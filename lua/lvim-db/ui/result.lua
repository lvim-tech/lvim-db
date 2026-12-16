-- lvim-db.ui.result: the query result dock.
--
-- A bottom-docked lvim-ui.surface (never a raw float): the content panel renders
-- the current page as an aligned text grid (zebra body, NULL/number tints from
-- the theme factory), and the surface FOOTER carries the pagination band +
-- edit/yank/export/close buttons. The whole result is buffered in the daemon;
-- this dock only ever holds one page and pages through the client API
-- (query.page). Executes go through here so the call is recorded in history and
-- the destructive-statement guard is applied by the caller.
--
-- Three things about the grid are worth knowing before changing it:
--
--   • WIDTHS AND OFFSETS ARE DISPLAY CELLS, never bytes. See "cells, not bytes".
--   • The COLUMN HEADER is the window's winbar, not a line in the buffer — that
--     is what makes it stick while the rows scroll under it (see `M.winbar`),
--     and it also makes buffer line `ri` exactly result row `ri`.
--   • A row can be EDITED only when the dock knows both where the rows came from
--     (`state.origin`) and how to name one (`resolve_key`); everything else is
--     honestly read-only. See "addressing a row" and "editing a row".
--   • Nothing is ever typed INTO the grid buffer. The cells show a padded,
--     truncated, flattened rendering of the values — editing that text would be
--     editing a picture of the data. Fields are edited in a popup holding the
--     real value. See "editing a row".
--
---@module "lvim-db.ui.result"

local api = vim.api
local surface = require("lvim-ui.surface")
local config = require("lvim-db.config")

local M = {}

-- The separator between two columns, and the widest a cell may render before it is cut. `SEP` is 3 display
-- CELLS and 5 bytes — the exact discrepancy that makes the cells-vs-bytes rule below non-negotiable.
local SEP = " │ "
local SEP_CELLS = 3
local MAX_CELL = 60

local state = {
    surface = nil, ---@type table?
    buf = nil, ---@type integer?
    win = nil, ---@type integer?  the grid PANEL window (owns the sticky header's winbar)
    ns = api.nvim_create_namespace("LvimDbResult"),
    -- A SECOND namespace, deliberately: `ns` carries the grid's own paint and is cleared and rewritten on
    -- every render, while these marks belong to the LOCKED row and must outlive that.
    ns_edit = api.nvim_create_namespace("LvimDbResultEdit"),
    -- A THIRD namespace for the CURSOR ROW. `cursorline` alone cannot show it: the zebra stripe
    -- (`LvimDbRowAlt`) is a background extmark, and extmarks paint OVER the window's CursorLine — so the
    -- hover vanished on exactly the striped (even) rows. Re-painting the row here as an extmark above the
    -- stripe makes it win on every row. Its own namespace so a cursor move clears just this mark, never the
    -- grid paint (`ns`) or the locked-row marks (`ns_edit`).
    ns_cursor = api.nvim_create_namespace("LvimDbResultCursor"),
    view = "result", ---@type "result"|"log"  which tab is shown
    call_id = nil, ---@type integer?
    conn_id = nil, ---@type integer?
    conn = nil, ---@type string?
    driver = nil, ---@type string?
    statement = nil, ---@type string?  the statement the current page came from (re-run to refresh after a write)
    offset = 0,
    ---@type table?  the rendered grid's LAYOUT — see `render_result`. The sticky header, the column jump and
    --- the inline editor all read it; nil whenever the grid is not showing a result.
    grid = nil,
    active_col = 1, ---@type integer  the column the cursor is in (its header cell is tinted)
    ---@type LvimDbEdit?  the row LOCKED for editing — see `start_edit`. nil when not editing.
    edit = nil,
    page = nil, ---@type table?  the current page { columns, rows, from, has_more, total, affected }
    ---@type table[]  the session CALL LOG (newest last): { call_id, conn_id, conn, driver, statement, origin, state, ms, rows, offset }
    calls = {},
    log_rows = {}, ---@type table[]  line → call descriptor for the log view
    ---@type table?  where the current rows CAME FROM — `{ schema, object, key }` — set only when the run was
    --- a single-OBJECT preview (the drawer's `Data` facet). nil for an ad-hoc statement, and that is not a
    --- gap: an arbitrary query has no answer to "which table is this cell", so its rows are not addressable
    --- and the grid stays read-only. `key` is the object's identifying columns, resolved lazily (see
    --- `resolve_key`): the PRIMARY-key index's columns for SQL, `_id` for mongo.
    origin = nil,
}

---@return boolean
local function is_open()
    return state.surface ~= nil and state.buf ~= nil and api.nvim_buf_is_valid(state.buf)
end

-- ── cells, not bytes ─────────────────────────────────────────────────────────
--
-- The grid has ONE coordinate system for width and position: display CELLS. That is not tidiness, it is the
-- only system the pieces agree in — `leftcol` (what the sticky header has to track) is in cells, `│` is 3
-- bytes and 1 cell, and a Cyrillic letter is 2 bytes and 1 cell. The first cut of this grid mixed all three:
-- header widths in BYTES, truncation slicing BYTES, padding in CELLS. On ASCII the three agree and it looked
-- right; on the user's own data it did not — a Cyrillic header made its column its byte-length too wide, and
-- a byte-sliced value rendered as `<d1>` (a character cut in half). Any header sliced against `leftcol` on
-- top of that model was measuring one thing and cutting another, which is why it drifted on a real grid.
--
-- Bytes appear below ONLY where the API demands them (extmark columns), and are converted explicitly.

local strwidth = api.nvim_strwidth

--- Flatten a display string: every ASCII control character becomes a space. A raw newline would split the
--- row and a tab would expand to a tabstop — either way the column stops being the width we measured.
--- The class is written out as an explicit ASCII range rather than `%c`: Lua's character classes are
--- byte-wise and locale-bound, so `%c` can match UTF-8 continuation bytes (0x80-0xBF) and shred a
--- multibyte character — the very bug this section exists to prevent.
---@param s string
---@return string
local function flatten(s)
    return (s:gsub("[%z\1-\31\127]", " "))
end

--- The first `n` display CELLS of `s`. A wide character straddling the edge is dropped whole and replaced by
--- spaces for the cells it would have covered, so the result is EXACTLY `n` cells wide — dropping it
--- silently would shift everything after it a cell to the left.
---@param s string
---@param n integer
---@return string
local function take_cells(s, n)
    if n <= 0 then
        return ""
    end
    if strwidth(s) <= n then
        return s
    end
    local pos = vim.str_utf_pos(s)
    local w = 0
    for i = 1, #pos do
        local b = pos[i]
        local e = (pos[i + 1] or (#s + 1)) - 1
        local cw = strwidth(s:sub(b, e))
        if w + cw > n then
            return s:sub(1, b - 1) .. string.rep(" ", n - w)
        end
        w = w + cw
    end
    return s
end

--- Cut `s` to at most `max` display CELLS, marking the cut with `…`. Never splits a character.
---@param s string
---@param max integer
---@return string text, boolean truncated
local function cut_cells(s, max)
    if strwidth(s) <= max then
        return s, false
    end
    return take_cells(s, max - 1) .. "…", true -- the ellipsis costs a cell of its own
end

--- Drop the first `n` display CELLS off `s` — the horizontal-scroll slice. A wide character straddling the
--- cut contributes its overhanging cells as spaces, so what remains stays aligned with the rows below it.
---@param s string
---@param n integer
---@return string
local function drop_cells(s, n)
    if n <= 0 then
        return s
    end
    local pos = vim.str_utf_pos(s)
    local w = 0
    for i = 1, #pos do
        local b = pos[i]
        if w >= n then
            return s:sub(b)
        end
        local e = (pos[i + 1] or (#s + 1)) - 1
        w = w + strwidth(s:sub(b, e))
        if w > n then
            return string.rep(" ", w - n) .. s:sub(e + 1)
        end
    end
    return ""
end

--- Pad `s` to `w` display CELLS.
---@param s string
---@param w integer
---@return string
local function pad_cells(s, w)
    return s .. string.rep(" ", math.max(0, w - strwidth(s)))
end

--- Re-indent a COMPACT json string (what `vim.json.encode` emits — no whitespace) into a readable one.
--- A string REFORMATTER, not a re-encoder: it walks the valid json text and inserts newlines + 2-space
--- indent around structural punctuation, leaving values byte-for-byte intact. Working on the text (rather
--- than re-encoding a Lua table) sidesteps the array-vs-object ambiguity of an empty Lua table, and keeps
--- extended-JSON forms (`{"$oid": …}`) exactly as they were.
---@param s string
---@return string
local function pretty_json(s)
    local out, indent, i, n = {}, 0, 1, #s
    local in_str, esc = false, false
    local function nl()
        out[#out + 1] = "\n" .. string.rep("  ", indent)
    end
    while i <= n do
        local c = s:sub(i, i)
        if in_str then
            out[#out + 1] = c
            if esc then
                esc = false
            elseif c == "\\" then
                esc = true
            elseif c == '"' then
                in_str = false
            end
        elseif c == '"' then
            in_str = true
            out[#out + 1] = c
        elseif c == "{" or c == "[" then
            local nxt = s:sub(i + 1, i + 1)
            if nxt == "}" or nxt == "]" then
                out[#out + 1] = c .. nxt -- an empty container stays on one line
                i = i + 1
            else
                indent = indent + 1
                out[#out + 1] = c
                nl()
            end
        elseif c == "}" or c == "]" then
            indent = math.max(0, indent - 1)
            nl()
            out[#out + 1] = c
        elseif c == "," then
            out[#out + 1] = c
            nl()
        elseif c == ":" then
            out[#out + 1] = ": "
        else
            out[#out + 1] = c
        end
        i = i + 1
    end
    return table.concat(out)
end

-- Per-VALUE type icons for the row popup's field keys (all single-width Nerd codepoints, verified). Built
-- with nr2char so the glyphs are never mangled in source; a field shows WHAT KIND of value it holds.
---@type table<string, string>
local TYPE_ICON = {
    key = vim.fn.nr2char(0xEA93), -- ObjectId / id
    number = vim.fn.nr2char(0xEA90), -- number
    date = vim.fn.nr2char(0xF00ED), -- date/time
    bool = vim.fn.nr2char(0xEA8F), -- boolean
    string = vim.fn.nr2char(0xEB8D), -- string
    json = vim.fn.nr2char(0xEB0F), -- nested document / array / json
    null = vim.fn.nr2char(0xEABD), -- null / bytes
}

--- The type icon for a raw cell value — ObjectId, number, date, bool, document, null, or plain string.
---@param raw any
---@return string
local function value_icon(raw)
    if raw == nil or raw == vim.NIL then
        return TYPE_ICON.null
    end
    local t = type(raw)
    if t == "number" then
        return TYPE_ICON.number
    end
    if t == "boolean" then
        return TYPE_ICON.bool
    end
    if t == "table" then
        if raw.__oid ~= nil then
            return TYPE_ICON.key
        end
        if raw.__int ~= nil then
            return TYPE_ICON.number
        end
        if raw.__ext ~= nil then
            return raw.__ext == "$date" and TYPE_ICON.date or TYPE_ICON.number
        end
        if raw.__bytes ~= nil then
            return TYPE_ICON.null
        end
        return TYPE_ICON.json -- a nested document or array
    end
    return TYPE_ICON.string
end

--- Render one cell value to a display string + a highlight group.
---@param v any
---@return string text, string? hl
local function cell_display(v)
    if v == nil or v == vim.NIL then
        return "NULL", "LvimDbCellNull"
    end
    local t = type(v)
    if t == "number" then
        return tostring(v), "LvimDbCellNumber"
    elseif t == "boolean" then
        return tostring(v), "LvimDbCellNumber"
    elseif t == "table" then
        -- A TAGGED value from the daemon — a value whose TYPE had to survive the trip because two different
        -- things would otherwise render the same. It still shows as the plain thing a human wants to read
        -- (an ObjectId as its hex); the tag exists so the row can be addressed, not to be looked at.
        if type(v.__oid) == "string" then
            return v.__oid, "LvimDbCellNumber"
        end
        if type(v.__int) == "string" then
            -- a big integer the daemon sent as exact decimal TEXT (JSON numbers lose precision above 2^53)
            return v.__int, "LvimDbCellNumber"
        end
        if type(v.__ext) == "string" then
            -- a tagged date/decimal (`{ __ext = "$date"|"$numberDecimal", v = text }`): show the readable
            -- value; a decimal takes the number tint.
            return tostring(v.v), v.__ext == "$numberDecimal" and "LvimDbCellNumber" or nil
        end
        if type(v.__bytes) == "string" then
            return ("<%d bytes>"):format(tonumber(v.len) or 0), "LvimDbCellNull"
        end
        return vim.json.encode(v), nil
    end
    return tostring(v), nil
end

---@type fun()  forward declaration: paint_edit is defined far below but render_result (above it) re-applies it
local paint_edit

--- Write lines + extmark highlights into the dock buffer.
---@param lines string[]
---@param hls table[]  { line, col_start, col_end, group }
local function write_buf(lines, hls)
    vim.bo[state.buf].modifiable = true
    api.nvim_buf_set_lines(state.buf, 0, -1, false, lines)
    vim.bo[state.buf].modifiable = false
    api.nvim_buf_clear_namespace(state.buf, state.ns, 0, -1)
    -- ALSO clear the edit namespace: any buffer rewrite (e.g. switching to the call log) must not leave the
    -- lock/pending-cell tints painted over the new content; render_result re-applies them when state.edit is set.
    api.nvim_buf_clear_namespace(state.buf, state.ns_edit, 0, -1)
    for _, h in ipairs(hls) do
        pcall(api.nvim_buf_set_extmark, state.buf, state.ns, h[1], h[2], { end_col = h[3], hl_group = h[4] })
    end
end

--- Paint the CURSOR ROW so it wins over the zebra stripe. `cursorline` is drawn UNDER buffer extmarks, so on
--- a striped (even) row `LvimDbRowAlt`'s background hid the hover completely — the row under the cursor read
--- as untinted every other line. Re-painting it as a `line_hl_group` extmark above the grid paint restores it
--- on every row; the group is the same `LvimDbCursorLine`, so the rows where the built-in cursorline already
--- showed look unchanged. Cheap: one mark, cleared and re-set per cursor move.
local function paint_cursor_row()
    if not (state.buf and api.nvim_buf_is_valid(state.buf)) then
        return
    end
    api.nvim_buf_clear_namespace(state.buf, state.ns_cursor, 0, -1)
    if state.view ~= "result" or not state.grid then
        return
    end
    if not (state.win and api.nvim_win_is_valid(state.win)) then
        return
    end
    local ok, cur = pcall(api.nvim_win_get_cursor, state.win)
    if not ok then
        return
    end
    pcall(api.nvim_buf_set_extmark, state.buf, state.ns_cursor, cur[1] - 1, 0, {
        line_hl_group = "LvimDbCursorLine",
        -- Above the stripe and the cell marks (default extmark priority 4096) so this background is the one
        -- that lands; those cell groups carry only a foreground, which still merges through.
        priority = 5000,
    })
end

-- state → highlight group for the call-log accent.
local STATE_HL = {
    running = "LvimDbStateRunning",
    done = "LvimDbStateDone",
    failed = "LvimDbStateFailed",
    cancelled = "LvimDbStateCancelled",
}

--- Render the session CALL LOG: one row per call with a state accent.
local function render_log()
    state.log_rows = {}
    local lines, hls = {}, {}
    if #state.calls == 0 then
        write_buf({ "", "  no calls yet" }, { { 1, 0, 14, "LvimDbEmpty" } })
        return
    end
    -- newest first
    for i = #state.calls, 1, -1 do
        local c = state.calls[i]
        local st = (c.state or "running"):upper()
        -- Pad/cut by DISPLAY CELLS (not bytes) so a Cyrillic conn name or SQL literal never misaligns the
        -- columns or gets shredded mid-UTF-8 (the "cells, not bytes" canon).
        local meta = ("%-9s %5sms  %s"):format(st, tostring(c.ms or "·"), pad_cells(c.conn or "", 10))
        local stmt = (cut_cells((c.statement or ""):gsub("[\n\r]+", " "), 90))
        local line = " " .. meta .. "  " .. stmt
        local lineno = #lines
        lines[#lines + 1] = line
        hls[#hls + 1] = { lineno, 0, 1 + #st, STATE_HL[c.state] or "LvimDbStateRunning" }
        state.log_rows[lineno + 1] = c
    end
    write_buf(lines, hls)
end

--- Point the grid window's sticky header at `M.winbar` (or clear it — the call log has no columns).
--- Re-asserted from `render_result` rather than set once at open: a panel that is re-opened / re-docked gets
--- a FRESH window, and a fresh window has no winbar.
---@param on boolean
local function set_winbar(on)
    if not (state.win and api.nvim_win_is_valid(state.win)) then
        return
    end
    -- `%!` = evaluate on every redraw of THIS window. Every group the bar paints is named inline (`%#…#`),
    -- including its padding, so the window's own WinBar group never shows through and lvim-ui's winhighlight
    -- is left exactly as the chassis set it.
    vim.wo[state.win].winbar = on and "%!v:lua.require'lvim-db.ui.result'.winbar()" or ""
end

--- Render the current page into the dock buffer as an aligned grid, and build `state.grid` — the layout the
--- sticky header, the column jump and the inline editor all read.
---
--- The COLUMN HEADER is deliberately NOT a line in this buffer: it is the window's winbar (see `M.winbar`).
--- A winbar cannot scroll, which is the whole point — and it also makes buffer line `ri` exactly result row
--- `ri`, so no caller has to remember to add one for a header line.
local function render_result()
    if not is_open() then
        return
    end
    state.grid = nil
    local page = state.page or { columns = {}, rows = {} }
    local cols = page.columns or {}
    local rows = page.rows or {}

    -- affected-count / empty statements have no columns
    if #cols == 0 then
        set_winbar(false)
        if page.affected ~= nil then
            write_buf({ "", "  " .. ("%d row(s) affected"):format(page.affected) }, {})
        else
            -- Nothing has run yet (the persistent dock) — the same dim placeholder style as the call log's.
            write_buf({ "", "  no result yet" }, { { 1, 0, 15, "LvimDbEmpty" } })
        end
        return
    end

    -- Column widths — CELLS on both sides of the max. (`#col.name` counted BYTES, so every non-ASCII header
    -- made its own column that many cells too wide.)
    local gcols, cells = {}, {}
    for ci, col in ipairs(cols) do
        gcols[ci] = { name = col.name, type = col.type, label = flatten(col.name), width = 0 }
        gcols[ci].width = strwidth(gcols[ci].label)
    end
    for ri, row in ipairs(rows) do
        cells[ri] = {}
        for ci = 1, #cols do
            local disp, hl = cell_display(row[ci])
            local text, truncated = cut_cells(flatten(disp), MAX_CELL)
            cells[ri][ci] = { text = text, hl = hl, truncated = truncated }
            gcols[ci].width = math.max(gcols[ci].width, strwidth(text))
        end
    end

    -- Each column's first display CELL in a row line. Uniform across rows — that IS the alignment — which is
    -- what lets the winbar slice the header by `leftcol` and land on the same columns as the rows below.
    --   line = " " col1 SEP col2 SEP … " "
    local at = 1 -- the leading space
    for ci = 1, #gcols do
        gcols[ci].start = at
        at = at + gcols[ci].width + SEP_CELLS
    end

    local lines, hls = {}, {}
    for ri, row in ipairs(cells) do
        local parts, bpos = {}, 1 -- byte offset within the line (past the leading space)
        for ci = 1, #gcols do
            parts[ci] = pad_cells(row[ci].text, gcols[ci].width)
            -- BYTE geometry, per row: a padded cell's byte length depends on its own characters, so unlike
            -- `start` this cannot be shared. The inline editor anchors its extmarks on exactly this range.
            row[ci].bstart, row[ci].blen = bpos, #parts[ci]
            bpos = bpos + #parts[ci] + #SEP
        end
        local line = " " .. table.concat(parts, SEP) .. " "
        local lineno = #lines
        lines[#lines + 1] = line
        if ri % 2 == 0 then
            hls[#hls + 1] = { lineno, 0, #line, "LvimDbRowAlt" }
        end
        for ci = 1, #gcols do
            local hl = row[ci].hl
            if hl then
                hls[#hls + 1] = { lineno, row[ci].bstart, row[ci].bstart + row[ci].blen, hl }
            end
        end
    end

    state.grid = { cols = gcols, rows = cells }
    if state.active_col > #gcols then
        state.active_col = 1
    end
    write_buf(lines, hls)
    set_winbar(true)
    -- A locked/edited row must survive a view round-trip (r ⇄ L) VISIBLY: re-apply the edit tints after the
    -- grid repaint (write_buf cleared ns_edit). `M.run` owns killing state.edit, so this only fires mid-edit.
    if state.edit then
        paint_edit()
    end
end

--- The STICKY column header — Neovim evaluates this on every redraw of the grid window (its `winbar` is
--- `%!v:lua.…`), so it is a pure function of where the grid is scrolled RIGHT NOW.
---
--- That is what makes it correct rather than merely usually-correct: there is no event to subscribe to, no
--- cached position to invalidate and nothing to keep in step — the header cannot lag the rows because it is
--- recomputed from them. MEASURED against the real grid: exactly one evaluation per horizontal scroll, with
--- `leftcol` stepping 0 → 40 → 65 in lockstep.
---
--- `g:statusline_winid` is the window being drawn. Reading `leftcol` from the CURRENT window instead is the
--- classic way this goes wrong — the grid is often not focused while it redraws.
---@return string
function M.winbar()
    local g = state.grid
    local win = vim.g.statusline_winid
    if not (g and win and win ~= 0 and api.nvim_win_is_valid(win)) then
        return ""
    end
    local leftcol = api.nvim_win_call(win, function()
        return vim.fn.winsaveview().leftcol
    end)
    local width = api.nvim_win_get_width(win)

    -- Emit the header a segment at a time, in CELLS: skip what is scrolled off to the left, stop at the
    -- window's right edge, and pad the remainder — so the bar is exactly `width` cells and never depends on
    -- statusline truncation (which cuts at the START by default and would shift the header off the columns).
    local out, used, skip = {}, 0, leftcol
    local function emit(text, group)
        if used >= width then
            return
        end
        local w = strwidth(text)
        if skip >= w then
            skip = skip - w
            return
        end
        if skip > 0 then
            text = drop_cells(text, skip)
            w = strwidth(text)
            skip = 0
        end
        if used + w > width then
            text = take_cells(text, width - used)
            w = strwidth(text)
        end
        used = used + w
        -- a `%` in a column name is a statusline ITEM introducer — escape it or the header goes haywire
        out[#out + 1] = "%#" .. group .. "#" .. text:gsub("%%", "%%%%")
    end

    -- The active column's bright bg covers ONLY its own label+padding; the `│` separators and the leading /
    -- trailing pad stay the normal header blue. (An earlier try extended the bright over the flanking
    -- separators to read as a solid block, but that made the active column bleed into its neighbours —
    -- reverted at the user's call.)
    emit(" ", "LvimDbHeader")
    for ci, col in ipairs(g.cols) do
        if ci > 1 then
            emit(SEP, "LvimDbHeader")
        end
        emit(pad_cells(col.label, col.width), ci == state.active_col and "LvimDbHeaderActive" or "LvimDbHeader")
    end
    emit(" ", "LvimDbHeader")
    if used < width then
        out[#out + 1] = "%#LvimDbHeader#" .. string.rep(" ", width - used)
    end
    return table.concat(out)
end

--- Render whichever tab is active.
local function render()
    if not is_open() then
        return
    end
    if state.view == "log" then
        render_log()
    else
        render_result()
    end
    -- The rewrite above replaced the lines the cursor mark was anchored to — re-assert it.
    paint_cursor_row()
end

--- The dock TITLE (left of the header): which database + object the current rows came from — `db 󰅂 object`
--- (`󰅂` the set-wide breadcrumb separator). Falls back to the connection name for an ad-hoc query (no
--- object), and names the call-log view when it is showing.
---@return string
local function title_left()
    if state.view == "log" then
        local n = #state.calls
        return n > 0 and ("Call log  (%d calls)"):format(n) or "Call log"
    end
    local o = state.origin
    if o and o.object then
        local db = (o.schema and o.schema ~= "") and o.schema or (state.conn or "")
        return db ~= "" and ("%s 󰅂 %s"):format(db, o.object) or o.object
    end
    return state.conn or "Result"
end

--- The dock COUNTER (right of the header): which records of the total are shown — "1–20/536". Empty in the
--- call-log view and before any page has loaded. `total` shows `?` when the driver did not report a count.
---@return string
local function range_text()
    if state.view ~= "result" then
        return ""
    end
    local page = state.page
    if not (page and page.rows) then
        return ""
    end
    local n = #page.rows
    if n == 0 then
        return "0"
    end
    local from = (page.from or 0) + 1
    local to = (page.from or 0) + n
    -- Total, best source first: the object's COUNT (`fetch_total`, shown immediately for a table browse), else
    -- the daemon's own count once it has streamed to the END (an ad-hoc query has no object to count), else
    -- `?` while it is genuinely unknown. Never the raw `vim.NIL` sentinel.
    local o = state.origin
    local total = (o and type(o.count) == "number" and tostring(o.count))
        or (type(page.total) == "number" and tostring(page.total))
        or "?"
    return ("%d–%d/%s"):format(from, to, total)
end

--- The header tab-bar spec, marking the CURRENT view's tab active — declared here, defined with the other
--- bar specs below (it needs `set_view` as the tabs' action, which is defined just above).
---@type fun(): table
local header_spec

--- Re-derive the FOOTER for the current mode — declared here (defined below) so `set_view` can call it, since
--- the result and call-log views carry DIFFERENT footer buttons.
---@type fun()
local refresh_footer

--- Switch the active tab and re-render + re-title. Rebuilds the header AND the footer too, so the ACTIVE tab
--- (a solid highlight, see `header_spec`) and the mode-specific footer buttons both follow the view — the tab
--- is the persistent "which view am I in" marker, independent of which sector has focus.
---@param view "result"|"log"
local function set_view(view)
    state.view = view
    render()
    -- The header carries BOTH the title/counter (a `title_counter` band) and the tabs, so rebuilding it is
    -- the single "refresh the top of the dock" call — the active tab, the `db 󰅂 object` title and the range
    -- counter all re-derive from the new view.
    if state.surface and state.surface.set_header then
        pcall(state.surface.set_header, header_spec())
    end
    -- The footer differs by view (grid actions vs call-log actions), so re-derive it too.
    if refresh_footer then
        refresh_footer()
    end
end

--- Fetch a page at `offset` and re-render.
---@param offset integer
local function goto_page(offset)
    if not state.call_id then
        return
    end
    local cid = state.call_id -- bind: the callback must attribute the page to THIS call, not a later run's
    ---@cast cid integer
    require("lvim-db").page(cid, offset, config.page_size, function(page, err)
        if err or not page or not page.ready then
            return
        end
        state.offset = page.from or offset
        state.page = page
        -- Remember the viewed position on this call's LOG entry, so re-opening the cached call restores the
        -- page the user paged to (n/p), not always page 0.
        for _, e in ipairs(state.calls) do
            if e.call_id == cid then
                e.offset = state.offset
                break
            end
        end
        vim.schedule(function()
            render()
            -- rebuild the header so the range counter (1–20/536) follows the new page
            if state.surface and state.surface.set_header then
                pcall(state.surface.set_header, header_spec())
            end
        end)
    end)
end

--- Yank the whole current page as TSV to the clipboard.
local function yank_page()
    local page = state.page
    if not page or not page.columns then
        return
    end
    local out = {}
    local head = {}
    for _, c in ipairs(page.columns) do
        head[#head + 1] = c.name
    end
    out[1] = table.concat(head, "\t")
    for _, row in ipairs(page.rows or {}) do
        local r = {}
        for ci = 1, #page.columns do
            r[ci] = (cell_display(row[ci]))
        end
        out[#out + 1] = table.concat(r, "\t")
    end
    local text = table.concat(out, "\n")
    vim.fn.setreg('"', text)
    pcall(vim.fn.setreg, "+", text)
    vim.notify(("lvim-db: yanked %d rows (TSV)"):format(#(page.rows or {})), vim.log.levels.INFO)
end

--- Export the current page to a temp TSV file and open it.
local function export_page()
    local page = state.page
    if not page then
        return
    end
    yank_page() -- reuse the TSV builder via the register
    local text = vim.fn.getreg('"')
    local path = vim.fn.stdpath("state") .. "/lvim-db/export-" .. os.time() .. ".tsv"
    vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
    vim.fn.writefile(vim.split(text, "\n"), path)
    vim.notify("lvim-db: exported to " .. path, vim.log.levels.INFO)
end

-- ── addressing a row (what makes editing possible at all) ────────────────────
--
-- To change or delete ONE row, the grid must be able to name that row and no other. Two things are needed
-- and BOTH can be absent, in which case the honest answer is "read-only", not a best guess:
--
--   1. an ORIGIN — these rows are one object's. An arbitrary JOIN has no answer to "which table does this
--      cell belong to", so only the drawer's `Data` facet marks a result as addressable.
--   2. a KEY — the object's identifying columns. Without one, `UPDATE … WHERE question = '…'` could match
--      several rows and quietly rewrite them all; that is data loss wearing a helpful face.
--
-- The key comes from the COLUMNS (`Column.primary`), not from the primary INDEX. They disagree, and the
-- disagreement is not exotic: sqlite makes NO index for `id INTEGER PRIMARY KEY` — that column is the rowid
-- alias — so an index-derived key calls an obviously-keyed table unaddressable (measured; it was the first
-- design here and it failed on the user's own database). Every engine reports the key per column instead:
-- sqlite/duckdb `PRAGMA table_info.pk`, mysql `COLUMN_KEY='PRI'`, postgres `pg_index.indisprimary`, mssql
-- `sys.indexes.is_primary_key`, CQL `kind IN (partition_key, clustering)`, mongo `_id`.

--- Resolve the current origin's KEY columns, then call `cb(key|nil)`. Cached on the origin: it is a property
--- of the object, and re-asking on every keystroke would put a round-trip in the edit path.
---@param cb fun(key: string[]?)
--- The OBJECT's columns — `schema.columns`, cached on the origin — or nil when they cannot be had.
---
--- NOT the result's columns, and the difference is load-bearing: `SELECT a, b` does not mean the table has
--- two columns, so a form for a new row built from a result would silently drop the other eight. It is also
--- where `primary` and `kind` come from, which is why one request answers three questions.
---
--- Not cached on an RPC error: an empty list remembered would read as "this object has no columns" forever.
---@param cb fun(columns: table[]?)
local function resolve_columns(cb)
    local o = state.origin
    if not (o and o.object and state.conn_id) then
        return cb(nil)
    end
    if o.meta_columns then
        return cb(o.meta_columns)
    end
    require("lvim-db").columns(state.conn_id, { name = o.object, schema = o.schema }, function(cols, err)
        if err then
            vim.notify("lvim-db: could not read the object's columns: " .. tostring(err), vim.log.levels.WARN)
            return cb(nil)
        end
        o.meta_columns = cols or {}
        cb(o.meta_columns)
    end)
end

local function resolve_key(cb)
    local o = state.origin
    if not (o and state.conn_id) then
        return cb(nil)
    end
    if o.key then
        return cb(#o.key > 0 and o.key or nil)
    end
    resolve_columns(function(cols)
        if not cols then
            return cb(nil)
        end
        local key = {}
        for _, c in ipairs(cols) do
            if c.primary then
                key[#key + 1] = c.name
            end
        end
        o.key = key -- remember even when EMPTY: "this object has no key" is an answer worth not re-asking
        cb(#key > 0 and key or nil)
    end)
end

--- Why the current result cannot be edited, or nil when it can. A sentence, not a boolean: the user should
--- learn WHY a grid is read-only instead of finding the keys silently inert.
---@return string?
local function readonly_reason()
    local o = state.origin
    if not o then
        return "this result is not one object's rows — open a table's Data facet to edit"
    end
    -- Ask the ENGINE before the data. `caps.edit` is the DRIVER'S OWN claim that it can write one row
    -- safely — bind every value, and roll the write back if it turned out to match more than one row — and a
    -- driver that can merely build an UPDATE does not make it. This used to be a list of driver names in this
    -- file, and the list was wrong: it said Redis had no addressable row to update while the engine's Redis
    -- driver was editing hash fields.
    local proto = require("lvim-db.proto")
    if not proto.has(5) then
        return "this engine cannot write single rows (it is older than protocol 5)"
    end
    if not proto.caps(state.driver).edit then
        return ("the %s driver does not write single rows"):format(state.driver)
    end
    if o.key and #o.key == 0 then
        return ("'%s' has no primary key — a row cannot be addressed uniquely"):format(o.object)
    end
    return nil
end

--- Count the origin object's TOTAL rows with the DRIVER'S OWN count template and stash it on the origin, then
--- rebuild the header so the counter reads `1–N / <total>` right away instead of `?`.
---
--- The total cannot come from the browse: a browse is BOUNDED (`config.browse_limit`), so it knows how much
--- it read and never how much there is. It cannot come from the daemon's own row count either — that is only
--- known once a result has streamed to the END, which for a big table never happens on the first page.
---
--- The statement is `DriverMeta.count` filled in, not written here: CQL's COUNT takes no alias, a document
--- store counts with a command, and several engines have no cheap count at all and declare an empty template.
--- Runs through the LOW-LEVEL `db.execute` — NOT `M.run` — so this background count never appears in the call
--- log or replaces the visible result. Cached on the origin, because it is a property of the object.
---@param origin table  the SAME table set on `state.origin` (identity-checked before it is used, so a later
---       run's count cannot land on this one)
local function fetch_total(origin)
    if not (state.conn_id and state.driver) then
        return
    end
    -- The ENGINE'S count template (protocol 28), filled in here. An empty one is
    -- an answer — "do not ask me" — from an engine that has no cheap count: a
    -- Redis key, an object listing, a log stream, a time series. The counter then
    -- stays `?`, which is true, instead of a number paid for with a full scan.
    local proto = require("lvim-db.proto")
    local meta = proto.meta(state.driver)
    if (meta.count or "") == "" then
        return
    end
    local stmt = proto.render_full(meta.count, { name = origin.object, schema = origin.schema })
    local db = require("lvim-db")
    local cid
    db.execute(state.conn_id, stmt, function(st)
        if st.state ~= "done" or not cid then
            return
        end
        db.page(cid, 0, 1, function(page)
            local row = page and page.rows and page.rows[1]
            if row then
                -- the count is the first NUMBER in the one result row (SQL `COUNT(*) AS n`, mongo `{ n, ok }`, …)
                local total
                for _, v in ipairs(row) do
                    if type(v) == "number" then
                        total = v
                        break
                    end
                end
                if type(total) == "number" and state.origin == origin then
                    origin.count = total
                    vim.schedule(function()
                        if state.surface and state.surface.set_header then
                            pcall(state.surface.set_header, header_spec())
                        end
                    end)
                end
            end
            -- the count call is a throwaway; free its server-side buffer immediately.
            require("lvim-db").release(cid)
        end)
    end, function(call_id)
        cid = call_id
    end)
end

-- ── moving by COLUMN ─────────────────────────────────────────────────────────
--
-- Every column is rendered, always. Paging the grid sideways a screen at a time was considered and dropped:
-- a column you cannot see is a column you forget the table has, and the widths are already known — so the
-- grid stays one wide surface and the CURSOR does the travelling.

--- Which column display cell `cell` falls in (the last column whose `start` it has reached).
---@param cell integer
---@return integer
local function column_at(cell)
    local g = state.grid
    if not g then
        return 1
    end
    local ci = 1
    for i, col in ipairs(g.cols) do
        if cell >= col.start then
            ci = i
        end
    end
    return ci
end

--- The column the cursor is in, from its DISPLAY cell (`virtcol` is 1-based, `col.start` is 0-based-ish in
--- the same run of cells — hence the -1).
---@return integer
local function cursor_column()
    if not (state.win and api.nvim_win_is_valid(state.win)) then
        return 1
    end
    return column_at(api.nvim_win_call(state.win, function()
        return vim.fn.virtcol(".") - 1
    end))
end

--- Track the active column as the cursor moves and re-tint the header when it changes. `redrawstatus`
--- re-evaluates the winbar (Neovim redraws the status line AND the window bar) — needed because a cursor
--- move WITHIN a line does not otherwise force the bar to re-run.
local function track_column()
    if state.view ~= "result" or not state.grid then
        return
    end
    local ci = cursor_column()
    if ci ~= state.active_col then
        state.active_col = ci
        pcall(vim.cmd.redrawstatus)
    end
end

--- Jump the cursor to column `ci`'s first cell and scroll that column fully into view.
---@param ci integer
local function goto_column(ci)
    local g = state.grid
    if not (g and g.cols[ci] and state.win and api.nvim_win_is_valid(state.win)) then
        return
    end
    local col = g.cols[ci]
    api.nvim_win_call(state.win, function()
        local lnum = api.nvim_win_get_cursor(state.win)[1]
        -- CELLS → the byte column of that cell on THIS row: the two differ per row (Cyrillic is 2 bytes and 1
        -- cell), and `virtcol2col` is the conversion Neovim already owns — recomputing it here would be a
        -- second, worse copy of it.
        local bcol = vim.fn.virtcol2col(state.win, lnum, col.start + 1)
        api.nvim_win_set_cursor(state.win, { lnum, math.max(0, bcol - 1) })
        -- Position the VIEW, not just the cursor: landing the cursor scrolls only far enough to show the
        -- cursor itself, which leaves the rest of a wide column off the right edge. Show the whole column
        -- when it fits; otherwise put its first cell at the left edge.
        local view = vim.fn.winsaveview()
        local width = api.nvim_win_get_width(state.win)
        local left, right = col.start, col.start + col.width
        local leftcol = view.leftcol
        if left < leftcol then
            -- The FIRST column owns the grid's leading margin, so reaching it means scrolling fully home —
            -- landing on `start` instead would clip that margin and leave the grid looking scrolled when it
            -- is not.
            leftcol = ci == 1 and 0 or left
        elseif right > leftcol + width then
            leftcol = math.min(left, math.max(0, right - width))
        end
        if leftcol ~= view.leftcol then
            view.leftcol = leftcol
            vim.fn.winrestview(view)
        end
    end)
    state.active_col = ci
    pcall(vim.cmd.redrawstatus)
end

--- `next_column`: the column after the cursor's, wrapping at the last.
local function next_column()
    local g = state.grid
    if state.view ~= "result" or not g or #g.cols == 0 then
        return
    end
    goto_column(cursor_column() % #g.cols + 1)
end

--- `prev_column`: the column before the cursor's, wrapping at the first.
local function prev_column()
    local g = state.grid
    if state.view ~= "result" or not g or #g.cols == 0 then
        return
    end
    goto_column((cursor_column() - 2) % #g.cols + 1)
end

-- ── editing a row ────────────────────────────────────────────────────────────
--
-- `e` LOCKS the focused row: the row is pinned to the key values it had at that moment and tinted so it
-- reads as the one live row. `<CR>` on a cell opens that ONE field in a popup, holding the value itself;
-- `S` writes exactly one `UPDATE … SET … WHERE key=…` carrying every field that changed; `c` throws the
-- whole edit away.
--
-- NOTHING is typed into the grid buffer, and that is the design, not a shortcut. What the grid shows is a
-- PADDED, TRUNCATED, FLATTENED rendering of a value — a `…` prefix, spaces that may be padding or may be
-- data, a tab drawn as a space, a whole BSON document reduced to one line of JSON. Typing on that text means
-- editing a picture of the value and hoping it can be read back into the thing it depicts; for a truncated
-- cell it cannot (writing it back writes the prefix over the real value), and for a document it never could.
-- So the value is edited where the value actually is: in a field seeded from the raw row data.
--
-- The lock is by KEY, not by line: the WHERE is built from the key values captured when the row was locked,
-- so editing a key field re-points nothing — the statement still addresses the row the user chose. (Reading
-- the key back at save time would let a typo in the id field silently rewrite a DIFFERENT row.)
--
-- Only CHANGED fields reach the SET, so a field the user never opened is never rewritten.

--- The LOCKED row. `where` is captured once, when the row is locked, and never re-read — that is what makes
--- the lock a lock: the statement addresses the row the user chose, whatever they then type into a key field.
---@class LvimDbEdit
---@field ri integer                            the result row (== the buffer line) being edited
---@field where { name: string, value: any }[]  the key columns and the values they had at lock time
---@field row any[]                             the row's RAW values, as the page delivered them
---@field pending table<integer, { value: any }>  ci → the new value, for fields changed but not yet written

--- A column whose value has no faithful SCALAR text round-trip on `driver`, keyed on the engine's OWN type
--- name (`col.type`) rather than the received `Value` shape. Some hazards the shape cannot reveal: a Snowflake
--- VARIANT/OBJECT/ARRAY and a Postgres BYTEA both arrive as plain text, so the shape-based `field_editable`
--- would wave them through — but writing the text back as a bare `'…'` literal stores a QUOTED STRING on a
--- VARIANT (Snowflake needs `PARSE_JSON`) or hand-mangled hex on BYTEA. View-only, like the Bytes/structured
--- guard. Returns the reason it is view-only, or nil when the type is freely editable (the common case).
---@param driver string
---@param coltype string?
---@return string?
local function structured_type(driver, coltype)
    if type(coltype) ~= "string" or coltype == "" then
        return nil
    end
    local t = coltype:upper()
    if driver == "snowflake" then
        -- Semi-structured (VARIANT/OBJECT/ARRAY) prints as JSON but is stored parsed; a plain string literal
        -- would land as a VARIANT-wrapped STRING, not the structure. BINARY has no text surface.
        if t == "VARIANT" or t == "OBJECT" or t == "ARRAY" then
            return "semi-structured value — view only (needs a typed constructor to write back)"
        end
        if t == "BINARY" then
            return "binary value — view only"
        end
    elseif driver == "postgres" then
        -- bytea prints as `\x…` hex; editing that by hand is a footgun with no faithful UX (arrays and
        -- json/jsonb DO round-trip: their text form is the engine's own input form, which it re-parses).
        if t == "BYTEA" then
            return "binary value — view only"
        end
    end
    return nil
end

--- The value to write for a re-typed field. The popup edits TEXT, so the new text is read against the
--- ORIGINAL value's type — a number stays a number, and `NULL` is the same sentinel the grid displays for
--- one. Anything else goes to the engine as a string literal for IT to coerce: it is the authority on its own
--- column types, and a second type system here could only disagree with it. `coltype` (the engine's declared
--- column type) closes the gaps a value SHAPE cannot — see `structured_type`; this is the last-line guard the
--- popup save relies on, since it coerces without a pre-open `field_editable` check.
---@param text string
---@param orig any
---@param driver string
---@param coltype string?
---@param colname string?
---@return any value, string? err
local function coerce(text, orig, driver, coltype, colname)
    if driver == "mongodb" and colname == "_document" then
        return nil, "synthetic whole-document column — view only"
    end
    local sty = structured_type(driver, coltype)
    if sty then
        return nil, sty
    end
    if text == "NULL" then
        return nil
    end
    if type(orig) == "number" then
        return tonumber(text) or text
    elseif type(orig) == "boolean" then
        local l = text:lower()
        if l == "true" or l == "1" then
            return true
        elseif l == "false" or l == "0" then
            return false
        end
        return text
    elseif type(orig) == "table" then
        -- A tagged / structured value. An ObjectId is edited as its hex (the daemon re-checks it via
        -- `Bson::try_from`); a nested document/array is edited as EXTENDED JSON and PARSED here — the parse is
        -- the syntax gate (Lua's job) and also how the value re-enters the statement as structure, not a
        -- string, so the daemon's `Bson::try_from` reconstructs its BSON types (`$oid`/`$date`/…). Binary and
        -- a structured value on a non-mongo engine have no faithful text round-trip — refused (see
        -- `field_editable`, which stops these before the field even opens; this is the last-line guard).
        if type(orig.__oid) == "string" then
            return { __oid = vim.trim(text) }
        end
        if type(orig.__int) == "string" then
            -- keep the edited digits as an exact-integer tag so M.literal emits them verbatim (unquoted)
            return { __int = vim.trim(text) }
        end
        if type(orig.__ext) == "string" then
            -- a tagged date/decimal: re-wrap the edited text under its extended-JSON key so the daemon's
            -- `Bson::try_from` reconstructs the BSON type ({ "$date" = … } / { "$numberDecimal" = … }).
            return { [orig.__ext] = vim.trim(text) }
        end
        if type(orig.__bytes) == "string" then
            return nil, "binary value cannot be edited as text"
        end
        if driver == "mongodb" then
            local ok, parsed = pcall(vim.json.decode, text)
            if not ok then
                return nil, "not valid JSON — " .. (tostring(parsed):gsub("^.-:%s*", ""))
            end
            return parsed
        end
        return nil, "structured value cannot be edited as text on this engine"
    end
    return text
end

--- Can this field be edited AND written back faithfully, for `driver`? The client can only judge by the
--- `Value` SHAPE it received (not the real column type). Binary (`{__bytes}`) has no text surface. A
--- structured value (a nested document / array, a `{__oid}` aside) round-trips only where the write path
--- reconstructs it: mongo, via extended JSON → `Bson::try_from`. The same structure on any other engine
--- (e.g. a ClickHouse Array/Tuple/Map, which arrives as JSON) cannot be written back from a JSON-string edit
--- to the engine's native literal, so it is VIEW-ONLY. Scalars are always editable — the ENGINE validates
--- the literal. (Driver-side rendering losses that masquerade as a scalar — a decimal shown as NULL, a date
--- shown as a Rust Debug string — are NOT catchable here; they are separate driver fixes.)
---@param raw any
---@param driver string
---@param coltype string?
---@param colname string?
---@return boolean ok, string? reason
local function field_editable(raw, driver, coltype, colname)
    -- Mongo's synthetic trailing `_document` cell is the WHOLE document; editing it would write a literal
    -- `_document` FIELD into the doc instead of replacing it. Its type is a normal json, so refuse by NAME.
    if driver == "mongodb" and colname == "_document" then
        return false, "synthetic whole-document column — view only"
    end
    -- A type-name guard first: it catches hazards the value SHAPE hides (a Snowflake VARIANT / Postgres bytea
    -- both arrive as plain text). `structured_type` is nil for the common editable case.
    local sty = structured_type(driver, coltype)
    if sty then
        return false, sty
    end
    if type(raw) ~= "table" then
        return true
    end
    if type(raw.__bytes) == "string" then
        return false, "binary value — view only"
    end
    if type(raw.__oid) == "string" then
        return true -- an ObjectId, edited as its hex
    end
    if type(raw.__int) == "string" then
        return true -- a big integer edited as its exact decimal digits
    end
    if driver == "mongodb" then
        return true -- a nested document / array, edited as extended JSON
    end
    return false, "structured value — view only (no faithful text form on this engine)"
end

--- Paint the locked row: its own tint, plus a stronger one on every field the user has changed but not yet
--- written. A pending change has to be VISIBLE — it lives only in `state.edit` until `S`, and an edit you
--- cannot see is an edit you lose.
function paint_edit()
    local e, g = state.edit, state.grid
    if not (e and g and is_open()) then
        return
    end
    api.nvim_buf_clear_namespace(state.buf, state.ns_edit, 0, -1)
    api.nvim_buf_set_extmark(state.buf, state.ns_edit, e.ri - 1, 0, { line_hl_group = "LvimDbEditRow" })
    for ci, cell in ipairs(g.rows[e.ri]) do
        if e.pending[ci] then
            pcall(api.nvim_buf_set_extmark, state.buf, state.ns_edit, e.ri - 1, cell.bstart, {
                end_col = cell.bstart + cell.blen,
                hl_group = "LvimDbEditCell",
            })
        end
    end
end

--- Leave edit mode and drop everything pending.
local function cancel_edit()
    if not state.edit then
        return
    end
    state.edit = nil
    if is_open() then
        api.nvim_buf_clear_namespace(state.buf, state.ns_edit, 0, -1)
        render()
    end
    refresh_footer()
end

--- Lock `ri` for editing, keyed on `key`.
---@param ri integer      the result row (== the buffer line)
---@param row table       the row's RAW values (not the display strings)
---@param key string[]    its key columns
--- The focused row's ADDRESS: its key columns paired with the values the row carries NOW, which is what the
--- engine matches on. nil (having said why) when a key column is not in this result.
---
--- That refusal is the point: a projection (`SELECT a, b`) may not carry the key at all, and a row that
--- cannot be addressed must not be guessed at — an invented address is a write to some OTHER row.
---@param row any[]       the result row, raw values
---@param key string[]    the object's key column names
---@return { name: string, value: any }[]?
local function address_of(row, key)
    local g = state.grid
    if not g then
        return nil
    end
    local index = {}
    for ci, c in ipairs(g.cols) do
        index[c.name] = ci
    end
    local where = {}
    for _, name in ipairs(key) do
        local ci = index[name]
        if not ci then
            vim.notify(
                ("lvim-db: key column '%s' is not in this result — cannot address the row"):format(name),
                vim.log.levels.WARN
            )
            return nil
        end
        where[#where + 1] = { name = name, value = row[ci] }
    end
    return where
end

local function start_edit(ri, row, key)
    local g = state.grid
    if not (g and g.rows[ri]) then
        return
    end
    -- Capture the key's ORIGINAL values now — this is the "locked by its key" part.
    local where = address_of(row, key)
    if not where then
        return
    end
    -- `pending[ci] = { value = … }` — a BOX, not the bare value: setting a field to NULL means a pending
    -- `nil`, and a bare nil in a Lua table is indistinguishable from "never touched", so the NULL would be
    -- dropped on the way to the statement.
    state.edit = { ri = ri, where = where, row = row, pending = {} }
    paint_edit()
    refresh_footer()
    vim.notify(
        ("lvim-db: row locked — %s edits a field, %s saves, %s cancels"):format(
            tostring(config.keys.result.edit_cell),
            tostring(config.keys.result.save_edit),
            tostring(config.keys.result.cancel_edit)
        ),
        vim.log.levels.INFO
    )
end

--- `edit_row`: lock the focused row, once it is established that it CAN be addressed. `after` runs once the
--- lock is held — resolving the key is a round trip, so "lock, then open this field" cannot be two statements
--- at the call site.
---@param after fun()?
local function edit_row(after)
    if state.view ~= "result" or state.edit then
        return
    end
    local why = readonly_reason()
    if why then
        vim.notify("lvim-db: read-only — " .. why, vim.log.levels.WARN)
        return
    end
    local ri = api.nvim_win_get_cursor(0)[1]
    local row = state.page and state.page.rows and state.page.rows[ri]
    if not (row and state.grid and state.grid.rows[ri]) then
        return
    end
    resolve_key(function(key)
        if not key then
            vim.notify("lvim-db: read-only — " .. (readonly_reason() or "no key"), vim.log.levels.WARN)
            return
        end
        start_edit(ri, row, key)
        if after and state.edit then
            after()
        end
    end)
end

--- `edit_cell`: the field under the cursor, in a popup ON the cell.
---
--- `bare` + `at` is the one popup shape that can sit on a grid cell (lvim-ui built it for exactly this): no
--- title row and no footer, so the popup IS the field — one row, over the value it edits. A titled popup
--- would be several rows of chrome anchored to the cell, with the field itself landing over the wrong row.
--- Seeded from the RAW value, never from the rendered cell, so a truncated or flattened value is edited
--- whole.
--- Which edit surface fits a value — see `edit_cell`. The rule the user asked for: a value that fits the
--- CELL edits in the cell; one that overflows the cell but still fits the whole ROW edits across the row;
--- anything longer, or MULTI-LINE / a document (JSON, code, paragraphs), edits in the full bottom PANEL.
---@param disp string       the value's display text (may contain newlines)
---@param is_doc boolean    a formatted value (document / json / multi-line) — always the panel
---@param col_width integer the cell's column width, in cells
---@param row_width integer the whole grid's usable width, in cells
---@return "cell"|"row"|"panel"
local function edit_mode(disp, is_doc, col_width, row_width)
    if is_doc or disp:find("\n") then
        return "panel"
    end
    local w = strwidth(flatten(disp))
    if w <= col_width then
        return "cell"
    end
    if w <= row_width then
        return "row"
    end
    return "panel"
end

local function edit_cell()
    local e, g = state.edit, state.grid
    if not (e and g and state.win and api.nvim_win_is_valid(state.win)) then
        return
    end
    local ci = cursor_column()
    local col, cell = g.cols[ci], g.rows[e.ri][ci]
    if not (col and cell) then
        return
    end
    -- A pending BOX exists precisely so a pending nil (NULL) / false is distinguishable — an `and/or` would
    -- collapse it and re-seed the ORIGINAL value, silently undoing a NULL on re-open.
    local box = e.pending[ci]
    local raw
    if box then
        raw = box.value
    else
        raw = e.row[ci]
    end

    -- Mongo's synthetic `_document` cell is the WHOLE document (relaxed extended JSON). It is not a per-field
    -- edit — it opens as pretty JSON in the panel editor and saves as a document REPLACE (by `_id`), a path
    -- of its own that never touches the per-column pending set.
    if state.driver == "mongodb" and col.name == "_document" then
        local o = state.origin
        if not (o and o.object) then
            vim.notify("lvim-db: this result has no addressable collection", vim.log.levels.WARN)
            return
        end
        local pretty = pretty_json((vim.json.encode(raw)))
        require("lvim-ui").input({
            title = "_document (JSON)",
            -- A TALL bottom dock, not an anchor over the grid: the grid window is only as tall as its
            -- current rows, so anchoring to it made a stubby editor. Docked to the bottom edge at a fixed
            -- FRACTION OF THE SCREEN, the JSON editor is full-height whatever the grid holds.
            position = "bottom",
            width = 1.0,
            height = math.max(10, math.floor(vim.o.lines * 0.7)),
            -- Above the docked splits' own decoration layer, so nothing (a drawer/result active-row band)
            -- shows over the editor.
            zindex = 250,
            -- Edit the document as JSON CODE: treesitter highlighting + a json LSP (validation/format) if one
            -- attaches on the `json` filetype.
            filetype = "json",
            default = pretty,
            callback = function(ok, value)
                if not ok or not state.edit then
                    return
                end
                local ok_json, doc = pcall(vim.json.decode, value)
                if not ok_json or type(doc) ~= "table" then
                    vim.notify("lvim-db: not valid JSON — the document was not saved", vim.log.levels.WARN)
                    return
                end
                local stmt, jwhy = require("lvim-db.query").replace_document(state.driver, o.object, doc)
                if not stmt then
                    vim.notify("lvim-db: " .. tostring(jwhy), vim.log.levels.WARN)
                    return
                end
                cancel_edit()
                M.write(stmt)
            end,
        })
        return
    end

    -- Guard the field BEFORE opening: a binary / non-mongo-structured cell has no faithful text edit, so say
    -- so and do nothing rather than open a field whose save could only be refused or corrupt the value.
    local ok_edit, why = field_editable(raw, state.driver, col.type, col.name)
    if not ok_edit then
        vim.notify("lvim-db: " .. tostring(why), vim.log.levels.WARN)
        return
    end

    --- The one write path all three surfaces funnel into: coerce the typed text, stash it pending, and
    --- repaint the cell (cut to the column width so the row stays aligned). Identical whichever editor
    --- produced `value` — only the editor's geometry differs between the modes.
    ---@param ok boolean
    ---@param value any
    local function apply(ok, value)
        if not ok or not state.edit then
            return
        end
        local coerced, cerr = coerce(value, e.row[ci], state.driver, col.type, col.name)
        if cerr then
            vim.notify("lvim-db: " .. cerr, vim.log.levels.WARN)
            return
        end
        e.pending[ci] = { value = coerced }
        local text = cut_cells(flatten((cell_display(e.pending[ci].value))), col.width)
        vim.bo[state.buf].modifiable = true
        api.nvim_buf_set_text(
            state.buf,
            e.ri - 1,
            cell.bstart,
            e.ri - 1,
            cell.bstart + cell.blen,
            { pad_cells(text, col.width) }
        )
        vim.bo[state.buf].modifiable = false
        -- the byte length of this cell just changed; re-derive the row's geometry so the marks and the
        -- next edit land on the right bytes
        local bpos = 1
        for i = 1, #g.cols do
            g.rows[e.ri][i].bstart = bpos
            if i == ci then
                g.rows[e.ri][i].blen = #pad_cells(text, col.width)
                g.rows[e.ri][i].text = text
            end
            bpos = bpos + g.rows[e.ri][i].blen + #SEP
        end
        paint_edit()
    end

    local disp = (cell_display(raw))
    local win_w = api.nvim_win_get_width(state.win)
    -- A document/json cell (a NESTED table, or a json/jsonb column) always earns the panel — its text is
    -- formatted and a one-line field cannot show it. But a TAGGED SCALAR is also a table (`{__oid}` for an
    -- ObjectId, `{__int}` a big int, `{__ext}` a date/decimal, `{__bytes}`) and renders as a SHORT string —
    -- it is not a document and must be placed by width like any scalar, so an `_id` edits on its cell, not in
    -- the panel. A plain string is placed purely by how wide it is.
    local tagged_scalar = type(raw) == "table"
        and (raw.__oid ~= nil or raw.__int ~= nil or raw.__ext ~= nil or raw.__bytes ~= nil)
    local is_doc = (type(raw) == "table" and not tagged_scalar)
        or (type(col.type) == "string" and col.type:upper():find("JSON") ~= nil)
        or disp:find("\n") ~= nil
    local mode = edit_mode(disp, is_doc, col.width, win_w - 2)

    if mode == "panel" then
        -- A TALL bottom-docked editor for a long or formatted value (code, JSON, paragraphs). Docked at a
        -- fraction of the SCREEN rather than anchored over the grid window (which is only as tall as its
        -- current rows), so it is full-height regardless. A JSON value (a document, or a `{`/`[`-leading
        -- string) opens PRETTY-PRINTED so it reads as code; the engine re-parses the whitespace on save.
        local seed, ft = disp, nil
        if type(raw) == "table" or disp:match("^%s*[%[{]") then
            local okp, pj = pcall(pretty_json, disp)
            if okp then
                seed, ft = pj, "json" -- edit as JSON code (treesitter + a json LSP if one attaches)
            end
        end
        require("lvim-ui").input({
            title = col.name,
            position = "bottom",
            width = 1.0,
            height = math.max(10, math.floor(vim.o.lines * 0.7)),
            zindex = 250,
            filetype = ft,
            default = seed,
            callback = apply,
        })
    elseif mode == "row" then
        -- The full row width: the value overflows its cell but is a single line that fits the grid — a bare
        -- field spanning the row, so the whole value is visible while typing. Anchored at the grid's current
        -- LEFTCOL (the leftmost VISIBLE column), not text column 0: when the grid is scrolled right, column 0
        -- is off-screen and a col-0 anchor would land the field off the left edge. Leftcol pins it to the
        -- window's left edge whatever the scroll.
        local leftcol = api.nvim_win_call(state.win, function()
            return vim.fn.winsaveview().leftcol
        end)
        require("lvim-ui").input({
            bare = true,
            at = { win = state.win, row = e.ri - 1, col = leftcol },
            width = win_w - 2,
            default = disp,
            callback = apply,
        })
    else
        -- On the cell: the field sits EXACTLY on the column, aligned with the value it edits.
        require("lvim-ui").input({
            bare = true,
            at = { win = state.win, row = e.ri - 1, col = col.start },
            width = col.width,
            default = disp,
            callback = apply,
        })
    end
end

--- `save_edit`: write every changed field as ONE statement.
local function save_edit()
    local e = state.edit
    local g = state.grid
    local o = state.origin
    -- `readonly_reason` already cleared these when the row was locked; re-established here so the statement
    -- builder is handed real values, not maybes.
    if not (e and g and o and o.object and state.driver and is_open()) then
        return
    end
    local set = {}
    for ci in ipairs(g.cols) do
        if e.pending[ci] then
            set[#set + 1] = { name = g.cols[ci].name, value = e.pending[ci].value }
        end
    end
    if #set == 0 then
        vim.notify("lvim-db: nothing changed", vim.log.levels.INFO)
        cancel_edit()
        return
    end
    cancel_edit()
    M.write_row(set, e.where)
end

-- ── editing a row in a POPUP (every column at once) ──────────────────────────

--- The whole focused row as a typed form — one row per column, seeded with the FULL values.
---
--- Opens even when the row CANNOT be written (`readonly`): a row is worth SEEING whole whether or not you
--- may change it — the grid truncates at `MAX_CELL` and flattens a document to one line, so this is the only
--- place some values are legible at all. A read-only row simply gets no save button and says why in its
--- title, instead of the key refusing to show you your own data.
---@param row any[]       its RAW values
---@param key string[]?   its key columns — nil when the row cannot be addressed
---@param readonly string?  why it cannot be written, or nil when it can
local function open_row_popup(_, row, key, readonly)
    local g = state.grid
    local o = state.origin
    if not (g and row) then
        return
    end
    local index, keyed = {}, {}
    for ci, c in ipairs(g.cols) do
        index[c.name] = ci
    end
    local where = {}
    for _, name in ipairs(key or {}) do
        local ci = index[name]
        if not ci then
            vim.notify(
                ("lvim-db: key column '%s' is not in this result — cannot address the row"):format(name),
                vim.log.levels.WARN
            )
            return
        end
        keyed[name] = true
        where[#where + 1] = { name = name, value = row[ci] }
    end
    do
        -- One typed row per column, holding the value as TEXT. `cell_display` (not tostring) so a NULL shows
        -- as the same `NULL` sentinel the grid uses and round-trips through `coerce` unchanged.
        local rows, orig = {}, {}
        -- Every label is PADDED to one width, so the coloured key boxes form a single uniform column (the
        -- tint reaches the same right edge on every row) and the values line up beside them — a keymap
        -- cheatsheet, not ragged tags. Width is measured in display cells (a Cyrillic column name counts).
        local key_w = 0
        for _, col in ipairs(g.cols) do
            local name = col.name .. (keyed[col.name] and "  (key)" or "")
            key_w = math.max(key_w, strwidth(name))
        end
        for ci, col in ipairs(g.cols) do
            local raw = row[ci]
            local text = (cell_display(raw))
            orig[ci] = text
            local name = col.name .. (keyed[col.name] and "  (key)" or "")
            -- A field is JSON/document when its value is a NESTED table (not a tagged scalar like an
            -- ObjectId/date) or a json column — same rule as the grid cell editor. Those get the SPECIAL
            -- float (tall, bottom-docked, treesitter-highlighted, pretty-printed); everything else gets a
            -- WIDER single-line input than the default.
            local tagged = type(raw) == "table"
                and (raw.__oid ~= nil or raw.__int ~= nil or raw.__ext ~= nil or raw.__bytes ~= nil)
            local is_json = (type(raw) == "table" and not tagged)
                or (type(col.type) == "string" and col.type:upper():find("JSON") ~= nil)
                or (col.name == "_document")
            local edit
            if is_json then
                local okp, pj = pcall(pretty_json, text)
                edit = {
                    position = "bottom",
                    width = 1.0,
                    height = math.max(10, math.floor(vim.o.lines * 0.7)),
                    zindex = 250,
                    filetype = "json",
                    default = okp and pj or text,
                }
            else
                -- FULL width, matching the row popup it opens over — both cover the drawer, so its icons
                -- never peek beside them, and the whole width makes a long value easy to read/edit.
                edit = { width = 1.0, width_fixed = true }
            end
            rows[#rows + 1] = {
                type = "string",
                name = "c" .. ci,
                -- A per-VALUE type icon (flat: it REPLACES the generic string glyph), so the key column shows
                -- what kind each field is — an ObjectId, a date, a number, a document, … The icon wears its
                -- own YELLOW box that runs from the row start, cushioned by a space on each side.
                flat = true,
                icon = " " .. value_icon(raw) .. " ",
                icon_hl = "LvimDbRowIcon",
                -- the key columns are marked (a `(key)` suffix): they are what addresses the row, and the
                -- WHERE uses the value they had on open regardless of what is typed here.
                -- The name is a RED key box, padded to ONE width and cushioned by a space on each side (air
                -- inside the tint); every box is the same width AND the same tint, so they form one column.
                label = " " .. pad_cells(name, key_w) .. " ",
                value = text,
                edit = edit,
                text_hl = "LvimDbRowKey",
            }
        end

        local fk = config.keys.result
        require("lvim-ui").tabs({
            -- The title carries the READ-ONLY reason: the popup is open precisely so the row can be read, so
            -- "why can't I save this" has to be answerable without closing it and pressing something else.
            title = readonly and ("Row — %s  (read-only: %s)"):format(o and o.object or "", readonly)
                or ("Edit row — %s"):format(o and o.object or ""),
            title_pos = "center",
            layout = "float",
            -- Above the docked grid/drawer splits' decoration layer, so their active-row band never draws
            -- over this popup.
            zindex = 250,
            -- FULL editor width. A centred canonical float (0.9) leaves the left DRAWER split's columns
            -- visible beside it, and its bright devicons read as covering the popup's left edge. Full width
            -- reaches column 0, so the drawer is covered rather than peeking. (The BACKDROP is still the
            -- canonical float veil from the central geometry — only the width is overridden here.)
            width = 1.0,
            -- No body lead pad: the field rows are icon/name BOXES that carry their own padding, so the tint
            -- starts right after the frame border instead of two indent spaces in.
            pad = 0,
            tabs = {
                {
                    label = "Row",
                    rows = rows,
                    footer = {
                        not readonly
                                and fk.save_edit
                                and {
                                    key = fk.save_edit,
                                    label = "save",
                                    run = function(st)
                                        -- `readonly` being nil already established these (that is what the check
                                        -- MEANS); re-stated so the statement builder is handed real values.
                                        if not (o and o.object and state.driver) then
                                            return
                                        end
                                        local set = {}
                                        for ci in ipairs(g.cols) do
                                            local now = rows[ci].value
                                            if now ~= orig[ci] then
                                                -- Coerce per field; a field with no faithful text round-trip (binary,
                                                -- non-mongo structured) or invalid JSON aborts the WHOLE save — never
                                                -- send a partial/corrupt update.
                                                local val, cerr =
                                                    coerce(now, row[ci], state.driver, g.cols[ci].type, g.cols[ci].name)
                                                if cerr then
                                                    vim.notify(
                                                        ("lvim-db: '%s' — %s"):format(g.cols[ci].name, cerr),
                                                        vim.log.levels.WARN
                                                    )
                                                    return
                                                end
                                                set[#set + 1] = { name = g.cols[ci].name, value = val }
                                            end
                                        end
                                        if #set == 0 then
                                            vim.notify("lvim-db: nothing changed", vim.log.levels.INFO)
                                            st.close()
                                            return
                                        end
                                        st.close()
                                        M.write_row(set, where)
                                    end,
                                }
                            or nil,
                        fk.close and { key = fk.close, label = "close", no_hotkey = true } or nil,
                    },
                },
            },
        })
    end
end

--- `edit_popup`: the focused row, every field at once.
local function edit_popup()
    if state.view ~= "result" or state.edit then
        return
    end
    local g = state.grid
    local ri = api.nvim_win_get_cursor(0)[1]
    local row = state.page and state.page.rows and state.page.rows[ri]
    if not (row and g and g.rows[ri]) then
        return
    end
    local why = readonly_reason()
    if why then
        return open_row_popup(ri, row, nil, why) -- readable, just not writable
    end
    resolve_key(function(key)
        open_row_popup(ri, row, key, key and nil or (readonly_reason() or "no key"))
    end)
end

-- ── viewing a row ────────────────────────────────────────────────────────────

--- A value as the lines the viewer shows: whole (never cut or flattened), a document or a JSON value
--- pretty-printed.
---@param raw any
---@param coltype string?
---@return string[] lines, string? hl
local function view_lines(raw, coltype)
    local text, hl = cell_display(raw)
    local json_col = type(coltype) == "string" and coltype:upper():find("JSON") ~= nil
    -- a text column holding a document counts too, but only when it really parses as one
    if text:match("^%s*[%[{]") and (type(raw) == "table" or json_col or pcall(vim.json.decode, text)) then
        local ok, pretty = pcall(pretty_json, text)
        if ok then
            text = pretty
        end
    end
    -- a carriage return or a NUL has no place in a buffer line
    text = text:gsub("\r\n?", "\n"):gsub("%z", " ")
    return vim.split(text, "\n", { plain = true }), hl
end

--- `view_row`: the whole focused record, read-only — a column name and its full value, one under the other.
--- Long values wrap under the value column, so nothing runs off to the right.
local function view_row()
    if state.view ~= "result" then
        return
    end
    local g = state.grid
    local ri = api.nvim_win_get_cursor(0)[1]
    local row = state.page and state.page.rows and state.page.rows[ri]
    if not (row and g and g.rows[ri]) then
        return
    end
    local key_w = 0
    for _, col in ipairs(g.cols) do
        key_w = math.max(key_w, strwidth(col.name))
    end
    local indent = key_w + 4 -- the name box (a space each side) and two cells of air
    local lines, hls = {}, {}
    for ci, col in ipairs(g.cols) do
        local values, hl = view_lines(row[ci], col.type)
        local name = " " .. pad_cells(col.name, key_w) .. " "
        for i, value in ipairs(values) do
            local head = i == 1 and (name .. "  ") or string.rep(" ", indent)
            if i == 1 then
                hls[#hls + 1] = { #lines, 0, #name, "LvimDbRowKey" }
            end
            if hl then
                hls[#hls + 1] = { #lines, #head, #head + #value, hl }
            end
            lines[#lines + 1] = head .. value
        end
    end
    -- the height the wrapped lines take, so a record that fits the screen is shown without scrolling
    local avail = math.max(1, vim.o.columns - 2)
    local height = 0
    for _, line in ipairs(lines) do
        local w = strwidth(line)
        height = height + (w <= avail and 1 or 1 + math.ceil((w - avail) / math.max(1, avail - indent)))
    end
    local object = state.origin and state.origin.object
    require("lvim-ui").info(lines, {
        title = object and ("Row — %s"):format(object) or "Row",
        title_pos = "center",
        highlights = hls,
        width = 1.0,
        -- a given height is the whole frame's: its title, footer and the air around them take six rows
        height = math.min(height + 6, math.floor(vim.o.lines * 0.8)),
        wrap = true,
        on_open = function(_, win)
            if win and api.nvim_win_is_valid(win) then
                vim.wo[win].linebreak = true
                vim.wo[win].breakindent = true
                vim.wo[win].breakindentopt = "shift:" .. indent .. ",min:1"
            end
        end,
    })
end

-- ── adding and removing a row ────────────────────────────────────────────────
--
-- Both go through the engine's `row.write`, the same door an edit goes through:
-- values, never a statement, nothing written before the statement it would run has been shown. What differs
-- between the three is one flag — which is why a client cannot get one of them right and the others wrong.

--- `delete_row`: remove the focused row, addressed by its key and nothing else.
local function delete_row()
    if state.view ~= "result" or state.edit then
        return
    end
    local why = readonly_reason()
    if why then
        vim.notify("lvim-db: cannot remove a row here — " .. why, vim.log.levels.WARN)
        return
    end
    local ri = api.nvim_win_get_cursor(0)[1]
    local row = state.page and state.page.rows and state.page.rows[ri]
    if not (row and state.grid and state.grid.rows[ri]) then
        return
    end
    resolve_key(function(key)
        if not key then
            vim.notify("lvim-db: cannot remove a row here — " .. (readonly_reason() or "no key"), vim.log.levels.WARN)
            return
        end
        local where = address_of(row, key)
        if where then
            -- NO confirm of our own in front of this. `write_row` asks the engine what it WOULD run, shows
            -- that statement, and writes nothing until it is answered — a dialog of ours before it would be
            -- this client asking a question whose answer it does not have.
            M.write_row({}, where, { delete = true })
        end
    end)
end

--- The form for a new row: one box per column of the OBJECT, then one insert.
---
--- The columns are the object's, not the result's: `SELECT a, b` does not mean the table has two columns, and
--- a form built from a projection would quietly leave the other eight out of the row.
---
--- Key columns are MARKED (`pk`) and not withheld. A table whose key is a counter wants them left empty; one
--- whose key is a code wants them typed in — and only the person at the keyboard knows which this is.
---@param cols table[]  the object's columns (`schema.columns`)
local function open_insert_form(cols)
    local o = state.origin
    local fk = config.keys.result
    -- The rule of the form, as its first line: the two things an empty box could mean are different, and this
    -- says which is which before anybody types.
    local rows = {
        { type = "spacer", flat = true, tight = true, label = "empty = the column's default · null = NULL" },
    }
    for _, c in ipairs(cols) do
        local note = c.type or c.kind or ""
        if c.primary then
            note = note ~= "" and (note .. " · pk") or "pk"
        end
        rows[#rows + 1] = {
            type = "string",
            name = c.name,
            label = c.name,
            value = "",
            suffix = note ~= "" and ("(" .. note .. ")") or nil,
        }
    end
    require("lvim-ui").tabs({
        title = ("New row — %s"):format(o.object),
        title_pos = "center",
        layout = "float",
        tabs = {
            {
                label = "Row",
                rows = rows,
                footer = {
                    fk.save_edit and {
                        key = fk.save_edit,
                        label = "add",
                        run = function(st)
                            -- The row tables are mutated IN PLACE by the form, so what is read here is what
                            -- is on screen.
                            local typed = {}
                            for _, r in ipairs(rows) do
                                if r.name then
                                    typed[r.name] = tostring(r.value or "")
                                end
                            end
                            local set = require("lvim-db.rules").insert_set(cols, typed)
                            if #set == 0 then
                                vim.notify(
                                    "lvim-db: nothing to add — a new row with no values in it is not a row",
                                    vim.log.levels.INFO
                                )
                                return
                            end
                            st.close()
                            M.write_row(set, {}, { insert = true })
                        end,
                    } or nil,
                    fk.close and { key = fk.close, label = "close", no_hotkey = true } or nil,
                },
            },
        },
    })
end

--- `new_row`: the three refusals, then the form.
local function new_row()
    if state.view ~= "result" or state.edit then
        return
    end
    local proto = require("lvim-db.proto")
    local o = state.origin
    if not (o and o.object) then
        vim.notify(
            "lvim-db: this result is not one object's rows — open a table's Data facet to add one",
            vim.log.levels.WARN
        )
        return
    end
    -- Protocol 27 is where `row.write` learned to ADD. An older engine would ignore the flag and read the
    -- empty key as "this is not the object's key", refusing with a reason about addressing a row that was
    -- never meant to be addressed — so it is not asked.
    if not proto.has(27) then
        vim.notify("lvim-db: this engine cannot add rows (it is older than protocol 27)", vim.log.levels.WARN)
        return
    end
    if not proto.caps(state.driver).edit then
        vim.notify(("lvim-db: the %s driver does not write single rows"):format(state.driver), vim.log.levels.WARN)
        return
    end
    resolve_columns(function(cols)
        if not cols or #cols == 0 then
            vim.notify("lvim-db: no columns to fill in yet", vim.log.levels.WARN)
            return
        end
        open_insert_form(cols)
    end)
end

-- ── the help window (the canonical cheatsheet) ───────────────────────────────

-- Key id → description, in display order. Built from the LIVE `config.keys.result`, so a rebind shows up
-- and a key the user set to `false` drops its row.
---@type { [1]: string, [2]: string }[]
local HELP = {
    -- The result / call-log HEADER TABS are now keyless (click / hover), so they have no cheatsheet row; the
    -- view still switches from the body with `view_result` / `view_log` below.
    { "view_result", "switch to the result view" },
    { "view_log", "switch to the call-log view" },
    { "rerun", "call log: open the focused call's cached result (or re-run when cache is off)" },
    { "run_new", "call log: re-run the focused call as a new row" },
    { "cancel", "call log: cancel the running call" },
    { "next_page", "result: next page" },
    { "prev_page", "result: previous page" },
    { "next_column", "result: jump to the next column" },
    { "prev_column", "result: jump to the previous column" },
    { "view_row", "result: view the whole record (read-only)" },
    { "edit_row", "result: lock the focused row for editing" },
    { "edit_popup", "result: edit the focused row in a popup (every field)" },
    { "new_row", "result: add a row (a form over the object's columns)" },
    { "delete_row", "result: remove the focused row" },
    { "edit_cell", "editing: open the field under the cursor" },
    { "insert_cell", "result: start editing the field under the cursor" },
    { "save_edit", "editing: write every changed field back (one UPDATE)" },
    { "cancel_edit", "editing: discard the edit" },
    { "yank", "result: yank the page as TSV" },
    { "export", "result: export the page to a file" },
    { "help", "this help" },
    { "close", "close the dock" },
}

--- The result dock's keymap cheatsheet — the shared `lvim-ui.help` component owns the rows, the striping,
--- the colours and the window; this only supplies the plugin's LIVE keys.
local function show_help()
    local k = config.keys.result
    local items = {}
    for _, e in ipairs(HELP) do
        local lhs = k[e[1]]
        if type(lhs) == "table" then
            lhs = table.concat(lhs, " / ") -- a key bound to several lhs (i / a) shows all of them
        end
        if lhs then
            items[#items + 1] = { lhs, e[2] }
        end
    end
    require("lvim-ui").help({
        title = "Result keymaps",
        items = items,
        close_keys = { "q", "<Esc>", k.help or "g?" },
    })
end

-- ── the footer bands (browsing ⇄ editing) ────────────────────────────────────
--
-- The dock has TWO footers and swaps between them, because it has two modes. That swap is also what binds
-- and unbinds `S`/`c`: `set_footer` re-derives the bar hotkeys (lvim-ui `map_hotkeys`), so the save/cancel
-- keys exist exactly while a row is locked and the browse keys come back the moment it is not — no keymap of
-- our own to leak, and the bar can never advertise a key that is not live.

-- (declared above `set_view`, which rebuilds the header on a view switch)

--- The view-tab button BOX-COLOUR override (the record's `hl`, NOT `style` — `style` names an M.STYLES KIND,
--- `hl` is the per-state colour merged over it). The lvim-installer toolbar canon, identical to lvim-rest's
--- dock tabs: a keyless single-part caption with symmetric padding so ui.button auto-braces the hovered tab in
--- `[ ]`; the YELLOW family fg-ONLY — dim inactive, light-yellow-bold active, yellow-bold cursor.
---@return table
local function tab_hl()
    return {
        text = {
            padding = { 1, 1 }, -- the cells the hover `[ ]` consume, so bracketing never reflows the bar
            normal = "LvimDbTabInactive",
            active = "LvimDbTabActive",
            hover = "LvimDbTabHover",
            hover_active = "LvimDbTabHover",
        },
    }
end

-- The two header tabs read like the lvim-rest dock tabs: keyless captions in the yellow family, the OPEN view
-- light-yellow-bold, the sector cursor bracketing the hovered tab in `[ ]`.
function header_spec()
    -- `snap_active`: on a set_header rebuild the tab bar's selection FOLLOWS the active tab, so switching the
    -- view from the body (open / re-run) never leaves a stale `[ ]` hover on the old tab.
    local tabs = surface.bar({ { "result_tab", "log_tab" } }, {
        result_tab = {
            name = "result",
            active = state.view == "result",
            hl = tab_hl(),
            run = function()
                set_view("result")
            end,
        },
        log_tab = {
            name = "log",
            active = state.view == "log",
            hl = tab_hl(),
            run = function()
                set_view("log")
            end,
        },
    })
    tabs.snap_active = true
    return {
        bars = {
            -- The TITLE row: `db 󰅂 object` on the LEFT, the range counter (1–20/536) pushed to the RIGHT — a
            -- `title_counter` band (title_pos "left", `count` a live function re-read on every chrome render).
            -- This replaces the old centred brand: the title now says WHICH object the rows are, and the
            -- counter says WHICH of the total is on screen.
            {
                title_counter = true,
                text = title_left(),
                count = range_text,
                -- No `hl`/`text_hl`: the band takes the canon — a blue strip that deepens while the dock has
                -- focus, with the title fg-only ON it — and the counter keeps its green badge.
                count_hl = "LvimUiPeekCounter",
                title_pos = "left",
            },
            -- The view tabs (built above so `snap_active` can be set): KEYLESS single-part captions (so ui.button
            -- braces the hovered tab in `[ ]`), a YELLOW family fg-ONLY via `hl` per state — dim inactive,
            -- light-yellow-bold active, yellow-bold cursor — over the row's own yellow `LvimUiBarFill` strip.
            tabs,
        },
    }
end

--- The result dock's `close` action. The dock is one of the workspace's THREE parts, so `q` (and the
--- footer close) tears the WHOLE workspace tab down — closing just this panel would strand a two-part
--- workspace. Routed through `workspace.close()`, whose teardown calls `M.close()` (the surface path), so
--- there is no recursion. Outside a workspace (defensive) it just closes the dock. Mirrors the drawer's
--- `request_close`.
local function request_close()
    local ws = require("lvim-db.ui.workspace")
    if ws.is_open() then
        ws.close()
    else
        M.close()
    end
end

--- The BROWSE footer: paging, the row editors, yank/export, help, close.
---@return table
local function browse_footer()
    local k = config.keys.result
    return {
        bars = {
            surface.bar({
                { "prev", "next" },
                { "view_row", "edit", "edit_popup" },
                -- Adding and removing sit in their own group, beside editing but not inside it: they are
                -- writes of a different KIND, and a chip that reads `add  remove` next to `edit  edit row`
                -- says that without a word.
                { "new_row", "delete_row" },
                { "yank", "export" },
                { "help", "close" },
            }, {
                prev = {
                    name = "prev",
                    key = k.prev_page or nil,
                    run = function()
                        goto_page(math.max(0, state.offset - config.page_size))
                    end,
                },
                next = {
                    name = "next",
                    key = k.next_page or nil,
                    run = function()
                        if state.page and state.page.has_more then
                            goto_page(state.offset + config.page_size)
                        end
                    end,
                },
                -- Wrapped, never `run = edit_row` directly: the bar invokes `run(surface_state)`, and
                -- `edit_row`'s first param is now `after` (a continuation) — the state table would be called
                -- as one. `edit_popup` ignores extra args, but wrap it too for symmetry.
                view_row = {
                    name = "view",
                    key = k.view_row or nil,
                    run = function()
                        view_row()
                    end,
                },
                edit = {
                    name = "edit",
                    key = k.edit_row or nil,
                    run = function()
                        edit_row()
                    end,
                },
                edit_popup = {
                    name = "edit row",
                    key = k.edit_popup or nil,
                    run = function()
                        edit_popup()
                    end,
                },
                new_row = {
                    name = "add row",
                    key = k.new_row or nil,
                    run = function()
                        new_row()
                    end,
                },
                delete_row = {
                    name = "remove row",
                    key = k.delete_row or nil,
                    run = function()
                        delete_row()
                    end,
                },
                yank = { name = "yank", key = k.yank or nil, run = yank_page },
                export = { name = "export", key = k.export or nil, run = export_page },
                -- The dock's keys are not discoverable from the grid, so the bar has to say where the
                -- cheatsheet is (the key itself is bound in `set_keys`, through the chassis).
                help = { name = "help", key = k.help or nil, run = show_help },
                close = {
                    name = "close",
                    key = k.close or nil,
                    run = request_close, -- close the WHOLE workspace, not just this dock
                },
            }),
        },
    }
end

--- The EDIT-MODE footer — the two keys that end the edit, and nothing else.
---@return table
local function edit_footer()
    local k = config.keys.result
    return {
        bars = {
            surface.bar({ { "save", "cancel" } }, {
                save = { name = "save", key = k.save_edit or nil, run = save_edit },
                cancel = { name = "cancel", key = k.cancel_edit or nil, run = cancel_edit },
            }),
        },
    }
end

--- The log row under the cursor (in the dock's grid window), or nil.
---@return table?
local function focused_call()
    if not (state.win and api.nvim_win_is_valid(state.win)) then
        return nil
    end
    return state.log_rows[api.nvim_win_get_cursor(state.win)[1]]
end

--- Open a log entry's CACHED result — NO re-execution. Its daemon buffer is still ALIVE (kept by `M.run` while
--- cached), so this just re-points `state.call_id` at it and re-pages: the view is then IDENTICAL to a fresh
--- run — fully pageable, and editable when it was an object browse (`origin`). Used by the log's open key and
--- its footer "open" button. A released call (beyond `cache.size`) has no `call_id`, so the caller re-runs.
---@param c table?  a log-row entry (must carry a live `call_id`)
local function open_cached(c)
    if not (c and c.call_id) then
        return
    end
    state.conn, state.driver, state.conn_id = c.conn, c.driver, c.conn_id
    state.statement, state.call_id = c.statement, c.call_id
    state.origin = c.origin and { schema = c.origin.schema, object = c.origin.object } or nil
    state.offset = c.offset or 0
    if state.origin then
        fetch_total(state.origin) -- restore the header's total counter for an object browse
    end
    set_view("result") -- switch the view + header/footer …
    goto_page(state.offset) -- … then re-page the live buffer at the LAST viewed position (fully functional)
end

--- Re-run the focused log call as a NEW row.
local function rerun_call()
    local c = focused_call()
    if c and c.conn_id then
        M.run(c.conn_id, c.conn, c.driver, c.statement)
    end
end

--- The CALL-LOG footer — its buttons depend on `config.cache.enabled`. Cache ON: `open` shows the focused
--- call's cached result and `re-run` re-executes it as a new row. Cache OFF: nothing is cached, so `re-run`
--- (the same open key) just re-executes. Cancel / help / close are shared.
---@return table
local function log_footer()
    local k = config.keys.result
    local cancel = {
        name = "cancel",
        key = k.cancel or nil,
        run = function()
            local c = focused_call()
            if c and c.state == "running" and c.call_id then
                require("lvim-db").cancel(c.call_id)
            end
        end,
    }
    local help = { name = "help", key = k.help or nil, run = show_help }
    local close = { name = "close", key = k.close or nil, run = request_close }
    if config.cache.enabled then
        return {
            bars = {
                surface.bar({ { "open", "rerun" }, { "cancel" }, { "help", "close" } }, {
                    open = {
                        name = "open",
                        key = k.rerun or nil,
                        run = function()
                            open_cached(focused_call())
                        end,
                    },
                    rerun = { name = "re-run", key = k.run_new or nil, run = rerun_call },
                    cancel = cancel,
                    help = help,
                    close = close,
                }),
            },
        }
    end
    return {
        bars = {
            surface.bar({ { "rerun" }, { "cancel" }, { "help", "close" } }, {
                rerun = { name = "re-run", key = k.rerun or nil, run = rerun_call },
                cancel = cancel,
                help = help,
                close = close,
            }),
        },
    }
end

-- (declared above `cancel_edit`, which swaps the footer back)
function refresh_footer()
    if not (state.surface and state.surface.set_footer) then
        return
    end
    local spec
    if state.edit then
        spec = edit_footer()
    elseif state.view == "log" then
        spec = log_footer()
    else
        spec = browse_footer()
    end
    pcall(state.surface.set_footer, spec)
end

--- Open (or refresh) the dock with the current result.
local function open_dock()
    if is_open() then
        render()
        if state.surface and state.surface.set_header then
            pcall(state.surface.set_header, header_spec())
        end
        return
    end
    -- Buffer-local keys (all from config.keys.result): switch views, and in the
    -- call-log view re-open a call (re-runs its statement) or cancel a running one.
    -- A key set to `false` is left unbound.
    local k = config.keys.result
    -- Bind THROUGH the chassis `map` (the provider's `keys` hook), never with a raw `vim.keymap.set`: only
    -- the keys the chassis binds itself land in its `used` set, and that set is what makes the panel OWN a
    -- chord PREFIX (the `g` of `g?`) — otherwise a `g?` typed at human speed falls through to the builtin
    -- `g` once `timeoutlen` expires.
    ---@param chassis_map fun(lhs: string|string[], fn: fun())
    local function set_keys(chassis_map)
        local function map(lhs, fn)
            if not lhs then
                return
            end
            chassis_map(lhs, fn)
        end
        map(k.help, show_help)
        map(k.close, request_close) -- close the whole workspace tab (this dock is one of its three parts)
        map(k.view_result, function()
            set_view("result")
        end)
        map(k.view_log, function()
            set_view("log")
        end)
        -- `<CR>` is the "act on what is under the cursor" key, and what that means depends on what the dock is
        -- showing: a call in the log → re-run it; a field of a LOCKED row → open it. Sharing the key keeps
        -- both as the same gesture instead of inventing a second one for the grid.
        -- `<CR>` is the "act on what is under the cursor" key, and what that means depends on what the dock is
        -- showing: a LOCKED grid cell → open it; a call in the log → OPEN ITS CACHED RESULT (no re-run) when
        -- `cache_results` is on, else re-run it. The explicit re-run (new row) is `run_new` below.
        map(k.rerun, function()
            if state.view == "result" then
                if state.edit then
                    edit_cell()
                end
                return
            end
            local c = focused_call()
            if not c then
                return
            end
            if config.cache.enabled and c.call_id then
                open_cached(c) -- re-page the still-alive buffer — no re-run
            elseif c.conn_id then
                M.run(c.conn_id, c.conn, c.driver, c.statement) -- buffer gone / cache off → re-run
            end
        end)
        -- Explicit RE-RUN of the focused call as a NEW log row (only meaningful with caching on, where `<CR>`
        -- opens the cache instead of re-running).
        map(k.run_new, function()
            if state.view == "log" then
                rerun_call()
            end
        end)
        map(k.cancel, function()
            if state.view ~= "log" then
                return
            end
            local c = state.log_rows[api.nvim_win_get_cursor(0)[1]]
            if c and c.state == "running" and c.call_id then
                require("lvim-db").cancel(c.call_id)
            end
        end)
        map(k.next_column, next_column)
        map(k.prev_column, prev_column)
        map(k.edit_row, function()
            edit_row()
        end)
        map(k.edit_popup, edit_popup)
        map(k.view_row, view_row)
        map(k.new_row, new_row)
        map(k.delete_row, delete_row)
        -- "start typing here", the way i/a mean it everywhere else: open the field under the cursor, taking
        -- the row lock first if it is not held. Bound rather than left alone BECAUSE the grid is read-only —
        -- an unbound `i` falls through to the builtin insert and raises E21 on every press.
        map(k.insert_cell, function()
            if state.edit then
                edit_cell()
            else
                edit_row(edit_cell)
            end
        end)
    end

    local provider = {
        -- A visible cursor line (a blue wash) — the neutral default `LvimUiCursorLine` is the faintest tint
        -- in the set and vanishes against the grid, so name a distinct group.
        cursorline = "LvimDbCursorLine",
        filetype = "lvim-db-result",
        -- The grid is a cursor-VISIBLE panel the user scrolls but never types into (edits go through the
        -- popups). `readonly` tells the chassis to nop the builtin EDIT operators (o / dd / p / s / …) while
        -- keeping the motions — else, on the nomodifiable buffer, every unbound edit key raises
        -- `E21: Cannot make changes` (a bare `s` did, expecting to save).
        readonly = true,
        update = function(pan)
            state.buf, state.win = pan.buf, pan.win
            vim.bo[pan.buf].buftype = "nofile"
            render()
        end,
        keys = function(map)
            set_keys(map)
        end,
        on_close = function()
            state.surface, state.buf, state.win, state.edit, state.grid = nil, nil, nil, nil, nil
        end,
    }
    -- Dock FULL WIDTH at the bottom of the tab (the chassis splits the far tabpage edge → the result spans
    -- under BOTH the tree and the editor). This wraps the existing top row `[tree | editor]` into
    -- `[ [tree | editor] / result ]`, so the tree shrinks to the top-left and its footer stays visible ABOVE
    -- the result. The docked split keeps the full chrome (header tabs · grid · footer) and its own `<C-j/k>`
    -- sector nav, whose TOP-edge `<C-k>` steps back up to the tree or editor above the cursor column
    -- (escape_to_neighbor). A `<C-j>` from either top window descends onto the result (the chassis WinEnter
    -- hook enters the docked panel).
    -- The dock geometry comes from the SHARED workspace layout state (`:LvimDb dock` toggles it): "full"
    -- (default) docks full-width at the tabpage far edge under tree+editor; "stacked" anchors it under the
    -- editor (tree full-height). One place decides both, so every lvim-tech workspace docks identically.
    local geom = require("lvim-ui.workspace").dock_split(
        "lvim-db",
        require("lvim-db.ui.workspace").editor_win(),
        { stacked = 0.66, full = 0.35 }
    )
    state.surface = surface.open({
        mode = "split",
        dock = geom.dock,
        anchor = geom.anchor,
        -- No `title` on the surface: the title lives in the header's FIRST band (a `title_counter` row —
        -- `db 󰅂 object` left, the 1–20/536 counter right — see `header_spec`), so a separate centred brand
        -- would only duplicate it.
        size = geom.size,
        -- NO panel border on the result grid — `border = "none"` (not CONTENT_BORDER, the shared blank " "
        -- ring every other content panel uses). The ring's 1-cell side inset is what stopped the STICKY HEADER
        -- (the winbar) from reaching the window edge: its blue filled the text area but not the gutter, so the
        -- header read as "not edge to edge". With no ring the winbar spans the full width, blue edge-to-edge,
        -- and it keeps its OWN 1-cell padding inside (its leading/trailing blue space) so the labels don't butt
        -- the edge. The ROWS keep their inset too — they already pad themselves (`" " .. cells .. " "`), so
        -- dropping the ring moves only the header out to the edge, not the row text. (`"none"` is explicit: a
        -- block with NO border key falls back to a drawn rounded ring.)
        content = { blocks = { { id = "result", provider = provider, border = "none" } } },
        header = header_spec(),
        footer = state.view == "log" and log_footer() or browse_footer(),
        -- NOT a surface close_key: `k.close` is bound in `set_keys` to `request_close` so `q` tears down the
        -- WHOLE workspace (this dock is one of its three parts), never just this panel.
        close_keys = {},
        -- Vertical layer nav, past the dock's own edges: `<C-j>` off the BOTTOM sector descends into the
        -- message zone below (lvim-msgarea), `<C-k>` off the TOP sector is already handled by the chassis
        -- (escape_to_neighbor → the editor/tree above). The dock is the bottom LAYER of the workspace, and the
        -- msgarea is the layer under it, so this closes the down half of the "layer after layer" chain the
        -- user expects. Guarded + optional: no lvim-msgarea (or nothing to descend into) ⇒ `focus_content`
        -- returns false and the chassis just stops at the edge, exactly as before. Cross-plugin optional dep,
        -- so the require is inline (never hoisted).
        on_escape_below = function()
            local ok, msg = pcall(require, "lvim-msgarea")
            return ok and msg.focus_content and msg.focus_content() == true
        end,
    })

    -- Track which column the cursor is in, so the sticky header can tint it. A cursor move within a line does
    -- not re-run the winbar on its own; `track_column` forces it only when the column actually CHANGES, so
    -- moving down a column costs nothing.
    api.nvim_create_autocmd("CursorMoved", {
        buffer = state.buf,
        callback = function()
            track_column()
            paint_cursor_row()
        end,
    })
end

--- Re-open the dock over a preserved session (used when the workspace tab is re-opened): if a result page
--- or any call log survives in the module state, rebuild the dock and re-render it so the last result — or
--- at least the call log — comes back exactly as it was. A no-op when nothing has run yet, so the dock only
--- appears once there is something to show.
function M.reopen()
    if state.page == nil and #state.calls == 0 then
        return
    end
    open_dock()
    render()
end

--- Ensure the result dock is OPEN even with no result yet — so the workspace shows all THREE parts (tree +
--- editor + result) from the moment it opens. Renders whatever is in state (an empty page shows "(no
--- result)" via `render_result`). Used by the workspace open + the layout toggle; `run` still drives the
--- real result. Idempotent.
function M.ensure_open()
    if not is_open() then
        open_dock()
    end
    render()
end

--- Execute `statement` on `conn_id` and show its first page in the dock. Records
--- the call in both the session call log and the persisted history. Does NOT
--- apply the destructive guard — use `M.run_guarded` for that.
---@param conn_id integer
---@param conn_name string
---@param driver string
---@param statement string
---@param origin? table  `{ schema, object }` when these rows ARE one object's — the drawer's `Data` facet
---       passes it; an ad-hoc statement passes nothing and its result stays read-only.
---@param offset? integer  which page to land on (default 0). The refresh after a row is written passes the
---       page the user was ON, so saving an edit does not throw them back to the top of a long table.
---@param on_done fun(ok: boolean)?  fired when the statement resolves, with whether it WORKED — lets a caller run the NEXT
---                       statement of a multi-statement buffer only after this one finished (see the editor).
function M.run(conn_id, conn_name, driver, statement, origin, offset, on_done)
    local db = require("lvim-db")
    -- A LOCKED row belongs to the result being replaced. Its `where` was captured from THAT object's key, so
    -- carrying it into a new result would let `S` build an UPDATE addressing the old table with the new
    -- grid's columns — a write to something the user is no longer even looking at. The lock dies with the
    -- result it locked. (Measured: without this, running another object's preview left the edit footer up and
    -- `e` inert, because the stale lock was still held.)
    cancel_edit()
    state.conn, state.driver, state.conn_id, state.call_id, state.page, state.offset =
        conn_name, driver, conn_id, nil, nil, 0
    state.statement = statement
    -- Rebound on EVERY run: a result is only editable while it is showing the object it came from, so a
    -- later ad-hoc query must clear this rather than inherit the last preview's identity.
    state.origin = origin and { schema = origin.schema, object = origin.object } or nil
    -- Count the object's total in the background so the header reads `1–N / <total>` right away (see
    -- `fetch_total`). Only for an object browse — an ad-hoc query has nothing to count.
    if state.origin then
        fetch_total(state.origin)
    end

    -- A pending entry in the session call log (accent = running until it resolves). `origin` lets the log's
    -- open key restore an editable object-browse; `call_id` (set on registration) stays live while cached, and
    -- is what the open key re-pages.
    local entry = {
        call_id = nil,
        conn_id = conn_id,
        conn = conn_name,
        driver = driver,
        statement = statement,
        origin = state.origin,
        state = "running",
        ms = nil,
        rows = nil,
    }
    state.calls[#state.calls + 1] = entry
    if #state.calls > 200 then
        table.remove(state.calls, 1)
    end
    local function relog()
        if is_open() and state.view == "log" then
            vim.schedule(render)
        end
    end
    relog()

    db.execute(conn_id, statement, function(st)
        entry.state = st.state
        entry.ms = st.ms
        entry.rows = st.affected
        db.store.record({
            conn = conn_name,
            driver = driver,
            statement = statement,
            state = st.state,
            ms = st.ms,
            rows = st.affected,
        })
        relog()
        -- DID THE SCHEMA MOVE? The driver says (protocol 26), because a client cannot tell from the text:
        -- `{"create": …}` is a schema change in mongo and `{"find": …}` is not, and `DROP` inside a string is
        -- not one at all. A tree that still lists a table somebody just dropped is a tree that lies, and the
        -- next click on it opens an error.
        if st.schema_changed then
            require("lvim-db.ui.drawer").reload_schema(conn_id)
        end
        if st.state ~= "done" then
            vim.schedule(function()
                vim.notify(
                    ("lvim-db: query %s%s"):format(st.state, st.error and (": " .. st.error) or ""),
                    st.state == "failed" and vim.log.levels.ERROR or vim.log.levels.WARN
                )
                if on_done then
                    -- `false`: this one FAILED. A caller running a buffer stops there — statement three
                    -- usually depends on statement two, and carrying on after a failed `CREATE TABLE`
                    -- produces a second error about something that was never going to exist.
                    on_done(false)
                end
            end)
            return
        end
        vim.schedule(function()
            state.view = "result"
            open_dock()
            goto_page(offset or 0)
            if on_done then
                on_done(true)
            end
        end)
    end, function(call_id, err)
        if err then
            vim.schedule(function()
                vim.notify("lvim-db: execute failed: " .. tostring(err), vim.log.levels.ERROR)
            end)
            return
        end
        local prev = state.call_id
        entry.call_id = call_id
        state.call_id = call_id
        if config.cache.enabled then
            -- Keep this call's server-side buffer ALIVE so the log's open key re-pages it (no re-run) — opening
            -- a cached call is then IDENTICAL to a fresh one (paging, editing, everything), because it IS the
            -- same buffer. Bounded: release the buffers of every call older than the `cache.size` most-recent
            -- LIVE ones; a released call's `call_id` is cleared so its open key falls back to re-run.
            local live = {}
            for _, e in ipairs(state.calls) do
                if e.call_id then
                    live[#live + 1] = e
                end
            end
            for i = 1, #live - config.cache.size do
                require("lvim-db").release(live[i].call_id)
                live[i].call_id = nil
            end
        elseif prev and prev ~= call_id then
            -- Caching off: only the current call's buffer is ever paged again, so release the previous one.
            require("lvim-db").release(prev)
        end
    end)
end

--- Execute a WRITE the grid built (the row editors' single `UPDATE`), then re-read the page so the grid
--- shows what the engine actually holds.
---
--- It does NOT re-render from what we sent: a trigger, a default, or the engine's own type coercion can all
--- make the stored row differ from the literal in the statement, and painting our version over it would make
--- the grid quietly lie about the database. The re-read costs one round trip and is the only way the rows on
--- screen are the rows in the table.
---
--- The destructive guard is not applied here and does not need to be: the statement is generated, always
--- carries a key WHERE, and touches exactly one row (the guard is for the free-text statements a person
--- types — see `M.run_guarded`).
---@param statement string
function M.write(statement)
    local db = require("lvim-db")
    local conn_id, conn_name, driver = state.conn_id, state.conn, state.driver
    if not (conn_id and conn_name and driver) then
        return
    end
    local entry = {
        conn_id = conn_id,
        conn = conn_name,
        driver = driver,
        statement = statement,
        state = "running",
    }
    state.calls[#state.calls + 1] = entry
    if #state.calls > 200 then
        table.remove(state.calls, 1)
    end
    db.execute(conn_id, statement, function(st)
        entry.state, entry.ms, entry.rows = st.state, st.ms, st.affected
        db.store.record({
            conn = conn_name,
            driver = driver,
            statement = statement,
            state = st.state,
            ms = st.ms,
            rows = st.affected,
        })
        vim.schedule(function()
            if st.state ~= "done" then
                vim.notify(
                    ("lvim-db: write %s%s"):format(st.state, st.error and (": " .. st.error) or ""),
                    vim.log.levels.ERROR
                )
                return
            end
            vim.notify(("lvim-db: %d row(s) updated"):format(st.affected or 0), vim.log.levels.INFO)
            -- back to the page the user was on, showing the engine's version of the row
            if state.statement then
                local o = state.origin
                M.run(
                    conn_id,
                    conn_name,
                    driver,
                    state.statement,
                    o and { schema = o.schema, object = o.object } or nil,
                    state.offset
                )
            end
        end)
    end, function(_, err)
        if err then
            vim.schedule(function()
                vim.notify("lvim-db: write failed: " .. tostring(err), vim.log.levels.ERROR)
            end)
        end
    end)
end

--- Ordered `{ name, value }` fields as the wire's ordered PAIRS. A Lua nil in a
--- list would end the list, so an absent value is the JSON null the engine reads
--- as "write NULL here".
---@param list { name: string, value: any }[]?
---@return table[]
local function row_pairs(list)
    local out = {}
    for _, f in ipairs(list or {}) do
        out[#out + 1] = { f.name, f.value == nil and vim.NIL or f.value }
    end
    return out
end

--- STEP TWO of a row write: perform it, log it, and re-read the page from the table.
---@param plan table        the same plan step one was shown for
---@param statement string  what the engine said it would run (for the call log)
local function apply_row(plan, statement)
    local db = require("lvim-db")
    local conn_id, conn_name, driver = state.conn_id, state.conn, state.driver
    if not (conn_id and conn_name and driver) then
        return
    end
    local entry = {
        conn_id = conn_id,
        conn = conn_name,
        driver = driver,
        statement = statement,
        state = "running",
    }
    state.calls[#state.calls + 1] = entry
    if #state.calls > 200 then
        table.remove(state.calls, 1)
    end
    db.row_write(conn_id, plan, true, function(res, err)
        entry.state = err and "failed" or "done"
        entry.rows = type(res) == "table" and res.affected or nil
        db.store.record({
            conn = conn_name,
            driver = driver,
            statement = statement,
            state = entry.state,
            rows = entry.rows,
        })
        vim.schedule(function()
            if err then
                -- The engine's refusals are SENTENCES — "the key must be exactly (id)", "that key matched 3
                -- rows, so nothing was written" — and they are shown as they arrived. A client that
                -- summarised them to "write failed" would be throwing away the only part that tells somebody
                -- what to do next.
                vim.notify("lvim-db: " .. tostring(err), vim.log.levels.ERROR)
                return
            end
            vim.notify(("lvim-db: %d row(s) written"):format((type(res) == "table" and res.affected) or 0))
            -- Re-READ rather than repaint: a trigger, a default or the engine's own coercion can all make the
            -- stored row differ from what was sent, and painting our version over it would make the grid
            -- quietly lie about the database.
            if state.statement then
                local o = state.origin
                M.run(
                    conn_id,
                    conn_name,
                    driver,
                    state.statement,
                    o and { schema = o.schema, object = o.object } or nil,
                    state.offset
                )
            end
        end)
    end)
end

--- Add, change or remove ONE row through the ENGINE — values, never a statement.
---
--- This is the whole of what used to be a generated `UPDATE` with the values
--- quoted into it. Now the client sends the columns and what should be in them;
--- the driver writes the statement in its own dialect and binds every value, so
--- there is no quoting on this side to get wrong and no way for a value to become
--- syntax. The engine also refuses what a client must not be trusted to refuse —
--- a key that is not exactly the object's key, a change to a key column, a write
--- that turns out to match more than one row.
---
--- TWO STEPS, because nothing is written without a `confirm` and the statement is
--- shown first: step one asks what WOULD run and writes nothing, the confirm
--- shows exactly that text, and only the answer performs it.
---@param set { name: string, value: any }[]      the columns to write (the whole new row, for an insert)
---@param where { name: string, value: any }[]    the key columns and their ORIGINAL values (none for an insert)
---@param opts { delete: boolean?, insert: boolean? }?
function M.write_row(set, where, opts)
    local db = require("lvim-db")
    local o = state.origin
    if not (state.conn_id and state.conn and state.driver and o and o.object) then
        return
    end
    opts = opts or {}
    local plan = {
        obj = { name = o.object, schema = o.schema },
        key = row_pairs(where),
        set = row_pairs(set),
        delete = opts.delete == true,
        insert = opts.insert == true,
    }
    db.row_write(state.conn_id, plan, false, function(res, err)
        if err or type(res) ~= "table" then
            vim.schedule(function()
                vim.notify("lvim-db: " .. tostring(err or "the engine said nothing"), vim.log.levels.WARN)
            end)
            return
        end
        local statement = tostring(res.statement or "")
        vim.schedule(function()
            require("lvim-ui").confirm({
                title = opts.delete and "Delete row" or (opts.insert and "Add row") or "Write row",
                message = statement
                    .. (type(res.reason) == "string" and ("\n\n" .. res.reason) or "")
                    .. "\n\nWrite it?",
                callback = function(yes)
                    if yes then
                        apply_row(plan, statement)
                    end
                end,
            })
        end)
    end)
end

--- Execute `statement`, first asking the ENGINE whether it is destructive and
--- confirming in the engine's own words if it is (`db.classify`, config
--- `confirm_destructive`). This is THE entry point for free-text statements (the
--- SQL editor, ad-hoc runs); the drawer's browse may use it too.
---
--- The question costs a round trip, which is why it is asked here and not at
--- every call site: one place asks, one place prompts, and nothing runs in
--- between. The reason comes back as PROSE and is shown as it arrived — the
--- engine naming what the statement does to which rows is the whole of what
--- makes somebody stop, and paraphrasing it in a client would lose it.
---@param conn_id integer
---@param conn_name string
---@param driver string
---@param statement string
---@param on_done fun(ok: boolean)?  forwarded to `M.run`, and called with `false` when the statement is
---       DECLINED — a multi-statement run stops on both.
function M.run_guarded(conn_id, conn_name, driver, statement, origin, on_done)
    local db = require("lvim-db")
    db.classify(driver, statement, function(dangerous, reason)
        if not dangerous then
            vim.schedule(function()
                M.run(conn_id, conn_name, driver, statement, origin, nil, on_done)
            end)
            return
        end
        vim.schedule(function()
            require("lvim-ui").confirm({
                title = "Destructive statement",
                message = (reason or "This looks destructive.")
                    .. "\n\n"
                    .. statement:sub(1, 200)
                    .. "\n\nRun it anyway?",
                callback = function(yes)
                    if yes then
                        M.run(conn_id, conn_name, driver, statement, origin, nil, on_done)
                    elseif on_done then
                        -- Declined, so the chain STOPS here too. The statement did not happen, and
                        -- everything after it in the buffer was written for a database in which it had.
                        on_done(false)
                    end
                end,
            })
        end)
    end)
end

--- Open the call-log tab (creating the dock if needed).
function M.show_log()
    open_dock()
    set_view("log")
end

--- Close the dock.
function M.close()
    local s = state.surface
    if s then
        state.surface = nil
        pcall(function()
            s.close()
        end)
    end
end

return M
