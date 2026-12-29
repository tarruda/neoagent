local assert = require("luassert")
local Applet = require("applet")

describe("Pane buffer surfaces input", function()
  local fixture = require("tests.helpers.pane_ui")()
  local surface = fixture.surface
  local lines = fixture.lines
  local image_backend = fixture.image_backend
  local mapping = fixture.mapping
  local pane = fixture.pane
  local ui = fixture.ui
  local widgets = fixture.widgets
  local get_extmarks = fixture.get_extmarks

  it("routes dialog quick keys throughout the modal surface", function()
    ---@type Applet.ActionEvent<Applet.Pane>?
    local chosen
    local value = pane({
      key = "dialog-quick-keys",
      handlers = {
        choose = function(event) chosen = event.payload.id end,
      },
    })
    local host, window = surface("applet-dialog-quick-keys", true)
    value:_connect(host)
    value:update(widgets.dialog({
      key = "confirm",
      title = "Confirm action",
      body = "Choose an answer.",
      actions = {
        {
          key = "yes",
          label = "Yes",
          action = ui.action("choose", { id = "yes" }),
          quick_keys = { "y" },
        },
        {
          key = "no",
          label = "No",
          action = ui.action("choose", { id = "no" }),
          quick_keys = { "n" },
        },
      },
    }))
    value:flush()

    vim.api.nvim_win_set_cursor(window(), { 2, 0 })
    assert.is_nil(require("applet.pane.input").focus_target(value))
    local quick_key = mapping(host.buffer, "n", "y")
    assert.is_function(assert(quick_key).callback)
    assert(assert(quick_key).callback)()
    assert.are.equal("yes", chosen)
  end)

  it("keeps editable lines under Neovim and dispatches declared text changes", function()
    local changes = {}
    local value = pane({
      key = "editable",
      buffer_mode = "editable",
      handlers = {
        changed = function(event) changes[#changes + 1] = event.pane:text() end,
        submit = function(event) changes[#changes + 1] = "submit:" .. event.pane:text() end,
      },
    })
    local host, window = surface("applet-editable")
    value:_connect(host)
    assert.is_true(value:replace_text("draft", nil, 0))
    value:update({
      root = ui.scope({
        key = "input:scope",
        bindings = {
          {
            mode = "i",
            lhs = "<C-s>",
            action = ui.action("submit"),
          },
        },
        child = ui.virtual({
          key = "prompt",
          placement = "below-end",
          lines = { { { text = "Ask", style = "Comment" } } },
        }),
      }),
      edit = { on_change = ui.action("changed") },
    })
    value:flush()
    assert.is_true(vim.bo[host.buffer].modifiable)
    assert.is_false(vim.bo[host.buffer].readonly)
    assert.is_true(value:replace_text("one\ntwo", { 2, 1 }, 1))
    assert.is_false(value:replace_text("ignored", nil, 1))
    assert.are.equal("one\ntwo", value:text())
    assert.are.same({ 2, 1 }, vim.api.nvim_win_get_cursor(window()))
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = host.buffer })
    assert.are.same({}, changes)
    vim.api.nvim_buf_set_text(host.buffer, 1, 3, 1, 3, { "!" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = host.buffer })
    assert.are.same({ "one\ntwo!" }, changes)
    assert.is_truthy(mapping(host.buffer, "i", "<C-S>"))
    assert.is_true(require("applet.pane.input").dispatch(value, "i", "<C-s>"))
    assert.are.same({ "one\ntwo!", "submit:one\ntwo!" }, changes)
    local virtuals = get_extmarks(
      host.buffer, value.virtual_namespace, 0, -1, { details = true })
    assert.are.equal("Ask", assert(assert(virtuals[1])[4].virt_lines)[1][1][1])
  end)

  it("keeps directly supplied content when state has no renderer", function()
    local value = pane({ key = "direct-content" })
    local host = surface("applet-direct-content")
    value:_connect(host)
    value:update(ui.text({ key = "content", text = "committed" }))
    assert.is_true((value:flush()))
    local committed = value.layout
    value:set_state({ text = "unrendered" })
    local updated, err = value:flush()
    assert.is_nil(updated)
    assert.are.equal("render", assert(err).phase)
    assert.matches("Pane has no render function", assert(err).message)
    assert.are.equal(committed, value.layout)
    assert.are.same({ "committed" }, lines(host.buffer))
    value:update(ui.text({ key = "content", text = "recovered" }))
    assert.is_true((value:flush()))
    assert.are.same({ "recovered" }, lines(host.buffer))
  end)

  it("reports commit observer errors without discarding native content", function()
    ---@type Applet.PaneError[]
    local errors = {}
    local commits = 0
    local value = pane({ key = "commit-observer", on_error = function(err) errors[#errors + 1] = err end })
    local host = surface("applet-commit-observer")
    host.on_commit = function()
      commits = commits + 1
      if commits == 1 then error("observer failed") end
    end
    value:_connect(host)
    value:update(ui.text({ key = "content", text = "committed" }))
    assert.is_true((value:flush()))
    assert.are.same({ "committed" }, lines(host.buffer))
    assert.are.equal("surface", assert(errors[1]).phase)
    assert.matches("observer failed", assert(errors[1]).message)
    value:update(ui.text({ key = "content", text = "next" }))
    assert.is_true((value:flush()))
    assert.are.equal(2, commits)
    assert.are.equal(1, #errors)
    assert.are.same({ "next" }, lines(host.buffer))
  end)

  it("honors nested and modal scope precedence", function()
    local actions = {}
    local value = pane({
      key = "scope-precedence",
      theme = { groups = {} },
      handlers = {
        root = function() actions[#actions + 1] = "root" end,
        inner = function() actions[#actions + 1] = "inner" end,
      },
    })
    local host = surface("applet-scope-precedence")
    value:_connect(host)
    value:update(ui.scope({
      key = "root",
      modal = true,
      bindings = { { lhs = "x", action = ui.action("root") } },
      child = ui.scope({
        key = "inner",
        bindings = { { lhs = "x", action = ui.action("inner") } },
        child = ui.text({ key = "text", text = "inside" }),
      }),
    }))
    value:flush()
    assert.is_true(require("applet.pane.input").dispatch(value, "n", "x"))
    assert.are.same({ "root" }, actions)
    value:update(ui.scope({
      key = "outer",
      bindings = { { lhs = "o", action = ui.action("root") } },
      child = ui.scope({
        key = "inner-two",
        bindings = { { lhs = "o", action = ui.action("inner") } },
        child = ui.text({ key = "text-two", text = "inside" }),
      }),
    }))
    value:flush()
    assert.is_true(require("applet.pane.input").dispatch(value, "n", "o"))
    assert.are.same({ "root", "inner" }, actions)
    local installed = mapping(host.buffer, "n", "o")
    assert.is_function(assert(installed).callback)
    assert(assert(installed).callback)()
    assert.are.same({ "root", "inner", "inner" }, actions)
  end)

  it("ignores interaction when a Surface window displays another buffer", function()
    local invoked = false
    local value = pane({
      key = "surface-buffer-boundary",
      handlers = {
        invoke = function() invoked = true end,
      },
    })
    local host, window = surface("surface-buffer-boundary")
    value:_connect(host)
    value:update(ui.scope({
      key = "scope",
      bindings = { { lhs = "x", action = ui.action("invoke") } },
      child = ui.target({
        key = "target",
        child = ui.text({ key = "text", text = "content" }),
      }),
    }))
    value:flush()
    local replacement = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_win_set_buf(window(), replacement)
    local input = require("applet.pane.input")
    assert.is_false(input.dispatch(value, "n", "x"))
    assert.is_false(input.apply_target_intent(value, { key = "select", select = "target" }))
    assert.is_false(invoked)
    vim.api.nvim_win_set_buf(window(), host.buffer)
    vim.api.nvim_buf_delete(replacement, { force = true })
  end)

  it("recovers a native mapping after its Surface window callback throws", function()
    local calls = 0
    local value = pane({ key = "mapping-window-failure", handlers = {
      invoke = function() calls = calls + 1 end,
    } })
    local host, window = surface("applet-mapping-window-failure")
    local unavailable = false
    host.window = function()
      if unavailable then error("Surface window is unavailable") end
      return window()
    end
    value:_connect(host)
    value:update(ui.scope({ key = "scope", bindings = {{ lhs = "x", action = ui.action("invoke") }},
      child = ui.text({ key = "text", text = "content" }),
    }))
    assert(value:flush())
    local callback = assert(assert(mapping(host.buffer, "n", "x")).callback)
    unavailable = true
    local ok, err = pcall(callback)
    unavailable = false
    assert.is_false(ok)
    assert.matches("Surface window is unavailable", tostring(err))
    assert.are.equal(0, calls)
    callback()
    assert.are.equal(1, calls)
    value:update(ui.text({ key = "text", text = "no binding" }))
    assert(value:flush())
    assert.is_false(callback())
    assert.are.equal(1, calls)
    assert.is_nil(mapping(host.buffer, "n", "x"))
  end)

  it("rejects unknown actions and contains handler failures", function()
    local errors = {}
    local value = pane({
      key = "action-errors",
      handlers = {
        explode = function() error("handler exploded") end,
      },
      on_error = function(err) errors[#errors + 1] = err end,
    })
    local host = surface("applet-action-errors")
    value:_connect(host)
    value:update(ui.scope({
      key = "scope",
      bindings = {
        { lhs = "x", action = ui.action("explode") },
      },
      child = ui.text({ key = "text", text = "text" }),
    }))
    value:flush()
    assert.is_false(require("applet.pane.input").dispatch(value, "n", "x"))
    assert.are.equal("handler", errors[#errors].phase)
    assert.matches("handler exploded", errors[#errors].message)
    local input = require("applet.pane.input")
    local activate = ui.action("applet.target.activate")
    assert.is_false(input.dispatch_action(value, activate, nil, 1, "n", 0, 0))
    assert.is_false(input.dispatch_action(value, activate, {
      key = "disabled",
      rectangles = {},
      disabled = true,
      action = ui.action("explode"),
    } --[[@as Applet.InputTarget]], 1, "n", 0, 0))
    assert.is_false(input.dispatch_action(value, activate, {
      key = "inert",
      rectangles = {},
      disabled = false,
    } --[[@as Applet.InputTarget]], 1, "n", 0, 0))
    local committed = value.layout
    value:update(ui.scope({
      key = "unknown",
      bindings = {
        { lhs = "u", action = ui.action("missing") },
      },
      child = ui.text({ key = "unknown:text", text = "unknown" }),
    }))
    value:flush()
    assert.are.equal(committed, value.layout)
    assert.are.equal("compile", errors[#errors].phase)
    assert.matches("unknown action", errors[#errors].message)
  end)

  it("contains mapping installation failures as commit failures", function()
    local errors = {}
    local value = pane({
      key = "mapping-errors",
      handlers = { action = function() end },
      on_error = function(err) errors[#errors + 1] = err end,
    })
    local host = surface("applet-mapping-errors")
    value:_connect(host)
    local original = vim.keymap.set
    vim.keymap.set = function() error("mapping exploded") end
    value:update(ui.scope({
      key = "scope",
      bindings = { { lhs = "x", action = ui.action("action") } },
      child = ui.text({ key = "text", text = "text" }),
    }))
    value:flush()
    vim.keymap.set = original
    assert.are.equal("commit", errors[#errors].phase)
    assert.matches("mapping exploded", errors[#errors].message)
    assert.is_true(value.reconcile_state.unknown)
    assert.is_nil(mapping(host.buffer, "n", "x"))
    value:update(ui.text({ key = "recovered", text = "recovered" }))
    value:flush()
    assert.are.same({ "recovered" }, lines(host.buffer))
  end)

  it("retains the current image and releases a failed commit candidate", function()
    local source_module = require("applet.image.source")
    local function source_value(revision)
      return {
        kind = "png_bytes",
        id = "mapping-image",
        data = "frame-" .. revision,
        revision = revision,
      }
    end
    local first_id = source_module.identity(source_value(1))
    local second_id = source_module.identity(source_value(2))
    local resources = {
      [first_id] = {
        id = first_id,
        data = "frame-1",
        bytes = 7,
        width = 2,
        height = 1,
      },
      [second_id] = {
        id = second_id,
        data = "frame-2",
        bytes = 7,
        width = 2,
        height = 1,
      },
    }
    local images = Applet.ImageSystem._new({
      _backend = image_backend(),
    })
    images.status = "available"
    images.resources = resources
    images.cache_bytes = 14
    local errors = {}
    local value = pane({
      key = "mapping-image-leases",
      image_system = images,
      handlers = { action = function() end },
      on_error = function(err) errors[#errors + 1] = err end,
    })
    local host = surface("applet-mapping-image-leases", true)
    value:_connect(host)
    local function image(revision)
      return ui.image({
        key = "mapping:image",
        source = source_value(revision),
        alt = "mapping image",
        width = 2,
        height = 1,
      })
    end
    value:update(image(1))
    assert(value:flush())

    local keymap_set = vim.keymap.set
    vim.keymap.set = function() error("mapping exploded") end
    value:update(ui.scope({
      key = "mapping:scope",
      bindings = { { lhs = "x", action = ui.action("action") } },
      child = image(2),
    }))
    local flushed, flush_error = pcall(value.flush, value)
    vim.keymap.set = keymap_set

    assert(flushed, flush_error)
    assert.are.equal("commit", errors[#errors].phase)
    assert.are.equal(first_id,
      images:snapshot(value).presented["mapping:image"])
    assert.is_truthy(images.resources[first_id])
    assert.is_nil(images.resources[second_id])
    images:destroy()
  end)

  it("owns and restores floating chrome as complete state", function()
    local value = pane({ key = "chrome" })
    local host, window = surface("applet-chrome", true)
    local original_wrap = vim.wo[window()].wrap
    local original_cursorline = vim.wo[window()].cursorline
    value:_connect(host)
    value:update({
      root = ui.text({ key = "text", text = "text" }),
      chrome = {
        title = { { text = " Managed " } },
        title_pos = "center",
        footer = { { text = " Footer " } },
        footer_pos = "right",
        options = { cursorline = not original_cursorline },
      },
    })
    value:flush()
    assert.are.equal(" Managed ", vim.api.nvim_win_get_config(window()).title[1][1])
    assert.are.equal("center", vim.api.nvim_win_get_config(window()).title_pos)
    assert.are.equal("right", vim.api.nvim_win_get_config(window()).footer_pos)
    assert.are.equal(not original_cursorline, vim.wo[window()].cursorline)
    assert.is_false(vim.wo[window()].wrap)
    value:update({ root = ui.text({ key = "text", text = "text" }),
      chrome = { title = {}, footer = {} } })
    assert(value:flush())
    local empty = vim.api.nvim_win_get_config(window())
    assert.is_nil(empty.title)
    assert.is_nil(empty.footer)
    value:update(ui.text({ key = "text", text = "text" }))
    value:flush()
    local config = vim.api.nvim_win_get_config(window())
    assert.is_true(config.title == nil or config.title == "")
    assert.is_true(config.footer == nil or config.footer == "")
    assert.are.equal(original_cursorline, vim.wo[window()].cursorline)
    local replacement = vim.api.nvim_open_win(host.buffer, true, {
      relative = "editor",
      row = 4,
      col = 4,
      width = 30,
      height = 4,
      style = "minimal",
    })
    host.window = function() return replacement end
    value:_connect(host)
    value:update(ui.text({ key = "text", text = "text" }))
    value:flush()
    assert.is_false(vim.wo[replacement].wrap)
    vim.api.nvim_win_close(replacement, true)
    value:_disconnect()
    assert.is_nil(value.reconcile_state.chrome)
    host.window = window
    value:_connect(host)
    value:update(ui.text({ key = "text", text = "text" }))
    value:flush()
    value:_disconnect()
    assert.are.equal(original_wrap, vim.wo[window()].wrap)
    assert.are.equal(original_cursorline, vim.wo[window()].cursorline)
  end)

  it("restores floating chrome after partial native failures", function()
    local host, window = surface("applet-partial-chrome", true)
    local chrome = require("applet.chrome")
    local record = {
      window = window(),
      descriptor = { chrome = { top = 1, right = 1, bottom = 1, left = 1 } },
    }
    local partial = chrome.new(record, "floating")
    local get_config = vim.api.nvim_win_get_config
    local calls = 0
    vim.api.nvim_win_get_config = function(target)
      calls = calls + 1
      if calls == 2 then error("configuration disappeared") end
      return get_config(target)
    end
    local applied = pcall(partial.apply, {
      title = { { text = " Partial " } },
    })
    vim.api.nvim_win_get_config = get_config
    assert.is_false(applied)
    partial.restore()

    local unavailable = chrome.new(record, "floating")
    unavailable.apply({ title = { { text = " Managed " } } })
    vim.api.nvim_win_get_config = function() error("window disappeared") end
    local restored, restore_error = pcall(unavailable.restore)
    vim.api.nvim_win_get_config = get_config
    assert(restored, restore_error)
    assert.is_true(vim.api.nvim_win_is_valid(window()))
    assert.are.equal(host.buffer, vim.api.nvim_win_get_buf(window()))
  end)

  it("restores original float footers and replaces Surface chrome adapters", function()
    local value = pane({ key = "replace-chrome-adapter" })
    local host, window = surface("applet-replace-chrome-adapter", true)
    local config = vim.api.nvim_win_get_config(window())
    config.footer = { { " Original ", "Comment" } }
    config.footer_pos = "left"
    vim.api.nvim_win_set_config(window(), config)
    value:_connect(host)
    value:update({
      root = ui.text({ key = "text", text = "chrome" }),
      chrome = { footer = { { text = " Managed " } }, footer_pos = "right" },
    })
    assert(value:flush())
    value:_disconnect()
    config = vim.api.nvim_win_get_config(window())
    assert.are.equal(" Original ", config.footer[1][1])
    assert.are.equal("left", config.footer_pos)

    local restored = { first = 0, second = 0 }
    ---@param name "first"|"second"
    ---@return Applet.WindowChrome
    local function adapter(name)
      return {
        kind = "floating",
        apply = function() end,
        measure = function() return { top = 0, bottom = 0, left = 0, right = 0 } end,
        restore = function() restored[name] = restored[name] + 1 end,
      }
    end
    host.chrome = adapter("first")
    value:_connect(host)
    value:update(ui.text({ key = "adapter-text", text = "adapter" }))
    assert(value:flush())
    ---@type Applet.PaneSurface<Applet.Pane>
    local replacement = vim.tbl_extend("force", {}, host)
    replacement.chrome = adapter("second")
    value:_connect(replacement)
    assert(value.surface_changed)(value, { chrome = true })
    assert(value:flush())
    assert.are.equal(1, restored.first)
    value:_disconnect()
    assert.are.equal(1, restored.second)
  end)

  for _, adapter in ipairs({ false, true }) do
    it("removes empty floating chrome and restores native originals " .. (adapter and "with an adapter" or "directly"), function()
      local value = pane({ key = "empty-chrome" })
      local host, window = surface("applet-empty-chrome", true)
      local original = vim.api.nvim_win_get_config(window())
      original.title, original.footer = "Original title", "Original footer"
      vim.api.nvim_win_set_config(window(), original)
      if adapter then
        host.chrome = require("applet.chrome").new({ window = window(), descriptor = {
          chrome = { top = 1, bottom = 1, left = 1, right = 1 },
        } }, "floating")
      end
      value:_connect(host)
      value:update({ root = ui.text({ key = "text", text = "retained" }), chrome = {
        title = {{ text = "Managed title" }}, footer = {{ text = "Managed footer" }},
      } })
      assert(value:flush())
      assert.are.equal("Managed title", vim.api.nvim_win_get_config(window()).title[1][1])
      value:update({ root = ui.text({ key = "text", text = "retained" }), chrome = { title = {}, footer = {} } })
      assert(value:flush())
      local cleared = vim.api.nvim_win_get_config(window())
      assert.are.equal("Original title", cleared.title[1][1])
      assert.are.equal("Original footer", cleared.footer[1][1])
      value:_disconnect()
      local restored = vim.api.nvim_win_get_config(window())
      assert.are.equal("Original title", restored.title[1][1])
      assert.are.equal("Original footer", restored.footer[1][1])
    end)
  end

  it("restores mappings that existed before connection", function()
    local host = surface("applet-mapping-restore")
    vim.keymap.set("n", "z", "<Cmd>let g:applet_original = 1<CR>", {
      buffer = host.buffer,
      desc = "Original mapping",
    })
    vim.keymap.set("n", "y", "<Cmd>let g:applet_original_y = 1<CR>", {
      buffer = host.buffer,
      desc = "Original Y mapping",
    })
    local value = pane({
      key = "mapping-restore",
      handlers = { action = function() end },
    })
    value:_connect(host)
    value:update(ui.scope({
      key = "scope",
      bindings = {
        { lhs = "z", action = ui.action("action") },
        { lhs = "y", action = ui.action("action") },
      },
      child = ui.text({ key = "text", text = "text" }),
    }))
    value:flush()
    assert.are.equal(value.mapping_description,
      assert(mapping(host.buffer, "n", "z")).desc)
    vim.keymap.set("n", "y", "<Cmd>let g:applet_user_y = 1<CR>", {
      buffer = host.buffer,
      desc = "User Y mapping",
    })
    value:_disconnect()
    assert.are.equal("Original mapping", assert(mapping(host.buffer, "n", "z")).desc)
    assert.are.equal("User Y mapping", assert(mapping(host.buffer, "n", "y")).desc)
    vim.keymap.del("n", "z", { buffer = host.buffer })
    vim.keymap.del("n", "y", { buffer = host.buffer })
  end)

  it("disconnects when its connected buffer is wiped", function()
    local value = pane({ key = "wiped" })
    local host = surface("applet-wiped")
    host.owns_buffer = false
    value:_connect(host)
    value:update(ui.text({ key = "text", text = "text" }))
    value:flush()
    vim.api.nvim_buf_delete(host.buffer, { force = true })
    assert.is_nil(value.surface)
  end)

  it("disconnects safely when its buffer is unloaded", function()
    local value = pane({
      key = "unloaded",
      handlers = { action = function() end },
    })
    local host = surface("applet-unloaded")
    value:_connect(host)
    value:update(ui.scope({
      key = "scope",
      bindings = { { lhs = "x", action = ui.action("action") } },
      child = ui.text({ key = "text", text = "text" }),
    }))
    value:flush()
    vim.cmd("bunload! " .. host.buffer)
    assert(vim.wait(1000, function() return value.surface == nil end))
    assert.is_true(vim.api.nvim_buf_is_valid(host.buffer))
    assert.is_false(vim.api.nvim_buf_is_loaded(host.buffer))
    value:destroy()
    assert.is_false(vim.api.nvim_buf_is_valid(host.buffer))
  end)
end)
