local assert = require("luassert")
local Applet = require("applet")

describe("Pane buffer surfaces scenes", function()
  local fixture = require("tests.helpers.pane_ui")()
  local tree = fixture.tree
  local surface = fixture.surface
  local lines = fixture.lines
  local image_backend = fixture.image_backend
  local new_image_system = fixture.new_image_system
  local pane = fixture.pane
  local ui = fixture.ui

  it("defers drawing retained layer movements until the screen redraws", function()
    local value = pane({ key = "deferred-layer-movement" })
    local host, window = surface("applet-deferred-layer-movement", true)
    value:_connect(host)
    value:update(ui.container({
      key = "stage", width = 12, height = 3,
      layers = { ui.container({
        key = "moving",
        position = { mode = "absolute", row = 0, col = 0 },
        width = 4, height = 1,
        child = ui.text({ key = "label", text = "MOVE" }),
      }) },
    }))
    assert.is_true((value:flush()))
    vim.api.nvim__redraw({ win = window(), valid = false, flush = true })

    local marks = {}
    local set_extmark = vim.api.nvim_buf_set_extmark
    vim.api.nvim_buf_set_extmark = function(buffer, namespace, row, col, opts)
      if namespace == value.scene_namespace and opts.ephemeral then
        marks[#marks + 1] = {
          row = row, col = opts.virt_text_win_col, text = opts.virt_text,
        }
      end
      return set_extmark(buffer, namespace, row, col, opts)
    end
    local ok, err = pcall(function()
      for col = 1, 4 do
        assert.is_true(value:set_position("moving", { row = 2, col = col }))
        assert.is_true((value:flush()))
      end
      assert.are.equal(0, #marks, "movement drew before the screen redraw")
      vim.api.nvim__redraw({ win = window(), valid = false, flush = true })
      assert.are.same({ {
        row = 2, col = 4, text = { { "MOVE", "Normal" } },
      } }, marks)
    end)
    vim.api.nvim_buf_set_extmark = set_extmark
    assert(ok, err)
  end)

  it("moves retained container layers without rebuilding their surface", function()
    ---@type Applet.ActionEvent<Applet.Pane>?
    local chosen
    local value = pane({
      key = "retained-layer-movement",
      handlers = {
        choose = function(event) chosen = event.payload.value end,
      },
    })
    local host, window = surface("applet-retained-layer-movement", true)
    value:_connect(host)
    value:update(ui.scope({
      key = "scope",
      bindings = { {
        lhs = "<CR>",
        action = ui.action("applet.target.activate"),
      } },
      child = ui.container({
        key = "stage",
        width = 12,
        height = 3,
        child = ui.target({
          key = "lower",
          action = ui.action("choose", { value = "lower" }),
          child = ui.text({ key = "lower:text", text = "lower surface" }),
        }),
        layers = {
          ui.container({
            key = "upper:container",
            position = { mode = "absolute", row = 0, col = 1, zindex = 4 },
            width = 5,
            height = 1,
            child = ui.target({
              key = "upper",
              action = ui.action("choose", { value = "upper" }),
              child = ui.text({ key = "upper:text", text = "UPPER" }),
            }),
          }),
        },
      }),
    }))
    assert.is_true((value:flush()))
    local before = value:_stats()
    local changedtick = vim.api.nvim_buf_get_changedtick(host.buffer)

    assert.is_true(value:set_position("upper:container", {
      mode = "absolute",
      row = 2,
      col = 6,
      zindex = 8,
    }))
    assert.is_true((value:flush()))
    assert.are.equal(changedtick,
      vim.api.nvim_buf_get_changedtick(host.buffer))
    local after = value:_stats()
    assert.are.equal(before.renders, after.renders)
    assert.are.equal(before.region_compilations, after.region_compilations)
    assert.are.equal(before.layer_compilations, after.layer_compilations)
    assert.are.equal(before.composed_cells, after.composed_cells)
    assert.are.equal(before.line_splices, after.line_splices)
    assert.are.equal(before.extmark_writes, after.extmark_writes)
    assert.are.equal(before.position_updates + 1, after.position_updates)

    vim.api.nvim_win_set_cursor(window(), { 3, 7 })
    assert.is_true(require("applet.pane.input").dispatch(value, "n", "<CR>"))
    assert.are.equal("upper", chosen)
    vim.api.nvim_win_set_cursor(window(), { 1, 2 })
    assert.is_true(require("applet.pane.input").dispatch(value, "n", "<CR>"))
    assert.are.equal("lower", chosen)

    vim.api.nvim_win_set_width(window(), 41)
    assert(value.surface_changed)(value)
    assert.is_true((value:flush()))
    vim.api.nvim_win_set_cursor(window(), { 3, 7 })
    assert.is_true(require("applet.pane.input").dispatch(value, "n", "<CR>"))
    assert.are.equal("upper", chosen)
  end)

  for _, reposition in ipairs({ false, true }) do
    it("recovers retained " .. (reposition and "placement" or "content") .. " after native chrome rejection", function()
      local value = pane({ key = "retained-chrome-recovery" })
      local host, window = surface("applet-retained-chrome-recovery", true)
      host.chrome = require("applet.chrome").new({ window = window(), descriptor = {
        chrome = { top = 1, right = 1, bottom = 1, left = 1 },
      } }, "floating")
      local apply_chrome = host.chrome.apply
      local reject_chrome = false
      host.chrome.apply = function(chrome, options)
        if reject_chrome then
          error("synthetic border rejection")
        end
        apply_chrome(chrome, options)
      end
      local root = ui.container({ key = "stage", width = 12, height = 3,
        child = ui.text({ key = "base", text = "base" }),
        layers = { ui.container({ key = "moving", width = 4, height = 1,
          position = { mode = "absolute", row = 1, col = 1 },
          child = ui.text({ key = "overlay", text = "move" }),
        }) },
      })
      value:_connect(host)
      value:update({ root = root, chrome = { title = { { text = "Managed" } } } })
      assert(value:flush())
      local committed = value.layout
      local before = value:_stats()
      local native = vim.api.nvim_win_get_config(window())
      native.title, native.border = "", "none"
      vim.api.nvim_win_set_config(window(), native)
      assert(value.surface_changed)(value, { chrome = true })
      reject_chrome = true
      if reposition then
        assert.is_true(value:set_position("moving", { col = 4 }))
      end
      local accepted, err = value:flush()
      assert.is_nil(accepted)
      assert.are.equal("commit", assert(err).phase)
      assert.matches("border rejection", assert(err).message)
      assert.are.equal(committed, value.layout)
      assert.are.equal(before.commits, value:_stats().commits)

      native.border = "single"
      vim.api.nvim_win_set_config(window(), native)
      assert(value.surface_changed)(value, { chrome = true })
      reject_chrome = false
      assert(value:flush())
      assert.are.equal("Managed", vim.api.nvim_win_get_config(window()).title[1][1])
      if reposition then
        local scene = assert(value.current_scene)
        assert.are.equal(4, assert(scene.layers[assert(scene.positions).moving]).col)
      end
    end)
  end

  it("rejects missing view targets before replacing its committed layout", function()
    local value = pane({ key = "invalid-view-target", handlers = { open = function() end } })
    local host = surface("applet-invalid-view-target", true)
    value:_connect(host)
    value:update(tree("retained"))
    assert(value:flush())
    local committed = value.layout
    for _, view in ipairs({
      { initial_target = "missing" },
      { target_intent = { key = "select", select = "missing" } },
      { target_intent = { key = "reveal", select = "message:target", reveal = "missing" } },
    }) do
      local replacement = tree("unpublished")
      replacement.view = view
      value:update(replacement)
      local accepted, err = value:flush()
      assert.is_nil(accepted)
      assert.are.equal("compile", assert(err).phase)
      assert.matches("must name a target", assert(err).message)
      assert.are.equal(committed, value.layout)
      assert.are.equal("retained", lines(host.buffer)[1])
    end
    value:update(tree("recovered"))
    assert(value:flush())
    assert.is_true(value:reveal_target("message:target"))
    assert.are.equal("recovered", lines(host.buffer)[1])
  end)

  it("repaints retained images after placement changes", function()
    local placed = {}
    local selected = image_backend({
      replace = function(_, _, placements)
        for _, image in ipairs(placements) do
          placed[#placed + 1] = vim.deepcopy(image)
        end
      end,
    })
    local images = Applet.ImageSystem._new({ _backend = selected })
    images.status = "available"
    local source_value = {
      kind = "png_bytes",
      id = "retained-position",
      data = "png",
      revision = 1,
    }
    local identity = require("applet.image.source").identity(source_value)
    images.resources[identity] = {
      id = identity,
      data = "png",
      bytes = 3,
      width = 4,
      height = 2,
    }
    local value = pane({
      key = "retained-image-position",
      image_system = images,
    })
    local host = surface("applet-retained-image-position", true)
    value:_connect(host)
    value:update(ui.container({
      key = "stage",
      width = 10,
      height = 4,
      layers = {
        ui.container({
          key = "image:container",
          position = { mode = "absolute", row = 0, col = 0, zindex = 1 },
          width = 4,
          height = 2,
          child = ui.image({
            key = "image",
            source = source_value,
            alt = "retained position",
            width = 4,
            height = 2,
            fit = "fill",
            align = "left",
          }),
        }),
      },
    }))
    assert.is_true((value:flush()))
    assert.are.equal(1, #placed)
    local before = value:_stats()
    local first_row, first_col = placed[1].screen_row, placed[1].screen_col

    assert.is_true(value:set_position("image:container", { row = 1, col = 3 }))
    assert.is_true((value:flush()))
    local after = value:_stats()
    assert.are.equal(2, #placed)
    assert.are.equal(first_row + 1, placed[2].screen_row)
    assert.are.equal(first_col + 3, placed[2].screen_col)
    assert.are.equal(1, assert(value.layout).images.image.row)
    assert.are.equal(3, assert(value.layout).images.image.col)
    assert.are.equal(before.renders, after.renders)
    assert.are.equal(before.position_updates + 1, after.position_updates)
    images:destroy()
  end)

  it("applies a prepared image generation during retained scene movement", function()
    local Source = require("applet.image.source")
    local resources, callbacks, presented, generation = {}, {}, {}, 0
    local image_system = new_image_system({
      subscribe = function(_, callback)
        callbacks[callback] = true
        return function() callbacks[callback] = nil end
      end,
      request = function(_, value)
        return resources[Source.identity(value)]
      end,
      snapshot = function()
        return {
          backend = "test", cell_width = 1, cell_height = 1,
          status = "available",
          generation = generation,
          resources = resources,
          presented = presented,
        }
      end,
      set_references = function() end,
      present = function(_, _, presentation)
        presented = vim.deepcopy(presentation.slots)
        return true
      end,
      clear = function() end,
    })
    local function source_value(revision)
      return {
        kind = "png_bytes",
        id = "moving-preview",
        data = "frame-" .. revision,
        revision = revision,
      }
    end
    local function identity(revision)
      return Source.identity(source_value(revision))
    end
    local function prepare(revision)
      local id = identity(revision)
      resources[id] = { id = id, width = 4, height = 2 }
      generation = generation + 1
      for callback in pairs(callbacks) do callback() end
    end
    local function content(revision)
      return ui.container({
        key = "stage",
        width = 10,
        height = 4,
        layers = {
          ui.container({
            key = "moving",
            position = { mode = "absolute", row = 0, col = 0 },
            width = 4,
            height = 2,
            child = ui.image({
              key = "preview",
              source = source_value(revision),
              alt = "moving preview",
              width = 4,
              height = 2,
            }),
          }),
        },
      })
    end

    local value = pane({
      key = "retained-image-generation",
      image_system = image_system,
    })
    local host = surface("applet-retained-image-generation", true)
    value:_connect(host)
    prepare(1)
    value:update(content(1))
    assert.is_true((value:flush()))
    assert.are.equal(identity(1), assert(value.layout).images.preview.source_identity)

    value:update(content(2))
    assert.is_true((value:flush()))
    assert.are.equal(identity(1), assert(value.layout).images.preview.source_identity)
    assert.is_true(value:set_position("moving", { row = 1, col = 3 }))
    prepare(2)
    assert.is_true((value:flush()))
    assert.are.equal(identity(2), assert(value.layout).images.preview.source_identity)
  end)

  it("draws clipped retained Unicode layers with their highlights", function()
    ---@type table<integer, vim.api.keyset.set_decoration_provider>
    local providers = {}
    local set_provider = vim.api.nvim_set_decoration_provider
    vim.api.nvim_set_decoration_provider = function(namespace, callbacks)
      providers[namespace] = callbacks
      return set_provider(namespace, callbacks)
    end

    local value = pane({ key = "retained-layer-drawing" })
    local host, window = surface("applet-retained-layer-drawing", true)
    local rendered, render_error = pcall(function()
      value:_connect(host)
      value:update(ui.container({
        key = "stage",
        width = 10,
        height = 3,
        background = "NormalFloat",
        child = ui.text({
          key = "base",
          background = "Visual",
          runs = { {
            text = "A界B",
            groups = { { group = "String", priority = 120 } },
          } },
        }),
        layers = {
          ui.container({
            key = "overlay",
            position = { mode = "absolute", row = 0, col = 1, zindex = 0 },
            width = 4,
            height = 1,
            child = ui.text({
              key = "overlay:text",
              background = "Statement",
              runs = { {
                text = "XY",
                groups = { { group = "ErrorMsg", priority = 120 } },
              } },
            }),
          }),
        },
      }))
      assert.is_true((value:flush()))
    end)
    vim.api.nvim_set_decoration_provider = set_provider
    assert(rendered, render_error)

    local callbacks = assert(providers[value.scene_namespace])
    assert.is_true(assert(callbacks.on_win)(nil, window(), host.buffer))
    assert.is_false(assert(callbacks.on_win)(nil, window() + 1000, host.buffer))
    assert.is_false(assert(callbacks.on_win)(nil, window(), host.buffer + 1000))

    ---@type {buffer: integer, row: integer, col: integer, options: vim.api.keyset.set_extmark}[]
    local marks = {}
    local set_extmark = vim.api.nvim_buf_set_extmark
    vim.api.nvim_buf_set_extmark = function(buffer, namespace, row, col, opts)
      if namespace == value.scene_namespace and opts.ephemeral then
        marks[#marks + 1] = {
          buffer = buffer,
          row = row,
          col = col,
          options = vim.deepcopy(opts),
        }
        return #marks
      end
      return set_extmark(buffer, namespace, row, col, opts)
    end
    local scene_provider = assert(value.reconcile_state.scene_provider)
    local scene_binding = assert(scene_provider.binding)
    local clipped_layer = assert(scene_binding.layers[1])
    local original_clip = clipped_layer.clip
    local drawn, draw_error = pcall(function()
      clipped_layer.clip = { row = 1, col = 0, width = 10, height = 1 }
      assert(callbacks.on_line)(nil, nil, host.buffer, 0)
      clipped_layer.clip = original_clip
      marks = {}
      assert(callbacks.on_line)(nil, nil, host.buffer + 1000, 0)
      assert(callbacks.on_line)(nil, nil, host.buffer, -1)
      assert(callbacks.on_line)(nil, nil, host.buffer, 3)
      assert(callbacks.on_line)(nil, nil, host.buffer, 0)
      assert(callbacks.on_line)(nil, nil, host.buffer, 0)
      assert(callbacks.on_line)(nil, nil, host.buffer, 1)
      assert(callbacks.on_line)(nil, nil, host.buffer, 2)
    end)
    clipped_layer.clip = original_clip
    vim.api.nvim_buf_set_extmark = set_extmark
    assert(drawn, draw_error)

    assert.are.equal(8, #marks)
    local function mark(priority, occurrence)
      local found = 0
      for _, candidate in ipairs(marks) do
        if candidate.options.priority == priority then
          found = found + 1
          if found == (occurrence or 1) then return candidate end
        end
      end
    end
    local base = assert(mark(1002))
    assert.are.equal(0, base.options.virt_text_win_col)
    assert.are.same({
      { "A界B", "String" },
      { "      ", "Visual" },
    }, base.options.virt_text)
    local overlay = assert(mark(1003))
    assert.are.equal(1, overlay.options.virt_text_win_col)
    assert.are.same({
      { "XY", "ErrorMsg" },
      { "  ", "Statement" },
    }, overlay.options.virt_text)
    assert.are.same(base.options.virt_text, assert(mark(1002, 2)).options.virt_text)

    local changedtick = vim.api.nvim_buf_get_changedtick(host.buffer)
    local before = value:_stats()
    assert.is_true(value:set_position("overlay", { col = 3 }))
    assert.is_true((value:flush()))
    local after = value:_stats()
    assert.are.equal(changedtick,
      vim.api.nvim_buf_get_changedtick(host.buffer))
    assert.are.equal(before.renders, after.renders)
    assert.are.equal(before.position_updates + 1, after.position_updates)

    value:destroy()
    assert.is_false(assert(callbacks.on_win)(nil, window(), host.buffer))
    assert(callbacks.on_line)(nil, nil, host.buffer, 0)
  end)

  it("reconciles replacement retained scenes and restores their provider", function()
    local value = pane({ key = "retained-scene-replacement" })
    local host = surface("applet-retained-scene-replacement", true)
    local function content(key, text)
      return ui.container({
        key = key,
        width = 8,
        height = 2,
        child = ui.text({ key = key .. ":text", text = text }),
        layers = {
          ui.container({
            key = "movable",
            position = { mode = "absolute", row = 1, col = 1, zindex = 1 },
            width = 2,
            height = 1,
            child = ui.text({ key = key .. ":layer", text = "xx" }),
          }),
        },
      })
    end
    value:_connect(host)
    value:update(content("first", "one"))
    assert.is_true((value:flush()))
    local changedtick = vim.api.nvim_buf_get_changedtick(host.buffer)
    local first_provider = assert(value.reconcile_state.scene_provider)

    value:update(content("second", "two"))
    assert.is_true((value:flush()))
    assert.are.equal("unchanged", value.reconcile_state.content_result)
    assert.are.equal(changedtick,
      vim.api.nvim_buf_get_changedtick(host.buffer))

    require("applet.pane.scene").clear(first_provider)
    value.reconcile_state.scene_provider = nil
    assert.is_true(value:set_position("movable", { col = 4 }))
    assert.is_true((value:flush()))
    assert.is_table(value.reconcile_state.scene_provider)
    assert.are_not.equal(first_provider, value.reconcile_state.scene_provider)
  end)
end)
