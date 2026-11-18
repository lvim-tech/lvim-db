-- lvim-db.ui.editor: the top-right SQL EDITOR of the workspace tab.
--
-- A genuine EDITABLE scratch buffer (filetype `sql`, so treesitter / LSP / lvim-cmp all work on it),
-- kept as a nofile scratch that PERSISTS across `:LvimDb close`/reopen — the module holds the buffer
-- handle, so its unsaved SQL survives a workspace teardown.
--
-- LANGUAGE TOOLING — three layers, all through the ecosystem's own seams:
--   • COLOURING (treesitter): the buffer is real `sql`; because a scratch buffer never triggers
--     lvim-installer's automatic on-open offer, `ensure_buf` explicitly offers the unified install
--     prompt for the `sql` tooling (parser + LSP tools) via the manual `offer` API. Per-DRIVER
--     grammar: a MongoDB connection's statements are extended-JSON, so `set_active` switches the
--     buffer's GRAMMAR (not its filetype) through lvim-ts's `b:lvim_ts_lang` seam (DRIVER_LANG).
--   • LSP: the ft is genuine `sql`, so any SQL language server the user's config wires for that
--     filetype attaches here like on any file — lvim-db configures none itself.
--   • SCHEMA COMPLETION (lvim-cmp): `lvim-db.cmp` completes the ACTIVE connection's real
--     schemas/objects/columns straight from the daemon — see that module.
--
-- The user writes SQL here and runs it:
--   • NORMAL <CR>  — run the STATEMENT UNDER THE CURSOR (the buffer is split into statements on `;`,
--                    respecting string literals and comments; the one spanning the cursor line runs).
--   • VISUAL <CR>  — run the current selection verbatim.
--   • run_buffer   — run every statement in the buffer, in order, after saying how many there are.
-- Every run goes through `result.run_guarded`, so the destructive-statement guard + call-log/history
-- apply exactly as for any other run.
--
-- ACTIVE CONNECTION model — the editor runs against ONE bound connection, the "active" one:
--   • Expanding / selecting a connection in the drawer binds it (drawer calls `M.set_active`).
--   • Loading a saved query binds that query's connection.
--   • The bound connection is shown in the editor's WINBAR ("editor → <conn>") and is (re)bindable
--     anytime from the tree. When nothing is bound, a run offers a canonical picker of saved
--     connections (or, with none saved, tells the user to add one) — the "which connection?"
--     question is answered explicitly, never guessed.
--
-- Saved queries live in lvim-db's OWN sqlite store (the `queries` table, scoped per connection), not
-- as files — `save_query` upserts the buffer under a name; the drawer's per-connection "Queries"
-- branch lists them and loads one back with `M.load_query`.
--
---@module "lvim-db.ui.editor"

local api = vim.api
local ui = require("lvim-ui")
local config = require("lvim-db.config")

local M = {}

-- The buffer-local marker (a var, NOT the filetype — the filetype is real `sql`) by which the
-- workspace re-finds the editor window on a reopen.
local MARK = "lvim_db_editor"
-- Per-DRIVER grammar for the editor buffer: the filetype stays real `sql` (so LSP servers and
-- lvim-cmp attach to it), but the treesitter GRAMMAR follows the active connection's statement
-- dialect — MongoDB statements are extended-JSON commands, not SQL. Applied through lvim-ts's
-- buffer-local `b:lvim_ts_lang` seam; drivers absent from this map use the ft's own grammar (sql).
---@type table<string, string>
local DRIVER_LANG = { mongodb = "json" }
-- The buffer-local var remembering which saved query (name) the buffer was last loaded from, so
-- `save_query` can default to that name.
local QNAME = "lvim_db_query_name"

---@class LvimDbEditorState
local state = {
    buf = nil, ---@type integer?  the persistent scratch SQL buffer
    active = nil, ---@type string?  the bound ("active") connection name
}

-- ── statement splitting ───────────────────────────────────────────────────────

--- Split SQL `text` into statements on top-level `;`, tracking each statement's 1-based line span.
--- A `;` inside a single/double/back-quoted string or a `--` line / `/* */` block comment does NOT
--- split — so a semicolon in a literal or comment never mis-cuts a statement.
---@param text string
---@return { sql: string, sline: integer, eline: integer }[]
local function split_statements(text)
    local stmts = {}
    local n = #text
    local line = 1
    local seg = {} ---@type string[]  chars of the current statement
    local seg_start = nil ---@type integer?  line of the first non-blank char
    -- lexer state: single-quote, double-quote, back-quote, line-comment, block-comment
    local sq, dq, bq, lc, bc = false, false, false, false, false

    local function push(ch)
        seg[#seg + 1] = ch
        if seg_start == nil and not ch:match("%s") then
            seg_start = line
        end
    end
    local function flush(endline)
        local sql = vim.trim(table.concat(seg))
        if sql ~= "" then
            stmts[#stmts + 1] = { sql = sql, sline = seg_start or endline, eline = endline }
        end
        seg = {}
        seg_start = nil
    end

    local i = 1
    while i <= n do
        local ch = text:sub(i, i)
        local nx = text:sub(i + 1, i + 1)
        if lc then
            push(ch)
            if ch == "\n" then
                lc = false
            end
        elseif bc then
            push(ch)
            if ch == "*" and nx == "/" then
                push(nx)
                i = i + 1
                bc = false
            end
        elseif sq then
            push(ch)
            if ch == "'" then
                sq = false -- a doubled '' re-enters on the next char, so string state stays correct
            end
        elseif dq then
            push(ch)
            if ch == '"' then
                dq = false
            end
        elseif bq then
            push(ch)
            if ch == "`" then
                bq = false
            end
        elseif ch == "-" and nx == "-" then
            push(ch)
            push(nx)
            i = i + 1
            lc = true
        elseif ch == "/" and nx == "*" then
            push(ch)
            push(nx)
            i = i + 1
            bc = true
        elseif ch == "'" then
            push(ch)
            sq = true
        elseif ch == '"' then
            push(ch)
            dq = true
        elseif ch == "`" then
            push(ch)
            bq = true
        elseif ch == ";" then
            flush(line)
        else
            push(ch)
        end
        if ch == "\n" then
            line = line + 1
        end
        i = i + 1
    end
    flush(line) -- the trailing statement (no terminating `;`)
    return stmts
end

--- Split MongoDB `text` into top-level JSON command documents (brace-balanced, string/escape aware) — each
--- `{ … }` is one statement, so a buffer of several `{...}` documents runs one per `<CR>`, not all as one
--- (which the mongo driver rejects: "statement must be a JSON document: trailing characters"). Braces
--- inside a `"…"` string never count.
---@param text string
---@return { sql: string, sline: integer, eline: integer }[]
local function split_json_docs(text)
    local stmts, seg, seg_start, line = {}, {}, nil, 1
    local depth, instr, esc = 0, false, false
    local function push(ch)
        seg[#seg + 1] = ch
        if seg_start == nil and not ch:match("%s") then
            seg_start = line
        end
    end
    local function flush(endline)
        local s = vim.trim(table.concat(seg))
        if s ~= "" then
            stmts[#stmts + 1] = { sql = s, sline = seg_start or endline, eline = endline }
        end
        seg, seg_start = {}, nil
    end
    for i = 1, #text do
        local ch = text:sub(i, i)
        push(ch)
        if instr then
            if esc then
                esc = false
            elseif ch == "\\" then
                esc = true
            elseif ch == '"' then
                instr = false
            end
        elseif ch == '"' then
            instr = true
        elseif ch == "{" then
            depth = depth + 1
        elseif ch == "}" then
            depth = depth - 1
            if depth == 0 then
                flush(line)
            end
        end
        if ch == "\n" then
            line = line + 1
        end
    end
    flush(line) -- any trailing remainder (an unbalanced tail)
    return stmts
end

--- Split `text` into one statement per NON-blank, non-comment line — the Redis shape (a command per line;
--- `#` / `//` lines are comments).
---@param text string
---@return { sql: string, sline: integer, eline: integer }[]
local function split_lines(text)
    local stmts = {}
    local line = 0
    for _, l in ipairs(vim.split(text, "\n", { plain = true })) do
        line = line + 1
        local t = vim.trim(l)
        if t ~= "" and not t:match("^#") and not t:match("^//") then
            stmts[#stmts + 1] = { sql = t, sline = line, eline = line }
        end
    end
    return stmts
end

--- Split `text` into statements for `driver`: `;`-delimited for SQL, brace-balanced JSON documents for
--- MongoDB, one-per-line for Redis. The ONE place statement boundaries are decided.
---@param text string
---@param driver string?
---@return { sql: string, sline: integer, eline: integer }[]
local function split(text, driver)
    if driver == "mongodb" then
        return split_json_docs(text)
    elseif driver == "redis" then
        return split_lines(text)
    end
    return split_statements(text)
end

--- The statement (text) spanning `cursor_line` in `buf`, split per the active `driver`: the one whose line
--- span contains the cursor, else the nearest statement starting at or before it, else the first. nil when
--- the buffer holds no statement.
---@param buf integer
---@param cursor_line integer  1-based
---@param driver string?
---@return string?
local function statement_at(buf, cursor_line, driver)
    local text = table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    local stmts = split(text, driver)
    if #stmts == 0 then
        return nil
    end
    for _, s in ipairs(stmts) do
        if cursor_line >= s.sline and cursor_line <= s.eline then
            return s.sql
        end
    end
    -- Cursor in a blank gap: prefer the last statement starting at/before it, else the first.
    local best
    for _, s in ipairs(stmts) do
        if s.sline <= cursor_line then
            best = s
        end
    end
    return (best or stmts[1]).sql
end

-- ── active connection ─────────────────────────────────────────────────────────

--- The currently bound ("active") connection name, or nil.
---@return string?
function M.active_conn()
    return state.active
end

--- Resolve a LIVE daemon connection for `conn_name` — reusing the drawer's open connection when
--- present, else connecting from the store — then `cb(conn_id, driver)`.
---@param conn_name string
---@param cb fun(conn_id: integer, driver: string)
local function with_conn(conn_name, cb)
    local db = require("lvim-db")
    local live, driver = require("lvim-db.ui.drawer").live_conn(conn_name)
    if live then
        cb(live, driver or "")
        return
    end
    db.connect_saved(conn_name, function(conn_id, err)
        if err or not conn_id then
            vim.schedule(function()
                vim.notify("lvim-db: connect '" .. conn_name .. "' failed: " .. tostring(err), vim.log.levels.ERROR)
            end)
            return
        end
        -- A query-triggered connect: hand the live link to the drawer so its tree reflects it (the Schema
        -- gate becomes the real tree) and later runs reuse this one connection instead of opening a second.
        pcall(require("lvim-db.ui.drawer").adopt, conn_name, conn_id)
        local saved = db.store.get_connection(conn_name)
        cb(conn_id, saved and saved.driver or "")
    end)
end

--- The editor window's winbar string for the current active connection — the NATIVE-SPLIT TITLE
--- canon (the drawer's "DATABASES" band): the whole bar wears the blue peek-title tint (set as
--- WinBar in the window's winhighlight, below) and the text sits centred: `EDITOR 󰅂 <conn>`.
---@return string
local function winbar_text()
    local arrow = "󰅂" -- the set-wide separator/pointer
    local name = state.active and (state.active:gsub("%%", "%%%%")) -- escape % against a `a%b` name
        or "(no connection)"
    return ("%%=EDITOR %s %s%%="):format(arrow, name)
end

--- Repaint the editor window's winbar (no-op when the workspace / editor window is not present).
function M.update_winbar()
    local win = require("lvim-db.ui.workspace").editor_win()
    if win and api.nvim_win_is_valid(win) then
        pcall(function()
            -- The blue title band exactly like a native-split surface title (drawer/outline).
            -- Deeper tint while the editor is the CURRENT window (WinBar), resting tint otherwise (WinBarNC).
            vim.wo[win].winhighlight = "WinBar:LvimUiPeekTitleHover,WinBarNC:LvimUiPeekTitle"
            vim.wo[win].winbar = winbar_text()
        end)
    end
end

--- Offer the unified install prompt for `ft`'s tooling (its treesitter parser + any missing
--- LSP tools). The editor is a SCRATCH buffer, so lvim-installer's automatic on-open offer
--- (real file buffers only, by design) never fires for it — the manual `offer` API is the
--- sanctioned seam for exactly this. The installer dedupes/snoozes/persists declines itself,
--- and shows nothing when nothing is missing.
---@param ft string
local function offer_tooling(ft)
    local ok_installer, installer = pcall(require, "lvim-installer")
    if ok_installer and installer.offer then
        installer.offer(ft)
    end
end

--- Re-resolve the editor buffer's treesitter GRAMMAR from the active connection's driver
--- (see DRIVER_LANG) and re-activate lvim-ts when it changed. No-op before the buffer exists.
--- The driver of the active connection (nil when nothing is bound). Drives the per-dialect grammar +
--- starter placeholder.
---@return string?
local function active_driver()
    if not state.active then
        return nil
    end
    local saved = require("lvim-db").store.get_connection(state.active)
    return saved and saved.driver or nil
end

local function apply_lang()
    if not (state.buf and api.nvim_buf_is_valid(state.buf)) then
        return
    end
    local driver = active_driver()
    local lang = driver and DRIVER_LANG[driver] or nil ---@type string?
    if vim.b[state.buf].lvim_ts_lang == lang then
        return
    end
    vim.b[state.buf].lvim_ts_lang = lang
    if lang then
        offer_tooling(lang) -- the override grammars map 1:1 to a filetype (json), so ft == lang
    end
    local ok_ts, ts = pcall(require, "lvim-ts")
    if ok_ts and ts.activate then
        ts.activate(state.buf)
    end
end

--- Bind `conn_name` as the editor's active connection, refresh the winbar and re-resolve the
--- buffer's grammar for the connection's dialect. nil clears it.
---@param conn_name string?
function M.set_active(conn_name)
    state.active = conn_name
    M.update_winbar()
    apply_lang()
    -- The hint is the DRIVER's, so binding another connection changes what an empty editor suggests.
    M.paint_hint()
end

-- ── running ───────────────────────────────────────────────────────────────────

--- Run free-text `statement` against the active connection (guarded). With no active connection, open a
--- canonical picker of saved connections to bind one first (or tell the user to add one). `on_done` fires
--- when the statement resolves — the seam `run_all` chains on for a multi-statement buffer.
---@param statement string
---@param on_done fun()?
local function run(statement, on_done)
    statement = vim.trim(statement or "")
    if statement == "" then
        if on_done then
            on_done() -- an empty split segment: skip to the next statement
        else
            vim.notify("lvim-db: nothing to run", vim.log.levels.WARN)
        end
        return
    end
    local conn_name = state.active
    if conn_name then
        with_conn(conn_name, function(conn_id, driver)
            require("lvim-db.ui.result").run_guarded(conn_id, conn_name, driver, statement, nil, on_done)
        end)
        return
    end
    -- No active connection — answer "which connection?" explicitly through the canonical picker.
    local conns = require("lvim-db").store.list_connections()
    if #conns == 0 then
        vim.notify(
            "lvim-db: no active connection — add one with :LvimDb add, then connect it in the tree",
            vim.log.levels.WARN
        )
        return
    end
    local items = {}
    for _, cn in ipairs(conns) do
        items[#items + 1] = { label = ("  %s (%s)"):format(cn.name, cn.driver), name = cn.name }
    end
    ui.select({
        title = "Run against connection",
        items = items,
        callback = function(confirmed, idx)
            if not confirmed then
                return
            end
            local name = items[idx].name
            M.set_active(name)
            with_conn(name, function(conn_id, driver)
                require("lvim-db.ui.result").run_guarded(conn_id, name, driver, statement, nil, on_done)
            end)
        end,
    })
end

--- Run each statement in `stmts` in ORDER — the next only after the previous RESOLVES — so a
--- multi-statement buffer (several mongo documents / redis commands) runs all of them without racing the
--- result dock or the connection. The dock ends on the last statement's result; the call log shows each.
---@param stmts { sql: string }[]
local function run_all(stmts)
    local i = 0
    local function step(ok)
        -- STOPS on the first failure (or refusal), rather than attempting the rest: statement three usually
        -- depends on statement two, so carrying on after a failed `CREATE TABLE` only produces a second error
        -- about a table that was never going to exist. How far it got is said, because "it stopped" and "it
        -- ran them all" must not look the same.
        if ok == false then
            vim.notify(
                ("lvim-db: stopped at statement %d of %d"):format(i, #stmts),
                vim.log.levels.WARN
            )
            return
        end
        i = i + 1
        local s = stmts[i]
        if not s then
            return
        end
        run(s.sql, step)
    end
    step()
end

--- Run the statement under the cursor (NORMAL <CR>).
function M.run_statement()
    local buf = M.ensure_buf()
    local win = require("lvim-db.ui.workspace").editor_win()
    local line = (win and api.nvim_win_is_valid(win)) and api.nvim_win_get_cursor(win)[1]
        or api.nvim_win_get_cursor(0)[1]
    local stmt = statement_at(buf, line, active_driver())
    if not stmt then
        vim.notify("lvim-db: no statement under the cursor", vim.log.levels.WARN)
        return
    end
    run(stmt)
end

--- Run the current visual selection (VISUAL <CR>) — ONLY what is selected. SQL runs the selection as one;
--- The statements in `text`, as the ENGINE cuts them (`query.split`, protocol 21).
---
--- Asked of the engine for EVERY dialect, because every dialect's boundaries are facts about it: a semicolon
--- inside a string or a `$$` body is not one, two JSON documents are two commands however they are laid out,
--- a Redis buffer is one command per line, and a Flux pipeline is not cut at all. This client used to decide
--- all of that by driver name, and the engine has two clients that would each have had to get it right.
---
--- Falls back to the local splitters for an engine too old to be asked, and to "the text as one statement"
--- when the question fails — never to a guess.
---@param text string
---@param driver string?
---@param cb fun(statements: string[])
local function statements_of(text, driver, cb)
    if not (driver and require("lvim-db.proto").has(21)) then
        local out = {}
        for _, s in ipairs(split(text, driver)) do
            out[#out + 1] = s.sql
        end
        return cb(out)
    end
    require("lvim-db.daemon").request("query.split", { driver = driver, text = text }, function(res, err)
        local stmts = type(res) == "table" and res.statements or nil
        vim.schedule(function()
            if err or type(stmts) ~= "table" or #stmts == 0 then
                return cb({ text })
            end
            cb(stmts)
        end)
    end)
end

--- Run the current visual selection (VISUAL <CR>) — ONLY what is selected, every statement in it, in order.
---
--- No "how many?" question here, unlike `run_buffer`: a selection IS the answer to that question. Where the
--- boundaries are is still the engine's to say.
function M.run_selection()
    local buf = api.nvim_get_current_buf()
    local s = api.nvim_buf_get_mark(buf, "<")
    local e = api.nvim_buf_get_mark(buf, ">")
    local text = table.concat(api.nvim_buf_get_lines(buf, s[1] - 1, e[1], false), "\n")
    if vim.trim(text) == "" then
        vim.notify("lvim-db: nothing selected to run", vim.log.levels.WARN)
        return
    end
    statements_of(text, active_driver(), function(stmts)
        if #stmts <= 1 then
            run(stmts[1] or text)
            return
        end
        local list = {}
        for _, sql in ipairs(stmts) do
            list[#list + 1] = { sql = sql }
        end
        run_all(list)
    end)
end

--- Run the whole buffer. SQL sends it as one batch (the driver runs the `;`-separated statements). A
--- MongoDB / Redis buffer can't be one request (the mongo driver rejects several documents: "trailing
--- characters"), so it runs EVERY document / command in order — no selection needed.
function M.run_buffer()
    local buf = M.ensure_buf()
    local text = table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    if vim.trim(text) == "" then
        vim.notify("lvim-db: nothing to run", vim.log.levels.WARN)
        return
    end
    statements_of(text, active_driver(), function(stmts)
        if #stmts <= 1 then
            run(stmts[1] or text)
            return
        end
        -- MORE THAN ONE. Not run silently: "run buffer" on a file of eight statements is a different act
        -- from running one, and the count is the thing worth knowing BEFORE it starts. Cancelling runs
        -- nothing at all, which is the third answer and the reason this is a list and not a yes/no.
        local items = {
            { label = ("  run all %d, in order"):format(#stmts), all = true },
            { label = "  run only the first", all = false },
        }
        require("lvim-ui").select({
            title = ("%d statements in this buffer"):format(#stmts),
            items = items,
            callback = function(confirmed, idx)
                if not (confirmed and items[idx]) then
                    return
                end
                if not items[idx].all then
                    run(stmts[1])
                    return
                end
                local list = {}
                for _, sql in ipairs(stmts) do
                    list[#list + 1] = { sql = sql }
                end
                run_all(list)
            end,
        })
    end)
end

-- ── saving / loading queries ──────────────────────────────────────────────────

--- Save the buffer's SQL as a named query under the active connection (upsert; confirm-overwrite).
function M.save_query()
    local buf = M.ensure_buf()
    local sql = table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    if vim.trim(sql) == "" then
        vim.notify("lvim-db: nothing to save (the editor is empty)", vim.log.levels.WARN)
        return
    end
    local conn_name = state.active
    if not conn_name then
        vim.notify(
            "lvim-db: no active connection — connect/select one in the tree to save a query under it",
            vim.log.levels.WARN
        )
        return
    end
    local default = vim.b[buf][QNAME]
    ui.input({
        title = ("Save query — %s"):format(conn_name),
        default = default or "",
        callback = function(ok, name)
            if not ok or not name or vim.trim(name) == "" then
                return
            end
            name = vim.trim(name)
            local db = require("lvim-db")
            local function do_save()
                db.store.save_query(conn_name, name, sql)
                vim.b[buf][QNAME] = name
                require("lvim-db.ui.drawer").refresh()
                vim.notify(("lvim-db: saved query '%s' for '%s'"):format(name, conn_name), vim.log.levels.INFO)
            end
            -- Confirm an overwrite ONLY when it would clobber a DIFFERENT existing query (renaming the
            -- currently-loaded one onto itself is just a re-save, no prompt).
            if name ~= default and db.store.get_query(conn_name, name) then
                ui.confirm({
                    title = "Overwrite query",
                    message = ("A query named '%s' already exists for '%s'. Overwrite it?"):format(name, conn_name),
                    callback = function(yes)
                        if yes then
                            do_save()
                        end
                    end,
                })
            else
                do_save()
            end
        end,
    })
end

--- Load a saved query into the editor buffer (replacing its content), bind that query's connection
--- as active, remember the name (so a later save defaults to it), and focus the editor window.
---@param conn_name string
---@param name string
function M.load_query(conn_name, name)
    local q = require("lvim-db").store.get_query(conn_name, name)
    if not q then
        vim.notify(("lvim-db: no saved query '%s' for '%s'"):format(name, conn_name), vim.log.levels.WARN)
        return
    end
    local buf = M.ensure_buf()
    vim.bo[buf].modifiable = true
    api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(q.sql or "", "\n", { plain = true }))
    vim.b[buf][QNAME] = name
    M.set_active(conn_name)
    require("lvim-db.ui.workspace").focus_editor()
end

--- Load arbitrary TEXT into the editor buffer (replacing its content), bind `conn_name` as active, and
--- focus the editor. The generic half of `load_query`: the drawer's `DDL` facet drops a CREATE statement in
--- here, so it lands in the one place that already syntax-highlights, yanks and re-runs SQL — instead of a
--- read-only float that can do none of those.
---
--- The query NAME is cleared: this text did not come from a saved query, and leaving the previous name bound
--- would make the next save silently overwrite THAT query with this DDL.
---@param conn_name string
---@param text string
function M.load_text(conn_name, text)
    local buf = M.ensure_buf()
    vim.bo[buf].modifiable = true
    api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text or "", "\n", { plain = true }))
    vim.b[buf][QNAME] = nil
    M.set_active(conn_name)
    require("lvim-db.ui.workspace").focus_editor()
end

--- Start a NEW query: BLANK the editor (empty) and UNBIND the loaded query name, so the next `save_query`
--- prompts for a FRESH name (a new saved query) instead of defaulting to — and overwriting — the one that
--- was loaded. Focuses the editor.
function M.new_query()
    local buf = M.ensure_buf()
    vim.b[buf][QNAME] = nil -- the next save is a NEW query, not a re-save of the loaded one
    vim.bo[buf].modifiable = true
    api.nvim_buf_set_lines(buf, 0, -1, false, { "" })
    require("lvim-db.ui.workspace").focus_editor()
end

-- ── the help window (the canonical cheatsheet) ───────────────────────────────

-- Key id → description, in display order. Built from the LIVE `config.keys.editor`, so a rebind
-- shows and a key set to `false` drops its row.
---@type { [1]: string, [2]: string }[]
local HELP = {
    { "run_statement", "run the statement under the cursor" },
    { "run_selection", "run the visual selection" },
    { "run_buffer", "run the whole buffer" },
    { "new_query", "start a new query (blank editor)" },
    { "save_query", "save the buffer as a named query" },
    { "help", "this help" },
}

--- The editor's keymap cheatsheet — the shared `lvim-ui.help` component owns the rows/striping/
--- colours/window; this only supplies the plugin's LIVE keys.
local function show_help()
    local k = config.keys.editor
    local items = {}
    for _, e in ipairs(HELP) do
        local lhs = k[e[1]]
        if lhs then
            items[#items + 1] = { lhs, e[2] }
        end
    end
    ui.help({
        title = "SQL editor keymaps",
        items = items,
        close_keys = { "q", "<Esc>", k.help or "<localleader>?" },
    })
end

-- ── the footer button bar ─────────────────────────────────────────────────────

--- A key's DISPLAY form for the footer chips: `<localleader>` resolved to the user's actual
--- leader (space reads "SPC"), `<CR>` to the return glyph — so a chip shows the key a finger
--- actually presses, not the mapping notation.
---@param lhs string|false
---@return string?
local function pretty_key(lhs)
    if type(lhs) ~= "string" then
        return nil
    end
    local ll = vim.g.maplocalleader or "\\"
    if ll == " " then
        ll = "SPC "
    end
    local s = lhs:gsub("<localleader>", ll):gsub("<[Cc]%-CR>", "\u{f0634}\u{f0311}"):gsub("<CR>", "\u{f0311}"):gsub("<Esc>", "Esc")
    return s
end

---@type table?  the attached footer-bar handle (an LvimUiWinFooter; closed with its window)
local footer_handle = nil

--- The editor's footer chips, from the LIVE `config.keys.editor` (a key set to `false` drops
--- its chip). Display + click only — the keys themselves are bound buffer-locally in set_keys.
---@return table[]
local function footer_items()
    local surface = require("lvim-ui.surface")
    local k = config.keys.editor
    local defs = {
        { key = k.run_statement, name = "run", run = M.run_statement },
        { key = k.run_buffer, name = "run buffer", run = M.run_buffer },
        { key = k.new_query, name = "new", run = M.new_query },
        { key = k.save_query, name = "save query", run = M.save_query },
        { key = k.help, name = "help", run = show_help },
    }
    local items = {}
    for _, d in ipairs(defs) do
        local disp = pretty_key(d.key)
        if disp then
            items[#items + 1] = surface.button({ name = d.name, key = disp, style = "action", run = d.run }, "action")
        end
    end
    return items
end

--- Attach (or re-attach) the button bar to the editor's window — called by the workspace when it
--- hosts the editor. The bar auto-closes with its window, so a re-open just attaches a fresh one.
---@param win integer
function M.attach_footer(win)
    if footer_handle then
        footer_handle.close()
        footer_handle = nil
    end
    footer_handle = require("lvim-ui.winband").attach(win, {
        items = footer_items(),
        align = "center",
        -- Keyboard footer nav: the bar is a layer between the editor and the result below it. `<C-j>` on the
        -- editor enters the bar (see set_keys); the bar's own `<C-j>` runs THIS to descend onto the result.
        nav_down = function()
            pcall(vim.cmd.wincmd, "j")
        end,
    })
end

-- ── buffer setup ──────────────────────────────────────────────────────────────

--- Install the editor's buffer-local keymaps (all from `config.keys.editor`; a `false` value leaves
--- the key unbound). The editor is an EDITABLE buffer, so the run/save keys are chords or leader
--- sequences (never bare letters, which would collide with typing); `<CR>` is the primary run gesture
--- (normal = statement under cursor, visual = the selection) matching the drawer/result `<CR>` action.
---@param buf integer
local function set_keys(buf)
    local k = config.keys.editor
    local function nmap(lhs, fn, desc)
        if lhs then
            vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true, desc = desc })
        end
    end
    nmap(k.run_statement, M.run_statement, "lvim-db: run statement under cursor")
    if k.run_selection then
        vim.keymap.set("x", k.run_selection, function()
            -- Leave visual mode so the '< / '> marks are set, then run the selection.
            api.nvim_feedkeys(api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
            M.run_selection()
        end, { buffer = buf, nowait = true, silent = true, desc = "lvim-db: run selection" })
    end
    nmap(k.run_buffer, M.run_buffer, "lvim-db: run whole buffer")
    nmap(k.new_query, M.new_query, "lvim-db: new query")
    nmap(k.save_query, M.save_query, "lvim-db: save query")
    nmap(k.help, show_help, "lvim-db: editor keymaps")
    -- Region navigation: the tree, editor and full-width result are one coherent set of tiled windows
    -- (see the workspace), so `<C-h/k/l>` step between them. `<C-j>` (down) is LAYER-BY-LAYER: it enters the
    -- editor's OWN footer bar first (the bar's `<C-j>` then descends onto the result), so the footer chips
    -- are keyboard-reachable and never skipped.
    for lhs, nav in pairs({ ["<C-h>"] = "h", ["<C-k>"] = "k", ["<C-l>"] = "l" }) do
        vim.keymap.set("n", lhs, function()
            pcall(vim.cmd.wincmd, nav)
        end, { buffer = buf, nowait = true, silent = true, desc = "lvim-db: focus " .. nav .. " region" })
    end
    vim.keymap.set("n", "<C-j>", function()
        if footer_handle and footer_handle.enter then
            footer_handle.enter()
        else
            pcall(vim.cmd.wincmd, "j")
        end
    end, { buffer = buf, nowait = true, silent = true, desc = "lvim-db: enter the editor footer bar" })
end


-- ── what an empty editor suggests ────────────────────────────────────────────

---@type integer the namespace for the ghost hint on an empty buffer
local HINT_NS = api.nvim_create_namespace("lvim_db_editor_hint")

--- Show the active driver's own `hint` on an empty buffer, as GHOST TEXT.
---
--- The engine declares what an empty editor should suggest, in the language the connection actually speaks
--- (`DriverMeta.hint`, protocol 3): `SELECT * FROM table LIMIT 100` for SQL, `{"find": "collection", "limit":
--- 50}` for MongoDB, `GET key` for Redis. A client that showed SQL for all of them invited SQL into a MongoDB
--- connection, which answers `statement must be a JSON document: expected value at line 1 column 1`.
---
--- Virtual text, NOT buffer content — which is what keeps the old decision ("start empty, the user writes
--- from scratch") intact: there is nothing to delete, nothing to run by accident, and `run_buffer` on an
--- untouched editor still has nothing to send. It goes the moment anything is typed, and comes back if the
--- buffer is emptied again.
local function paint_hint()
    local buf = state.buf
    if not (buf and api.nvim_buf_is_valid(buf)) then
        return
    end
    api.nvim_buf_clear_namespace(buf, HINT_NS, 0, -1)
    local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
    if #lines > 1 or vim.trim(lines[1] or "") ~= "" then
        return
    end
    local driver = active_driver()
    local hint = driver and require("lvim-db.proto").hint(driver) or ""
    if hint == "" then
        return -- an engine that said nothing suggests nothing, rather than being guessed for
    end
    pcall(api.nvim_buf_set_extmark, buf, HINT_NS, 0, 0, {
        virt_text = { { hint, "Comment" } },
        virt_text_pos = "overlay",
    })
end

M.paint_hint = paint_hint

--- Ensure the persistent editor scratch buffer exists (creating + configuring it once) and return
--- it. A nofile `sql` scratch marked with `MARK`, seeded with the run/save keys and, while it is empty, the
--- active driver's own hint as ghost text.
---@return integer
function M.ensure_buf()
    if state.buf and api.nvim_buf_is_valid(state.buf) then
        return state.buf
    end
    local buf = api.nvim_create_buf(false, true)
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].swapfile = false
    vim.bo[buf].filetype = "sql" -- REAL sql, so treesitter / LSP / lvim-cmp all work here
    vim.b[buf][MARK] = true
    -- lvim-cmp skips scratch buffers (they are usually UI); this one is a genuine editor —
    -- opt it in through the buffer-local seam so completion runs like on a real file.
    vim.b[buf].lvim_cmp_enable = true
    -- Start EMPTY — no starter template in the BUFFER (the user writes from scratch, in any dialect). What
    -- the engine suggests is drawn over the empty line as ghost text instead; see `paint_hint`.
    api.nvim_buf_set_lines(buf, 0, -1, false, { "" })
    set_keys(buf)
    state.buf = buf
    api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "BufEnter" }, {
        buffer = buf,
        desc = "lvim-db: the empty editor's ghost hint",
        callback = paint_hint,
    })
    -- The scratch buffer never triggers lvim-installer's automatic offer, so ask for the sql
    -- tooling (treesitter parser / LSP server) explicitly the one time the editor is created.
    offer_tooling("sql")
    apply_lang() -- a connection may already be active (bound from the drawer before the first open)
    return buf
end

return M
