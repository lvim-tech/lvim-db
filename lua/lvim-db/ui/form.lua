-- lvim-db.ui.form: the add/edit connection form — ONE lvim-ui.tabs panel.
--
-- DriverMeta-driven: the driver list and each driver's typed params, auth methods and capabilities come
-- from the daemon (rpc.hello), so a new database type appears in the form with no change here. A NEW
-- connection first picks its driver (a canonical lvim-ui.select); an EDIT opens straight on its tabs, with
-- the driver it has. The tabs are Main / Auth / Encryption / Tunnel / Settings — Encryption and Tunnel only
-- where the driver's `caps` say it has TLS or a TCP endpoint an SSH tunnel can front.
--
-- Rows follow the parameter's declared TYPE: an int is a number row, a bool a toggle, a file gets path
-- completion, a secret is masked in the row and in its editor, an AWS profile is picked from the profiles
-- the engine found. Rows that do not apply — another auth method's fields, the inline tunnel's fields while
-- a saved profile is chosen — are HIDDEN rather than shown and ignored.
--
-- Each tab carries its OWN footer band (lvim-ui's per-tab `footer`): TEST this tab's layer, TEST ALL the
-- layers in order (stopping at the first that fails), SAVE, and close. The answer of a test is not a
-- notification that vanishes: it stays on the tab, in its first row, until the tab's fields change.
--
---@module "lvim-db.ui.form"

local config = require("lvim-db.config")
local ui = require("lvim-ui")

local M = {}

-- What the profile row shows when the engine holds no saved tunnel. It is an
-- option rather than an empty select because a select with no options cannot be
-- rendered, and it is checked for by name on save so it can never be stored as
-- the name of a profile.
local NO_PROFILES = "(no saved tunnels)"

-- What an AWS-profile row shows for "none": the parameter is then not stored at all.
local NO_AWS = "(none)"

-- The write policies, in the order a person reads them, and what each one means — shown under the choice,
-- because "confirm" alone does not say WHAT is confirmed.
local POLICIES = { "confirm", "read_only", "open" }
M.ENVS = { "none", "dev", "test", "stage", "prod" }
local POLICY_SAYS = {
    confirm = "writes run; the destructive ones (DROP, a DELETE without WHERE…) ask first",
    read_only = "nothing that changes the database runs — not an INSERT, not a CREATE",
    open = "everything runs, nothing asks — for a scratch database",
}

--- Coerce a value to a display string, treating nil / JSON-null (vim.NIL) as "".
---@param v any
---@return string
local function str(v)
    if v == nil or v == vim.NIL then
        return ""
    end
    return tostring(v)
end

--- A plain string row.
---@param name string
---@param label string
---@param value any
---@return table
local function srow(name, label, value)
    return { type = "string", name = name, label = label, value = str(value) }
end

--- The SSH secret a stored tunnel spec carries, whichever auth method it used.
--- (Seeding this row empty would silently WIPE the secret on the next save.)
---@param tun table?
---@return string
local function tunnel_secret(tun)
    local a = tun and tun.auth or nil
    if not a then
        return ""
    end
    return str(a.passphrase ~= nil and a.passphrase ~= vim.NIL and a.passphrase or a.password)
end

--- The connection spec a set of form values means — a PURE function, so the one
--- rule that cost a person their tunnel can be tested without opening anything.
---
--- `seed` is the spec as stored (empty for a new connection) and is where the
--- answer STARTS: a connection carries fields this form does not show — the
--- write `policy`, `hooks`, a proxy, a tunnel PROFILE — and a spec assembled
--- from the visible rows alone deletes every one of them. (Measured on a real
--- connection: saving it from here dropped `tunnel_profile` and `policy`,
--- leaving it dialling 127.0.0.1 locally, where nothing answers.) What the form
--- owns it overwrites; the rest it carries.
---@param meta table   the driver's declaration (its params)
---@param network boolean  false for a file engine: no TLS, no tunnel
---@param seed table?  the stored spec being edited
---@param result table<string, any>  the live row values
---@return table
function M.spec_of(meta, network, seed, result)
    -- `network` is `true` (TLS and tunnel both), `false` (neither — a file engine) or `{ tls, tunnel }`.
    local has_tls, has_tunnel = network, network
    if type(network) == "table" then
        has_tls, has_tunnel = network.tls == true, network.tunnel == true
    end
    -- Stored params the driver no longer declares are CARRIED: they are not this form's to drop.
    local params = {}
    local declared = {}
    for _, p in ipairs(meta.params) do
        declared[p.key] = true
    end
    if seed and type(seed.params) == "table" then
        for k, v in pairs(seed.params) do
            if not declared[k] and v ~= vim.NIL then
                params[k] = v
            end
        end
    end
    for _, p in ipairs(meta.params) do
        local v = result["p_" .. p.key]
        if v == vim.NIL then
            v = nil
        end
        -- The engine keeps every parameter as TEXT; a typed row hands back a number or a boolean.
        if type(v) == "boolean" then
            v = v and "true" or "false"
        elseif type(v) == "number" then
            v = tostring(math.floor(v) == v and math.floor(v) or v)
        end
        if v and v ~= "" and v ~= NO_AWS then
            params[p.key] = v
        end
    end

    -- A secret typed under a SOURCE is stored as that source's template; a form without source rows (an
    -- older caller, a test) passes the value as it is.
    result = vim.deepcopy(result)
    for _, f in ipairs({ "a_password", "a_token", "k_secret" }) do
        local src = result[f .. "_src"]
        if src then
            result[f] = M.wrap_secret(src, result[f])
        end
    end
    -- Auth: only the selected method's fields.
    local kind = result.a_kind or "none"
    -- Same method as stored: start from the stored auth, so a field the form has no row for (a client key's
    -- `key_password`) survives the save. A changed method starts clean — its fields belong to another kind.
    local sa = seed and type(seed.auth) == "table" and seed.auth or {}
    local auth = sa.kind == kind and vim.deepcopy(sa) or { kind = kind }
    if kind == "password" then
        auth.user, auth.password = result.a_user or "", result.a_password or ""
    elseif kind == "client_cert" then
        auth.cert, auth.key, auth.user = result.a_cert or "", result.a_key or "", result.a_user or ""
    elseif kind == "provider" then
        auth.provider, auth.token, auth.user = result.a_provider or "", result.a_token or "", result.a_user or ""
    elseif kind == "kerberos" then
        auth.principal = (result.a_user and result.a_user ~= "") and result.a_user or nil
    end

    local spec = vim.deepcopy(seed or {})
    spec.params, spec.auth = params, auth
    -- The environment tag: "none" takes it off (the key goes, rather than storing a word that means nothing).
    if result.s_env ~= nil then
        spec.env = (result.s_env ~= "none" and result.s_env ~= "") and result.s_env or nil
    end
    if result.s_policy and result.s_policy ~= "" then
        spec.policy = result.s_policy
    end

    if has_tls then
        local tls = { mode = result.t_mode or "prefer" }
        if result.t_ca and result.t_ca ~= "" then
            tls.ca = result.t_ca
        end
        if result.t_cc and result.t_cc ~= "" then
            tls.client_cert = result.t_cc
        end
        if result.t_ck and result.t_ck ~= "" then
            tls.client_key = result.t_ck
        end
        spec.tls = tls
    end

    if has_tunnel then
        -- The three answers are exclusive, and the engine refuses a spec that
        -- gives two (a tunnel AND a profile), so exactly one of the two fields
        -- survives a save.
        local tmode = result.k_mode or "none"
        spec.tunnel, spec.tunnel_profile = nil, nil
        if tmode == "profile" then
            local chosen = str(result.k_profile)
            if chosen ~= "" and chosen ~= NO_PROFILES then
                spec.tunnel_profile = chosen
            end
        elseif tmode ~= "none" then
            local tauth = { kind = tmode }
            if tmode == "key" then
                tauth.path = result.k_path or ""
                tauth.passphrase = result.k_secret or ""
            else
                tauth.password = result.k_secret or ""
            end
            spec.tunnel = {
                host = result.k_host or "",
                port = tonumber(result.k_port) or 22,
                user = result.k_user or "",
                auth = tauth,
            }
        end
    end

    return spec
end

--- What a parameter's row is, by its declared type.
---@param p table     the driver's ParamSpec: { key, label, type, required, secret, default }
---@param value any   the stored value, or nil
---@param aws string[] the AWS profile names the engine found
---@return table
function M.param_row(p, value, aws)
    local name, label = "p_" .. p.key, p.label .. (p.required and " *" or "")
    local v = value
    if v == nil or v == vim.NIL then
        v = p.default
    end
    -- A declared default of JSON null decodes to vim.NIL: it means "none", and must not be saved as a value.
    if v == vim.NIL then
        v = nil
    end
    local t = p.type or "string"
    if t == "int" then
        return { type = "int", name = name, label = label, value = tonumber(v) or (v and v ~= "" and v) or nil }
    elseif t == "bool" then
        return { type = "bool", name = name, label = label, value = v == true or v == "true" or v == "1" }
    elseif t == "aws_profile" then
        local opts = { NO_AWS }
        for _, n in ipairs(aws or {}) do
            opts[#opts + 1] = n
        end
        -- A stored profile that is no longer in the files is still offered: dropping it from the list
        -- would silently clear it on the next save.
        if v and v ~= "" and not vim.tbl_contains(opts, v) then
            opts[#opts + 1] = v
        end
        return { type = "select", name = name, label = label, value = (v and v ~= "") and v or NO_AWS, options = opts }
    end
    local row = srow(name, label, v)
    if t == "file" then
        row.edit = { completion = "file" }
    end
    row.secret = p.secret == true
    return row
end

--- The parameters a save is missing, by label.
---@param meta table
---@param result table<string, any>
---@return string[]
function M.missing(meta, result)
    local out = {}
    for _, p in ipairs(meta.params) do
        local v = result["p_" .. p.key]
        if p.required and (v == nil or v == vim.NIL or v == "" or v == NO_AWS) and p.type ~= "bool" then
            out[#out + 1] = p.label
        end
    end
    return out
end

--- Whether a name may be saved: free, or the one being edited. A save is an UPSERT in the engine, so a new
--- connection given a taken name silently replaced somebody else's.
---@param name string
---@param editing string?  the name the form was opened on
---@param exists fun(name: string): boolean
---@return boolean ok
---@return string? why
function M.name_free(name, editing, exists)
    if name == editing then
        return true
    end
    if exists(name) then
        return false, ("a connection named '%s' already exists — pick another name"):format(name)
    end
    return true
end

-- Where a secret comes from. The ENGINE resolves the templates (`{{ env … }}`, `{{ cmd … }}`, `{{ vault … }}`);
-- the form only has to say which one is meant, and what the box then holds.
M.SOURCES = { "value", "env", "command", "keyring" }
local SOURCE_TAG = { env = "env", command = "cmd", keyring = "vault" }
local SOURCE_LABEL = {
    value = "Value",
    env = "Variable",
    command = "Command",
    keyring = "Keyring path",
}

--- Split a stored secret into its source and what the box shows: `{{ env "PG" }}` is ("env", "PG"); anything
--- that is not exactly one template is a literal value, shown as it is.
---@param v any
---@return string source
---@return string raw
function M.split_secret(v)
    v = str(v)
    local tag, raw = v:match('^%s*{{%s*(%a+)%s+"(.-)"%s*}}%s*$')
    for src, t in pairs(SOURCE_TAG) do
        if tag == t then
            return src, raw
        end
    end
    return "value", v
end

--- The stored form of a secret typed under `source`.
---@param source string
---@param raw any
---@return string
function M.wrap_secret(source, raw)
    raw = vim.trim(str(raw))
    local tag = SOURCE_TAG[source]
    if raw == "" or not tag then
        return tag and "" or str(raw)
    end
    return ('{{ %s "%s" }}'):format(tag, raw)
end

local HOOK_ON = { pre_connect = true, post_connect = true, pre_disconnect = true, post_disconnect = true }
local HOOK_KIND = { command = true, script = true, inline = true }

--- The hooks a spec carries, as plain tables a form row set can edit — and the ones it must NOT touch: an
--- `on`/`kind` this client does not know (a newer engine's), or an inline body over several lines, which a
--- one-line box would flatten. Those are written back exactly as they came.
---@param hooks any
---@return table[] editable
---@return table[] kept
function M.read_hooks(hooks)
    local out, kept = {}, {}
    -- Each remembers where it stood: the order of hooks is the order they RUN, so a save must not reshuffle
    -- the edited ones behind the kept ones.
    for i, h in ipairs(type(hooks) == "table" and hooks or {}) do
        local known = type(h) == "table"
            and HOOK_ON[h.on]
            and HOOK_KIND[h.kind or "command"]
            and not str(h.source):find("\n")
        if not known then
            kept[#kept + 1] = { at = i, hook = h }
        else
            out[#out + 1] = {
                at = i,
                on = str(h.on) ~= "" and h.on or "pre_connect",
                kind = str(h.kind) ~= "" and h.kind or "command",
                source = str(h.source),
                lang = h.lang ~= vim.NIL and h.lang or nil,
                timeout_ms = h.timeout_ms ~= vim.NIL and h.timeout_ms or nil,
            }
        end
    end
    return out, kept
end

--- The hooks to store: one with nothing to run is dropped (the engine would refuse it); a timeout of 0 or
--- none means the engine's default.
---@param hooks table[]
---@param kept? table[]  the hooks read_hooks set aside, written first and untouched
---@return table[]
function M.write_hooks(hooks, kept)
    local placed = {}
    for _, k in ipairs(kept or {}) do
        placed[#placed + 1] = { at = k.at or 0, hook = vim.deepcopy(k.hook or k) }
    end
    for n, h in ipairs(hooks) do
        if vim.trim(str(h.source)) ~= "" then
            local t = tonumber(h.timeout_ms)
            placed[#placed + 1] = {
                -- A hook added here has no place yet: it goes after every stored one, in the order added.
                at = h.at or (math.huge - (#hooks - n)),
                hook = {
                    on = h.on,
                    kind = h.kind,
                    source = h.source,
                    lang = h.kind == "inline" and (h.lang or "bash") or nil,
                    timeout_ms = (t and t > 0) and t or nil,
                },
            }
        end
    end
    table.sort(placed, function(a, b)
        return a.at < b.at
    end)
    local out = {}
    for _, x in ipairs(placed) do
        out[#out + 1] = x.hook
    end
    return out
end

--- Whether two sets of row values are the same — what decides if closing the form loses anything.
---@param a table<string, any>
---@param b table<string, any>
---@return boolean
function M.unchanged(a, b)
    return vim.deep_equal(a, b)
end

--- Build and open the tabs panel for `meta`, seeded from an existing connection.
---@param meta table
---@param existing table?
---@param aws string[]
---@param prefill table?  a spec read from a pasted URL, for a NEW connection
local function open_tabs(meta, existing, aws, prefill)
    local seed = vim.deepcopy(existing and existing.spec or prefill or {})
    -- A JSON null in a stored spec (a hand edit, another client) decodes to vim.NIL, which is truthy: read
    -- as a value it picked the "profile" tunnel mode for a null profile, or failed to index. Null is absent.
    for _, k in ipairs({ "auth", "tls", "tunnel", "tunnel_profile", "proxy", "proxy_profile", "hooks", "env", "policy" }) do
        if seed[k] == vim.NIL then
            seed[k] = nil
        end
    end
    local sa, stls, stun = seed.auth or {}, seed.tls or {}, seed.tunnel
    local caps = meta.caps or {}
    -- From the driver's capabilities; the old "anything but sqlite/duckdb" rule gave s3, dynamodb and libsql
    -- TLS and tunnel tabs they cannot use. A driver too old to declare caps keeps that rule.
    local file_engine = meta.kind == "sqlite" or meta.kind == "duckdb"
    local has_tls = (meta.caps and caps.tls == true) or (not meta.caps and not file_engine)
    local has_tunnel = (meta.caps and caps.tunnel == true) or (not meta.caps and not file_engine)
    local network = { tls = has_tls, tunnel = has_tunnel }

    ---@type table<string, string> what the last test of each stage said, shown on its tab
    local status = {}
    ---@type table? the ui.tabs handle (captured below)
    local handle
    local function repaint()
        if handle and handle.render then
            handle.render()
        end
    end
    --- The first row of a tab: what its last test said. A function label, so it is read at every paint.
    local function status_row(stage)
        return {
            type = "spacer",
            label = function()
                return status[stage] or ("t tests the " .. stage .. "; T tests every layer in turn")
            end,
        }
    end

    -- Main: the name, the folder, and each declared parameter as its type says.
    local main_rows = {
        status_row("endpoint"),
        srow("__name", "Connection name *", existing and existing.name or ""),
        srow("__group", "Folder (empty = none)", existing and existing.group or ""),
    }
    for _, p in ipairs(meta.params) do
        main_rows[#main_rows + 1] = M.param_row(p, seed.params and seed.params[p.key], aws)
    end

    -- Auth: the method, and only the chosen method's fields.
    local method_opts = {}
    for _, k in ipairs(meta.auth or { "none" }) do
        method_opts[#method_opts + 1] = k
    end
    -- A stored method the driver no longer offers is not kept: it would be saved back and refused.
    local kind = vim.tbl_contains(method_opts, sa.kind) and sa.kind or method_opts[1]
    local auth_kind = {
        type = "select",
        name = "a_kind",
        label = "Method",
        value = kind,
        options = method_opts,
    }
    local function only(...)
        local kinds = { ... }
        return function()
            return not vim.tbl_contains(kinds, auth_kind.value)
        end
    end
    local function hide(row, pred)
        row.hidden = pred
        return row
    end
    local function path(row)
        row.edit = { completion = "file" }
        return row
    end
    --- A secret as TWO rows: where it comes from, and what the box holds under that source — the value itself,
    --- a variable's name, a command line, or a path in the keyring. One box for all four (what this was) did
    --- not say which was expected, and switching source showed one source's text as another's. Each source
    --- keeps its own text, so moving between them loses nothing.
    ---@param name string
    ---@param label string
    ---@param stored any
    ---@param pred fun(): boolean  hidden when
    ---@return table src_row, table value_row
    local function secret_pair(name, label, stored, pred)
        local src, raw = M.split_secret(stored)
        local stash = { [src] = raw }
        local value
        local source = {
            type = "select",
            name = name .. "_src",
            label = label .. " from",
            value = src,
            options = M.SOURCES,
            hidden = pred,
        }
        value = {
            type = "string",
            name = name,
            value = raw,
            secret = src == "value",
            hidden = pred,
            label = function()
                return label .. " — " .. (SOURCE_LABEL[source.value] or "Value")
            end,
        }
        source.run = function(new)
            stash[source._was or src] = value.value
            source._was = new
            value.value = stash[new] or ""
            -- Only the value ITSELF is a secret; a variable's name or a keyring path is what a person checks.
            value.secret = new == "value"
        end
        return source, value
    end
    local pw_src, pw = secret_pair("a_password", "Password", sa.password, only("password"))
    local tok_src, tok = secret_pair("a_token", "Token", sa.token, only("provider"))
    local auth_rows = {
        status_row("auth"),
        auth_kind,
        hide(srow("a_user", "User (Kerberos: principal)", sa.user or sa.principal),
            only("password", "client_cert", "provider", "kerberos")),
        pw_src,
        pw,
        hide(path(srow("a_cert", "Client certificate path", sa.cert)), only("client_cert")),
        hide(path(srow("a_key", "Client key path", sa.key)), only("client_cert")),
        hide(srow("a_provider", "Provider (aws / oauth / oidc)", sa.provider), only("provider")),
        tok_src,
        tok,
    }
    --- The secret row the keyring picker fills: the one the chosen method shows.
    local function keyring_target()
        if auth_kind.value == "provider" then
            return tok_src, tok
        end
        return pw_src, pw
    end

    local tabs = {
        { label = "Main", rows = main_rows, stage = "endpoint" },
        { label = "Auth", rows = auth_rows, stage = "auth" },
    }

    if has_tls then
        tabs[#tabs + 1] = {
            label = "Encryption",
            stage = "tls",
            rows = {
                status_row("tls"),
                {
                    type = "select",
                    name = "t_mode",
                    label = "TLS mode",
                    value = stls.mode or "prefer",
                    options = { "prefer", "require", "verify_ca", "verify_full", "disable" },
                },
                path(srow("t_ca", "CA certificate path (verify modes)", stls.ca)),
                path(srow("t_cc", "TLS client cert (mutual X.509)", stls.client_cert)),
                path(srow("t_ck", "TLS client key", stls.client_key)),
            },
        }
    end

    local ks_src, ks
    if has_tunnel then
        -- The SAVED TUNNELS the engine holds, by name: several connections usually share one.
        local profiles = {}
        for _, pr in ipairs(require("lvim-db").store.list_profiles("tunnel")) do
            profiles[#profiles + 1] = pr.name
        end
        table.sort(profiles)
        local k_mode = {
            type = "select",
            name = "k_mode",
            label = "SSH tunnel",
            value = (seed.tunnel_profile and "profile") or (stun and stun.auth and stun.auth.kind) or "none",
            options = { "none", "profile", "key", "password", "agent" },
        }
        local function when(...)
            local modes = { ... }
            return function()
                return not vim.tbl_contains(modes, k_mode.value)
            end
        end
        local port = stun and stun.port or 22
        ks_src, ks = secret_pair("k_secret", "SSH passphrase / password", tunnel_secret(stun), when("key", "password"))
        tabs[#tabs + 1] = {
            label = "Tunnel",
            stage = "tunnel",
            rows = {
                status_row("tunnel"),
                k_mode,
                hide({
                    type = "select",
                    name = "k_profile",
                    label = "Saved tunnel (profile)",
                    value = str(seed.tunnel_profile) ~= "" and str(seed.tunnel_profile) or (profiles[1] or NO_PROFILES),
                    options = #profiles > 0 and profiles or { NO_PROFILES },
                }, when("profile")),
                hide(srow("k_host", "SSH host", stun and stun.host), when("key", "password", "agent")),
                hide({ type = "int", name = "k_port", label = "SSH port", value = tonumber(port) or 22 },
                    when("key", "password", "agent")),
                hide(srow("k_user", "SSH user", stun and stun.user), when("key", "password", "agent")),
                hide(path(srow("k_path", "SSH private key path", stun and stun.auth and stun.auth.path)), when("key")),
                ks_src,
                ks,
            },
        }
    end

    -- Settings: the write policy, said in words; and what the connection carries that is edited elsewhere —
    -- shown, so a read-only prod connection or a hook that runs on connect is never invisible.
    local s_policy = {
        type = "select",
        name = "s_policy",
        label = "Write policy",
        value = vim.tbl_contains(POLICIES, seed.policy) and seed.policy or "confirm",
        options = POLICIES,
    }
    -- The environment: dev / test / stage / prod, shown next to the name in the tree (PROD in red). Choosing
    -- prod on a connection that writes freely moves it to "confirm" — a choice can still undo that, but the
    -- default for production is to ask.
    local s_env = {
        type = "select",
        name = "s_env",
        label = "Environment",
        value = vim.tbl_contains(M.ENVS, seed.env) and seed.env or "none",
        options = M.ENVS,
        run = function(v)
            if v == "prod" and s_policy.value == "open" then
                s_policy.value = "confirm"
                vim.notify("lvim-db: production — the write policy is now 'confirm'", vim.log.levels.INFO)
            end
        end,
    }
    local settings_rows = {
        s_env,
        s_policy,
        {
            type = "spacer",
            label = function()
                return "  " .. (POLICY_SAYS[s_policy.value] or "")
            end,
        },
        { type = "spacer_line" },
    }
    local proxy = seed.proxy_profile or (seed.proxy and seed.proxy ~= vim.NIL and "inline") or nil
    settings_rows[#settings_rows + 1] = {
        type = "spacer",
        label = proxy and ("Proxy: " .. proxy .. " (kept as it is)") or "Proxy: none",
    }
    tabs[#tabs + 1] = { label = "Settings", rows = settings_rows }

    -- Hooks: what runs around connect and disconnect. Each hook is a block of rows; an empty command drops
    -- it on save, so removing one is clearing its box.
    local hooks, kept_hooks = M.read_hooks(seed.hooks)
    local hooks_tab = { label = "Hooks", rows = {}, hooks = true }
    local function hook_rows()
        local rows = {
            {
                type = "spacer",
                label = #hooks == 0 and "No hooks — a adds one" or "Clear a hook's command to remove it",
            },
        }
        if #kept_hooks > 0 then
            rows[#rows + 1] = {
                type = "spacer",
                label = ("%d more (multi-line or newer kinds) — kept as they are; edit them in lode"):format(#kept_hooks),
            }
        end
        for i, h in ipairs(hooks) do
            local kind = {
                type = "select",
                name = ("h%d_kind"):format(i),
                label = ("Hook %d — kind"):format(i),
                value = h.kind,
                options = { "command", "script", "inline" },
                run = function(v)
                    h.kind = v
                end,
            }
            rows[#rows + 1] = { type = "spacer_line" }
            rows[#rows + 1] = {
                type = "select",
                name = ("h%d_on"):format(i),
                label = ("Hook %d — when"):format(i),
                value = h.on,
                options = { "pre_connect", "post_connect", "pre_disconnect", "post_disconnect" },
                run = function(v)
                    h.on = v
                end,
            }
            rows[#rows + 1] = kind
            rows[#rows + 1] = {
                type = "string",
                name = ("h%d_source"):format(i),
                label = function()
                    return kind.value == "command" and "Command line"
                        or kind.value == "script" and "Script name"
                        or "Inline body (one line; longer ones in lode)"
                end,
                value = h.source,
                run = function(v)
                    h.source = v
                end,
            }
            rows[#rows + 1] = {
                type = "select",
                name = ("h%d_lang"):format(i),
                label = "Language",
                value = h.lang or "bash",
                options = { "bash", "python", "lua" },
                hidden = function()
                    return kind.value ~= "inline"
                end,
                run = function(v)
                    h.lang = v
                end,
            }
            rows[#rows + 1] = {
                type = "int",
                name = ("h%d_timeout"):format(i),
                label = "Timeout ms (0 = default)",
                value = tonumber(h.timeout_ms) or 0,
                run = function(v)
                    h.timeout_ms = v
                end,
            }
            rows[#rows + 1] = {
                type = "spacer",
                label = function()
                    return h.on == "pre_connect" and "  a failure here stops the connect"
                        or "  runs after the fact — a failure is reported, nothing is stopped"
                end,
            }
        end
        return rows
    end
    hooks_tab.rows = hook_rows()
    tabs[#tabs + 1] = hooks_tab

    --- The LIVE row values, keyed by row name — across every tab, not just the focused one.
    ---@return table<string, any>
    local function values()
        local v = {}
        for _, t in ipairs(tabs) do
            for _, r in ipairs(t.rows) do
                if r.name then
                    v[r.name] = r.value
                end
            end
        end
        v.__hooks = vim.deepcopy(hooks)
        return v
    end

    --- Assemble the connection spec (the store template) from the live values.
    ---@return table
    local function build_spec()
        local spec = M.spec_of(meta, network, seed, values())
        spec.hooks = M.write_hooks(hooks, kept_hooks)
        if #spec.hooks == 0 then
            spec.hooks = nil
        end
        if spec.tunnel and spec.tunnel.auth and spec.tunnel.auth.kind == "agent" then
            spec.tunnel.auth = { kind = "agent" }
        end
        return spec
    end

    -- A test's answer stays until a field of ITS tab changes — then it is about values no longer there.
    for _, t in ipairs(tabs) do
        for _, r in ipairs(t.rows) do
            if r.name and t.stage then
                local stage, run = t.stage, r.run
                r.run = function(v)
                    status[stage] = nil
                    if run then
                        run(v)
                    end
                end
            end
        end
    end

    --- Dry-run one layer of the spec in the daemon; the verdict is written on the tab. `done(ok)` follows.
    ---@param stage string
    ---@param done? fun(ok: boolean)
    local function test(stage, done)
        local db = require("lvim-db")
        local spec = build_spec()
        spec.driver = meta.kind
        status[stage] = "… testing " .. stage
        repaint()
        db.test(spec, stage, function(detail, err, ms)
            vim.schedule(function()
                if err then
                    status[stage] = ("✗ %s — %s"):format(stage, tostring(err):gsub("\n", " "))
                else
                    status[stage] = ("✓ %s %d ms — %s"):format(stage, ms or 0, tostring(detail):gsub("\n", " "))
                end
                repaint()
                if done then
                    done(err == nil)
                end
            end)
        end)
    end

    --- Every layer in the order a connect goes through them, stopping at the first that fails — the one
    --- answer that says WHERE a connection breaks.
    local function test_all()
        local v = values()
        local order = { "endpoint" }
        if seed.proxy_profile or (seed.proxy and seed.proxy ~= vim.NIL) then
            order[#order + 1] = "proxy"
        end
        if has_tunnel and (v.k_mode or "none") ~= "none" then
            order[#order + 1] = "tunnel"
        end
        if has_tls then
            order[#order + 1] = "tls"
        end
        order[#order + 1] = "auth"
        local i = 0
        local function step()
            i = i + 1
            local stage = order[i]
            if not stage then
                vim.notify("lvim-db: every layer passed", vim.log.levels.INFO)
                return
            end
            test(stage, function(ok)
                if ok then
                    step()
                else
                    vim.notify(("lvim-db: stopped at %s — see its tab"):format(stage), vim.log.levels.WARN)
                end
            end)
        end
        step()
    end

    --- Write the connection to the store. Returns false (and keeps the panel open) when it cannot.
    ---@return boolean
    local function save()
        local v = values()
        local name = vim.trim(str(v.__name))
        if name == "" then
            vim.notify("lvim-db: a connection name is required", vim.log.levels.WARN)
            return false
        end
        local missing = M.missing(meta, v)
        if #missing > 0 then
            vim.notify("lvim-db: still needed — " .. table.concat(missing, ", "), vim.log.levels.WARN)
            return false
        end
        local store = require("lvim-db").store
        local old_name = existing and existing.name or nil
        local free, why = M.name_free(name, old_name, function(n)
            return store.get_connection(n) ~= nil
        end)
        if not free then
            vim.notify("lvim-db: " .. why, vim.log.levels.WARN)
            return false
        end
        local spec = build_spec()
        if (v.k_mode or "none") == "profile" and not spec.tunnel_profile then
            vim.notify(
                "lvim-db: this connection says it tunnels through a saved profile, but none is chosen "
                    .. "— pick one, or set the tunnel to none",
                vim.log.levels.WARN
            )
            return false
        end
        -- A RENAME moves the connection and everything filed under its name in one engine call; saving under
        -- the new name and leaving the old one made a duplicate and orphaned the saved queries.
        -- The spec is saved under the name it HAS first, and renamed after: a save that failed after a rename
        -- that worked left the form pointing at a name that no longer existed, and every retry was refused as
        -- "already exists".
        local renaming = old_name and old_name ~= name
        local save_as = renaming and old_name or name
        local group = vim.trim(str(v.__group))
        local was = existing and str(existing.group) or ""
        local group_arg = nil
        if group ~= was then
            group_arg = group ~= "" and group or false
        end
        if not store.save_connection(save_as, meta.kind, spec, group_arg) then
            vim.notify(
                ("lvim-db: could not save '%s' — the store is %s"):format(
                    name,
                    store.available() and "reachable but rejected the write" or "unavailable (sqlite.lua missing?)"
                ),
                vim.log.levels.ERROR
            )
            return false
        end
        local drawer = require("lvim-db.ui.drawer")
        if renaming then
            -- The RENAME moves the connection and everything filed under its name in one engine call.
            local ok, rerr = store.rename_connection(old_name, name)
            if not ok then
                drawer.reload()
                vim.notify(
                    ("lvim-db: saved '%s', but could not rename it to '%s' — %s"):format(old_name, name, rerr or "?"),
                    vim.log.levels.ERROR
                )
                return false
            end
            drawer.rename(old_name, name)
            existing.name = name
        end
        -- Encrypted means TLS, a tunnel of either kind, or a proxy profile that carries one; a file engine
        -- has no link to encrypt and gets no verdict.
        if not (has_tls or has_tunnel) then
            vim.notify(("lvim-db: saved '%s'"):format(name), vim.log.levels.INFO)
        else
            local enc = (spec.tls and spec.tls.mode ~= "disable") or spec.tunnel ~= nil or spec.tunnel_profile ~= nil
            vim.notify(
                ("lvim-db: saved '%s' (%s)"):format(name, enc and "encrypted" or "PLAINTEXT — no TLS/tunnel"),
                enc and vim.log.levels.INFO or vim.log.levels.WARN
            )
        end
        drawer.reload()
        -- A live connection still runs on the spec it was opened with; say so, and offer to reopen it.
        if old_name and drawer.live_conn(name) then
            vim.schedule(function()
                ui.confirm({
                    title = "Reconnect",
                    message = ("'%s' is connected with the old settings. Reconnect now?"):format(name),
                    callback = function(yes)
                        if yes then
                            drawer.reconnect(name)
                        end
                    end,
                })
            end)
        end
        return true
    end

    --- Store the Auth secret (password, or the provider token) in the lvim-keyring wallet under
    --- `db/<connection-name>`, then rewrite that field to `{{ vault "db/<name>" }}` — so the secret lives
    --- ENCRYPTED in the wallet and the store keeps only the template.
    local function store_in_keyring()
        local v = values()
        local name = vim.trim(str(v.__name))
        if name == "" then
            vim.notify("lvim-db: enter a connection name first (it is the wallet key)", vim.log.levels.WARN)
            return
        end
        local field = (v.a_kind == "provider") and "a_token" or "a_password"
        local secret_value = str(v[field])
        if secret_value == "" then
            vim.notify("lvim-db: no value in the Auth field to store", vim.log.levels.WARN)
            return
        end
        if (v[field .. "_src"] or "value") ~= "value" or secret_value:match("^%s*{{") then
            vim.notify("lvim-db: the field is already a {{ … }} template", vim.log.levels.INFO)
            return
        end
        local ok_kr, kr = pcall(require, "lvim-keyring")
        if not ok_kr then
            vim.notify("lvim-db: lvim-keyring is not installed", vim.log.levels.WARN)
            return
        end
        local vault_name = "db/" .. name
        kr.ensure_unlocked(function(unlocked, uerr)
            if not unlocked then
                if uerr and uerr ~= "" then
                    vim.notify("lvim-db: " .. uerr, vim.log.levels.WARN)
                end
                return
            end
            kr.set(vault_name, secret_value, nil, function(sok, serr)
                if not sok then
                    vim.notify("lvim-db: keyring — " .. (serr or "store failed"), vim.log.levels.WARN)
                    return
                end
                local template = ('{{ vault "%s" }}'):format(vault_name)
                local src_row, value_row = keyring_target()
                src_row.run("keyring")
                src_row.value = "keyring"
                value_row.value = vault_name
                repaint()
                vim.notify(("lvim-db: stored in the keyring — field set to %s"):format(template), vim.log.levels.INFO)
            end)
        end)
    end

    --- Pick an entry of the lvim-keyring wallet for the shown secret: the source becomes Keyring and the box
    --- its path. Names only ever cross — `list` never returns a value.
    local function pick_keyring()
        local kr = require("lvim-keyring")
        kr.list(function(entries, err)
            vim.schedule(function()
                if err or not entries or #entries == 0 then
                    vim.notify("lvim-db: the wallet " .. (err and ("— " .. err) or "is empty"), vim.log.levels.WARN)
                    return
                end
                local items = {}
                for _, e in ipairs(entries) do
                    items[#items + 1] = { label = e.name or tostring(e), name = e.name or tostring(e) }
                end
                ui.select({
                    title = "Keyring entry",
                    items = items,
                    callback = function(ok, idx)
                        if not ok then
                            return
                        end
                        local src, value = keyring_target()
                        src.run("keyring")
                        src.value = "keyring"
                        value.value = items[idx].name
                        status.auth = nil
                        repaint()
                    end,
                })
            end)
        end)
    end

    local guarded_close
    ---@type table<string, any>? the values the panel opened with — what "unsaved" is measured against
    local opened
    local saved = false

    --- Close the panel; ask first when a field differs from what it opened with and nothing was saved.
    ---@param st table  the frame state
    guarded_close = function(st)
        local function shut()
            if st and st.close then
                st.close()
            elseif handle and handle.close then
                handle.close()
            end
        end
        if saved or not opened or M.unchanged(opened, values()) then
            shut()
            return
        end
        ui.confirm({
            title = "Unsaved changes",
            message = "Close the form and lose the changes?",
            callback = function(yes)
                if yes then
                    shut()
                end
            end,
        })
    end

    -- Per-tab footer band. The defaults are PLAIN LETTERS, like every other lvim-tech panel footer: the panel
    -- is modal and its body binds only j/k, <CR>, ←/→ and ⌫, so letters are free.
    local fk = config.keys.form
    for _, t in ipairs(tabs) do
        local footer = {}
        if fk.test and t.stage then
            local test_label = t.stage == "endpoint" and ((has_tls or has_tunnel) and "test endpoint" or "test file")
                or ("test " .. t.stage)
            footer[#footer + 1] = {
                key = fk.test,
                label = test_label,
                run = function()
                    test(t.stage)
                end,
            }
        end
        if fk.test_all then
            footer[#footer + 1] = { key = fk.test_all, label = "test all", run = test_all }
        end
        if t.hooks and fk.add_hook then
            footer[#footer + 1] = {
                key = fk.add_hook,
                label = "add hook",
                run = function()
                    hooks[#hooks + 1] = { on = "pre_connect", kind = "command", source = "" }
                    t.rows = hook_rows()
                    if handle and handle.recalc then
                        handle.recalc()
                    end
                end,
            }
        end
        if fk.save then
            footer[#footer + 1] = {
                key = fk.save,
                label = "save",
                run = function(st)
                    if save() then
                        saved = true
                        st.close()
                    end
                end,
            }
        end
        if t.stage == "auth" and fk.keyring and pcall(require, "lvim-keyring") then
            footer[#footer + 1] = { key = fk.keyring, label = "store in keyring", run = store_in_keyring }
        end
        if t.stage == "auth" and fk.pick_keyring and pcall(require, "lvim-keyring") then
            footer[#footer + 1] = { key = fk.pick_keyring, label = "pick from keyring", run = pick_keyring }
        end
        if fk.close then
            footer[#footer + 1] = { key = fk.close, label = "close", run = guarded_close }
        end
        t.footer = footer
    end

    handle = ui.tabs({
        title = existing and ("Edit connection: " .. existing.name)
            or ("New connection: " .. (meta.display or meta.kind)),
        title_pos = "center",
        tabs = tabs,
        layout = "float",
        -- The frame's own close keys would shut the panel with whatever was typed still in it. Closing goes
        -- through `guarded_close` instead, which asks first when something changed.
        close_keys = {},
        keymaps = { { key = "<Esc>", run = guarded_close } },
    })
    opened = values()
end

--- The AWS profile names the engine finds in ~/.aws, for an `aws_profile` row; `cb(names)`.
---@param meta table
---@param cb fun(names: string[])
local function aws_profiles(meta, cb)
    local wants = false
    for _, p in ipairs(meta.params) do
        wants = wants or p.type == "aws_profile"
    end
    if not wants then
        cb({})
        return
    end
    require("lvim-db.daemon").request("access.list", vim.empty_dict(), function(res)
        local names = {}
        for _, x in ipairs(type(res) == "table" and res.profiles or {}) do
            names[#names + 1] = x.name
        end
        vim.schedule(function()
            cb(names)
        end)
    end)
end

--- Ask for a connection URL, have the engine read it (`conn.parse_url`), and open a NEW connection's form
--- filled in from it. Nothing is saved until the form is.
---@param drivers table[]
function M.from_url(drivers)
    ui.input({
        title = "Connection URL",
        default = "",
        callback = function(ok, url)
            if not ok or not url or vim.trim(url) == "" then
                return
            end
            require("lvim-db.daemon").request("conn.parse_url", { url = url }, function(res, err)
                vim.schedule(function()
                    if err or type(res) ~= "table" then
                        vim.notify("lvim-db: " .. tostring(err or "the URL could not be read"), vim.log.levels.WARN)
                        return
                    end
                    local meta
                    for _, d in ipairs(drivers) do
                        if d.kind == res.driver then
                            meta = d
                        end
                    end
                    if not meta then
                        vim.notify(("lvim-db: this engine has no '%s' driver"):format(res.driver), vim.log.levels.WARN)
                        return
                    end
                    for _, n in ipairs(res.notes or {}) do
                        vim.notify("lvim-db: " .. n, vim.log.levels.INFO)
                    end
                    if res.has_password then
                        vim.notify(
                            "lvim-db: the URL carried a password — K on the Auth tab moves it into the wallet",
                            vim.log.levels.WARN
                        )
                    end
                    aws_profiles(meta, function(aws)
                        open_tabs(meta, nil, aws, res.spec)
                    end)
                end)
            end)
        end,
    })
end

--- Open the connection form. With `edit_name`, seed from that saved connection and open its tabs straight
--- away — the driver is the one it has, so it is not asked again (asking let an edit change it, and carry an
--- auth method the new driver did not have).
---@param edit_name string?
function M.open(edit_name)
    local db = require("lvim-db")
    db.drivers(function(drivers, err)
        -- On a cold daemon this callback runs inside the reply's dispatch, where the store's synchronous
        -- calls are refused; the rest runs on the next tick, outside it.
        vim.schedule(function()
            M._open_with(drivers, err, edit_name)
        end)
    end)
end

---@private
function M._open_with(drivers, err, edit_name)
    local db = require("lvim-db")
    do
        if err or not drivers or #drivers == 0 then
            vim.notify("lvim-db: backend unavailable — cannot add a connection", vim.log.levels.ERROR)
            return
        end
        local existing = edit_name and db.store.get_connection(edit_name) or nil
        if edit_name and not existing then
            vim.notify(("lvim-db: no saved connection '%s'"):format(edit_name), vim.log.levels.WARN)
            return
        end
        if existing then
            for _, d in ipairs(drivers) do
                if d.kind == existing.driver then
                    aws_profiles(d, function(aws)
                        open_tabs(d, existing, aws)
                    end)
                    return
                end
            end
            vim.notify(("lvim-db: this engine has no '%s' driver"):format(existing.driver), vim.log.levels.ERROR)
            return
        end
        local items = {}
        if require("lvim-db.proto").has(30) then
            items[1] = { label = "From a URL… (postgres://, mysql://, JDBC, …)", url = true }
        end
        for _, d in ipairs(drivers) do
            items[#items + 1] = { label = d.display or d.kind, meta = d }
        end
        ui.select({
            title = "New connection — driver",
            items = items,
            callback = function(confirmed, idx)
                if not confirmed then
                    return
                end
                if items[idx].url then
                    M.from_url(drivers)
                    return
                end
                local meta = items[idx].meta
                aws_profiles(meta, function(aws)
                    open_tabs(meta, nil, aws)
                end)
            end,
        })
    end
end

return M
