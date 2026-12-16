-- lvim-db.ui.drawer: the persistent connections/schema side panel.
--
-- Built on lvim-ui.surface in NATIVE-SPLIT mode (the same window class as
-- lvim-files' tree — never a raw nvim_open_win), pinned to one edge and
-- registered as a `panel_ft` so lvim-utils.cursor hides the cursor while it is
-- the current window. The tree is three levels: saved CONNECTION → SCHEMA →
-- TABLE/VIEW/COLLECTION (a table expands once more to its COLUMNS). Each connection also carries a
-- "Queries" BRANCH listing its saved queries from lvim-db's own store (metadata, so it shows even when
-- the connection is disconnected); <CR> on a query loads it into the SQL editor, the delete key removes
-- it. Per-node actions: connect/expand (l or <CR>), collapse/disconnect (h), run a preview select on a
-- table (<CR>), add/edit/delete a connection, refresh. All schema data comes from the daemon through the
-- client API — the drawer holds no SQL.
--
---@module "lvim-db.ui.drawer"

local api = vim.api
local surface = require("lvim-ui.surface")
local config = require("lvim-db.config")
local hl = require("lvim-utils.highlight")
local colors = require("lvim-utils.colors")

local M = {}

-- kind → { icon, highlight } for the lead glyph + label (Nerd Font, single width).
local KIND = {
    connection = { icon = "", hl = "LvimDbConnection" }, -- saved, disconnected (nf-fa-plug U+F1E6)
    connection_open = { icon = "", hl = "LvimDbConnectionOpen" }, -- connected, live (nf-fa-database U+F1C0)
    schema = { icon = "", hl = "LvimDbSchema" }, -- nf-fa-sitemap U+F0E8
    queries = { icon = "", hl = "LvimDbQueries" }, -- saved-queries BRANCH (nf-fa-bookmark U+F02E)
    query = { icon = "", hl = "LvimDbQuery" }, -- one saved query (nf-fa-file-code-o U+F1C9)
    table = { icon = "", hl = "LvimDbTable" }, -- nf-fa-table U+F0CE
    view = { icon = "", hl = "LvimDbView" }, -- nf-fa-eye U+F06E
    collection = { icon = "", hl = "LvimDbCollection" }, -- nf-fa-cubes U+F1B3
    column = { icon = "", hl = "LvimDbColumn" }, -- nf-fa-columns U+F0DB
    -- The per-object HELPER rows (an expanded table's children): each is one FACET of the same object, so
    -- each carries its own glyph rather than repeating the object's. Deliberately NOT reusing `list`
    -- (U+F0CA) or `key` (U+F084) — those already mean a redis list / redis key, and one glyph meaning two
    -- things in the same tree means nothing.
    data = { icon = "", hl = "LvimDbData" }, -- nf-fa-list-ol U+F0CB — runs the bounded preview
    columns_h = { icon = "", hl = "LvimDbColumn" }, -- U+F0DB — the BRANCH of the column rows below it
    indexes_h = { icon = "", hl = "LvimDbIndex" }, -- nf-fa-sliders U+F1DE — the branch of index rows
    index = { icon = "", hl = "LvimDbIndex" }, -- one index
    ddl = { icon = "", hl = "LvimDbDdl" }, -- nf-fa-file-text-o U+F0F6 — the CREATE statement
    key = { icon = "", hl = "LvimDbKey" }, -- redis key (nf-fa-key U+F084)
    string = { icon = "", hl = "LvimDbKey" }, -- redis string (nf-fa-quote-left U+F10D)
    list = { icon = "", hl = "LvimDbKey" }, -- redis list (nf-fa-list-ul U+F0CA)
    hash = { icon = "", hl = "LvimDbKey" }, -- redis hash (nf-fa-hashtag U+F292)
    set = { icon = "", hl = "LvimDbKey" }, -- redis set (nf-fa-th U+F00A)
    zset = { icon = "", hl = "LvimDbKey" }, -- redis sorted set (nf-fa-sort-numeric-asc U+F162)
}
local CARET_OPEN = "󰅀" -- nf-md-chevron_down U+F0140
local CARET_CLOSED = "󰅂" -- nf-md-chevron_right U+F0142
local LOCK = "" -- nf-fa-lock U+F023 (link encrypted: native TLS or SSH tunnel)
local UNLOCK = "" -- nf-fa-unlock U+F09C (link is plaintext)
local ICON_DRIVER = "" -- nf-fa-cog U+F013 (the connection-info Driver row)
local ICON_HOST = "" -- nf-fa-server U+F233 (the connection-info Host row)

---@class LvimDbDrawerState
local state = {
    surface = nil, ---@type table?
    buf = nil, ---@type integer?
    win = nil, ---@type integer?
    rows = {}, ---@type table[]  the flat list of visible rows (1-based → row descriptor)
    ---@type table<string, LvimDbDrawerConn>  connection name → live drawer state
    conns = {},
    ns = api.nvim_create_namespace("LvimDbDrawer"),
    content_hls = {}, ---@type table[]  the last render's fg spans ({line, col_start, col_end, group}); re-applied by paint()
    nrows = 0, ---@type integer  how many rows the last render wrote (so paint() can stripe them)
    footer_ctx = nil, ---@type "connected"|"disconnected"|"none"|nil  the focused row's state the footer was last built for
}

---@class LvimDbDrawerConn
---@field name string
---@field driver string
---@field conn_id integer?    daemon connection id once connected
---@field encrypted boolean?  whether the live link negotiated TLS
---@field tunneled boolean?   whether the live link rides an SSH tunnel
---@field expanded boolean
---@field queries_open boolean?  whether the connection's saved-queries branch is expanded
---@field nodes table[]?      schema tree from the daemon (schema → children)
---@field open table<string, boolean>  expand state keyed by "schema" / "schema.table"

--- The live config.
local function ns()
    return state.ns
end

--- The live daemon conn_id for a saved connection name, if it is connected in
--- the drawer right now (so the editor / ad-hoc runs reuse the open connection).
---@param name string
---@return integer? conn_id
---@return string? driver
function M.live_conn(name)
    local c = state.conns[name]
    if c and c.conn_id then
        return c.conn_id, c.driver
    end
    return nil, c and c.driver or nil
end

--- Whether the drawer is open.
---@return boolean
function M.is_open()
    return state.surface ~= nil and state.win ~= nil and api.nvim_win_is_valid(state.win)
end

-- ── render ───────────────────────────────────────────────────────────────────

--- A glyph as its lvim-icons IMAGE where UI icons are images ("material"): the image cells and the image's
--- group. A glyph with no image there comes back padded to the same two cells (rows stay aligned) and nil;
--- in every other mode it comes back as given, with nil.
---@param glyph string
---@param group string
---@return string text, string? img_hl
local function ui_icon(glyph, group)
    if glyph == "" then
        return glyph, nil
    end
    local t, h, img = require("lvim-utils.icons").ui_text(glyph, group)
    return t, img and h or nil
end

--- Append one visual row and record its descriptor.
---@param lines string[]
---@param hls table[]   {line, col_start, col_end, group}
---@param descr table   the row descriptor (kind, ref, depth, …)
---@param depth integer
---@param caret string?  the expand caret ("" when a leaf)
---@param icon string
---@param icon_hl string
---@param label string
---@param label_hl string
---@param suffix string?  a dim trailing note (e.g. child count)
---@param tail string?     a SECOND trailing segment coloured `tail_hl` (e.g. the connection lock glyph)
---@param tail_hl string?
---@param caret_hl string?  the caret colour (default `LvimDbCaret`, yellow — every tree caret is yellow)
---@param suffix_hl string?  the suffix colour (default the dim count; a connection row passes yellow)
local function push_row(
    lines,
    hls,
    descr,
    depth,
    caret,
    icon,
    icon_hl,
    label,
    label_hl,
    suffix,
    tail,
    tail_hl,
    caret_hl,
    suffix_hl
)
    local indent = string.rep("  ", depth)
    local caret_str = caret ~= "" and (caret .. " ") or "  "
    -- Glyphs as their lvim-icons IMAGES where UI icons are images ("material"), each painted with the image's
    -- own group (its fg IS the image id). The caret image fills the caret's two cells (glyph + blank), so a
    -- child's caret still sits under its parent's icon.
    local caret_len = #caret
    caret_hl = caret_hl or "LvimDbCaret"
    if caret ~= "" then
        local t, img_hl = ui_icon(caret, caret_hl)
        if img_hl then
            caret_str, caret_len, caret_hl = t, #t, img_hl
        end
    end
    local icon_img
    icon, icon_img = ui_icon(icon, icon_hl)
    icon_hl = icon_img or icon_hl
    if tail then
        local tail_img
        tail, tail_img = ui_icon(tail, tail_hl or "LvimDbCount")
        tail_hl = tail_img or tail_hl
    end
    local text = indent
        .. caret_str
        .. icon
        .. " "
        .. label
        .. (suffix and (" " .. suffix) or "")
        .. (tail and (" " .. tail) or "")
    local lineno = #lines
    lines[#lines + 1] = text
    local base = #indent
    -- caret
    if caret ~= "" then
        hls[#hls + 1] = { lineno, base, base + caret_len, caret_hl }
    end
    local icon_start = base + #caret_str
    hls[#hls + 1] = { lineno, icon_start, icon_start + #icon, icon_hl }
    local label_start = icon_start + #icon + 1
    hls[#hls + 1] = { lineno, label_start, label_start + #label, label_hl }
    local at = label_start + #label
    if suffix then
        hls[#hls + 1] = { lineno, at + 1, at + 1 + #suffix, suffix_hl or "LvimDbCount" }
        at = at + 1 + #suffix
    end
    if tail then
        hls[#hls + 1] = { lineno, at + 1, at + 1 + #tail, tail_hl or "LvimDbCount" }
    end
    state.rows[lineno + 1] = descr
end

-- object `obj.kind` → its bg WASH group base (the "Alt" variant is the zebra even-row). Redis key kinds all
-- share the key wash. Anything unmapped falls back to the table wash.
local OBJ_BG = {
    table = "LvimDbBgTable",
    view = "LvimDbBgView",
    collection = "LvimDbBgCollection",
    key = "LvimDbBgKey",
    string = "LvimDbBgKey",
    list = "LvimDbBgKey",
    hash = "LvimDbBgKey",
    set = "LvimDbBgKey",
    zset = "LvimDbBgKey",
}

--- The full-row bg WASH group for a row descriptor — its OWN accent tint (bg-only). Object rows alternate a
--- base/"Alt" pair (the zebra, keyed by `alt`); connection rows switch on the live link; column / empty rows
--- get no wash (nil → plain panel bg). The colour is bg-only so the node's label fg still reads over it.
---@param descr table?  the row descriptor from render()
---@param alt boolean   the zebra even-row (object rows only)
---@return string?
local function wash_group(descr, alt)
    if not descr then
        return nil
    end
    local kind = descr.kind
    if kind == "connection" then
        return (descr.conn and descr.conn.conn_id) and "LvimDbBgConnectionOpen" or "LvimDbBgConnection"
    elseif kind == "schema" then
        return "LvimDbBgSchema"
    elseif kind == "queries" then
        return "LvimDbBgQueries" -- the saved-queries BRANCH (a container row)
    elseif kind == "query" then
        return alt and "LvimDbBgQueryAlt" or "LvimDbBgQuery" -- saved-query leaves zebra like objects
    elseif kind == "object" then
        local base = OBJ_BG[descr.obj and descr.obj.kind] or "LvimDbBgTable"
        return alt and (base .. "Alt") or base
    end
    return nil -- column / empty → plain
end

--- Paint the drawer buffer: the full-row bg WASH per node kind UNDER the content fg spans the last
--- `render()` produced. Split out from `render()` because it must also run on CursorMoved so the selected
--- marker follows the cursor WITHOUT rebuilding the lines — and because a re-render rewrites the buffer and
--- wipes every extmark, the wash has to be (re)applied here, never set once on the side.
---
--- Wash policy (why bg-only, why per-kind colour):
---   • Every CONTAINER row (connection / schema / object) is tinted in ITS OWN accent (the "тинт" canon) so
---     the colour reads on both the label AND the row bg; COLUMN/field rows stay plain (leaf tier).
---   • The tint is bg-ONLY — a `line_hl_group` carrying a fg (as the shared msgarea groups do) would
---     override every label's colour, which is exactly why distinct colours would not read.
---   • OBJECT rows additionally alternate two depths (a zebra), keyed by OBJECT-row index (not absolute line
---     parity) so a run of sibling objects alternates cleanly even across an expanded table's column rows.
---   • The SELECTED row of ANY kind takes the stronger bg-only `LvimDbRowSel` as its cursor marker, so the
---     cursor is visible on a connection / schema / column row too — without wiping that row's node colour.
local function paint()
    if not (state.buf and api.nvim_buf_is_valid(state.buf)) then
        return
    end
    api.nvim_buf_clear_namespace(state.buf, ns(), 0, -1)
    local sel
    if state.win and api.nvim_win_is_valid(state.win) then
        sel = api.nvim_win_get_cursor(state.win)[1]
    end
    local obj_i, q_i = 0, 0
    for lineno = 0, state.nrows - 1 do
        local descr = state.rows[lineno + 1]
        local alt = false
        if descr and descr.kind == "object" then
            obj_i = obj_i + 1 -- advance for EVERY object row (even a selected one) so the zebra stays stable
            alt = (obj_i % 2) == 0
        elseif descr and descr.kind == "query" then
            q_i = q_i + 1 -- the saved-query leaves get their OWN zebra counter
            alt = (q_i % 2) == 0
        end
        local group = (sel == lineno + 1) and "LvimDbRowSel" or wash_group(descr, alt)
        if group then
            pcall(api.nvim_buf_set_extmark, state.buf, ns(), lineno, 0, { line_hl_group = group })
        end
    end
    for _, h in ipairs(state.content_hls) do
        pcall(api.nvim_buf_set_extmark, state.buf, ns(), h[1], h[2], {
            end_col = h[3],
            hl_group = h[4],
            priority = 220,
        })
    end
end

--- The HELPER rows an expanded object offers, in display order. Each is one facet of the SAME object, so
--- expanding a table answers "what can I know about this?" instead of dumping one fixed list.
---
--- `Indexes` / `DDL` appear ONLY where the driver advertises the capability (`caps.indexes` / `caps.ddl`).
--- That gate is the whole reason the daemon reports caps: support is genuinely uneven — a document/KV store
--- has no DDL at all, and several SQL engines expose indexes while having no server-side CREATE statement —
--- so a fixed list would grow rows that dead-end on half the engines. `Data` and `Columns` are unconditional:
--- every driver can preview an object, and `columns()` is a required trait method.
---@param conn LvimDbDrawerConn
---@return { id: string, kind: string, label: string, branch: boolean }[]
local function helpers_for(conn)
    local caps = require("lvim-db").caps(conn.driver)
    local out = {
        { id = "data", kind = "data", label = "Data", branch = false },
        { id = "columns", kind = "columns_h", label = "Columns", branch = true },
    }
    if caps.indexes then
        out[#out + 1] = { id = "indexes", kind = "indexes_h", label = "Indexes", branch = true }
    end
    if caps.ddl then
        out[#out + 1] = { id = "ddl", kind = "ddl", label = "DDL", branch = false }
    end
    return out
end

--- A short "1 unique · (email)" style suffix for an index row — the shape at a glance without opening it.
---@param idx table
---@return string
local function index_suffix(idx)
    local tags = {}
    if idx.primary then
        tags[#tags + 1] = "pk"
    elseif idx.unique then
        tags[#tags + 1] = "unique"
    end
    local cols = table.concat(idx.columns or {}, ", ")
    if cols ~= "" then
        tags[#tags + 1] = "(" .. cols .. ")"
    end
    return table.concat(tags, " ")
end

-- Forward declaration: the footer is rebuilt context-aware (connect ⇄ disconnect chip) from CursorMoved
-- and after a connect/disconnect flips a row's state — both of which run through code defined above this
-- point (M.refresh, render callbacks), so the name has to exist before them.
local update_footer

--- Rebuild the flat row list + render into the drawer buffer.
local function render()
    if not (state.buf and api.nvim_buf_is_valid(state.buf)) then
        return
    end
    state.rows = {}
    local lines, hls = {}, {}

    local names = vim.tbl_keys(state.conns)
    table.sort(names)
    if #names == 0 then
        lines[1] = "  no connections"
        hls[1] = { 0, 0, #lines[1], "LvimDbEmpty" }
        state.rows[1] = { kind = "empty" }
    end

    for _, name in ipairs(names) do
        local conn = state.conns[name]
        local connected = conn.conn_id ~= nil
        local kind = connected and "connection_open" or "connection"
        local caret = conn.expanded and CARET_OPEN or CARET_CLOSED
        -- Surface the encryption status once connected: a lock glyph (encrypted
        -- or tunnelled) or an open-lock warning (plaintext) — never silent.
        local lock = ""
        if connected then
            lock = (conn.encrypted or conn.tunneled) and LOCK or UNLOCK -- link encrypted (TLS/tunnel) vs plaintext
        end
        local suffix = conn.env and ("(%s · %s)"):format(conn.driver, conn.env:upper()) or ("(%s)"):format(conn.driver)
        -- PROD is the one tag that must be impossible to miss: the whole suffix takes the error colour.
        local suffix_hl = conn.env == "prod" and "DiagnosticError" or "LvimDbConnMeta"
        push_row(
            lines,
            hls,
            { kind = "connection", conn = conn },
            0,
            caret,
            KIND[kind].icon,
            KIND[kind].hl,
            name,
            KIND[kind].hl,
            suffix,
            lock ~= "" and lock or nil, -- the lock glyph
            "LvimDbConnMeta", -- tail_hl (lock)
            "LvimDbCaret", -- caret_hl (the ▸/▾ before the name — same yellow caret group as every other row)
            suffix_hl -- suffix_hl (the (driver · ENV) type)
        )

        -- The saved-queries BRANCH — metadata, so it shows under an expanded connection REGARDLESS of the
        -- live link (even disconnected). Its leaves come from lvim-db's own store, scoped to this connection.
        if conn.expanded then
            local queries = require("lvim-db").store.list_queries(name)
            local qcaret = (#queries > 0) and (conn.queries_open and CARET_OPEN or CARET_CLOSED) or ""
            push_row(
                lines,
                hls,
                { kind = "queries", conn = conn },
                1,
                qcaret,
                KIND.queries.icon,
                KIND.queries.hl,
                "Queries",
                KIND.queries.hl,
                ("(%d)"):format(#queries)
            )
            if conn.queries_open then
                for _, q in ipairs(queries) do
                    push_row(
                        lines,
                        hls,
                        { kind = "query", conn = conn, query = q },
                        2,
                        "",
                        KIND.query.icon,
                        KIND.query.hl,
                        q.name,
                        KIND.query.hl
                    )
                end
            end
        end

        -- SCHEMA gate: expanded but NOT connected → a single row. Opening it (or running a query) is what
        -- connects — prompting the keyring for a vaulted secret — so browsing a connection needs no password
        -- until you actually want its schema. Once connected, `conn.nodes` is set and the real tree renders.
        if conn.expanded and not conn.nodes then
            push_row(
                lines,
                hls,
                { kind = "schema_gate", conn = conn },
                1,
                CARET_CLOSED,
                KIND.schema.icon,
                KIND.schema.hl,
                "Schema",
                KIND.schema.hl,
                "(connect)"
            )
        end

        if conn.expanded and conn.nodes then
            for _, schema in ipairs(conn.nodes) do
                local skey = schema.name
                local sopen = conn.open[skey]
                local scaret = (#(schema.children or {}) > 0) and (sopen and CARET_OPEN or CARET_CLOSED) or ""
                push_row(
                    lines,
                    hls,
                    { kind = "schema", conn = conn, schema = schema },
                    1,
                    scaret,
                    KIND.schema.icon,
                    KIND.schema.hl,
                    schema.name,
                    KIND.schema.hl,
                    ("(%d)"):format(#(schema.children or {}))
                )
                if sopen then
                    for _, obj in ipairs(schema.children or {}) do
                        local okey = skey .. "." .. obj.name
                        local km = KIND[obj.kind] or KIND.table
                        local ocaret = conn.open[okey] and CARET_OPEN or CARET_CLOSED
                        push_row(
                            lines,
                            hls,
                            { kind = "object", conn = conn, schema = schema, obj = obj },
                            2,
                            ocaret,
                            km.icon,
                            km.hl,
                            obj.name,
                            km.hl
                        )
                        if conn.open[okey] then
                            -- The object's FACETS (Data / Columns / Indexes / DDL), then whichever of the
                            -- branch ones is itself expanded. `Columns` keeps the column rows exactly as they
                            -- rendered before — one level deeper, but never taken away.
                            for _, h in ipairs(helpers_for(conn)) do
                                local hkey = okey .. "#" .. h.id
                                local hkm = KIND[h.kind]
                                local hcaret = ""
                                if h.branch then
                                    hcaret = conn.open[hkey] and CARET_OPEN or CARET_CLOSED
                                end
                                push_row(
                                    lines,
                                    hls,
                                    { kind = "helper", conn = conn, schema = schema, obj = obj, helper = h },
                                    3,
                                    hcaret,
                                    hkm.icon,
                                    hkm.hl,
                                    h.label,
                                    hkm.hl
                                )
                                if h.id == "columns" and conn.open[hkey] and obj.columns then
                                    for _, col in ipairs(obj.columns) do
                                        push_row(
                                            lines,
                                            hls,
                                            { kind = "column", conn = conn, schema = schema, obj = obj, col = col },
                                            4,
                                            "",
                                            KIND.column.icon,
                                            KIND.column.hl,
                                            col.name,
                                            KIND.column.hl,
                                            col.type ~= "" and col.type or nil
                                        )
                                    end
                                elseif h.id == "indexes" and conn.open[hkey] and obj.indexes then
                                    if #obj.indexes == 0 then
                                        -- An engine that CAN list indexes and reports none: say so, rather
                                        -- than render an expanded branch with nothing under it (which reads
                                        -- as "still loading" / "broken").
                                        push_row(
                                            lines,
                                            hls,
                                            { kind = "empty", conn = conn },
                                            4,
                                            "",
                                            KIND.index.icon,
                                            "LvimDbEmpty",
                                            "(no indexes)",
                                            "LvimDbEmpty"
                                        )
                                    end
                                    for _, idx in ipairs(obj.indexes) do
                                        push_row(
                                            lines,
                                            hls,
                                            { kind = "index", conn = conn, schema = schema, obj = obj, index = idx },
                                            4,
                                            "",
                                            KIND.index.icon,
                                            KIND.index.hl,
                                            idx.name,
                                            KIND.index.hl,
                                            index_suffix(idx)
                                        )
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    vim.bo[state.buf].modifiable = true
    api.nvim_buf_set_lines(state.buf, 0, -1, false, lines)
    vim.bo[state.buf].modifiable = false
    -- Hand the fg spans + row count to paint(), which lays the stripes down and re-applies these on top —
    -- the same code path CursorMoved uses, so the render and the cursor-follow selection never diverge.
    state.content_hls = hls
    state.nrows = #lines
    paint()
end

--- Public: re-render if open (used after an async data fetch resolves). Also refreshes the context footer,
--- since an async resolve (a connect completing) flips the focused row's connect-state under a stationary
--- cursor — so the connect chip must become the disconnect chip without a cursor move.
function M.refresh()
    if M.is_open() then
        vim.schedule(function()
            render()
            if update_footer then
                update_footer()
            end
        end)
    end
end

-- ── data / actions ───────────────────────────────────────────────────────────

--- Load saved connections from the store into the drawer state (preserving any
--- live connection ids / expand state for names that still exist).
local function load_connections()
    local db = require("lvim-db")
    local saved = db.store.list_connections()
    local seen = {}
    for _, s in ipairs(saved) do
        seen[s.name] = true
        if not state.conns[s.name] then
            state.conns[s.name] = { name = s.name, driver = s.driver, expanded = false, open = {} }
        else
            state.conns[s.name].driver = s.driver
        end
        -- The environment tag (dev / test / stage / prod) rides in the spec; the tree shows it next to the name.
        local env = type(s.spec) == "table" and s.spec.env or nil
        state.conns[s.name].env = (type(env) == "string" and env ~= "") and env or nil
    end
    for name in pairs(state.conns) do
        if not seen[name] then
            state.conns[name] = nil
        end
    end
end

--- The row descriptor under the cursor.
---@return table?
local function current_row()
    if not state.win then
        return nil
    end
    local line = api.nvim_win_get_cursor(state.win)[1]
    return state.rows[line]
end

--- Expand a connection (connecting + fetching its schema if needed). Expanding a connection also SELECTS it:
--- it becomes the SQL editor's active connection. The row expands IMMEDIATELY (so the saved-queries branch
--- shows at once — it needs no live link); the schema tree fills in asynchronously once the connect resolves.
---@param conn LvimDbDrawerConn
--- Expand a connection — LAZILY: bind it as the editor's active connection and show its children (the
--- local saved Queries + a "Schema" gate), but do NOT connect. Browsing a connection needs no live link
--- (and no keyring prompt for a vaulted secret); the connect is DEFERRED to `load_schema` (opening the
--- Schema gate) or to actually running a query.
local function expand_connection(conn)
    require("lvim-db.ui.editor").set_active(conn.name) -- bind (does not connect); a run/gate connects on demand
    conn.expanded = true
    render()
end

--- Connect the saved connection (prompting the keyring for a vaulted secret) and load its schema tree —
--- the DEFERRED half of expanding a connection. Called when the user opens the "Schema" gate, and by the
--- editor's `adopt` after a query-triggered connect. Idempotent (a live/loading link returns at once).
local function load_schema(conn)
    if conn.conn_id then
        return
    end
    local db = require("lvim-db")
    db.connect_saved(conn.name, function(conn_id, err, info)
        if err or not conn_id then
            vim.notify("lvim-db: connect '" .. conn.name .. "' failed: " .. tostring(err), vim.log.levels.ERROR)
            return
        end
        conn.conn_id = conn_id
        conn.encrypted = info and info.encrypted or false
        conn.tunneled = info and info.tunneled or false
        db.structure(conn_id, function(nodes, serr)
            if serr then
                vim.notify("lvim-db: schema failed: " .. tostring(serr), vim.log.levels.ERROR)
                return
            end
            conn.nodes = nodes or {}
            M.refresh()
        end)
    end)
end

--- Public: READ the saved connections again and re-render. `refresh` only repaints what the drawer already
--- holds, so a connection saved, renamed or removed from the form did not appear (or did not go away) until
--- the drawer was closed and opened again. A no-op when the drawer is closed: `open` loads them anyway.
function M.reload()
    if not M.is_open() then
        return
    end
    load_connections()
    M.refresh()
end

--- Public: a saved connection was RENAMED. The drawer's entry — its live session, expansion and tree — moves
--- to the new name, and so does the editor's binding; a reload that only re-read the list dropped the old
--- entry with its conn_id, leaving the session open in the engine with nothing holding it.
---@param from string
---@param to string
function M.rename(from, to)
    local c = state.conns[from]
    if c and not state.conns[to] then
        state.conns[from] = nil
        c.name = to
        state.conns[to] = c
    end
    local ok, editor = pcall(require, "lvim-db.ui.editor")
    if ok and editor.active_conn and editor.active_conn() == from then
        editor.set_active(to)
    end
end

--- Public: connect `name` again with its spec as saved now — after an edit, a live connection still runs on
--- the spec it was opened with. The old link is let go of first; the schema is read again from the new one.
---@param name string
function M.reconnect(name)
    local conn = state.conns[name]
    if not conn then
        return
    end
    local db = require("lvim-db")
    local old = conn.conn_id
    conn.conn_id, conn.nodes = nil, nil
    -- Connected again whether or not the row is expanded: somebody who said "reconnect" to a live connection
    -- meant it to be live afterwards, not closed. (load_schema connects and reads the tree; a collapsed row
    -- just does not show it.)
    local function again()
        load_schema(conn)
        M.refresh()
    end
    if old then
        db.disconnect(old, function()
            vim.schedule(again)
        end)
    else
        again()
    end
end

--- Re-read the schema of a LIVE connection, because a statement changed it.
---
--- Called when the engine says so (`query.state.schema_changed`, protocol 26) and never guessed at from the
--- statement's text: `{"create": …}` is a schema change in mongo and `{"find": …}` is not, a `DROP` inside a
--- string is neither, and the driver is the only side that can tell. A tree still listing a table that was
--- dropped a second ago is a tree that lies, and the next click on it opens an error.
---
--- No-op for a connection this drawer does not hold open — a statement run from the editor against a
--- connection the tree never expanded has no nodes to refresh.
---@param conn_id integer
function M.reload_schema(conn_id)
    for _, conn in pairs((state.conns or {})) do
        if conn.conn_id == conn_id and conn.nodes then
            require("lvim-db").structure(conn_id, function(nodes, err)
                if err then
                    return -- the statement worked; a failed re-read is not its failure
                end
                conn.nodes = nodes or {}
                M.refresh()
            end)
            return
        end
    end
end

--- Adopt a connection the EDITOR opened (a query-triggered connect) into the drawer, so the tree reflects
--- the live link (the Schema gate becomes the real tree) and later runs reuse the one connection instead of
--- opening a second. Loads the structure once. No-op for an unknown / already-live connection.
---@param conn_name string
---@param conn_id integer
function M.adopt(conn_name, conn_id)
    local conn = state.conns and state.conns[conn_name]
    if not conn or conn.conn_id then
        return
    end
    conn.conn_id = conn_id
    require("lvim-db").structure(conn_id, function(nodes)
        conn.nodes = nodes or {}
        M.refresh()
    end)
end

--- Run a non-branch facet: `Data` previews the object, `DDL` loads its CREATE statement into the SQL
--- editor. DDL goes to the EDITOR rather than the result dock on purpose — it is a statement, not a result
--- set: in the editor it is syntax-highlighted, yankable, and directly re-runnable (the shape you actually
--- want when you are about to copy a table's definition).
---@param row table  a `kind == "helper"` row descriptor
---@return nil
local function helper_action(row)
    local conn, obj = row.conn, row.obj
    if row.helper.id == "data" then
        -- BROWSE this object, in the ENGINE'S OWN WORDS: the statement is the driver's `browse` template with
        -- the name, the schema and the limit put in (`meta.browse`). It is not written here, and that is the
        -- point — a table is `SELECT *`, a Redis hash is `HGETALL`, a sorted set is `ZRANGE … WITHSCORES`, and
        -- the driver is also what labelled the node, so `obj.kind` picks the right one of its templates.
        --
        -- The template carries `{limit}`, so a browse is BOUNDED by whatever the client puts there
        -- (`config.browse_limit`) rather than unbounded: the words are the driver's and the number is ours.
        -- The grid still pages inside that (n / p), and the counter still reads `… / <total>` because the
        -- total is counted separately, against the object.
        --
        -- Guarded runner for consistency (a read never trips the guard — and the engine, not a regex here, is
        -- what says so).
        local proto = require("lvim-db.proto")
        local stmt = proto.render_browse(
            proto.meta(conn.driver),
            obj.kind,
            {},
            obj.name,
            row.schema.name,
            require("lvim-db.config").browse_limit
        )
        if stmt == "" then
            -- The engine declared no browse for this driver: say so instead of running an empty statement.
            vim.notify(
                ("lvim-db: %s declares no way to read one object"):format(conn.driver),
                vim.log.levels.WARN
            )
            return
        end
        -- Pass the ORIGIN: these rows ARE this object's, so the result dock can address them (edit them) AND
        -- count them for the total. An ad-hoc statement from the editor passes none and stays read-only.
        require("lvim-db.ui.result").run_guarded(conn.conn_id, conn.name, conn.driver, stmt, {
            schema = row.schema.name,
            object = obj.name,
        })
    elseif row.helper.id == "ddl" then
        require("lvim-db").ddl(conn.conn_id, { name = obj.name, schema = row.schema.name }, function(sql, err)
            if err or not sql or sql == "" then
                -- The driver claimed `caps.ddl` yet gave nothing back: report it instead of opening a blank
                -- editor, which would read as "this table has no definition".
                vim.notify(
                    ("lvim-db: no DDL for '%s'%s"):format(obj.name, err and (": " .. tostring(err)) or ""),
                    vim.log.levels.WARN
                )
                return
            end
            require("lvim-db.ui.editor").load_text(conn.name, sql)
        end)
    end
end

-- ── schema changes: GENERATED, never run ───────────────────────────────────
--
-- `a` / `e` / `x` on a schema row mean what they mean everywhere else, one tier down: act on the thing under
-- the cursor. WHICH acts exist there is the engine's answer now (`DriverMeta.ddl_ops`, each with its
-- `scope`), and the statement they produce goes into the SQL editor to be read and run by a person — see
-- `ui/ddl.lua`. The five generators this file used to call are gone with the dialect knowledge in them.

--- WHAT A ROW IS, in the words the declaration uses for it.
---
--- Each declared operation says what it is done TO (`DdlOp.scope`, protocol 26), so a row answers with its
--- scope and the menu is a FILTER. This replaced the client deciding by NAME — `columns_h` offers
--- `add_column`, an index row offers `drop_index` — which is a guess from the one operation that happened to
--- exist and is wrong for the next one any dialect declares.
---
--- nil for a row that is not part of a schema (a connection, a saved query): those keep the gestures they
--- always had.
---@param row table
---@return string? scope, table? ctx
local function scope_of(row)
    local schema = row.schema and row.schema.name or nil
    local obj = row.obj and row.obj.name or ""
    if row.kind == "column" then
        return "column", { schema = schema, table = obj, column = row.col and row.col.name or "" }
    end
    if row.kind == "index" then
        return "index", { schema = schema, table = obj, index = row.index and row.index.name or "" }
    end
    if row.kind == "helper" then
        local id = row.helper and row.helper.id
        if id == "columns" then
            return "column", { schema = schema, table = obj }
        end
        if id == "indexes" then
            return "index", { schema = schema, table = obj }
        end
        return nil
    end
    if row.kind == "object" then
        return "object", { schema = schema, table = obj }
    end
    -- A schema node, or the connection itself on an engine with no schemas: this is where something that
    -- does not exist yet is made, and `{qualified}` comes from the ask called `name` rather than from an
    -- object there is none of.
    if row.kind == "schema" then
        return "new", { schema = schema, table = "" }
    end
    if row.kind == "connection" and row.conn and row.conn.conn_id and not require("lvim-db").caps(row.conn.driver).schemas then
        return "new", { table = "" }
    end
    return nil
end

--- The declared schema changes for the row under the cursor. True when this row had any to offer, so the
--- caller can fall through to what the key means elsewhere.
---@param row table
---@return boolean handled
local function schema_ops(row, intent)
    local scope, ctx = scope_of(row)
    -- MAKING an index is done to columns (the op is declared with the column scope), so `a` on the Indexes
    -- branch, or on an index, asks for the column-scoped ops — it offered only "drop this index" before.
    if intent == "add" and scope == "index" then
        scope = "column"
        ctx = { schema = ctx.schema, table = ctx.table }
    end
    if not (scope and ctx and row.conn) then
        return false
    end
    if not row.conn.conn_id then
        vim.notify("lvim-db: connect first — the schema changes come from the engine", vim.log.levels.WARN)
        return true
    end
    require("lvim-db.ui.ddl").menu(row.conn, ctx, scope, intent)
    return true
end

--- Toggle expand/collapse (or connect) on the row under the cursor.
---@param open boolean  true = expand/connect, false = collapse
local function toggle(open)
    local row = current_row()
    if not row then
        return
    end
    if row.kind == "connection" then
        if open then
            expand_connection(row.conn)
        else
            row.conn.expanded = false
            render()
        end
    elseif row.kind == "queries" then
        row.conn.queries_open = open or nil
        render()
    elseif row.kind == "query" then
        if open then
            require("lvim-db.ui.editor").load_query(row.conn.name, row.query.name)
        end
    elseif row.kind == "schema_gate" then
        if open then
            load_schema(row.conn) -- deferred connect (keyring prompt) + schema load
        end
    elseif row.kind == "schema" then
        row.conn.open[row.schema.name] = open or nil
        render()
    elseif row.kind == "object" then
        -- Expanding an object shows its FACETS; the data behind each one is fetched only when that facet is
        -- itself opened (below), so opening a table costs no round-trip.
        row.conn.open[row.schema.name .. "." .. row.obj.name] = open or nil
        render()
    elseif row.kind == "helper" then
        local h = row.helper
        if not h.branch then
            -- Data / DDL are ACTIONS, not branches: `l` on one does what `<CR>` does.
            if open then
                helper_action(row)
            end
            return
        end
        local key = row.schema.name .. "." .. row.obj.name .. "#" .. h.id
        local obj, conn = row.obj, row.conn
        local fetched = (h.id == "columns" and obj.columns) or (h.id == "indexes" and obj.indexes)
        if open and not fetched then
            -- LAZY: fetch this facet once, then remember it on the object (same shape as the old column
            -- cache). A refetch is the `refresh` key's job, not an accident of collapsing and reopening.
            local db = require("lvim-db")
            local ref = { name = obj.name, schema = row.schema.name }
            local done = function(list, err)
                -- On an RPC error do NOT cache an empty answer (that would remember the object as keyless /
                -- column-less → wrongly read-only until a manual refresh) and do NOT open the branch — surface
                -- the reason and let the next expand retry. "no X" and "could not ask X" must not look the same.
                if err then
                    vim.notify("lvim-db: " .. tostring(err), vim.log.levels.WARN)
                    return
                end
                if h.id == "columns" then
                    obj.columns = list or {}
                else
                    obj.indexes = list or {}
                end
                conn.open[key] = true
                M.refresh()
            end
            if h.id == "columns" then
                db.columns(conn.conn_id, ref, done)
            else
                db.indexes(conn.conn_id, ref, done)
            end
        else
            conn.open[key] = open or nil
            render()
        end
    end
end

--- The default action: connect/expand a connection, run a preview on a table.
local function default_action()
    local row = current_row()
    if not row then
        return
    end
    if row.kind == "connection" then
        expand_connection(row.conn)
    elseif row.kind == "schema_gate" then
        load_schema(row.conn) -- deferred connect (keyring prompt) + schema load
    elseif row.kind == "queries" then
        toggle(not row.conn.queries_open)
    elseif row.kind == "query" then
        -- Load the saved query into the editor (replacing its content) and focus the editor window.
        require("lvim-db.ui.editor").load_query(row.conn.name, row.query.name)
    elseif row.kind == "schema" then
        toggle(not row.conn.open[row.schema.name])
    elseif row.kind == "object" then
        -- <CR> on the object EXPANDS it to its facets. The preview moved onto the `Data` facet: an object now
        -- answers "what do you want to know?" rather than assuming. (`Data` is the first row, so the old
        -- one-key flow is <CR><CR>.)
        toggle(not row.conn.open[row.schema.name .. "." .. row.obj.name])
    elseif row.kind == "helper" then
        -- A BRANCH facet (Columns / Indexes) opens on <CR> exactly as it does on `l`: it has children, so
        -- "activate" can only sensibly mean "show them". Only the leaf facets (Data / DDL) run an action.
        -- (Routing every facet straight to `helper_action` made <CR> silently do NOTHING on the two branch
        -- rows — they only opened with `l`.)
        if row.helper.branch then
            toggle(not row.conn.open[row.schema.name .. "." .. row.obj.name .. "#" .. row.helper.id])
        else
            helper_action(row)
        end
    elseif row.kind == "index" or row.kind == "column" then
        -- A leaf: nothing to open. Its own actions (add/rename/drop) hang off the a/e/x keys.
        return
    end
end

-- ── the help window (the canonical cheatsheet) ───────────────────────────────

-- Key id → description, in display order. Built from the LIVE `config.keys.drawer`, so a rebind shows up
-- and a key the user set to `false` drops its row.
---@type { [1]: string, [2]: string }[]
local HELP = {
    { "action", "connect / expand the row · run a Data / DDL facet" },
    { "expand", "expand (connect the connection)" },
    { "collapse", "collapse the row (visual)" },
    { "disconnect", "disconnect the connection" },
    { "add", "add: a connection · a column (on Columns) · an index (on Indexes)" },
    { "edit", "edit: the connection · rename the column (→ SQL editor)" },
    { "delete", "delete: the connection / query · drop the column / index (→ SQL editor)" },
    { "refresh", "re-read the schema" },
    { "info", "connection info (driver, host, link encryption)" },
    { "help", "this help" },
    { "close", "close the drawer" },
}

--- The drawer's keymap cheatsheet — the shared `lvim-ui.help` component owns the rows, the striping, the
--- colours and the window; this only supplies the plugin's LIVE keys.
local function show_help()
    local k = config.keys.drawer
    local items = {}
    for _, e in ipairs(HELP) do
        local lhs = k[e[1]]
        if lhs then
            items[#items + 1] = { lhs, e[2] }
        end
    end
    require("lvim-ui").help({
        title = "Databases keymaps",
        items = items,
        close_keys = { "q", "<Esc>", k.help or "g?" },
    })
end

-- ── keymaps ──────────────────────────────────────────────────────────────────

--- The drawer's `close` action. When the drawer lives inside the db workspace tab (the normal case), `q`
--- must tear the WHOLE workspace down — otherwise closing the drawer would strand an empty tab. Routed
--- through `workspace.close()`, which teardown-calls `M.close()` (the surface path) directly, so there is
--- no recursion back into this handler. Outside a workspace it just closes the drawer.
local function request_close()
    local ws = require("lvim-db.ui.workspace")
    if ws.is_open() then
        ws.close()
    else
        M.close()
    end
end

--- Close the LIVE connection on the focused connection row (a real disconnect, not the visual `collapse`).
--- Tells the daemon to drop the link, then optimistically clears the drawer's live state for that
--- connection so it flips straight back to the disconnected icon/colour (the daemon closes async and we
--- never reuse the stale id). A no-op unless the cursor is on a CONNECTED connection row.
local function disconnect_row()
    local row = current_row()
    if not (row and row.kind == "connection" and row.conn and row.conn.conn_id) then
        return
    end
    local conn = row.conn
    require("lvim-db").disconnect(conn.conn_id, function(err)
        if err then
            vim.schedule(function()
                vim.notify("lvim-db: disconnect '" .. conn.name .. "' failed: " .. tostring(err), vim.log.levels.ERROR)
            end)
        end
    end)
    -- Drop the live link + schema tree, but KEEP the connection expanded: its saved-queries branch is
    -- metadata (not a live thing), so it stays visible after a disconnect. Re-expand/connect refills schema.
    conn.conn_id, conn.nodes = nil, nil
    conn.encrypted, conn.tunneled = nil, nil
    render()
    if update_footer then
        update_footer() -- the row flipped connected → disconnected under a stationary cursor
    end
end

-- Per-open, palette-tracking highlight groups for the info popup, keyed by the row's accent COLOUR (a live
-- hex from lvim-utils.colors). The KEY box is the accent washed onto the bg (the "тинт" canon — a coloured
-- cell is its own accent mtint-ed toward the bg) with the accent as a bold fg; the VALUE is the accent as a
-- plain readable fg. Recomputed on every open so both track the theme (no static groups to drift).
---@param color string  a "#rrggbb" accent
---@return string keybox_group, string value_group
local function info_groups(color)
    local tag = color:gsub("#", "")
    local kb = "LvimDbInfoK" .. tag
    local vg = "LvimDbInfoV" .. tag
    api.nvim_set_hl(0, kb, { fg = color, bg = hl.blend(color, colors.bg, 0.3), bold = true })
    api.nvim_set_hl(0, vg, { fg = color })
    return kb, vg
end

--- A framed, read-only INFO popup for the focused connection: its identity (name / driver / host / db) plus
--- — the whole point of the row's padlock glyph — a plain-language LINK line saying whether the LIVE link is
--- encrypted (native TLS, or riding an SSH tunnel) or PLAINTEXT. Each row is a fixed-width, bg-TINTED KEY box
--- (`<icon> <label>`, all rows widened to the longest key) followed by the VALUE; the cursor lands in the
--- value column and is pinned there (it cannot cross left into the key boxes). Built on `lvim-ui.info`.
---@param conn table  a `state.conns` entry (name, driver, conn_id, encrypted, tunneled)
local function connection_info(conn)
    local ui = require("lvim-ui")
    local connected = conn.conn_id ~= nil

    -- Collect the rows first (icon · label · value · accent colour), so the KEY box can be widened to the
    -- longest key present (host / database rows are conditional).
    local rows = {}
    local kind = connected and "connection_open" or "connection"
    rows[#rows + 1] = { KIND[kind].icon, "Connection", conn.name, connected and colors.green or colors.magenta }
    rows[#rows + 1] = { ICON_DRIVER, "Driver", conn.driver, colors.yellow }

    -- Best-effort host / database from the SAVED spec params (keys differ per driver; each row shown only
    -- when present, so an embedded/file engine simply omits it rather than printing an empty line).
    local saved = require("lvim-db").store.get_connection(conn.name)
    local params = (saved and saved.spec and saved.spec.params) or {}
    if params.host then
        local host = params.port and (params.host .. ":" .. tostring(params.port)) or params.host
        rows[#rows + 1] = { ICON_HOST, "Host", host, colors.blue }
    end
    local db = params.database or params.db or params.dbname or params.path
    if db then
        rows[#rows + 1] = { KIND.connection_open.icon, "Database", tostring(db), colors.cyan }
    end

    -- The LINK line — the padlock in words. The daemon reports `encrypted` = (native TLS OR SSH tunnel) and
    -- `tunneled` = (an SSH tunnel is in use), so the connected states read unambiguously; a disconnected row
    -- has nothing live to measure.
    if not connected then
        rows[#rows + 1] = { UNLOCK, "Link", "not connected — connect to check the link", colors.comment }
    elseif conn.encrypted and conn.tunneled then
        rows[#rows + 1] = { LOCK, "Link", "encrypted — rides the SSH tunnel", colors.green }
    elseif conn.encrypted then
        rows[#rows + 1] = { LOCK, "Link", "encrypted — native TLS negotiated", colors.green }
    else
        rows[#rows + 1] = { UNLOCK, "Link", "PLAINTEXT — no TLS and no SSH tunnel", colors.red }
    end

    -- Widen every KEY box to the longest `" <icon> <label>"` (display cells) + 1 trailing pad, so the tinted
    -- boxes form one aligned column. Every icon is a 3-byte / 1-cell Nerd glyph and labels are ASCII, so the
    -- BYTE length of each padded box is identical → one constant value column (`value_col`) to pin against.
    -- Where UI icons are images ("material") each icon is its image (two cells, many bytes — and not the same
    -- byte count for every image), so the widths come from what is drawn and the value column is kept PER ROW.
    local iconlib = require("lvim-utils.icons")
    for _, r in ipairs(rows) do
        local kb = info_groups(r[4])
        local img_hl
        r[1], img_hl = ui_icon(r[1], kb)
        -- on the key box's tint: the image id in the foreground, the box's background behind it
        r.img_hl = img_hl and (iconlib.on_bg({ image = true, hl = img_hl }, kb) or img_hl) or nil
    end
    local keyw = 0
    for _, r in ipairs(rows) do
        keyw = math.max(keyw, vim.fn.strdisplaywidth(" " .. r[1] .. " " .. r[2]))
    end
    keyw = keyw + 1

    local lines, hls, value_cols = {}, {}, {}
    for _, r in ipairs(rows) do
        local icon, label, value, color = r[1], r[2], r[3], r[4]
        local box = " " .. icon .. " " .. label
        box = box .. string.rep(" ", keyw - vim.fn.strdisplaywidth(box))
        -- One UNTINTED space separates the tinted key box from the value column, then the value starts.
        local box_bytes = #box
        local value_col = box_bytes + 1
        local ri = #lines
        value_cols[ri + 1] = value_col
        lines[#lines + 1] = box .. " " .. value
        local kb, vg = info_groups(color)
        if r.img_hl then
            -- the box split around the image: its tint stays under the image, the image id is its fg
            hls[#hls + 1] = { ri, 0, 1, kb }
            hls[#hls + 1] = { ri, 1, 1 + #icon, r.img_hl }
            hls[#hls + 1] = { ri, 1 + #icon, box_bytes, kb }
        else
            hls[#hls + 1] = { ri, 0, box_bytes, kb } -- the tinted KEY box (icon + label + padding)
        end
        hls[#hls + 1] = { ri, value_col, value_col + #value, vg } -- the VALUE (after the 1-space gap)
    end

    ui.info(lines, {
        title = "Connection info",
        highlights = hls,
        max_width = 0.7,
        on_open = function(buf, win)
            -- Land the cursor in the VALUE column and PIN it there: a CursorMoved guard snaps the column back
            -- whenever a motion (or the mouse) tries to carry it left into the key boxes. Vertical movement is
            -- unrestricted; every value has ≥1 char so `value_col` is always a valid column on each row.
            if win and api.nvim_win_is_valid(win) then
                pcall(api.nvim_win_set_cursor, win, { 1, value_cols[1] })
            end
            api.nvim_create_autocmd("CursorMoved", {
                buffer = buf,
                callback = function()
                    if not (win and api.nvim_win_is_valid(win)) then
                        return
                    end
                    local pos = api.nvim_win_get_cursor(win)
                    local value_col = value_cols[pos[1]] or value_cols[1]
                    if pos[2] < value_col then
                        pcall(api.nvim_win_set_cursor, win, { pos[1], value_col })
                    end
                end,
            })
        end,
    })
end

--- The focused row's connect-state, for the context footer: a DISCONNECTED / CONNECTED connection row, or
--- "none" for anything else (a schema / object / column / the empty state).
---@return "connected"|"disconnected"|"schema"|"none"
local function focused_ctx()
    local row = current_row()
    if row and row.kind ~= "connection" and row.conn and row.conn.conn_id and scope_of(row) then
        return "schema"
    end
    if not (row and row.kind == "connection" and row.conn) then
        return "none"
    end
    return row.conn.conn_id and "connected" or "disconnected"
end

--- Build the drawer footer band for a given focused-row context: the CONTEXT chip first (⏎ connect on a
--- disconnected connection, C-q disconnect on a connected one, nothing otherwise), then the always-present
--- help + close chips. Returns the `surface.open` `footer` spec.
---@param ctx "connected"|"disconnected"|"none"
---@return table
local function build_footer(ctx)
    local k = config.keys.drawer
    local items = {}
    if ctx == "disconnected" and k.action then
        items[#items + 1] =
            surface.button({ name = "connect", key = k.action, style = "action", run = default_action }, "action")
    elseif ctx == "schema" then
        -- On a column, an index, a table: the schema changes the engine declares for it. Shown, because
        -- they were reachable only by knowing that a/e/x meant something here.
        local function chip(key, name, intent)
            if key then
                items[#items + 1] = surface.button({
                    name = name,
                    key = key,
                    style = "action",
                    run = function()
                        local row = current_row()
                        if row then
                            schema_ops(row, intent)
                        end
                    end,
                }, "action")
            end
        end
        chip(k.add, "add", "add")
        chip(k.edit, "change", "edit")
        chip(k.delete, "drop", "delete")
    elseif ctx == "connected" and k.disconnect then
        items[#items + 1] = surface.button(
            { name = "disconnect", key = k.disconnect, style = "action", run = disconnect_row },
            "action"
        )
    end
    items[#items + 1] =
        surface.button({ name = "help", key = k.help or "g?", style = "action", run = show_help }, "action")
    items[#items + 1] =
        surface.button({ name = "close", key = k.close or "q", style = "action", run = request_close }, "action")
    -- LEFT-aligned (not centered): the leading CONTEXT chip is the priority action, so on the narrow 36-col
    -- drawer it stays fully readable and the responsive bar overflows only the trailing help/close hints (their
    -- keys still work) — instead of a centered bar clipping the important chip's own key badge to "q>".
    return { bars = { { align = "left", items = items } } }
end

--- Rebuild the context footer IF the focused row's connect-state changed since the last build (so it is not
--- rebuilt on every cursor move, only when the connect/disconnect chip actually needs to swap). Reused by the
--- CursorMoved autocmd (alongside the stripe repaint) and after a connect/disconnect flips a row.
update_footer = function()
    if not (M.is_open() and state.surface and state.surface.set_footer) then
        return
    end
    local ctx = focused_ctx()
    if ctx == state.footer_ctx then
        return
    end
    state.footer_ctx = ctx
    state.surface.set_footer(build_footer(ctx))
end

--- Bind the drawer's keys THROUGH the chassis `map` (the provider's `keys` hook), never with a raw
--- `vim.keymap.set`: only the keys the chassis binds itself land in its `used` set, and that set is what
--- makes the panel OWN a chord PREFIX (the `g` of `g?`) — otherwise a `g?` typed at human speed falls
--- through to the builtin `g` once `timeoutlen` expires.
---@param chassis_map fun(lhs: string|string[], fn: fun())
local function set_keys(chassis_map)
    local k = config.keys.drawer
    -- `false` on any key leaves it unbound (the user's opt-out), so every map is guarded.
    local function map(lhs, fn)
        if not lhs then
            return
        end
        chassis_map(lhs, fn)
    end
    map(k.help, show_help)
    map(k.expand, function()
        toggle(true)
    end)
    map(k.collapse, function()
        toggle(false)
    end)
    map(k.disconnect, disconnect_row)
    map(k.action, default_action)
    -- CONTEXT-sensitive, as it always was: on a schema row, `a` / `e` / `x` all open the DECLARED schema
    -- changes for what that row is (`scope_of`), because the declaration is what says which operations
    -- exist there — this client no longer knows that a column can be renamed and an index cannot. On a
    -- connection row they keep their old meanings: add, edit and delete a saved connection.
    map(k.add, function()
        local row = current_row()
        if row and row.kind ~= "connection" and schema_ops(row, "add") then
            return
        end
        require("lvim-db.ui.form").open()
    end)
    map(k.edit, function()
        local row = current_row()
        if row and row.kind == "connection" then
            require("lvim-db.ui.form").open(row.conn.name)
        elseif row then
            schema_ops(row, "edit")
        end
    end)
    map(k.delete, function()
        local row = current_row()
        if row and row.kind ~= "connection" and schema_ops(row, "delete") then
            return
        end
        if row and row.kind == "connection" then
            require("lvim-ui").confirm({
                title = "Delete connection",
                message = ("Delete saved connection '%s'?"):format(row.conn.name),
                callback = function(yes)
                    if yes then
                        -- Drop the LIVE daemon link (and any SSH tunnel it owns) before forgetting the row —
                        -- else load_connections discards the conn_id and the daemon keeps the connection open
                        -- until it exits.
                        local name = row.conn.name
                        -- The answer is READ: a refused remove used to look exactly like a done one. And the
                        -- link is let go of only once the remove is done — a refused delete must not close
                        -- a session the drawer still shows as open.
                        if not require("lvim-db").store.remove_connection(name) then
                            vim.notify(("lvim-db: could not delete '%s'"):format(name), vim.log.levels.ERROR)
                            return
                        end
                        if row.conn.conn_id then
                            require("lvim-db").disconnect(row.conn.conn_id, function() end)
                        end
                        load_connections()
                        render()
                        -- The secret the form stored for it stays in the wallet unless asked: it may be shared.
                        local ok_kr, kr = pcall(require, "lvim-keyring")
                        if ok_kr and kr.delete then
                            vim.schedule(function()
                                require("lvim-ui").confirm({
                                    title = "Wallet",
                                    message = ("Also remove the secret 'db/%s' from the wallet, if it is there?"):format(name),
                                    callback = function(also)
                                        if also then
                                            kr.delete("db/" .. name, function(ok, err)
                                                if not ok and err then
                                                    vim.notify("lvim-db: keyring — " .. err, vim.log.levels.WARN)
                                                end
                                            end)
                                        end
                                    end,
                                })
                            end)
                        end
                    end
                end,
            })
        elseif row and row.kind == "query" then
            require("lvim-ui").confirm({
                title = "Delete query",
                message = ("Delete saved query '%s' (connection '%s')?"):format(row.query.name, row.conn.name),
                callback = function(yes)
                    if yes then
                        require("lvim-db").store.delete_query(row.conn.name, row.query.name)
                        render()
                    end
                end,
            })
        end
    end)
    map(k.refresh, function()
        local row = current_row()
        if row and row.conn and row.conn.conn_id then
            require("lvim-db").structure(row.conn.conn_id, function(nodes)
                row.conn.nodes = nodes or {}
                M.refresh()
            end)
        end
    end)
    map(k.info, function()
        local row = current_row()
        if row and row.kind == "connection" and row.conn then
            connection_info(row.conn)
        end
    end)
    map(k.close, request_close)
    -- Region navigation: the tree, the editor and the full-width result are one coherent set of tiled
    -- windows, so `<C-h/j/k/l>` move between them (directional `<C-w>` nav). `h`/`l` remain the tree's own
    -- collapse/expand — only the Ctrl chords navigate. `<C-j>` (down) is LAYER-BY-LAYER: the surface
    -- `footer_nav` intercepts it so the FIRST `<C-j>` enters the drawer's own footer chips, and the footer's
    -- own `<C-j>` runs THIS `wincmd j` to descend onto the result below — the footer is never skipped.
    for lhs, nav in pairs({ ["<C-h>"] = "h", ["<C-j>"] = "j", ["<C-k>"] = "k", ["<C-l>"] = "l" }) do
        chassis_map(lhs, function()
            pcall(vim.cmd.wincmd, nav)
        end)
    end
end

-- ── open / close ─────────────────────────────────────────────────────────────

--- Open the drawer (idempotent). `enter` focuses it.
---@param enter boolean?
function M.open(enter)
    if M.is_open() then
        if enter then
            api.nvim_set_current_win(state.win)
        end
        return
    end
    load_connections()

    local provider = {
        -- No 'cursorline': the SELECTED-row look is the shared `LvimUiMsgAreaSel*` tint painted by paint(),
        -- moved by the CursorMoved autocmd below — a themed selection that matches the rest of the ecosystem
        -- instead of the plain CursorLine bar (and never doubles a bg with the stripes).
        cursorline = false,
        filetype = "lvim-db-drawer",
        -- The tree is read with the cursor and never typed into, so the chassis nops the builtin EDIT
        -- operators while keeping the motions. Without it they reach the `nomodifiable` buffer itself:
        -- `s`, `o`, `p`, `dd` are not mappings, so no binding here can intercept them, and each one
        -- answers with `E21: Cannot make changes, 'modifiable' is off`. The result grid declares this
        -- for the same reason; the drawer was the one panel that did not, and the E21 reached a log.
        readonly = true,
        size = function()
            local width = config.drawer_width or 36
            return math.max(24, width), 1
        end,
        update = function(pan)
            state.buf, state.win = pan.buf, pan.win
            vim.bo[pan.buf].buftype = "nofile"
            -- On every cursor move: repaint the stripes/selection so the selected tint tracks the cursor row
            -- (paint() only re-lays extmarks — no line rebuild), AND refresh the context footer so its
            -- connect/disconnect chip matches the focused row (update_footer no-ops unless the state changed).
            -- Buffer-scoped + cleared first so a re-open on a fresh buffer never stacks duplicate autocmds.
            local aug = api.nvim_create_augroup("LvimDbDrawerPaint", { clear = false })
            api.nvim_clear_autocmds({ group = aug, buffer = pan.buf })
            api.nvim_create_autocmd("CursorMoved", {
                group = aug,
                buffer = pan.buf,
                callback = function()
                    paint()
                    update_footer()
                end,
            })
            render()
        end,
        keys = function(map, pan)
            state.buf, state.win = pan.buf, pan.win
            set_keys(map)
        end,
        on_close = function()
            state.surface, state.win, state.buf, state.rows = nil, nil, nil, {}
        end,
    }

    state.surface = surface.open({
        mode = "split",
        native = true,
        dock = "left",
        enter = enter == true,
        persistent = true,
        normal_hl = "NormalSB",
        title = "Databases",
        size = { width = { fixed = config.drawer_width or 36 } },
        content = { blocks = { { id = "drawer", provider = provider } } },
        close_keys = {},
        -- A key-hint bar pinned to the drawer's bottom row (the panel had NONE, so its keys were
        -- undiscoverable). CONTEXT-AWARE: `build_footer` prepends a `⏎ connect` / `C-q disconnect` chip for
        -- the focused connection row before the always-present help + close chips; the CursorMoved autocmd
        -- swaps it via `set_footer` when the focused row's connect-state changes.
        footer = build_footer("none"),
        -- `<C-j>` on the drawer steps DOWN into the footer chips (connect / disconnect / help / close) — the
        -- drawer no longer binds `<C-j>` for region-nav (see set_keys), so this owns it cleanly. `<C-l>`/`<C-h>`
        -- move between chips, `<CR>` runs one, `<C-k>`/`q` step back up. (The result grid is reached from the
        -- editor: `<C-l>` to the editor, then its own `<C-j>`.)
        footer_nav = true,
    })
    state.footer_ctx = "none"
    -- The cursor opens on the first row (often a connection) — sync the chip to it once the surface exists.
    if update_footer then
        vim.schedule(update_footer)
    end
end

--- Close the drawer. Idempotent.
function M.close()
    local s = state.surface
    if s then
        state.surface = nil
        pcall(function()
            s.close()
        end)
    end
end

--- Toggle the drawer.
function M.toggle()
    if M.is_open() then
        M.close()
    else
        M.open(true)
    end
end

return M
