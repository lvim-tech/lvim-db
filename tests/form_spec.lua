-- The connection form may only change what it SHOWS.
--
-- A connection carries fields this form has no row for — the write `policy`, the
-- `hooks`, a proxy, and a tunnel PROFILE (a saved SSH tunnel the engine holds by
-- name, which several connections share). A spec rebuilt from the visible rows
-- alone deleted every one of them: saving a tunnelled connection from here left
-- it dialling 127.0.0.1 locally, where nothing answers.

local form = require("lvim-db.ui.form")

local META = {
    kind = "redis",
    params = {
        { key = "host", label = "Host" },
        { key = "port", label = "Port" },
    },
}

--- The row values a person would have in front of them for `seed`.
local function values(over)
    return vim.tbl_extend("force", {
        p_host = "127.0.0.1",
        p_port = "6380",
        a_kind = "password",
        a_user = "someone",
        a_password = "{{ vault \"db/redis\" }}",
        t_mode = "verify_ca",
        t_ca = "/home/x/.config/ca.pem",
        k_mode = "profile",
        k_profile = "neterra",
    }, over or {})
end

local SEED = {
    params = { host = "127.0.0.1", port = "6380" },
    auth = { kind = "password", user = "someone", password = "{{ vault \"db/redis\" }}" },
    tls = { mode = "verify_ca", ca = "/home/x/.config/ca.pem" },
    tunnel_profile = "neterra",
    policy = "confirm",
    hooks = {},
}

describe("the connection form keeps what it does not show")

it("carries the policy and the hooks through an edit", function()
    local spec = form.spec_of(META, true, SEED, values())
    eq("confirm", spec.policy, "the write policy")
    eq({}, spec.hooks, "the hooks")
end)

it("keeps the saved tunnel profile", function()
    local spec = form.spec_of(META, true, SEED, values())
    eq("neterra", spec.tunnel_profile)
    truthy(spec.tunnel == nil, "a profile and an inline tunnel are never both set")
end)

it("replaces the profile when an inline tunnel is chosen instead", function()
    local spec = form.spec_of(
        META,
        true,
        SEED,
        values({ k_mode = "key", k_host = "h", k_user = "u", k_port = "22", k_path = "/k" })
    )
    truthy(spec.tunnel_profile == nil, "the profile is gone")
    eq("h", spec.tunnel.host)
    eq("key", spec.tunnel.auth.kind)
end)

it("stores no profile when there is none to choose", function()
    local spec = form.spec_of(META, true, SEED, values({ k_profile = "(no saved tunnels)" }))
    truthy(spec.tunnel_profile == nil, "the placeholder is not the name of a profile")
end)

it("drops the tunnel entirely when the answer is none", function()
    local spec = form.spec_of(META, true, SEED, values({ k_mode = "none" }))
    truthy(spec.tunnel_profile == nil and spec.tunnel == nil)
end)

it("still writes what the form DOES own", function()
    local spec = form.spec_of(META, true, SEED, values({ p_port = "6381", t_mode = "require", t_ca = "" }))
    eq("6381", spec.params.port)
    eq("require", spec.tls.mode)
    truthy(spec.tls.ca == nil, "an emptied CA box clears the CA rather than keeping the seed's")
end)

it("a file engine gets no TLS and no tunnel at all", function()
    local spec = form.spec_of({ kind = "sqlite", params = { { key = "file" } } }, false, nil, { p_file = "/tmp/a.db" })
    truthy(spec.tls == nil and spec.tunnel == nil, "a file has no network to secure")
    eq("/tmp/a.db", spec.params.file)
end)

describe("the connection form v2")

it("draws each parameter as its declared type", function()
    local int = form.param_row({ key = "port", label = "Port", type = "int", default = "5432" }, nil, {})
    eq("int", int.type)
    eq(5432, int.value)
    local bool = form.param_row({ key = "ro", label = "RO", type = "bool" }, "true", {})
    eq("bool", bool.type)
    eq(true, bool.value)
    local file = form.param_row({ key = "file", label = "File", type = "file" }, "/x.db", {})
    eq("file", file.edit.completion)
    local pw = form.param_row({ key = "key", label = "Key", type = "string", secret = true }, "s3cr3t", {})
    eq(true, pw.secret)
    local aws = form.param_row({ key = "aws_profile", label = "Profile", type = "aws_profile" }, "gone", { "dev" })
    eq("select", aws.type)
    eq("gone", aws.value, "a stored profile that is no longer in the files is kept")
    truthy(vim.tbl_contains(aws.options, "dev"))
end)

it("stores typed values as the text the engine keeps", function()
    local meta = { kind = "pg", params = { { key = "port", label = "Port" }, { key = "ro", label = "RO" } } }
    local spec = form.spec_of(meta, false, {}, { p_port = 5432, p_ro = false })
    eq("5432", spec.params.port)
    eq("false", spec.params.ro)
end)

it("writes the policy only when the form has it, and TLS without a tunnel", function()
    local spec = form.spec_of(META, { tls = true, tunnel = false }, SEED, values({ s_policy = "read_only" }))
    eq("read_only", spec.policy)
    eq("verify_ca", spec.tls.mode)
    eq("neterra", spec.tunnel_profile, "a driver with no tunnel tab keeps what the seed had")
end)

it("names the required parameters that are still empty", function()
    local meta = { params = { { key = "host", label = "Host", required = true }, { key = "db", label = "Db" } } }
    eq({ "Host" }, form.missing(meta, { p_host = "" }))
    eq({}, form.missing(meta, { p_host = "h" }))
end)

it("refuses a name another connection has, but not its own", function()
    local taken = function(n)
        return n == "prod"
    end
    eq(true, (form.name_free("prod", "prod", taken)))
    eq(false, (form.name_free("prod", nil, taken)), "a new connection may not take it")
    eq(false, (form.name_free("prod", "dev", taken)), "nor may a rename")
    eq(true, (form.name_free("stage", "dev", taken)))
end)

it("reads a secret's source back out of its template, and writes it again", function()
    eq({ "env", "PGPASSWORD" }, { form.split_secret('{{ env "PGPASSWORD" }}') })
    eq({ "keyring", "db/prod" }, { form.split_secret('{{ vault "db/prod" }}') })
    eq({ "command", "aws rds token" }, { form.split_secret('{{ cmd "aws rds token" }}') })
    eq({ "value", "hunter2" }, { form.split_secret("hunter2") })
    eq({ "value", 'a{{ env "X" }}' }, { form.split_secret('a{{ env "X" }}') }, "not one whole template: a literal")
    eq('{{ env "PG" }}', form.wrap_secret("env", " PG "))
    eq("", form.wrap_secret("keyring", ""), "an empty keyring box saves nothing, not {{ vault \"\" }}")
    eq("p w", form.wrap_secret("value", "p w"))
end)

it("stores a secret under the source it was typed under", function()
    local meta = { kind = "pg", params = {}, auth = { "password" } }
    local spec = form.spec_of(meta, false, {}, { a_kind = "password", a_password = "PG", a_password_src = "env" })
    eq('{{ env "PG" }}', spec.auth.password)
end)

it("edits the hooks it knows and keeps the rest exactly", function()
    local stored = {
        { on = "pre_connect", kind = "command", source = "vpn up", timeout_ms = 5000 },
        { on = "post_connect", kind = "inline", lang = "bash", source = "a\nb" },
        { on = "on_tuesday", kind = "command", source = "x" },
    }
    local edit, kept = form.read_hooks(stored)
    eq(1, #edit)
    eq(2, #kept, "a multi-line body and an unknown event are not edited here")
    edit[1].source = "vpn up --fast"
    edit[2] = { on = "pre_disconnect", kind = "command", source = "" }
    local out = form.write_hooks(edit, kept)
    eq(3, #out, "the cleared hook is dropped, the kept ones stay")
    eq("vpn up --fast", out[1].source, "in the order they were stored: the order they run")
    eq(5000, out[1].timeout_ms)
    eq("a\nb", out[2].source)
    eq("on_tuesday", out[3].on)
end)

it("writes the environment tag, and takes it off for none", function()
    local meta = { kind = "pg", params = {} }
    eq("prod", form.spec_of(meta, false, {}, { s_env = "prod" }).env)
    eq(nil, form.spec_of(meta, false, { env = "dev" }, { s_env = "none" }).env)
    eq("dev", form.spec_of(meta, false, { env = "dev" }, {}).env, "a form without the row keeps it")
end)

it("carries what the form has no row for", function()
    local meta = { kind = "pg", params = { { key = "host", label = "Host" } } }
    local seed = {
        params = { host = "old", legacy_opt = "1" },
        auth = { kind = "client_cert", cert = "/c", key = "/k", key_password = "kp" },
    }
    local spec = form.spec_of(meta, false, seed, { p_host = "new", a_kind = "client_cert", a_cert = "/c2", a_key = "/k" })
    eq("new", spec.params.host)
    eq("1", spec.params.legacy_opt, "a param the driver no longer declares is kept")
    eq("kp", spec.auth.key_password, "a field the form does not show is kept")
    eq("/c2", spec.auth.cert)
    local other = form.spec_of(meta, false, seed, { a_kind = "password", a_user = "u", a_password = "p" })
    eq(nil, other.auth.key_password, "a changed method starts clean")
end)

it("never saves a null default as a value", function()
    local row = form.param_row({ key = "aws_profile", label = "P", type = "aws_profile", default = vim.NIL }, nil, {})
    eq("(none)", row.value)
    local int = form.param_row({ key = "n", label = "N", type = "int", default = vim.NIL }, nil, {})
    eq(nil, int.value)
    local meta = { kind = "x", params = { { key = "n", label = "N" } } }
    eq(nil, form.spec_of(meta, false, {}, { p_n = vim.NIL }).params.n)
end)
