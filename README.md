# lvim-db

A full database client for Neovim — connections, schema browsing, a query editor,
a paged results grid, and a call log — and nothing more: the database work itself
belongs to the **[lode](https://github.com/lvim-tech/lode) engine**, and lvim-db
is a **client** of it.

lode is a separate project: a Rust binary (`loded`) that Neovim spawns once and
talks to over newline-delimited JSON-RPC on stdio. Database drivers need an async
runtime, connection pools, TLS and query cancellation, and a driver (or a native
C dependency) crashing must take down the engine — **not the editor**. The engine
also owns the SAVED STATE (connections, saved queries, history), so the Neovim
client and the lode desktop client see one set rather than two. If no engine is
installed the plugin still loads and every action degrades gracefully with a
single notification.

Database types are **plugin types**: each driver lives behind one trait + a
registry in the engine, and the Lua side discovers the available drivers (and
builds each connection form) from the engine at runtime — so a new database type
is added without touching the core or any Lua.

Connections are **encrypted by default** — every network driver negotiates real
rustls TLS, and an SSH tunnel provides an encrypted channel for engines without
native TLS. A plaintext link is never silent (see Encryption below).

## Databases

The standard build ships these driver kinds (all behind one uniform trait):

PostgreSQL, MariaDB, MySQL, MongoDB, SQLite, DuckDB, SQL Server, Redis,
ClickHouse, Cassandra, ScyllaDB, CockroachDB, Firebird (pure-Rust wire
protocol), Snowflake (HTTP SQL REST API) — 14 driver kinds in the standard
build.

Oracle is available as an opt-in build feature (it needs the Oracle Instant Client
at runtime, so it is excluded from the self-contained standard build):

```sh
scripts/build --features oracle   # in the lode checkout
```

## Requirements

- Neovim 0.13+
- [lvim-utils](https://github.com/lvim-tech/lvim-utils) — palette, store, UI helpers
- [lvim-ui](https://github.com/lvim-tech/lvim-ui) — the windowed UI primitives
- [lvim-cmp](https://github.com/lvim-tech/lvim-cmp) — schema completion in the query editor
- [lode](https://github.com/lvim-tech/lode) — the database engine (`loded`), plus a
  Rust toolchain (`cargo`) to build it
- `sqlite.lua` (optional) — only for the LEGACY local store, used when no engine
  with a store is found
- Optional: [lvim-installer](https://github.com/lvim-tech/lvim-installer) and
  [lvim-ts](https://github.com/lvim-tech/lvim-ts) (editor grammars),
  [lvim-keyring](https://github.com/lvim-tech/lvim-keyring) (the secret wallet),
  [lvim-msgarea](https://github.com/lvim-tech/lvim-msgarea) (the message area)

## Install

Install with the lvim-tech installer (**lvim-installer**) or Neovim's native
`vim.pack`, then install the engine.

Native `vim.pack`. lvim-pack reads `lua/lvim-db/pack.lua` and installs the required plugins by itself;
other plugin managers do not, so list them. lvim-fuzzy (needed by lvim-cmp) also has a native library to
build with `sh native/build.sh`.

```lua
vim.pack.add({
    { src = "https://github.com/lvim-tech/lvim-utils" },
    { src = "https://github.com/lvim-tech/lvim-ui" },
    { src = "https://github.com/lvim-tech/lvim-fuzzy-nvim" },
    { src = "https://github.com/lvim-tech/lvim-cmp" },
    { src = "https://github.com/lvim-tech/lvim-db" },
})

require("lvim-db").setup()
```

Then install the engine once:

```sh
git clone https://github.com/lvim-tech/lode
cd lode && scripts/build
# put it where the plugin will find it — either on $PATH:
install -Dm755 build/loded ~/.local/bin/loded
```

The plugin probes, in order: `config.daemon_path`, `$LODE_DAEMON`,
`$LVIM_DB_DAEMON`, `loded` on `$PATH`, a `lode` checkout beside the plugin, and
finally the old in-plugin `native/build/lvim-db-daemon` (kept working for the
transition). Run `:checkhealth lvim-db` to see which engine answered, its
version, the driver set it was built with, and where the saved state lives.

## Migrating from the bundled daemon

The backend used to live in this repository, under `native/`. It is now the
separate [lode](https://github.com/lvim-tech/lode) project, because the same
engine also backs the lode desktop client — and the saved connections, saved
queries and history live inside it, so both clients see one set.

Nothing breaks if you do nothing: a built `native/build/lvim-db-daemon` is still
accepted, and the saved state then stays in the old Neovim-local file.

To move over:

1. Build and install the engine (see Install above).
2. Start Neovim and open lvim-db once. The first time the engine's store is
   reached, the old `stdpath("data")/lvim-db/lvim-db.db` is imported into it —
   additively, and the file is only READ. A marker
   (`stdpath("data")/lvim-db/migrated-to-lode`) records what moved.
3. Check it: `:checkhealth lvim-db` names the engine, its version, and says the
   saved state is "in the lode engine".
4. Only then, if you want to: drop the build hook that compiled the old daemon
   from your plugin spec, and delete this plugin's `native/` directory. Neither
   is done for you — your old daemon keeps working until you remove it, and the
   old store file stays on disk as a fallback.

## Configuration

`setup()` merges your options into the live config. The full default config:

```lua
require("lvim-db").setup({
    -- Absolute path to the engine binary (lode's `loded`). nil ⇒ probe:
    -- $LODE_DAEMON, $LVIM_DB_DAEMON, `loded` on $PATH, a lode checkout beside the
    -- plugin, then the old in-plugin native/ build (transition only).
    daemon_path = nil,
    -- Rows loaded per page — the "N" in the dock's `1–N / total` counter, and the step
    -- n / p page by. The daemon streams the object and serves slices on demand, so this
    -- bounds how many rows Neovim holds at once, never how many exist.
    page_size = 50,
    -- Cache each call's fetched page in the session call log.
    --   enabled = true (default): the log's OPEN key shows a call's cached result instantly (no re-run), and
    --     a separate "re-run" appends a NEW log row. false: nothing is cached and the open key just re-runs
    --     (the log footer buttons change to match).
    --   size: the number of most-recent calls whose page is kept in memory (at most size × page_size rows).
    cache = { enabled = true, size = 50 },
    -- Width (columns) of the connections drawer side panel.
    drawer_width = 36,
    -- Prompt before running a statement that matches destructive_patterns.
    confirm_destructive = true,
    -- Case-insensitive Lua patterns marking a statement as ALWAYS destructive
    -- (DROP / TRUNCATE). A DELETE / UPDATE with no WHERE clause is detected
    -- separately ("no WHERE" needs a negative check, not a pattern).
    destructive_patterns = {
        "^%s*drop%s",
        "^%s*truncate%s",
    },
    -- Where the LEGACY local store lives, and where the migration marker is written.
    -- With a lode engine the saved state lives in the ENGINE (see `LODE_DATA_DIR`),
    -- and this directory is only read once, to import the old data.
    -- nil ⇒ stdpath("data")/lvim-db/.
    data_dir = nil,
    -- Abandon a connect/handshake that takes longer than this (ms).
    connect_timeout_ms = 15000,
    -- Notify once (INFO) the first time an action needs the engine but none is installed.
    warn_on_missing = true,
    -- The keys lvim-db binds INSIDE its own panels (buffer-local — nothing global is
    -- touched). Remap any of them, or set one to `false` to leave it unbound.
    keys = {
        -- the connections drawer
        drawer = {
            help = "g?", -- the keymap CHEATSHEET (also a `help` chip on the drawer's bar)
            expand = "l", -- expand the row / connect
            collapse = "h", -- collapse the row (visual only — keeps the live link)
            disconnect = "<C-q>", -- close the live connection on the focused connection row
            action = "<CR>", -- connect, expand, or preview a table's first rows
            add = "a", -- open the connection form (add)
            edit = "e", -- open the connection form on the focused connection
            delete = "x", -- delete the focused saved connection (confirmed)
            refresh = "r", -- re-read the focused connection's schema
            info = "i", -- connection info popup (driver, host, and what the padlock means: link encryption)
            close = "q",
        },
        -- the result dock (grid + call log)
        result = {
            help = "g?", -- the keymap CHEATSHEET (also a `help` chip on the dock's bar)
            view_result = "r", -- body key: switch to the result view
            view_log = "L", -- body key: switch to the call-log view
            rerun = "<CR>", -- call log: open the focused call's cached result (or re-run when cache is off)
            run_new = "R", -- call log: re-run the focused call as a NEW row (cache on)
            cancel = "x", -- call log: cancel the focused running call
            next_page = "n",
            prev_page = "p",
            next_column = { "<C-n>", "<Tab>" }, -- jump to the next column (scrolls it into view)
            prev_column = { "<C-p>", "<S-Tab>" }, -- jump to the previous column
            edit_row = "e", -- LOCK the focused row for editing
            view_row = "v", -- view the whole record (read-only)
            edit_popup = "E", -- edit the focused row in a popup (every field at once)
            edit_cell = "<CR>", -- editing: open the field under the cursor, on the cell
            insert_cell = { "i", "a" }, -- start editing the field under the cursor (locks the row)
            save_edit = "S", -- editing: write every changed field back (one UPDATE)
            cancel_edit = "c", -- editing: discard the edit
            yank = "y", -- yank the page as TSV
            export = "Y", -- write the page to a TSV file
            close = "q",
        },
        -- the query editor (an editable `sql` buffer — chords / leader sequences,
        -- never bare letters, which would collide with typing)
        editor = {
            run_statement = "<CR>", -- NORMAL: run the statement under the cursor
            run_selection = "<CR>", -- VISUAL: run the selection (same key, visual mode)
            run_buffer = "<localleader>R", -- run the whole buffer as one statement
            save_query = "<localleader>w", -- save the buffer as a named query (active connection)
            help = "<localleader>?", -- the editor's keymap cheatsheet
        },
        -- the connection form (one footer band per tab)
        form = {
            test = "t", -- test the ACTIVE tab's layer
            test_all = "T", -- every layer in turn, stopping at the first that fails
            save = "s", -- save the connection (from any tab)
            close = "q",
            keyring = "K", -- Auth tab: store the secret in lvim-keyring + set the field to {{ vault … }}
        },
    },
})
```

Both panels carry a **`help` chip** on their bottom bar (`g?`): it opens the keymap CHEATSHEET —
every key of that panel, built from the live `keys` config above (rebind one and the cheatsheet
follows). `q` / `<Esc>` / `g?` close it.

The panel keys are deliberately **plain letters**: a key must survive the terminal and
the multiplexer to reach Neovim at all — a chord like `<C-s>` is tmux's default prefix in
many setups (and XON/XOFF flow control in others), so it can be swallowed upstream and
never arrive.

## Encryption (TLS + SSH tunnel)

Connections are encrypted by default. Every network driver negotiates real
**rustls TLS** (no OpenSSL), and the posture is set per connection with an
sslmode-style `tls.mode`:

| mode | meaning |
|---|---|
| `prefer` (default) | encrypt when the server supports it; a plaintext fallback is **surfaced**, never silent |
| `require` | encryption is mandatory — a plaintext-only server is **rejected** |
| `verify_ca` | require + verify the server certificate chain against the CA |
| `verify_full` | require + verify the chain **and** the hostname (strictest) |
| `disable` | explicit opt-out — the only unencrypted path |

`tls.ca` pins a CA certificate; `tls.client_cert` + `tls.client_key` enable
mutual **X.509** (client-certificate authentication). A connection that ends up
unencrypted is always surfaced — a warning notification, a `daemon.log` entry,
and an open-lock marker in the drawer — so plaintext is never silent.

For engines without native TLS (or as defence in depth for those with it), an
**SSH tunnel** (`tunnel`, via russh) forwards the connection over an encrypted
`direct-tcpip` channel — so even a plaintext database is reached only over an
encrypted link. Key, key+passphrase, password, and agent auth are supported. A
required tunnel is never silently bypassed: if the SSH session can't be
established, the connection fails.

```lua
-- example saved-connection spec (produced by :LvimDb add)
local example = {
    driver = "postgres",
    params = { host = "db.internal", port = "5432", database = "app" },
    auth = { kind = "password", user = "app", password = '{{ env "PGPASSWORD" }}' },
    tls = { mode = "verify_full", ca = "/etc/ssl/db-ca.pem" },
    tunnel = {
        host = "bastion.example.com",
        port = 22,
        user = "deploy",
        auth = { kind = "key", path = "~/.ssh/id_ed25519" },
    },
}
```

## Credentials

Passwords, key passphrases and tokens are stored as **templates**, resolved by the
daemon at connect time only — never persisted or logged as plain values:

- `{{ env "VAR" }}` — the value of an environment variable
- `{{ cmd "pass show db/prod" }}` — the stdout of a command (trimmed)
- `{{ vault "db/prod" }}` — the secret of that name from the **lvim-keyring** wallet (a
  per-user encrypted secrets agent); the daemon reads it over the wallet's socket at connect
  time. If the wallet is LOCKED, lvim-keyring pops its own master-password prompt and the connection
  proceeds once you unlock — lvim-db does nothing special, the wallet owns that. On the form's
  **Auth** tab, `store in keyring`
  (default `K`, shown when lvim-keyring is installed) moves the typed password/token into the
  wallet and rewrites the field to `{{ vault "db/<connection>" }}` for you.

`:LvimDb keyring-migrate` scans ALL saved connections for **plaintext** (literal, non-template)
passwords/tokens and offers to move them into the wallet in one step — storing each under
`db/<name>` and rewriting the stored spec to `{{ vault "db/<name>" }}`. A connection whose secret is
already a `{{ … }}` template is left untouched.
- literal text — used verbatim

This also covers token-style provider auth, e.g. an AWS RDS IAM token:
`{{ cmd "aws rds generate-db-auth-token …" }}`.

## Commands

- `:LvimDb` — open the db **workspace**: the whole client moves into its own dedicated
  tabpage — a top row of the connections drawer (top-left) and the query editor (top-right), with
  the result as a **full-width** dock along the bottom — never drawn over your code.
  Idempotent — a second `open` just switches to the tab.
- `:LvimDb toggle` — toggle the workspace tab (open ⇄ close), keeping the session state.
- `:LvimDb close` — close the workspace tab and return to where you were. The in-memory session
  (the drawer's expanded/connected connections and the current result/call log) is **preserved**,
  so the next `open`/`toggle` restores the workspace exactly as you left it.
- `:LvimDb dock` — toggle the result dock's layout: full-width along the bottom (default) ⇄ under the
  query editor only, with the drawer full-height
- `:LvimDb add` — add a saved connection (the DriverMeta-driven `lvim-ui.tabs` form)
- `:LvimDb log` — show the call-log tab in the result dock
- `:LvimDb keyring-migrate` — move plaintext saved secrets into the lvim-keyring wallet
  (each field is rewritten to `{{ vault "db/<name>" }}`)
- `:LvimDb status` — a one-line backend/store status snapshot
- `:LvimDb health` — open `:checkhealth lvim-db`

### Browsing an object

Expanding a table / view / collection shows its **facets** — one row per thing you can ask about it — and
each facet either opens or acts:

```
users
   Data          run a bounded preview into the result dock
  Columns        expands to the columns, with their types
  Indexes        expands to the indexes: name, unique/pk, and the columns (in index order)
   DDL           load the object's CREATE statement into the SQL editor
```

`Indexes` and `DDL` appear **only where the driver has them**, from the capabilities the daemon reports —
so no engine grows a row that dead-ends. A document store has no `DDL`; PostgreSQL and SQL Server list
indexes but have no server-side `CREATE` statement to show (their tooling reconstructs it client-side);
Redis has neither.

| | indexes | DDL |
| --- | --- | --- |
| SQLite · MySQL · MariaDB · ClickHouse · DuckDB | ✓ | ✓ |
| PostgreSQL · SQL Server · MongoDB · Cassandra · Firebird | ✓ | — |
| Snowflake | — (micro-partitions) | ✓ |
| Redis | — | — |

### Changing a schema

On the schema rows, `a` / `e` / `x` mean what they already mean for a connection — add / edit / delete **the
thing under the cursor** — one tier down:

| row | `a` | `e` | `x` |
| --- | --- | --- | --- |
| `Columns` | add a column | — | — |
| a column | — | rename it | drop it |
| `Indexes` | create an index | — | — |
| an index | — | — | drop it |

Each **generates the statement into the SQL editor** in your engine's dialect — it never runs it. You read
it and run it yourself (where the destructive guard still applies). That is deliberate: `ALTER` dialects
diverge far more than `SELECT`, and some engines cannot do what a tidy form would imply — SQLite has no
`ALTER COLUMN` at all, so changing a column's type means rebuilding the table and copying the data. A
generated statement makes that impossible to do silently.

### The workspace tab

`:LvimDb` hosts the client in its OWN tabpage (marked internally so it is always found again,
never over your buffers). Its three regions are **real tiled windows** in a two-row layout — a top
row of the tree (top-left) and the query editor (top-right), and a **full-width result** docked
along the bottom (spanning under both, so the tree shrinks to the top row and its footer stays
visible above the result). They navigate as **one coherent set**:

- `<C-j>` / `<C-k>` move between the top row and the result — from **either** the tree or the editor
  `<C-j>` **descends** onto the full-width result, and `<C-k>` from the result's top steps back up.
- `<C-h>` / `<C-l>` move between the tree and the editor in the top row.

Inside the drawer, `q` (close) tears the **whole workspace** down — so you never strand an empty
tab — while the result dock's `q` closes just the result panel and leaves you in the workspace.
The live database connections live in the daemon process, so closing and re-opening the workspace
never re-connects.

### Connection form

`:LvimDb add` (or `a` in the drawer; `e` edits) first picks the driver, then opens one
`lvim-ui.tabs` panel whose rows are built from that driver's `DriverMeta` — **Connection**,
**Auth**, and, for a networked engine, **Encryption** and **Tunnel**.

Each tab's footer carries the same two buttons:

- `t` — **test THIS tab's layer**, without saving anything. Every stage runs in the
  daemon (it owns the network, TLS and SSH), against the real machinery:
  - _Connection_ → the file is readable (SQLite / DuckDB), or `host:port` answers —
    dialled **through the SSH tunnel** when the spec configures one
  - _Auth_ → a full connect, reporting the identity the server accepted
  - _Encryption_ → a full connect, reporting the encryption posture (native TLS, tunnel,
    or a plaintext link — which fails the test)
  - _Tunnel_ → the SSH session authenticates and the local forward comes up on its own,
    so a bad host / key / passphrase is reported as a **tunnel** error, not a driver one
- `s` — **save** the connection (from any tab) and close the panel
- `q` — close without saving

A failing test leaves the panel open with everything typed so far, so it can be fixed and
retried. Secrets are saved as templates (see [Credentials](#credentials)), never resolved.

### Drawer keys

- `l` / `<CR>` — connect / expand a node (a table's `<CR>` previews its first rows)
- `h` — collapse the row (visual only — does **not** drop the live link)
- `<C-q>` — **disconnect** the focused connection (closes the live link; the row flips back to
  the disconnected icon/colour)
- `a` — add · `e` — edit · `x` — delete · `r` — refresh schema · `i` — info · `q` — close
- `i` — **connection info** popup: driver, host/database, and a plain-language **link** line saying
  whether the live connection is encrypted (native TLS or an SSH tunnel) or plaintext — this is exactly
  what the row's padlock glyph means (locked = encrypted, open padlock = plaintext)

The bottom **key-hint bar is context-aware**: on a disconnected connection it shows a `⏎ connect`
chip, on a connected one a `C-q disconnect` chip (plus the always-present help / close chips),
swapping as the cursor moves.

The tree carries a Nerd Font glyph per node kind — a **plug** for a disconnected connection that
becomes a **database** once connected (with a **lock** / **open-lock** suffix for the link's
encryption posture), a **sitemap** for a schema, a **table** / **eye** (view) / **cubes**
(collection) for its objects, and per-type glyphs for Redis keys. The four levels are each a
**distinct, readable colour** — connection (magenta → green when live), database/schema (blue),
objects (table yellow · view cyan · collection orange), and columns/fields (full foreground) — so
they read apart at a glance. Every **container row** is also washed in a subtle **background tint of
its own colour** (connection magenta/green, schema blue, objects in their object colour with an
odd/even **zebra** depth so adjacent same-type objects stay apart); column/field rows stay plain (the
leaf tier, so the washed containers stand out). The wash is **background-only** (`LvimDbBg*` groups),
so each row's fg + devicon read intact over it. The **cursor row** is marked on every kind by a
stronger background-only tint (`LvimDbRowSel`) — all groups are config-overridable. The hardware
cursor is hidden while the panel is focused (shown again in the code beside it).

### Result dock

A bottom dock spanning the full width. Its header carries, on one row, the **title** on the left —
`database 󰅂 object` for a table/collection browse (the connection name for an ad-hoc query) — and a
**counter** on the right: `1–50/536`, which rows of the total are loaded. Below it are two tabs, the
**result grid** and the **call log**, switchable with `r` / `L` (or by clicking the tab). Each view carries
its **own footer buttons**:

- Result: `n` / `p` — next / previous PAGE · `<C-n>` `<Tab>` / `<C-p>` `<S-Tab>` — next / previous column · `v` — view the record · `e` / `E` —
  edit the focused row · `y` — yank the page as TSV · `Y` — export · `q` — close
- Call log: one row per call with a state accent (running / done / failed). With result caching on (the
  default), `<CR>` **opens the focused call's cached result** — no re-execution — and `R` **re-runs** it as a
  new row; `x` cancels a running one. With caching off (`cache = { enabled = false }`), nothing is stored, so
  `<CR>` simply re-runs — and the footer buttons change to match.

Opening a table/collection's **Data** facet BROWSES the whole object: the daemon streams it and the
grid pages `page_size` rows at a time (`n`/`p`), so you can page all the way through — the counter's
total is the object's real row count (`COUNT(*)` / `countDocuments`, shown at once), not just what is
on screen.

The **column header sticks**: it is the grid window's winbar, not a row of the buffer, so it stays
put while the rows scroll under it — and it is re-sliced from the window's `leftcol` on every
redraw, so it also tracks a horizontal scroll exactly. Every column is rendered (the grid never
pages sideways); `<C-n>` walks to the next one and scrolls it fully into view.

#### Editing a row

`e` **locks** the focused row: it is pinned to the key values it had at that moment, tinted, and the
footer becomes `S save · c cancel`. `<CR>` — or `i` / `a`, which also take the lock for you — opens the field under the
cursor in a popup sitting **on the cell**; a changed field is tinted until written. `S` sends exactly one
`UPDATE … SET … WHERE key = …` carrying only the fields that changed; `c` discards everything.
`E` opens the whole row at once — every field, one per line.

Nothing is ever typed into the grid itself, by design. A cell shows a *padded, truncated, flattened*
rendering of a value — a `…` prefix, spaces that may be padding or may be data, a whole document
reduced to one line of JSON — so editing that text would mean editing a picture of the data and
hoping it reads back. The popups hold the value itself, which is why a truncated cell edits its full
value rather than writing its prefix over it.

A grid is editable only when lvim-db can answer **both** questions — where did these rows come from,
and how do I name one? So it is read-only for an ad-hoc query (an arbitrary join has no answer to
"which table is this cell"), for a table with no primary key, and for engines that cannot address a
single row. `e` says which of those it is rather than doing nothing.

Within an editable row, a single **field** is still view-only when it has no faithful text round-trip:
a binary value (BLOB / `bytea`), and a structured value that would have to be reconstructed to write it
back — a Postgres `bytea`, a Snowflake `VARIANT` / `OBJECT` / `ARRAY` / `BINARY`, a ClickHouse
`Array` / `Tuple` / `Map`. Editing is refused before the field opens (and the whole-row save aborts on
one) rather than silently writing a quoted string where the engine expected a parsed value. MongoDB is
the exception: a nested document / array edits as extended JSON, and an `ObjectId` / `Date` /
`Decimal128` round-trips through its BSON type.

### The query editor

The workspace's top-right window is a real, editable SQL buffer that **persists across
`:LvimDb close`/reopen** (unsaved SQL survives a teardown). It runs against the **active
connection** — bound by connecting/selecting a connection in the tree and shown in the
editor's **title band** (`EDITOR 󰅂 <conn>`, the blue centred winbar every lvim-tech panel
carries); with none bound, a run first opens a picker of the saved connections. Its keys are
also **buttons** on a bar along the editor's bottom row — clickable, and rebuilt from the live
`keys.editor` config.

- `<CR>` — run the **statement under the cursor** (the buffer is split on top-level `;`,
  respecting strings and comments); visual `<CR>` runs the **selection** verbatim
- `<localleader>R` — run the whole buffer as one statement · `<localleader>w` — save the
  buffer as a **named query** under the active connection · `<localleader>?` — cheatsheet

Saved queries live in lvim-db's own store and are listed in the tree under each
connection's **Queries** branch; `<CR>` there loads one back into the editor (and binds
its connection). Every free-text run passes the **destructive-statement guard**: a
`DROP` / `TRUNCATE`, or a `DELETE` / `UPDATE` with no `WHERE`, prompts a confirm before it
executes (config `confirm_destructive`).

#### Language tooling in the editor

- **Highlighting (treesitter)** — the buffer's filetype is genuine `sql`. Because a scratch
  buffer never triggers lvim-installer's automatic on-open offer, the editor asks for the
  unified install prompt itself the first time it opens, so the `sql` parser (and any LSP
  tools registered for the filetype) are offered right there. **Per-driver grammar**: for a
  MongoDB connection the statements are extended-JSON commands, so binding one switches the
  buffer's treesitter grammar to `json` (through lvim-ts's buffer-local `b:lvim_ts_lang`
  seam) — the filetype does not change, so SQL tooling stays attached.
- **Schema completion (lvim-cmp)** — lvim-db registers its own completion source, fed by the
  daemon: a plain keyword completes the active connection's **schema and object names**
  (tables / views / collections), and typing `object.` completes that object's **columns**
  with their types — for every driver, including the ones no SQL language server covers
  (MongoDB, Redis), and without handing credentials to any external tool (the daemon already
  owns the connection). Disable it via lvim-cmp:
  `require("lvim-cmp").setup({ sources = { ["lvim-db"] = { enabled = false } } })`.
- **LSP** — the filetype is real `sql`, so any SQL language server your config wires for
  that filetype attaches to the editor like to any file; lvim-db configures none itself.

## How it works

```
Neovim (Lua)                         lvim-db-daemon (Rust, tokio)
  lvim-db.daemon  ── JSON-RPC ─────►  registry + Driver/Connection traits
  (spawn, stdio)  ◄── (stdout) ────   one driver per database type
                                       async connect / schema / execute / page / cancel
```

Every driver presents results as uniform, paged tables of typed cells, so the grid
renders any database identically. The whole result is buffered in the daemon and
paged out to Neovim a page at a time (the editor only ever holds one page).

## Icons

Every icon this plugin draws is a Nerd Font glyph. When [lvim-icons](https://github.com/lvim-tech/lvim-icons)
runs in `mode = "material"` and the terminal shows kitty unicode placeholders, the plugin's own UI glyphs are
drawn as images of those same glyphs, in their own colours and with their columns kept; in `nerd` and `mix`
they stay text. There is nothing to set here: the mode is lvim-icons' (`lvim-utils.icons.ui_text` does the
work).

## License

BSD-3-Clause. See `LICENSE`.
