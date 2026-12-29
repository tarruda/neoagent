local assert = require("luassert")
local Applet = require("applet")

describe("Pane buffer surfaces publication", function()
  local fixture = require("tests.helpers.pane_ui")()
  local tree = fixture.tree
  local surface = fixture.surface
  local lines = fixture.lines
  local mapping = fixture.mapping
  local new_image_system = fixture.new_image_system
  local pane = fixture.pane
  local image_systems = fixture.image_systems
  local Domain = fixture.Domain
  local ui = fixture.ui
  local get_extmarks = fixture.get_extmarks

  it("preserves published content when image discovery receives a malformed Tree", function()
    local images = Applet.ImageSystem.new({ kitty = { available = false } })
    image_systems[#image_systems + 1] = images
    local value = pane({ key = "invalid-image-tree", image_system = images })
    local host = surface("applet-invalid-image-tree", true)
    value:_connect(host)
    value:update(ui.text({ key = "body", text = "retained" }))
    assert(value:flush())
    local cyclic = ui.column({ key = "cycle", children = {} })
    cyclic.children[1] = cyclic
    for _, invalid in ipairs({ { root = false }, { root = cyclic } }) do
      value:update(invalid --[[@as Applet.Tree]])
      local committed, err = value:flush()
      assert.is_nil(committed)
      assert.are.equal("compile", assert(err).phase)
      assert.are.same({ "retained" }, lines(host.buffer))
      assert.are.equal(0, images:_stats().pending_preparations)
    end
    value:update(ui.text({ key = "body", text = "recovered" }))
    assert(value:flush())
    assert.are.same({ "recovered" }, lines(host.buffer))
  end)

  it("ignores duplicate buffer notifications and repairs a later managed edit", function()
    local value = pane({ key = "duplicate-buffer-observer" })
    local host = surface("applet-duplicate-buffer-observer", true)
    local attach = vim.api.nvim_buf_attach
    ---@type vim.api.keyset.buf_attach?
    local observer
    vim.api.nvim_buf_attach = function(buffer, send_buffer, options)
      if buffer == host.buffer then
        observer = options
      end
      return attach(buffer, send_buffer, options)
    end
    local connected, err = pcall(value._connect, value, host)
    vim.api.nvim_buf_attach = attach
    assert.is_true(connected, vim.inspect(err))
    value:update(ui.text({ key = "body", text = "retained" }))
    assert(value:flush())
    local before = value:_stats()
    assert(assert(observer).on_lines)("lines", host.buffer, vim.api.nvim_buf_get_changedtick(host.buffer), 0, 1, 1, 0)
    assert.are.same(before, value:_stats())
    assert.is_false(value.reconcile_state.unknown)
    assert.are.same({ "retained" }, lines(host.buffer))
    vim.bo[host.buffer].modifiable = true
    vim.api.nvim_buf_set_lines(host.buffer, 0, -1, false, { "external edit" })
    assert(value:flush())
    assert.are.same({ "retained" }, lines(host.buffer))
    assert.is_true(value:_stats().commits > before.commits)
  end)

  it("ignores retained native observation callbacks after disconnecting its surface", function()
    local value = pane({ key = "retired-observers", buffer_mode = "editable" })
    local host = surface("applet-retired-observers", true)
    value:_connect(host)
    value:update(ui.text({ key = "body", text = "editable" }))
    assert(value:flush())
    local retained = {}
    local group = value.augroup
    for _, event in ipairs({ "VimResized", "WinScrolled", "ColorScheme", "CursorMoved" }) do
      local installed = vim.api.nvim_get_autocmds({ group = value.augroup, event = event })
      assert.are.equal(1, #installed)
      local callback = assert(installed[1]).callback
      assert.are.equal("function", type(callback))
      retained[#retained + 1] = callback
    end
    vim.api.nvim_buf_set_lines(host.buffer, 0, -1, false, { "native edit" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = host.buffer })
    assert.are.equal("native edit", value:text())
    value:_disconnect()
    local before = value:_stats()
    for _, callback in ipairs(retained) do callback() end
    assert.are.same(before, value:_stats())
    assert.is_false(value:is_connected())
    assert.is_nil(value.resize_timer)
    for _, installed in ipairs(vim.api.nvim_get_autocmds({})) do
      assert.are_not.equal(group, installed.group)
    end
  end)

  it("retires image redraw callbacks with their Pane Surface", function()
    ---@type table<integer, vim.api.keyset.set_decoration_provider>
    local providers = {}
    local set_provider = vim.api.nvim_set_decoration_provider
    vim.api.nvim_set_decoration_provider = function(namespace, callbacks)
      providers[namespace] = callbacks
      return set_provider(namespace, callbacks)
    end
    local redraws = 0
    local image_system = new_image_system({
      redraw = function()
        redraws = redraws + 1
        return true
      end,
    })
    local value = pane({ key = "retired-image-redraw", image_system = image_system })
    local host = surface("applet-retired-image-redraw", true)
    local connected, connect_error = pcall(value._connect, value, host)
    vim.api.nvim_set_decoration_provider = set_provider
    assert(connected, connect_error)

    local reconcile = require("applet.pane.reconcile")
    local provider = assert(value.reconcile_state.image_redraw_provider)
    local pane_callback = assert(provider.callback)
    reconcile.set_image_redraw_handler({
      surface = assert(value.surface),
      state = value.reconcile_state,
      image_namespace = value.image_namespace,
      callback = pane_callback,
    })
    local callbacks = assert(providers[value.image_namespace])
    provider.ranges = { { first = 2, last = 4 } }
    assert(callbacks.on_line)(nil, nil, host.buffer + 1, 2)
    local callback = provider.callback
    provider.callback = nil
    assert(callbacks.on_line)(nil, nil, host.buffer, 2)
    provider.callback = callback
    assert(callbacks.on_line)(nil, nil, host.buffer, 1)
    assert(callbacks.on_line)(nil, nil, host.buffer, 2)
    assert(callbacks.on_end)()
    assert(vim.wait(1000, function() return redraws == 1 end))

    local late = pane_callback
    value:_disconnect()
    assert.is_false(late())
    value:destroy()
    value:_request_resize()
  end)

  it("moves a Pane to a replacement buffer and releases its previous mappings", function()
    local value = pane({ key = "replacement-buffer", handlers = { open = function() end } })
    local original = surface("applet-previous-buffer", true)
    local replacement = surface("applet-replacement-buffer", true)
    value:_connect(original)
    local content = tree("retained")
    content.root = ui.scope({ key = "scope", bindings = { { lhs = "x", action = ui.action("open") } },
      child = content.root })
    value:update(content)
    assert(value:flush())
    assert.is_not_nil(mapping(original.buffer, "n", "x"))
    value:_connect(replacement)
    assert(value:flush())
    assert.is_nil(mapping(original.buffer, "n", "x"))
    assert.is_not_nil(mapping(replacement.buffer, "n", "x"))
    assert.are.same(lines(original.buffer), lines(replacement.buffer))
    value:update(tree("replacement content"))
    assert(value:flush())
    assert.are.equal("retained", lines(original.buffer)[1])
    assert.are.equal("replacement content", lines(replacement.buffer)[1])
  end)

  it("retains a single revised region after a nil render and accepts its replacement", function()
    local images = Applet.ImageSystem.new({ kitty = { available = false } })
    image_systems[#image_systems + 1] = images
    local value = pane({
      key = "single-region",
      image_system = images,
      ---@param state {revision: integer, text: string, omit?: boolean}
      render = function(state)
        if state.omit then return nil --[[@as Applet.Tree]] end
        return { root = ui.region({ key = "body", revision = state.revision,
          child = ui.text({ key = "text", text = state.text }) }) }
      end,
    })
    local host = surface("applet-single-region")
    value:_connect(host)
    value:set_state({ revision = 1, text = "retained" })
    assert.is_true((value:flush()))
    assert.are.same({ "retained" }, lines(host.buffer))
    local generation = value.committed_generation
    value:set_state({ revision = 2, text = "unpublished", omit = true })
    local committed, err = value:flush()
    assert.is_nil(committed)
    assert.are.equal("render", assert(err).phase)
    assert.are.equal("render returned nil", assert(err).message)
    assert.are.equal(generation, value.committed_generation)
    assert.are.same({ "retained" }, lines(host.buffer))
    value:set_state({ revision = 3, text = "replacement" })
    assert.is_true((value:flush()))
    assert.are.same({ "replacement" }, lines(host.buffer))
  end)

  it("connects a managed document and preserves native buffer behavior", function()
    ---@type Applet.ActionEvent<Applet.Pane>?
    local chosen
    local value = pane({
      key = "managed",
      render = function(state) return tree(state.message, state.revision) end,
      handlers = {
        open = function(event) chosen = event end,
      },
    })
    local host, window = surface("applet-managed", true)
    assert.is_false(value:is_destroyed())
    assert.is_false(value:is_editable())
    assert.is_false(value:is_connected())
    assert.is_true(value:is_settled())
    value:_connect(host)
    assert.is_true(value:is_connected())
    assert.is_true(vim.bo[host.buffer].modifiable == false)
    assert.is_true(vim.bo[host.buffer].readonly)
    value:set_state({ message = "first\nsecond", revision = 1 })
    assert.is_false(value:is_settled())
    assert.is_true((value:flush()))
    assert.is_true(value:is_settled())
    local targets = value:targets({ group = "messages" })
    assert.are.equal(1, #targets)
    assert.are.equal(1, #value:targets())
    assert.are.equal("message:target", assert(targets[1]).key)
    assert(targets[1]).disabled = true
    assert.is_false(assert(value:targets({ group = "messages" })[1]).disabled)
    assert.are.same({}, value:targets({ group = "missing" }))
    assert.has_error(function() value:targets(false --[[@as {group?: string}]]) end,
      "Pane.targets: options must be a table")
    assert.has_error(function() value:targets({ group = false } --[[@as {group?: string}]]) end,
      "Pane.targets.group: must be a string")
    assert.are.same({ "first", "second", "", "footer" }, lines(host.buffer))
    assert.are.equal("applet-test", vim.bo[host.buffer].filetype)
    assert.is_false(vim.wo[window()].wrap)
    assert.is_true(vim.wo[window()].cursorline)
    assert.are.same({ " Applet " },
      vim.tbl_map(function(chunk) return chunk[1] end,
        vim.api.nvim_win_get_config(window()).title))
    assert.is_nil(mapping(host.buffer, "n", "j"))
    assert.is_nil(mapping(host.buffer, "n", "k"))

    vim.api.nvim_win_set_cursor(window(), { 1, 0 })
    vim.api.nvim_win_call(window(), function() vim.cmd("normal! j") end)
    assert.are.equal(2, vim.api.nvim_win_get_cursor(window())[1])
    value:_draw_focus()
    local marks = get_extmarks(
      host.buffer, value.focus_namespace, 0, -1, { details = true })
    assert.are.equal(2, #marks)
    assert.are.equal("Visual", assert(marks[1])[4].hl_group)

    vim.api.nvim_win_call(window(), function() vim.cmd("normal! v") end)
    value:_draw_focus()
    assert.are.equal(0, #get_extmarks(
      host.buffer, value.focus_namespace, 0, -1, {}))
    vim.api.nvim_win_call(window(), function() vim.cmd("normal! " .. vim.keycode("<Esc>")) end)

    local action = assert(value.layout).targets["message:target"].action
    assert.is_true(require("applet.pane.input").dispatch_action(
      value, assert(action), assert(value.layout).targets["message:target"], 1, "n", 1, 0))
    assert.are.equal("open", assert(chosen).action)
    assert.are.equal("first\nsecond", assert(assert(chosen).payload).message)
    assert.are.equal(value.committed_generation, assert(chosen).generation)
    vim.api.nvim_win_set_cursor(window(), {
      vim.api.nvim_buf_line_count(host.buffer), 0,
    })
    value:update(vim.tbl_deep_extend("force", tree("first\nsecond", 1), {
      view = {
        scroll = "follow_end",
        target_intent = {
          key = "select-message",
          select = "message:target",
        },
      },
    }))
    local initial_ok, initial_error = value:flush()
    assert(initial_ok, vim.inspect(initial_error))
    assert.are.equal(1, vim.api.nvim_win_get_cursor(window())[1])

    value:update(tree("first\nsecond", 1))
    assert(value:flush())
    vim.api.nvim_win_set_cursor(window(), { 4, 0 })
    value:update(vim.tbl_deep_extend("force", tree("first\nsecond", 1), {
      view = {
        target_intent = {
          key = "select-message",
          select = "message:target",
        },
      },
    }))
    assert(value:flush())
    assert.are.equal(1, vim.api.nvim_win_get_cursor(window())[1])
    for revision = 1, 300 do
      value:update(vim.tbl_deep_extend("force", tree("first\nsecond", 1), {
        view = {
          target_intent = {
            key = "select-message-" .. revision,
            select = "message:target",
          },
        },
      }))
      assert(value:flush())
    end
    assert.are.equal("select-message-300", value.applied_target_intent)
    assert.is_nil(rawget(value, "applied_intents"))

    local config = vim.api.nvim_win_get_config(window())
    config.width = assert(config.width) + 1
    vim.api.nvim_win_set_config(window(), config)
    vim.api.nvim_exec_autocmds("WinResized", {})
    assert(vim.wait(1000, function()
      return value.last_width == vim.api.nvim_win_get_width(window())
    end))
    value:flush()
    local original_get_mode = vim.api.nvim_get_mode
    vim.api.nvim_get_mode = function() return { mode = "i" } end
    vim.api.nvim_exec_autocmds("BufEnter", { buffer = host.buffer })
    vim.api.nvim_get_mode = original_get_mode

    vim.api.nvim_win_call(window(), function()
      vim.api.nvim_win_set_cursor(0, { 1, 0 })
      vim.cmd("normal! Vjy")
    end)
    assert.are.equal("first\nsecond\n", vim.fn.getreg('"', 1))

    local started = vim.api.nvim_win_call(window(), function()
      local ok, err = pcall(function() vim.cmd("startinsert") end)
      return { ok = ok, error = err }
    end)
    if not started.ok then
      assert.matches("modifiable", tostring(started.error))
    end
    vim.api.nvim_exec_autocmds("InsertEnter", { buffer = host.buffer })
    assert(vim.wait(1000, function()
      return vim.api.nvim_get_mode().mode:sub(1, 1) ~= "i"
    end))
  end)

  it("coalesces automatic submissions at an optional frame cadence", function()
    assert.has_error(function()
      Applet.Pane.new({ key = "invalid-cadence", frame_interval_ms = 0 })
    end, "Pane.frame_interval_ms: must be a positive integer")

    local renders = 0
    local value = pane({
      key = "cadence",
      frame_interval_ms = 40,
      render = function(state)
        renders = renders + 1
        return tree(state.message, state.revision)
      end,
      handlers = { open = function() end },
    })
    local host = surface("applet-cadence", true)
    value:_connect(host)
    value:set_state({ message = "initial", revision = 1 })
    assert(vim.wait(1000, function() return value:is_settled() end))

    local before = renders
    for revision = 2, 8 do
      value:set_state({ message = "frame " .. revision, revision = revision })
    end
    assert.is_false(value:is_settled())
    assert(vim.wait(1000, function()
      return value:is_settled() and lines(host.buffer)[1] == "frame 8"
    end))
    assert.are.equal(before + 1, renders)

    assert.has_error(function()
      value:set_state({}, { unknown = true })
    end, "Pane.set_state.unknown: is not recognized")
    assert.has_error(function()
      value:set_state({}, "eager" --[[@as {eager?: boolean}]])
    end, "Pane.set_state: options must be a table")
    assert.has_error(function()
      value:set_state({}, { eager = "yes" } --[[@as {eager?: boolean}]])
    end, "Pane.set_state.eager: must be a boolean")
    value:set_state({ message = "eager", revision = 9 }, { eager = true })
    assert(vim.wait(1000, function()
      return value:is_settled() and lines(host.buffer)[1] == "eager"
    end))
    value:set_state({ message = "reconnected", revision = 10 })
    value:_disconnect()
    assert.is_false(value:is_connected())
    value:_connect(host)
    assert(vim.wait(1000, function()
      return value:is_settled() and lines(host.buffer)[1] == "reconnected"
    end))
  end)

  it("uses one Pane value for direct content and runtime access", function()
    local origin = vim.api.nvim_get_current_win()
    local value = pane({ key = "direct-runtime", buffer_mode = "editable" })
    local host, window = surface("applet-direct-runtime", true)
    value:_connect(host)
    assert.is_true(value:is_editable())
    assert.is_true(value:is_connected())
    value:update(ui.text({ key = "direct-text", text = "one\ntwo" }))
    assert(value:flush())
    assert(value:replace_text("one\ntwo"))

    assert.is_true(value:is_mounted())
    assert.is_true(value:is_visible())
    assert.is_true(value:is_focused())
    assert.are.equal("normal", value:mode())
    assert.are.same({ buffer = host.buffer, window = window() }, value:native())

    vim.api.nvim_set_current_win(origin)
    assert.is_false(value:is_focused())
    assert.is_true(value:focus())
    assert.are.equal(window(), vim.api.nvim_get_current_win())

    value:set_cursor({ line = 2, column = 1 })
    assert.are.same({ line = 2, column = 1 }, value:cursor())

    assert.are.same({
      host = "direct",
      row = 1,
      col = 1,
      content_width = 40,
      content_height = 8,
      outer_width = 40,
      outer_height = 8,
      screen_row = 1,
      screen_col = 1,
      screen_width = 40,
      screen_height = 8,
      zindex = vim.api.nvim_win_get_config(window()).zindex,
    }, value:geometry())
    assert.is_true(value:move_cursor("start"))
    assert.are.same({ line = 1, column = 0 }, value:cursor())
    assert.is_true(value:move_cursor("end"))
    assert.are.same({ line = 2, column = 2 }, value:cursor())
    assert.is_true(value:scroll({ target = "start", align = "top" }))
    assert.are.same({ line = 1, column = 0 }, value:cursor())

    local original_feedkeys = vim.api.nvim_feedkeys
    local fed = {}
    vim.api.nvim_feedkeys = function(keys, mode, escape)
      fed[#fed + 1] = { keys, mode, escape }
    end
    assert.is_boolean(value:completion_visible())
    assert.is_true(value:complete())
    assert.is_true(value:completion_move("next"))
    assert.is_true(value:completion_move("previous"))
    assert.is_true(value:completion_accept())
    vim.api.nvim_feedkeys = original_feedkeys
    assert.are.same({
      { vim.keycode("<C-x><C-f>"), "in", false },
      { vim.keycode("<C-n>"), "in", false },
      { vim.keycode("<C-p>"), "in", false },
      { vim.keycode("<C-y>"), "in", false },
    }, fed)

    local get_mode = vim.api.nvim_get_mode
    vim.api.nvim_get_mode = function() return { mode = "i" } end
    local mode = value:mode()
    vim.api.nvim_get_mode = get_mode
    assert.are.equal("insert", mode)

    value:_disconnect()
    assert.is_false(value:is_connected())
    value:destroy()
    assert.is_true(value:is_destroyed())
    assert.is_false(value:focus())
    assert.is_false(value:is_visible())
    assert.is_false(assert(value.surface_changed)(value))
    assert.are.equal("", value:text())
    assert.is_nil(value:focused_target())
    assert.is_false(value:move_target({ direction = "next" }))
    assert.is_false(value:reveal_target("missing"))
    assert.are.same({}, value:targets())
    assert.has_error(function() value:cursor() end, "Pane is unavailable")
  end)

  it("draws target-specific active and inactive focus decorations", function()
    local value = pane({ key = "focus-decorations" })
    local host, window = surface("applet-focus-decorations", true)
    value:_connect(host)
    value:update(ui.column({
      key = "focus-root",
      gap = 1,
      children = {
        ui.target({
          key = "focus-target",
          focus = {
            active = {
              {
                row = 0,
                chunks = { { text = "[open]", group = "String" } },
                win_col = 8,
              },
            },
            inactive = {
              {
                row = 0,
                chunks = { { text = "[idle]", group = "Comment" } },
                position = "eol",
              },
            },
          },
          child = ui.text({ key = "focus-text", text = "message" }),
        }),
        ui.text({ key = "focus-footer", text = "footer" }),
      },
    }))
    assert(value:flush())

    local function virtual_text()
      local result = {}
      for _, mark in ipairs(get_extmarks(
          host.buffer, value.focus_namespace, 0, -1, { details = true })) do
        if mark[4].virt_text then
          result[#result + 1] = {
            text = mark[4].virt_text[1][1],
            group = mark[4].virt_text[1][2],
            position = mark[4].virt_text_pos,
            win_col = mark[4].virt_text_win_col,
          }
        end
      end
      return result
    end

    vim.api.nvim_win_set_cursor(window(), { 1, 0 })
    value:_draw_focus()
    assert.are.same({ {
      text = "[open]", group = "String", position = "win_col", win_col = 8,
    } }, virtual_text())

    vim.api.nvim_win_set_cursor(window(), { 3, 0 })
    value:_draw_focus()
    assert.are.same({ {
      text = "[idle]", group = "Comment", position = "eol",
    } }, virtual_text())

    vim.api.nvim_win_call(window(), function() vim.cmd("normal! v") end)
    value:_draw_focus()
    assert.are.same({}, virtual_text())
  end)

  it("does not redraw stable focus decorations for chrome-only updates", function()
    local value = pane({ key = "stable-focus" })
    local host = surface("applet-stable-focus", true)
    value:_connect(host)
    local root = ui.target({
      key = "stable-focus:target",
      focus = {
        active = { {
          row = 0,
          chunks = { { text = "[active]", group = "String" } },
          position = "eol",
        } },
      },
      child = ui.text({ key = "stable-focus:text", text = "message" }),
    })
    local function document(title)
      return {
        root = root,
        chrome = { title = { { text = title } } },
      }
    end
    value:update(document("first"))
    assert(value:flush())
    local before = value:_stats()

    local original_clear = vim.api.nvim_buf_clear_namespace
    local focus_clears = 0
    vim.api.nvim_buf_clear_namespace = function(buffer, namespace, first, last)
      if buffer == host.buffer and namespace == value.focus_namespace then
        focus_clears = focus_clears + 1
      end
      return original_clear(buffer, namespace, first, last)
    end
    local ok, err = pcall(function()
      value:update(document("second"))
      assert(value:flush())
    end)
    vim.api.nvim_buf_clear_namespace = original_clear

    assert(ok, err)
    assert.are.equal(0, focus_clears)
    local after = value:_stats()
    assert.are.equal(before.region_compilations, after.region_compilations)
    assert.are.equal(before.region_reuses, after.region_reuses)
  end)

  it("redraws focus when a stable target region shifts during recovery", function()
    local value = pane({
      key = "shifted-focus",
      handlers = { open = function() end },
    })
    local host = surface("applet-shifted-focus")
    value:_connect(host)
    local function document(prefix)
      return {
        root = ui.column({
          key = "shifted-focus:root",
          children = {
            ui.region({
              key = "prefix",
              revision = prefix,
              child = ui.text({ key = "prefix:text", text = prefix }),
            }),
            ui.region({
              key = "target",
              revision = 1,
              child = ui.target({
                key = "choice",
                action = ui.action("open"),
                focus_style = "Visual",
                child = ui.text({ key = "choice:text", text = "choose" }),
              }),
            }),
          },
        }),
        view = { initial_target = "choice" },
      }
    end
    value:update(document("before"))
    assert(value:flush())

    vim.bo[host.buffer].modifiable = true
    vim.bo[host.buffer].readonly = false
    vim.api.nvim_buf_set_lines(host.buffer, 0, -1, false, {
      "externally edited",
      "choose",
    })
    vim.bo[host.buffer].modifiable = false
    vim.bo[host.buffer].readonly = true
    assert.is_true(value.reconcile_state.unknown)

    value:update(document("before\nand after"))
    assert(value:flush())

    local marks = get_extmarks(
      host.buffer,
      value.focus_namespace,
      0,
      -1,
      { details = true }
    )
    assert.are.equal(1, #marks)
    assert.are.equal(2, assert(marks[1])[2])
    assert.are.equal(2, assert(marks[1])[4].end_row)
  end)

  it("reconnects an idempotent buffer when its host window changes", function()
    local value = pane({ key = "reconnect-window" })
    local host = surface("applet-reconnect-window", true)
    local original_bufhidden = vim.api.nvim_get_option_value(
      "bufhidden", { buf = host.buffer })
    assert(host.buffer_options).bufhidden = "hide"
    value:_connect(host)
    assert.are.equal("hide", vim.api.nvim_get_option_value(
      "bufhidden", { buf = host.buffer }))
    value:update(ui.text({ key = "message", text = "first" }))
    assert(value:flush())

    local second = vim.api.nvim_open_win(host.buffer, true, {
      relative = "editor",
      row = 2,
      col = 2,
      width = 40,
      height = 8,
      style = "minimal",
    })
    assert(value:flush())
    assert.is_nil(assert(value.domain).dirty[value])
    host.window = function() return second end
    value:_connect(host)
    value:update(ui.text({ key = "message", text = "first" }))
    assert.is_true(assert(value.domain).dirty[value])
    assert(value:flush())
    assert.are.equal(second, assert(assert(value.surface).window)())
    assert.are.same({ "first" }, lines(host.buffer))

    ---@type Applet.PaneSurface<Applet.Pane>
    local replacement = vim.tbl_extend("force", {}, host)
    replacement.buffer_options = {
      buftype = "nofile",
      filetype = "applet-test",
    }
    value:_connect(replacement)
    assert.are.equal(original_bufhidden, vim.api.nvim_get_option_value(
      "bufhidden", { buf = host.buffer }))
  end)

  it("replaces ambient interaction scopes through one Applet dispatcher", function()
    local errors = {}
    local value = pane({
      key = "ambient-interaction",
      on_error = function(err) errors[#errors + 1] = err end,
    })
    local host = surface("applet-ambient-interaction", true)
    ---@param revision integer
    ---@param dispatch fun(event: Applet.ActionEvent<Applet.Pane>): unknown
    ---@param pass? fun(event: Applet.ActionEvent<Applet.Pane>): unknown
    ---@return Applet.PaneInteraction<Applet.Pane>
    local function interaction(revision, dispatch, pass)
      return {
        revision = revision,
        scopes = { {
          key = "applet", kind = "root",
          bindings = { {
            silent = true, nowait = false,
            mode = "n",
            lhs = "x",
            action = ui.action("ambient.action"),
          } },
        } },
        has_action = function(name) return name == "ambient.action" end,
        dispatch = dispatch,
        pass = pass,
      }
    end
    host.interaction = interaction(1, function(event) event:pass() end,
      function() error("native pass failed") end)
    value:_connect(host)
    value:update(ui.text({ key = "text", text = "ambient" }))
    assert(value:flush())
    local input = require("applet.pane.input")
    assert.is_false(input.dispatch(value, "n", "x"))
    assert.matches("native pass failed", errors[#errors].message)

    value:set_surface_interaction(interaction(2,
      function(event) event:pass() end))
    assert(value:flush())
    assert.is_false(input.dispatch(value, "n", "x"))

    value:set_surface_interaction(interaction(3, function() return false end))
    assert(value:flush())
    assert.is_false(input.dispatch(value, "n", "x"))

    value:set_surface_interaction(interaction(4, function() end))
    assert(value:flush())
    assert.is_true(input.dispatch(value, "n", "x"))
    assert.is_false(input.dispatch_action(value,
      ui.action("absent.action"), nil, 1, "n", 0, 0))
  end)

  it("retains the committed Layout on errors and restores connection state", function()
    local silent = pane({ key = "silent-errors" })
    local _, silent_error = silent:_report("direct", "silent failure", silent.generation)
    assert.are.equal("direct", silent_error.phase)
    assert.is_false(silent:_flush_requested())
    local errors = {}
    local value = pane({
      key = "errors",
      render = function(state)
        if state.throw then error("render exploded") end
        if state.semantic_error then
          error({ kind = "render", message = "semantic Applet failure" })
        end
        if state.invalid then return ui.text({ key = "", text = "bad" }) end
        ---@type Applet.Node
        local node = ui.text({ key = "ok", text = state.text })
        if state.source then
          node = ui.source({
            key = "source", language = "lua", child = node,
          })
        end
        return node
      end,
      on_error = function(err) errors[#errors + 1] = err end,
    })
    local host = surface("applet-errors")
    local original_modifiable = vim.bo[host.buffer].modifiable
    value:_connect(host)
    value:set_state({ text = "good" })
    value:flush()
    local committed = value.layout
    value:set_state({ throw = true })
    value:flush()
    assert.are.equal(committed, value.layout)
    assert.are.equal("render", errors[#errors].phase)
    assert.matches("render exploded", errors[#errors].message)
    value:set_state({ semantic_error = true })
    value:flush()
    assert.are.equal(committed, value.layout)
    assert.are.equal("semantic Applet failure", errors[#errors].message)
    value:set_state({ invalid = true })
    value:flush()
    assert.are.equal(committed, value.layout)
    assert.are.equal("compile", errors[#errors].phase)
    assert.are.same({ "good" }, lines(host.buffer))
    local _, direct_error = value:_report("test", "direct failure", value.generation)
    assert.are.equal("test", direct_error.phase)

    local source_adapter = require("applet.pane.source")
    local original_apply = source_adapter.apply
    source_adapter.apply = function() error("commit exploded") end
    value:set_state({ text = "commit", source = true })
    value:flush()
    source_adapter.apply = original_apply
    assert.are.equal("commit", errors[#errors].phase)
    assert.is_true(value.reconcile_state.unknown)

    value:_disconnect()
    assert.is_false((value:flush()))
    assert.are.equal(original_modifiable, vim.bo[host.buffer].modifiable)
    assert.is_nil(value.surface)
    value:_connect(host)
    value:set_state({ text = "again" })
    value:flush()
    assert.are.same({ "again" }, lines(host.buffer))
    local buffer = host.buffer
    value:destroy()
    assert.is_false(vim.api.nvim_buf_is_valid(buffer))
  end)

  it("coordinates safe commits through an explicit shared domain", function()
    local natural = Domain.new()
    assert.is_true(natural:is_safe())
    local original_get_mode = vim.api.nvim_get_mode
    vim.api.nvim_get_mode = function() return { mode = "no" } end
    assert.is_false(natural:is_safe())
    vim.api.nvim_get_mode = original_get_mode
    natural:destroy()

    local critical = true
    local domain = Domain.new({ critical = function() return critical end })
    domain:_track_key('"', "i")
    assert.is_false(domain.register_pending)
    domain:_track_key('"', "n")
    assert.is_true(domain.register_pending)
    domain.register_pending = false
    local one = pane({ key = "domain-one" })
    local two = pane({ key = "domain-two" })
    local first = surface("applet-domain-one")
    local second_buffer = vim.api.nvim_create_buf(false, true)
    local second = {
      buffer = second_buffer,
      owns_buffer = true,
      domain = domain,
    }
    first.domain = domain
    one:_connect(first)
    two:_connect(second)
    one:update(ui.text({ key = "one", text = "one" }))
    two:update(ui.text({ key = "two", text = "two" }))
    assert.is_false(domain:flush())
    assert.is_nil(one.layout)
    assert.is_nil(two.layout)
    critical = false
    assert.is_true(domain:flush())
    assert.are.same({ "one" }, lines(first.buffer))
    assert.are.same({ "two" }, lines(second.buffer))
    domain.register_pending = true
    domain:_wait_for_safe()
    assert.is_truthy(domain.safe_autocmd)
    vim.api.nvim_exec_autocmds("SafeState", {})
    assert.is_false(domain.register_pending)
    domain:request(one)
    assert(vim.wait(1000, function() return not domain.scheduled end))
    domain:remove(one)
    local ok = pcall(domain.request, domain, one)
    assert.is_false(ok)
    domain:add(one)
    domain:destroy()
    domain:destroy()
    domain:request(one)
    assert.is_false(domain:surfaces_changed())
    assert.is_false(domain:is_safe())
    assert.are.equal(0, domain:_stats().participants)
    assert.is_false(domain:flush())
    local add_ok = pcall(domain.add, domain, one)
    assert.is_false(add_ok)
  end)

  it("applies source annotations through Applet-owned syntax regions", function()
    local adapter = require("applet.pane.source")
    local buffer = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buffer, 0, -1, false, {
      "local value = 1",
      "return value",
      "plain text",
    })
    local ranges = {
      { key = "lua", first = 0, last = 2, language = "lua" },
      { key = "path", first = 2, last = 3, path = "example.lua" },
      { key = "invalid", first = -1, last = 99, language = "lua" },
    }
    assert.is_true(adapter.apply(buffer, ranges,
      vim.api.nvim_buf_get_lines(buffer, 0, -1, false)))
    assert.are.equal(2, vim.b[buffer].applet_source_regions)
    assert.is_true(#vim.b[buffer].applet_source_filetypes >= 1)
    assert.is_true(adapter.apply(buffer, ranges,
      vim.api.nvim_buf_get_lines(buffer, 0, -1, false)))
    adapter.clear(buffer)
    assert.are.equal(0, vim.b[buffer].applet_source_regions)
    assert.is_false(adapter.apply(buffer, {
      { first = 0, last = 1, path = "" },
    }, { "plain" }))
    assert.is_false(adapter.apply(buffer, { {
      first = 0,
      last = 1,
      language = "lua",
      rectangles = { invalid = true } --[[@as Applet.Rectangle[] ]],
    } }, { "plain" }))
    assert.is_false(adapter.apply(buffer, { {
      first = 0,
      last = 1,
      language = "lua",
      rectangles = { { row = 0, col = 0, width = 0, height = 1 } },
    } }, { "plain" }))

    local layered = { "xx local value yy" }
    vim.api.nvim_buf_set_lines(buffer, 0, -1, false, layered)
    assert.is_true(adapter.apply(buffer, { {
      key = "layered",
      first = 0,
      last = 1,
      language = "lua",
      linewise = false,
      rectangles = { { row = 0, col = 3, width = 11, height = 1 } },
    } }, layered))
    assert.are.equal(1, vim.b[buffer].applet_source_regions)
    ---@type string[]?, string[]?
    local inside, outside
    vim.api.nvim_buf_call(buffer, function()
      vim.cmd("syntax sync fromstart")
      local function names(column)
        return vim.tbl_map(function(id)
          return vim.fn.synIDattr(id, "name")
        end, vim.fn.synstack(1, column))
      end
      inside, outside = names(4), names(1)
    end)
    assert.is_true(vim.tbl_contains(assert(inside), "luaStatement"))
    assert.is_false(vim.tbl_contains(assert(outside), "luaStatement"))
    vim.api.nvim_buf_delete(buffer, { force = true })
    adapter.clear(buffer)
  end)

  it("contains direct access after a Surface buffer disappears", function()
    local value = pane({ key = "disappeared-surface", buffer_mode = "editable" })
    local host = surface("applet-disappeared-surface", true)
    value:_connect(host)
    value:update({
      root = ui.text({ key = "body", text = "secret" }),
      edit = { mask = "*" },
    })
    assert(value:flush())
    vim.cmd("noautocmd bwipeout! " .. host.buffer)
    assert.is_false(vim.api.nvim_buf_is_valid(host.buffer))
    assert.are.equal("", value:text())
    assert.are.equal(0, value:_refresh_mask())
    value:_disconnect()
  end)
end)
