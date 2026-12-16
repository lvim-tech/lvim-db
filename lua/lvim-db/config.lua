-- lvim-db.config: the live configuration table.
-- Holds the defaults; setup() merges user overrides into it IN PLACE (via
-- lvim-utils.utils.merge), so every require("lvim-db.config") reader sees the
-- effective values. The daemon path and driver set are discovered at runtime
-- (see daemon.lua / the backend's rpc.hello), so there is nothing DB-specific to
-- configure here — only how lvim-db spawns the backend and presents its UI.
--
---@module "lvim-db.config"

---@class LvimDbCache
---@field enabled boolean  Cache each call's page so the log's open key shows it without re-running
---@field size    integer  Number of most-recent calls whose result page is kept cached (memory bound)

---@class LvimDbConfig
---@field daemon_path      string?                 Explicit path to the lvim-db-daemon binary; nil = auto-probe
---@field page_size        integer                 Rows fetched per result page (the pagination band's page)
---@field browse_limit     integer                 Rows a table/collection browse is bounded to (the template's `{limit}`)
---@field cache            LvimDbCache             Cache call results in the log so the open key shows them (no re-run)
---@field drawer_width     integer                 Width (columns) of the connections drawer side panel
---@field confirm_destructive boolean              Confirm before running a statement the engine calls destructive
---@field destructive_patterns string[]            Lua patterns — the fallback answer for an engine too old to ask
---@field data_dir         string?                 Base dir for lvim-db's own store (connections/history/queries); nil = stdpath("data")/lvim-db
---@field connect_timeout_ms integer               How long a connect / handshake may take before it is abandoned
---@field warn_on_missing  boolean                 Notify once (INFO) when the daemon binary is not built
---@field keys             LvimDbKeys              Every key lvim-db binds in its own UI surfaces
---@field icons?           { database?: string }   Glyphs lvim-db shows outside its own panels (the shared dock menu entry); no defaults are shipped — set them through `setup()`

--- The keys lvim-db binds inside its OWN windows (the drawer, the result dock, the
--- connection form) — buffer-local to those panels, so they never touch the editor's
--- global maps. Each is a single `lhs`; set one to `false` to leave that key unbound.
---@class LvimDbKeys
---@field drawer LvimDbDrawerKeys
---@field result LvimDbResultKeys
---@field editor LvimDbEditorKeys
---@field form   LvimDbFormKeys

---@class LvimDbDrawerKeys
---@field help     string|false  Open the drawer's keymap cheatsheet
---@field expand   string|false  Expand the row / connect the connection
---@field collapse string|false  Collapse the row (visual only — does NOT drop the live link)
---@field disconnect string|false Close the live connection on the focused connection row (real disconnect)
---@field action   string|false  Default action (connect, expand, or preview a table's first rows)
---@field add      string|false  Open the connection form to ADD a connection
---@field edit     string|false  Open the connection form on the focused connection
---@field delete   string|false  Delete the focused saved connection (confirmed)
---@field refresh  string|false  Re-read the focused connection's schema
---@field info     string|false  Show the focused connection's info (driver, host, link encryption)
---@field close    string|false  Close the drawer

---@class LvimDbResultKeys
---@field help       string|false  Open the result dock's keymap cheatsheet
---@field view_result string|false Switch to the result view (body key)
---@field view_log   string|false  Switch to the call-log view (body key)
---@field rerun      string|false  Call log: open the focused call's cached result (or re-run when cache is off)
---@field run_new    string|false  Call log: re-run the focused call as a new row (cache on)
---@field cancel     string|false  Call log: cancel the focused running call
---@field next_page  string|false  Result: next page
---@field prev_page  string|false  Result: previous page
---@field next_column string|string[]|false Result: jump to the next column (scrolls it into view)
---@field prev_column string|string[]|false Result: jump to the previous column
---@field edit_row   string|false  Result: LOCK the focused row for editing
---@field view_row string|false    Result: view the whole focused record (read-only)
---@field edit_popup string|false  Result: edit the focused row in a popup (every column at once)
---@field edit_cell  string|false  Editing: open the field under the cursor in a popup on the cell
---@field insert_cell string|string[]|false  Result: start editing the field under the cursor (locks the row)
---@field save_edit  string|false  Editing: write every changed field back (one UPDATE)
---@field cancel_edit string|false Editing: discard the edit
---@field yank       string|false  Result: yank the page as TSV
---@field export     string|false  Result: export the page
---@field close      string|false  Close the dock

--- The SQL editor is an EDITABLE buffer, so its keys are chords / leader sequences (never bare
--- letters, which would collide with typing). `<CR>` is the primary run gesture — NORMAL runs the
--- statement under the cursor, VISUAL runs the selection.
---@class LvimDbEditorKeys
---@field run_statement string|false  NORMAL: run the statement under the cursor
---@field run_selection string|false  VISUAL: run the selection (same key, visual mode)
---@field run_buffer    string|false  Run the whole buffer as one statement
---@field new_query     string|false  Start a NEW query (blank editor, unbind the loaded name)
---@field save_query    string|false  Save the buffer as a named query (under the active connection)
---@field help          string|false  Open the editor's keymap cheatsheet

---@class LvimDbFormKeys
---@field keyring string|false  Auth tab: move the typed secret into the lvim-keyring wallet
---@field test  string|false  Test the ACTIVE tab's layer (endpoint / auth / tls / tunnel)
---@field save  string|false  Save the connection (from any tab) and close the form
---@field close string|false  Close the form without saving

---@type LvimDbConfig
return {
    -- Absolute path to the daemon binary. nil ⇒ probe (in order): $LVIM_DB_DAEMON,
    -- the plugin's own native/build/, then native/target/release/ (a local dev build).
    daemon_path = nil,
    -- Rows loaded per page — the "N" in the dock's `1–N / total` counter, and the step
    -- the result grid pages by (n / p). The daemon streams the object and serves slices
    -- on demand, so this only bounds how many rows Neovim holds/redraws at once, never how
    -- many exist; the total is counted separately (COUNT / countDocuments). Raise it to see
    -- more per page, lower it for a lighter redraw.
    page_size = 50,
    -- How many rows a BROWSE reads — the `{limit}` in the driver's own browse template
    -- (`DriverMeta.browse`). Every engine's template carries one, so a browse is bounded by
    -- this number rather than by the client's opinion of the dialect; the grid pages inside
    -- it (page_size at a time) and the object's real total is counted separately. Raise it to
    -- page deeper into a big table, lower it on a slow link.
    browse_limit = 1000,
    -- Cache call results in the session call log by keeping their daemon result-buffers ALIVE.
    --   enabled = true (default): the log's OPEN key re-opens a call's result instantly (no re-execution) —
    --     fully pageable and editable, because it re-points at the same live buffer — and a separate "re-run"
    --     action re-executes the statement as a NEW log row. false: each new query releases the previous
    --     buffer (only one alive), so the open key simply re-runs (the log footer buttons change to match).
    --   size: how many of the MOST-RECENT calls keep their buffer alive on the daemon. Older ones are released
    --     (their open key then re-runs). The memory lives on the daemon, bounded by this count.
    cache = {
        enabled = true,
        size = 50,
    },
    -- Width (columns) of the connections drawer side panel.
    drawer_width = 36,
    -- Guard destructive statements: prompt via lvim-ui.confirm before executing one
    -- the ENGINE calls destructive, in the engine's own words (`query.classify`).
    -- false means "do not stop me" on every path.
    confirm_destructive = true,
    -- The FALLBACK answer, for an engine too old to be asked (`query.classify`
    -- arrived with protocol 4) and for the moment before the handshake.
    -- Case-insensitive Lua patterns marking a statement as ALWAYS destructive,
    -- matched against the lowercased statement; DROP / TRUNCATE by default, and a
    -- DELETE / UPDATE without a WHERE clause is detected separately because "no
    -- WHERE" needs a negative check. These know ONE dialect's words — which is
    -- exactly why the engine is asked first.
    destructive_patterns = {
        "^%s*drop%s",
        "^%s*truncate%s",
    },
    -- lvim-db's OWN store (connections + query history + saved queries) — its own SQLite db, never a
    -- shared one. nil ⇒ stdpath("data")/lvim-db/.
    data_dir = nil,
    -- Abandon a connect/handshake that takes longer than this (a wrong host hangs otherwise).
    connect_timeout_ms = 15000,
    -- Emit a single INFO notification the first time an action needs the daemon but the
    -- binary is not built (so a user without a Rust toolchain knows to run native/build.sh).
    warn_on_missing = true,
    -- The keys lvim-db binds INSIDE its own panels (buffer-local — nothing global is
    -- touched). Any of them may be remapped, or set to `false` to leave it unbound.
    -- They are deliberately plain letters: a panel key must survive the terminal and the
    -- multiplexer, and a chord like <C-s> can be swallowed upstream (it is tmux's default
    -- prefix in many setups) and never reach Neovim at all.
    keys = {
        drawer = {
            help = "g?", -- the set-wide cheatsheet chord (the panel owns the `g` prefix — see lvim-ui)
            expand = "l",
            collapse = "h", -- VISUAL collapse only (keeps the live link); use `disconnect` to close it
            disconnect = "<C-q>", -- close the live connection on the focused connection row
            action = "<CR>",
            add = "a",
            edit = "e",
            delete = "x",
            refresh = "r",
            info = "i", -- connection info popup (driver, host, and what the padlock means: link encryption)
            close = "q",
        },
        result = {
            help = "g?", -- the set-wide cheatsheet chord
            -- The result / call-log HEADER TABS are keyless (click / hover, `[ ]`-braced on the cursor) — no `1`/`2`
            -- shortcut. The view still switches from the body with `view_result` / `view_log`.
            view_result = "r",
            view_log = "L",
            rerun = "<CR>", -- log: open the focused call's CACHED result (or re-run it when cache is off)
            run_new = "R", -- log: RE-RUN the focused call as a new row (only when cache is on)
            cancel = "x",
            next_page = "n",
            prev_page = "p",
            -- Jump the cursor to the next column's first cell and scroll that column into view. A CHORD, not
            -- a letter: it is the one result key that stays live INSIDE edit mode (where the buffer is
            -- modifiable and every bare letter is typing).
            next_column = { "<C-n>", "<Tab>" },
            prev_column = { "<C-p>", "<S-Tab>" }, -- jump to the PREVIOUS column (mirror of next_column)
            edit_row = "e", -- LOCK the focused row for editing (its fields then open one at a time)
            view_row = "v", -- show the whole focused record in a read-only popup
            edit_popup = "E", -- edit the focused row in a popup — every column at once, full values
            -- A row is ADDED and REMOVED with capitals, beside `E`. The lower-case letters in the grid are
            -- motions, `x` is already "cancel the running call" in the log, and `i`/`a` mean "start typing in
            -- this field" — so a destructive single letter would be one keystroke from a motion.
            new_row = "A", -- a form for a NEW row, over the OBJECT's columns
            delete_row = "D", -- remove the focused row, by its key and nothing else
            -- Bound only while a row is LOCKED, and unbound the moment it is not (the footer swap carries
            -- them — see `edit_footer`), so outside an edit they mean whatever they normally would.
            edit_cell = "<CR>", -- open the field under the cursor in a popup ON the cell
            -- `i` / `a` mean "start typing here" in every buffer, and the grid is no exception — they open
            -- the field under the cursor, locking the row first if it is not locked yet. They are bound
            -- because the grid is NOT modifiable: left unbound they fall through to the builtin insert and
            -- raise `E21: Cannot make changes, 'modifiable' is off` on every press.
            insert_cell = { "i", "a" },
            save_edit = "S", -- write every changed field as ONE UPDATE
            cancel_edit = "c", -- discard the whole edit
            yank = "y",
            -- `e` now opens the row editor (it is the edit gesture everywhere else in the set), so the page
            -- export moved to `Y` — paired with `y`: yank the page to the clipboard, Y write it to a file.
            export = "Y",
            close = "q",
        },
        -- the SQL editor (an editable `sql` buffer — chords / leader sequences, never bare letters)
        editor = {
            run_statement = "<CR>", -- NORMAL: run the statement under the cursor
            run_selection = "<CR>", -- VISUAL: run the selection (same key, visual mode)
            run_buffer = "<localleader>e", -- run the WHOLE buffer (execute-all); <C-CR> needs terminal extended-keys, unreliable in tmux
            new_query = "<localleader>n", -- start a NEW query (blank editor + unbind the loaded name)
            save_query = "<localleader>w", -- save the buffer as a named query (active connection)
            help = "g?", -- the editor's keymap cheatsheet (same chord as the drawer / result)
        },
        form = {
            test = "t",
            test_all = "T", -- every layer in turn (endpoint → proxy → tunnel → tls → auth), stopping at the first that fails
            save = "s",
            close = "q",
            pick_keyring = "P", -- Auth tab: pick a wallet entry for the secret (names only — no value is read)
            add_hook = "a", -- Hooks tab: add a hook
            keyring = "K", -- Auth tab: store the secret in the lvim-keyring wallet + set the field to {{ vault … }}
        },
    },
}
