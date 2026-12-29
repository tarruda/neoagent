local assert = require("luassert")
local Applet = require("applet")

describe("Pane buffer surfaces images", function()
  local fixture = require("tests.helpers.pane_ui")()
  local surface = fixture.surface
  local lines = fixture.lines
  local image_backend = fixture.image_backend
  local new_image_system = fixture.new_image_system
  local image_layout = fixture.image_layout
  local pane = fixture.pane
  local floating_windows = fixture.floating_windows
  local ui = fixture.ui

  it("prepares and presents optional images through an ImageSystem", function()
    local function uint32(value)
      return string.char(
        math.floor(value / 16777216) % 256,
        math.floor(value / 65536) % 256,
        math.floor(value / 256) % 256,
        value % 256)
    end
    local png = "\137PNG\r\n\26\n\0\0\0\rIHDR"
      .. uint32(2) .. uint32(2)
    local batches, redraws = {}, 0
    local selected = image_backend({
      replace = function(_, owner, placements)
        batches[#batches + 1] = {
          owner = owner,
          placements = vim.deepcopy(placements),
        }
      end,
      redraw = function()
        redraws = redraws + 1
        return true
      end,
    })
    local images = Applet.ImageSystem._new({ _backend = selected })
    local errors = {}
    local value = pane({
      key = "images",
      image_system = images,
      on_error = function(err) errors[#errors + 1] = err end,
    })
    local host = surface("applet-images", true)
    value:_connect(host)
    value:update(ui.image({
      key = "image",
      source = {
        kind = "png_bytes",
        id = "test",
        data = png,
        revision = 1,
      },
      alt = "tiny",
      width = 4,
      height = 2,
    }))
    value:flush()
    assert(vim.wait(1000, function() return images.status == "available" end))
    value:flush()
    assert(vim.wait(1000, function()
      return next(images:snapshot().resources) ~= nil
    end))
    assert.is_true((value:flush()))
    assert.are.equal(0, #errors, vim.inspect(errors))
    local layout_image = assert(assert(value.layout).images.image)
    local first = assert(batches[#batches].placements[1])
    assert.are.equal(png, assert(first).resource.data)
    local image_line = vim.api.nvim_buf_get_lines(
      host.buffer, layout_image.row, layout_image.row + 1, false)[1]
    local position = vim.fn.screenpos((assert(assert(host.window)())), layout_image.row + 1,
      require("applet.util").byte_col((assert(image_line)), layout_image.col) + 1)
    assert.are.equal(position.row, assert(first).screen_row)
    assert.are.equal(position.col, assert(first).screen_col)
    assert.are.equal(layout_image.source_identity,
      images:snapshot(value).presented.image)

    vim.api.nvim__redraw({
      win = assert(host.window)(),
      range = { layout_image.row, layout_image.row + layout_image.height },
      valid = false,
      flush = true,
    })
    assert(vim.wait(1000, function() return redraws > 0 end))

    local overlap_buffer = vim.api.nvim_create_buf(false, true)
    local overlap_window = vim.api.nvim_open_win(overlap_buffer, true, {
      relative = "editor",
      row = position.row - 1,
      col = position.col - 1,
      width = layout_image.width,
      height = 1,
      style = "minimal",
      border = { "", "", "", "", "", "", "", "" },
      zindex = 100,
    })
    value.force_images = true
    assert.is_true((value:flush()))
    local clipped = assert(batches[#batches].placements[1])
    assert.are.same({
      row = 1,
      col = 0,
      width = layout_image.width,
      height = 1,
    }, assert(clipped).viewport)

    vim.api.nvim_win_set_config(overlap_window, { hide = true })
    value.force_images = true
    assert.is_true((value:flush()))
    assert.are.same({
      row = 0,
      col = 0,
      width = layout_image.width,
      height = layout_image.height,
    }, batches[#batches].placements[1].viewport)
    vim.api.nvim_win_close(overlap_window, true)
    vim.api.nvim_buf_delete(overlap_buffer, { force = true })

    local original_pumvisible, original_pum_getpos =
      vim.fn.pumvisible, vim.fn.pum_getpos
    vim.fn.pumvisible = function() return 1 end
    vim.fn.pum_getpos = function()
      return {
        col = assert(first).screen_col - 1,
        row = assert(first).screen_row - 1,
        width = assert(first).width,
        height = assert(first).height,
      }
    end
    value.force_images = true
    assert.is_true((value:flush()))
    assert.are.equal(0, #batches[#batches].placements)
    vim.fn.pumvisible, vim.fn.pum_getpos =
      original_pumvisible, original_pum_getpos

    local image_window = assert(assert(host.window)())
    vim.api.nvim_win_set_config(image_window, { hide = true })
    value.force_images = true
    assert.is_true((value:flush()))
    assert.are.equal(0, #batches[#batches].placements)
    vim.api.nvim_win_set_config(image_window, { hide = false })

    vim.wo[image_window].foldmethod = "manual"
    vim.wo[image_window].foldenable = true
    vim.api.nvim_win_call(image_window, function()
      vim.cmd("silent! 1,2fold")
    end)
    value.force_images = true
    assert.is_true((value:flush()))
    assert.are.equal(0, #batches[#batches].placements)
    vim.api.nvim_win_call(image_window, function()
      vim.cmd("silent! normal! zE")
    end)

    value:_disconnect()
    assert.are.equal(0, #batches[#batches].placements)
    images:destroy()
    assert.are.equal(0, #errors)
  end)

  it("clips floating image placements to the editor screen", function()
    local placed = {}
    local selected = image_backend({
      replace = function(_, _, placements)
        placed = vim.deepcopy(placements)
      end,
    })
    local images = Applet.ImageSystem._new({ _backend = selected })
    images.status = "available"
    local source_value = {
      kind = "png_bytes", id = "screen-clip", data = "png", revision = 1,
    }
    local identity = require("applet.image.source").identity(source_value)
    images.resources[identity] = {
      id = identity,
      data = "png",
      bytes = 3,
      width = 60,
      height = 20,
    }
    local value = pane({
      key = "screen-clipped-image",
      image_system = images,
    })
    local host, window = surface("applet-screen-clipped-image", true)
    vim.api.nvim_win_set_config(window(), {
      relative = "editor",
      row = 2,
      col = -3,
      fixed = true,
    })
    value:_connect(host)
    value:update(ui.image({
      key = "image",
      source = source_value,
      alt = "clipped",
      width = 8,
      height = 2,
      fit = "fill",
      align = "left",
    }))
    assert.is_true((value:flush()))
    assert.are.equal(1, #placed)
    assert.are.equal(1,
      placed[1].screen_col + placed[1].viewport.col)
    assert.is_true(placed[1].viewport.col > 0)
    assert.are.equal(8 - placed[1].viewport.col, placed[1].viewport.width)

    placed = {}
    vim.api.nvim_win_set_config(window(), {
      relative = "editor",
      row = 2,
      col = -20,
    })
    assert(value.surface_changed)(value)
    assert.is_true((value:flush()))
    assert.are.same({}, placed)
    assert.are.same({}, placed)
    images:destroy()
  end)

  it("places only image cells exposed by Applet container layers", function()
    local placed = {}
    local selected = image_backend({
      replace = function(_, _, placements)
        placed = vim.tbl_map(function(image)
          return vim.deepcopy(image.viewport)
        end, placements)
      end,
      redraw = function() return true end,
    })
    local images = Applet.ImageSystem._new({ _backend = selected })
    images.status = "available"
    local source_value = {
      kind = "png_bytes",
      id = "container-clipped",
      data = "png",
      revision = 1,
    }
    local identity = require("applet.image.source").identity(source_value)
    images.resources[identity] = {
      id = identity,
      data = "png",
      bytes = 3,
      width = 8,
      height = 4,
    }
    local value = pane({
      key = "container-clipped-image",
      image_system = images,
    })
    local host = surface("applet-container-clipped-image", false)
    value:_connect(host)
    value:update(ui.container({
      key = "stage",
      width = 8,
      height = 4,
      child = ui.image({
        key = "image",
        source = source_value,
        alt = "container clipped",
        width = 8,
        height = 4,
        fit = "fill",
        align = "left",
      }),
      layers = {
        ui.container({
          key = "occluder",
          position = { mode = "absolute", row = 1, col = 3, zindex = 1 },
          width = 3,
          height = 2,
          background = "NormalFloat",
        }),
        ui.container({
          key = "nested-occluder",
          position = { mode = "absolute", row = 1, col = 3, zindex = 2 },
          width = 2,
          height = 2,
          background = "NormalFloat",
        }),
      },
    }))
    assert.is_true((value:flush()))
    assert.are.same({
      { row = 0, col = 0, width = 8, height = 1 },
      { row = 1, col = 0, width = 3, height = 2 },
      { row = 1, col = 6, width = 2, height = 2 },
      { row = 3, col = 0, width = 8, height = 1 },
    }, placed)

    local layout_image = assert(value.reconcile_state.layout).images.image
    layout_image.visible = {
      { row = 0, col = 0, width = 8, height = 3 },
      { row = 2, col = 0, width = 8, height = 2 },
    }
    local reconcile = require("applet.pane.reconcile")
    reconcile.refresh_images({
      surface = host,
      state = value.reconcile_state,
      image_system = images,
      image_owner = value,
    })
    assert.are.same({ { first = 0, last = 4 } },
      assert(value.reconcile_state.image_redraw_provider).ranges)
    images:destroy()
  end)

  it("keeps image fragments canonical when overlapping floats reopen", function()
    local placed, active, redraws = {}, {}, 0
    local selected = image_backend({
      replace = function(_, _, placements)
        placed = vim.tbl_map(function(image)
          return vim.deepcopy(image.viewport)
        end, placements)
        active = vim.deepcopy(placed)
      end,
      redraw = function()
        redraws = redraws + 1
        return true
      end,
    })
    local images = Applet.ImageSystem._new({ _backend = selected })
    images.status = "available"
    local source_value = {
      kind = "png_bytes", id = "canonical-fragments",
      data = "png", revision = 1,
    }
    local identity = require("applet.image.source").identity(source_value)
    images.resources[identity] = {
      id = identity,
      data = "png",
      bytes = 3,
      width = 24,
      height = 8,
    }
    local value = pane({
      key = "canonical-image-fragments",
      image_system = images,
    })
    local host, window = surface("applet-canonical-image-fragments", true)
    value:_connect(host)
    value:update(ui.image({
      key = "image",
      source = source_value,
      alt = "canonical fragments",
      width = 24,
      height = 8,
      fit = "fill",
      align = "left",
    }))
    assert.is_true((value:flush()))
    local image = assert(value.layout).images.image
    local line = vim.api.nvim_buf_get_lines(
      host.buffer, image.row, image.row + 1, false)[1]
    local position = vim.fn.screenpos(window(), image.row + 1,
      require("applet.util").byte_col((assert(line)), image.col) + 1)

    ---@param borderless? boolean
    local function blocker(_, row, col, width, height, zindex, borderless)
      local buffer = vim.api.nvim_create_buf(false, true)
      ---@type vim.api.keyset.win_config
      local config = {
        relative = "editor",
        row = row,
        col = col,
        width = width,
        height = height,
        style = "minimal",
        zindex = zindex,
      }
      if not borderless then
        config.border = {
          { "", "Normal" }, { "", "Normal" },
          { "", "Normal" }, { "", "Normal" },
          { "", "Normal" }, { "", "Normal" },
          { "", "Normal" }, { "", "Normal" },
        }
      end
      local window_id = vim.api.nvim_open_win(buffer, false, config)
      local result = { buffer = buffer, window = window_id }
      function result:destroy()
        if vim.api.nvim_win_is_valid(self.window) then
          vim.api.nvim_win_close(self.window, true)
        end
        if vim.api.nvim_buf_is_valid(self.buffer) then
          vim.api.nvim_buf_delete(self.buffer, { force = true })
        end
      end
      floating_windows[#floating_windows + 1] = result
      return result
    end
    local first_config = {
      row = position.row,
      col = position.col + 3,
      width = 12,
      height = 4,
      zindex = 70,
    }
    local first = blocker("applet-canonical-first",
      first_config.row, first_config.col,
      first_config.width, first_config.height, first_config.zindex)
    blocker("applet-canonical-same-left",
      first_config.row, first_config.col, 6, first_config.height, 80, true)
    blocker("applet-canonical-second",
      position.row + 3, position.col + 9, 12, 4, 90)

    placed = {}
    value.force_images = true
    assert.is_true((value:flush()))
    local before = vim.deepcopy(placed)
    assert.is_true(#before > 1)

    first:destroy()
    blocker("applet-canonical-first-reopened",
      first_config.row, first_config.col,
      first_config.width, first_config.height, first_config.zindex)
    placed = {}
    value.force_images = true
    assert.is_true((value:flush()))
    assert.are.same({}, placed)
    assert.is_true(redraws > 0)
    assert.are.same(before, active)
    images:destroy()
  end)

  it("places the visible horizontal slice of an image", function()
    local reconcile = require("applet.pane.reconcile")
    local buffer = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buffer, 0, -1, false, {
      "0123456789          abcdefghij",
    })
    local window = vim.api.nvim_open_win(buffer, true, {
      relative = "editor",
      row = 1,
      col = 1,
      width = 10,
      height = 1,
      style = "minimal",
    })
    vim.wo[window].wrap = false
    vim.api.nvim_win_call(window, function()
      vim.api.nvim_win_set_cursor(window, { 1, 10 })
      vim.fn.winrestview({ topline = 1, leftcol = 10, lnum = 1, col = 10 })
    end)
    local state = {
      layout = image_layout({
          image = {
            row = 0,
            col = 10,
            width = 10,
            height = 1,
            source_identity = "horizontal",
            cell_width = 1, cell_height = 1, fit = "contain",
            visible = { { row = 0, col = 0, width = 10, height = 1 } },
          },
      }),
    }
    local placed, signature = {}, nil
    local image_system = new_image_system({
      snapshot = function()
        return { generation = 0, presented = {}, backend = "test", status = "available", resources = {}, cell_width = 1, cell_height = 1 }
      end,
      present = function(_, _, presentation)
        local next_signature = vim.inspect(presentation.placements)
        if next_signature == signature then return false end
        signature = next_signature
        placed = vim.deepcopy(presentation.placements)
        return true
      end,
    })
    local function refresh()
      return reconcile.refresh_images({
        surface = {
          buffer = buffer,
          window = function() return window end,
        },
        state = state,
        image_system = image_system,
        image_owner = state,
      })
    end
    local function scroll(leftcol)
      vim.api.nvim_win_call(window, function()
        local col = math.min(20, math.max(10, leftcol))
        vim.api.nvim_win_set_cursor(window, { 1, col })
        vim.fn.winrestview({
          topline = 1,
          leftcol = leftcol,
          lnum = 1,
          col = col,
        })
      end)
    end
    assert.are.equal(1, refresh())
    assert.are.same({ row = 0, col = 0, width = 10, height = 1 },
      placed[1].viewport)

    scroll(15)
    assert.are.equal(1, refresh())
    assert.are.same({ row = 0, col = 5, width = 5, height = 1 },
      placed[1].viewport)

    scroll(20)
    assert.are.equal(1, refresh())
    assert.are.same({}, placed)

    scroll(10)
    assert.are.equal(1, refresh())
    assert.are.same({ row = 0, col = 0, width = 10, height = 1 },
      placed[1].viewport)
    vim.api.nvim_win_close(window, true)
    assert.are.equal(1, refresh())
    assert.are.same({}, placed)
    vim.api.nvim_buf_delete(buffer, { force = true })
  end)

  it("submits fragmented images as one complete presentation", function()
    local reconcile = require("applet.pane.reconcile")
    local buffer = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buffer, 0, -1, false, {
      "    ", "    ",
    })
    local window = vim.api.nvim_open_win(buffer, true, {
      relative = "editor",
      row = 1,
      col = 1,
      width = 4,
      height = 2,
      style = "minimal",
    })
    local state = {
      layout = image_layout({
          image = {
            row = 0,
            col = 0,
            width = 4,
            height = 2,
            cell_width = 1,
            cell_height = 1,
            fit = "fill",
            source_identity = "fragmented",
            visible = {
              { row = 0, col = 0, width = 4, height = 1 },
              { row = 1, col = 0, width = 2, height = 1 },
            },
          },
      }),
    }
    local presentations = {}
    local owner = {}
    local changes = reconcile.refresh_images({
      surface = {
        buffer = buffer,
        window = function() return window end,
      },
      state = state,
      image_system = new_image_system({
        snapshot = function()
          return { generation = 0, presented = {}, backend = "test", status = "available", resources = {}, cell_width = 1, cell_height = 1 }
        end,
        present = function(_, received_owner, presentation)
          assert.are.equal(owner, received_owner)
          presentations[#presentations + 1] = vim.deepcopy(presentation)
          return true
        end,
      }),
      image_owner = owner,
    })
    assert.are.equal(1, changes)
    assert.are.equal(1, #presentations)
    assert.are.same({ image = "fragmented" }, presentations[1].slots)
    assert.are.equal(2, #presentations[1].placements)
    for _, placement in ipairs(presentations[1].placements) do
      assert.are.equal("image", placement.key)
      assert.is_nil(placement.resource)
    end

    vim.api.nvim_win_close(window, true)
    vim.api.nvim_buf_delete(buffer, { force = true })
  end)

  it("resolves a complete image batch before mutating the backend", function()
    local reconcile = require("applet.pane.reconcile")
    local buffer = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buffer, 0, -1, false, {
      "    ", "    ", "    ",
    })
    local window = vim.api.nvim_open_win(buffer, true, {
      relative = "editor",
      row = 1,
      col = 1,
      width = 4,
      height = 3,
      style = "minimal",
    })
    local images = {}
    for _, key in ipairs({ "first", "second", "third" }) do
      images[key] = {
        row = 0,
        col = 0,
        width = 2,
        height = 1,
        cell_width = 1,
        cell_height = 1,
        fit = "fill",
        source_identity = key,
      }
    end
    local iteration = {}
    for key in pairs(images) do iteration[#iteration + 1] = key end
    images[assert(iteration[#iteration])].row = 1

    local presentations = 0
    local screenpos = vim.fn.screenpos
    vim.fn.screenpos = function(target, row, col)
      if row == 2 then error("image resolution failed") end
      return screenpos(target, row, col)
    end
    local refreshed, refresh_error = pcall(reconcile.refresh_images, {
      surface = {
        buffer = buffer,
        window = function() return window end,
      },
      state = {
        layout = image_layout(images),
      },
      image_system = new_image_system({
        present = function()
          presentations = presentations + 1
          return true
        end,
      }),
      image_owner = {},
    })
    vim.fn.screenpos = screenpos
    vim.api.nvim_win_close(window, true)
    vim.api.nvim_buf_delete(buffer, { force = true })

    assert.is_false(refreshed)
    assert.matches("image resolution failed", tostring(refresh_error))
    assert.are.equal(0, presentations)
  end)

  it("rejects image fragments whose screen rows are discontinuous", function()
    local reconcile = require("applet.pane.reconcile")
    local buffer = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buffer, 0, -1, false,
      { "xx", "xx", "xx" })
    local window = vim.api.nvim_open_win(buffer, true, {
      relative = "editor",
      row = 1,
      col = 1,
      width = 4,
      height = 3,
      style = "minimal",
    })
    local placements = 0
    local state = {
      layout = image_layout({
          image = {
            row = 0,
            col = 0,
            width = 2,
            height = 3,
            source_identity = "discontinuous",
            cell_width = 1, cell_height = 1, fit = "contain",
            visible = { { row = 0, col = 0, width = 2, height = 3 } },
          },
      }),
    }
    local presentations = 0
    local image_system = new_image_system({
      snapshot = function()
        return { generation = 0, presented = {}, backend = "test", status = "available", resources = {}, cell_width = 1, cell_height = 1 }
      end,
      present = function(_, _, presentation)
        presentations = presentations + 1
        placements = #presentation.placements
        return true
      end,
    })
    local screenpos = vim.fn.screenpos
    vim.fn.screenpos = function(_, row)
      return { row = row == 1 and 10 or row + 10, col = 5 }
    end
    local refreshed, refresh_error = pcall(reconcile.refresh_images, {
      surface = {
        buffer = buffer,
        window = function() return window end,
      },
      state = state,
      image_system = image_system,
      image_owner = state,
      image_namespace = vim.api.nvim_create_namespace(
        "applet-discontinuous-image"),
    })
    vim.fn.screenpos = screenpos
    vim.api.nvim_win_close(window, true)
    vim.api.nvim_buf_delete(buffer, { force = true })
    assert(refreshed, refresh_error)
    assert.are.equal(1, presentations)
    assert.are.equal(0, placements)
  end)

  it("contains image request failures and reports each rejected source once", function()
    local mode = "throw"
    local references = {}
    local image_system = new_image_system({
      subscribe = function() return function() end end,
      snapshot = function()
        return {
          backend = "test", cell_width = 1, cell_height = 1,
          status = "unavailable",
          generation = 0,
          resources = {},
          presented = {},
        }
      end,
      set_references = function(_, _, value)
        references = vim.deepcopy(value)
      end,
      present = function() return false end,
      clear = function() end,
      request = function()
        if mode == "throw" then error("request exploded") end
        return nil, "image rejected"
      end,
    })
    local errors = {}
    local value = pane({
      key = "image-errors",
      image_system = image_system,
      on_error = function(err) errors[#errors + 1] = err end,
    })
    local host = surface("applet-image-errors", true)
    value:_connect(host)
    local image = ui.image({
      key = "image",
      source = { kind = "png_bytes", id = "test", data = "bad", revision = 1 },
      alt = "bad",
      width = 2,
      height = 1,
    })
    value:_prepare_images(image)
    mode = "reject"
    value:_prepare_images(image)
    value:_prepare_images(image)
    assert.are.equal(2, #errors)
    assert.are.equal("image", errors[1].phase)
    assert.matches("request exploded", errors[1].message)
    assert.matches("image rejected", errors[2].message)

    local replacement = vim.deepcopy(image)
    replacement.source.revision = 2
    value:_prepare_images(replacement)
    assert.are.equal(3, #errors)
    assert.are.equal(1, vim.tbl_count(assert(value.image_errors)))
    assert.is_truthy(assert(value.image_errors)[
      require("applet.image.source").identity(replacement.source)])

    value:update(image)
    assert.is_true((value:flush()))
    assert.is_truthy(next(references))
    value:update({ type = "unknown", key = "invalid" } --[[@as Applet.Node]])
    assert.is_nil((value:flush()))
    assert.is_nil(next(references))
  end)

  it("presents scrolling images immediately despite a content cadence", function()
    local source_value = {
      kind = "png_bytes", id = "scroll-image", data = "png", revision = 1,
    }
    local identity = require("applet.image.source").identity(source_value)
    local resource = {
      id = identity, data = "png", bytes = 3, width = 4, height = 12,
    }
    local placed, presented = {}, {}
    local presentation_signature
    local image_system = new_image_system({
      subscribe = function() return function() end end,
      snapshot = function()
        return {
          backend = "test", cell_width = 1, cell_height = 1,
          status = "available",
          generation = 1,
          resources = {
            [identity] = {
              id = identity, width = resource.width, height = resource.height,
            },
          },
          presented = presented,
        }
      end,
      request = function() return resource end,
      set_references = function() end,
      present = function(_, _, presentation)
        local signature = vim.inspect(presentation)
        if signature == presentation_signature then return false end
        presentation_signature = signature
        presented = vim.deepcopy(presentation.slots)
        for _, image in ipairs(presentation.placements) do
          placed[#placed + 1] = vim.deepcopy(image)
        end
        return true
      end,
      clear = function() end,
    })
    local value = pane({
      key = "scroll-image",
      frame_interval_ms = 10000,
      image_system = image_system,
    })
    local host, window = surface("applet-scroll-image", true)
    value:_connect(host)
    local function content()
      return ui.image({
        key = "image",
        source = source_value,
        alt = "scrolling image",
        width = 4,
        height = 12,
        fit = "fill",
        align = "left",
      })
    end
    value:update(content())
    assert.is_true((value:flush()))
    assert.are.equal(1, #placed)
    assert.are.same({ row = 0, col = 0, width = 4, height = 8 },
      placed[1].viewport)

    value:update(content())
    assert.is_false(value:is_settled())
    vim.api.nvim_win_call(window(), function()
      vim.api.nvim_win_set_cursor(0, { 12, 0 })
      vim.cmd("normal! zb")
    end)
    vim.api.nvim_exec_autocmds("WinScrolled", {})
    assert.is_true(assert(value.domain):flush())
    assert.is_true(value:is_settled())
    assert.are.equal(2, #placed)
    assert.are.same({ row = 4, col = 0, width = 4, height = 8 },
      placed[2].viewport)
  end)

  it("replaces changed images and retains stable presentations", function()
    local resources, presented = {}, {}
    local placements, requests, presentations = 0, 0, 0
    local active, signature = {}, nil
    local image_generation = 0
    local image_system = new_image_system({
      subscribe = function() return function() end end,
      request = function(_, value)
        requests = requests + 1
        local id = require("applet.image.source").identity(value)
        image_generation = value.revision
        resources[id] = {
          id = id,
          content_id = value.revision,
          width = 1,
          height = 1,
        }
        return resources[id]
      end,
      snapshot = function()
        return {
          backend = "test", cell_width = 1, cell_height = 1,
          status = "available",
          generation = image_generation,
          resources = resources,
          presented = presented,
        }
      end,
      set_references = function() end,
      present = function(_, _, presentation)
        presentations = presentations + 1
        local next_signature = vim.inspect(presentation)
        if next_signature == signature then return false end
        signature = next_signature
        placements = placements + 1
        active = vim.deepcopy(presentation.placements)
        presented = vim.deepcopy(presentation.slots)
        return true
      end,
      clear = function() end,
    })
    local errors = {}
    local value = pane({
      key = "image-diffs",
      image_system = image_system,
      on_error = function(err) errors[#errors + 1] = err end,
    })
    local host, image_window = surface("applet-image-diffs", true)
    value:_connect(host)
    local function content(text, revision)
      return ui.column({ key = "content", children = {
        ui.text({ key = "text", text = text }),
        ui.image({
          key = "image",
          source = { kind = "png_bytes", id = "test", data = "png", revision = revision },
          alt = "image",
          width = 2,
          height = 1,
        }),
      } })
    end
    value:update(content("one", 1))
    value:flush()
    assert.is_truthy(assert(value.layout).images.image)
    assert.are.equal(1, assert(value.layout).image_generation)
    assert.are.equal(1, placements)
    value:update(content("one", 2))
    value:flush()
    assert.are.equal(2, assert(value.layout).image_generation)
    assert.are.equal(2, placements)
    local stable_requests = requests
    local stable_presentations = presentations
    value:update(content("two", 2))
    value:flush()
    assert.are.equal(0, #errors, vim.inspect(errors))
    assert.are.equal(2, placements)
    assert.are.same({
      requests = stable_requests,
      presentations = stable_presentations,
    }, {
      requests = requests,
      presentations = presentations,
    })

    vim.api.nvim_win_set_height(image_window(), 1)
    value:flush()
    assert.are.same({}, active)
    vim.api.nvim_win_set_height(image_window(), 8)
    value:flush()
    assert.are.equal(4, placements)
    value:update(ui.text({ key = "text-only", text = "done" }))
    value:flush()
    assert.are.same({}, active)
  end)

  it("keeps the presented image while a desired revision prepares", function()
    local source_module = require("applet.image.source")
    local resources, callbacks, presented = {}, {}, {}
    local references, batches = {}, {}
    local presentation_signature
    local generation = 1
    local rejected = {}
    local image_system = new_image_system({
      subscribe = function(_, callback)
        callbacks[callback] = true
        return function() callbacks[callback] = nil end
      end,
      request = function(_, source)
        local identity = source_module.identity(source)
        if rejected[identity] then return nil, "candidate rejected" end
        return resources[identity]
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
      set_references = function(_, _, value)
        references = vim.deepcopy(value)
      end,
      present = function(_, _, presentation)
        local signature = vim.inspect(presentation)
        if signature == presentation_signature then return false end
        presentation_signature = signature
        batches[#batches + 1] = vim.deepcopy(presentation)
        presented = vim.deepcopy(presentation.slots)
        return true
      end,
      clear = function()
        presented = {}
        return true
      end,
    })
    local errors = {}
    local value = pane({
      key = "staged-image",
      image_system = image_system,
      on_error = function(err) errors[#errors + 1] = err end,
    })
    local host = surface("applet-staged-image", true)
    value:_connect(host)
    local function source(revision)
      return {
        kind = "png_bytes",
        id = "preview",
        data = "frame-" .. revision,
        revision = revision,
      }
    end
    local function identity(revision)
      return source_module.identity(source(revision))
    end
    local function content(text, revision)
      return ui.column({ key = "content", children = {
        ui.text({ key = "status", text = text }),
        ui.image({
          key = "preview:image",
          source = source(revision),
          alt = "preview",
          width = 4,
          height = 2,
        }),
      } })
    end
    local function prepare(revision)
      local id = identity(revision)
      resources[id] = { id = id, width = 4, height = 2 }
      generation = generation + 1
      for callback in pairs(callbacks) do callback() end
    end

    prepare(1)
    value:update(content("one", 1))
    assert(value:flush())
    assert.are.equal(identity(1),
      assert(value.layout).images["preview:image"].source_identity)
    assert.are.equal(1, #batches)

    value:update(content("two", 2))
    assert(value:flush())
    assert.are.equal("two", lines(host.buffer)[1])
    assert.are.equal(identity(1),
      assert(value.layout).images["preview:image"].source_identity)
    assert.are.equal(1, #batches)
    assert.is_nil(references[identity(1)])
    assert.is_true(references[identity(2)])

    value:update(content("three", 3))
    assert(value:flush())
    assert.are.equal(identity(1),
      assert(value.layout).images["preview:image"].source_identity)
    assert.is_nil(references[identity(2)])
    assert.is_true(references[identity(3)])

    prepare(3)
    assert(value:flush())
    assert.are.equal(identity(3),
      assert(value.layout).images["preview:image"].source_identity)
    assert.are.equal(2, #batches)
    assert.are.equal(identity(3),
      presented["preview:image"])

    rejected[identity(4)] = true
    value:update(content("four", 4))
    assert(value:flush())
    assert.are.equal("four", lines(host.buffer)[1])
    assert.are.equal(identity(3),
      assert(value.layout).images["preview:image"].source_identity)
    assert.are.equal(1, #errors)
    assert.matches("candidate rejected", errors[1].message)

    value:update(ui.text({ key = "done", text = "done" }))
    assert(value:flush())
    assert.is_nil(assert(value.layout).images["preview:image"])
    assert.are.equal(0, #batches[#batches].placements)
    assert.is_nil(next(references))
  end)
end)
