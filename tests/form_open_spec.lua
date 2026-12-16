-- The connection form OPENS, on a real engine: an edit goes straight to its tabs (no driver picker), the
-- rows are built from the driver's declaration and carry the stored values.
--
-- Skipped without a built engine (`$LODE_DAEMON`), like the other engine specs.

local DAEMON = vim.env.LODE_DAEMON
if not DAEMON or DAEMON == "" or vim.fn.executable(DAEMON) ~= 1 then
    skip("the form-open specs", "$LODE_DAEMON does not name a built loded")
    return
end

package.loaded["lvim-db.daemon"] = nil
require("lvim-db.config").daemon_path = DAEMON
local db = require("lvim-db")
-- The store picks its backend ONCE per session, and the specs before this one ran with no engine.
package.loaded["lvim-db.store"] = nil
db.store = require("lvim-db.store")
local form = require("lvim-db.ui.form")

local ready = false
db.drivers(function()
    ready = true
end)
vim.wait(10000, function()
    return ready
end, 20)

describe("the connection form, opened")

it("opens an edit straight on its tabs, with its values", function()
    local file = vim.fn.tempname() .. ".sqlite"
    truthy(db.store.save_connection("form-open", "sqlite", {
        params = { file = file },
        auth = { kind = "none" },
    }), "the fixture connection was saved")
    local before = #vim.api.nvim_list_wins()
    form.open("form-open")
    vim.wait(5000, function()
        return #vim.api.nvim_list_wins() > before
    end, 20)
    local text = {}
    for _, w in ipairs(vim.api.nvim_list_wins()) do
        local b = vim.api.nvim_win_get_buf(w)
        vim.list_extend(text, vim.api.nvim_buf_get_lines(b, 0, -1, false))
    end
    local all = table.concat(text, "\n")
    truthy(#vim.api.nvim_list_wins() > before, "a window opened")
    truthy(all:find("form-open", 1, true) ~= nil, "the form shows the connection's name")
    truthy(all:find(file, 1, true) ~= nil, "and its file parameter")
    -- Close what opened.
    for _, w in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_is_valid(w) and vim.api.nvim_win_get_config(w).relative ~= "" then
            pcall(vim.api.nvim_win_close, w, true)
        end
    end
    db.store.remove_connection("form-open")
end)

it("opens a network connection with every tab, the password kept off the screen", function()
    truthy(db.store.save_connection("form-open-pg", "postgres", {
        params = { host = "db.example", port = "5432", database = "app" },
        auth = { kind = "password", user = "ann", password = "hunter2" },
        hooks = { { on = "pre_connect", kind = "command", source = "vpn up" } },
    }), "the fixture connection was saved")
    local before = #vim.api.nvim_list_wins()
    form.open("form-open-pg")
    vim.wait(5000, function()
        return #vim.api.nvim_list_wins() > before
    end, 20)
    local text = {}
    for _, w in ipairs(vim.api.nvim_list_wins()) do
        vim.list_extend(text, vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, -1, false))
    end
    local all = table.concat(text, "\n")
    truthy(all:find("db.example", 1, true) ~= nil, "the host is shown")
    truthy(all:find("Hooks", 1, true) ~= nil, "there is a Hooks tab")
    truthy(all:find("Tunnel", 1, true) ~= nil, "and a Tunnel tab")
    eq(nil, all:find("hunter2", 1, true), "the password is never on the screen")
    for _, w in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_is_valid(w) and vim.api.nvim_win_get_config(w).relative ~= "" then
            pcall(vim.api.nvim_win_close, w, true)
        end
    end
    db.store.remove_connection("form-open-pg")
end)

it("refuses to open an edit of a connection that is not there", function()
    local before = #vim.api.nvim_list_wins()
    form.open("no-such-connection")
    vim.wait(300)
    eq(before, #vim.api.nvim_list_wins())
end)

it("reads a pasted URL in the engine", function()
    local res, err
    require("lvim-db.daemon").request("conn.parse_url", { url = "postgres://ann:x@h:6432/app?sslmode=require" },
        function(r, e)
            res, err = r, e or false
        end)
    vim.wait(5000, function()
        return err ~= nil
    end, 20)
    eq(false, err)
    eq("postgres", res.driver)
    eq("6432", res.spec.params.port)
    eq("require", res.spec.tls.mode)
    eq(true, res.has_password)
end)
