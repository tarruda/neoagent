local assert = require("luassert")
local Applet = require("applet")

describe("Pane buffer surfaces regions", function()
  local fixture = require("tests.helpers.pane_ui")()
  local tree = fixture.tree
  local surface = fixture.surface
  local lines = fixture.lines
  local mapping = fixture.mapping
  local new_image_system = fixture.new_image_system
  local pane = fixture.pane
  local ui = fixture.ui
  local widgets = fixture.widgets
  local get_extmarks = fixture.get_extmarks
  local get_extmark_by_id = fixture.get_extmark_by_id

  it("restores document content and actions when revisiting matching Region keys and revisions", function()
    local selected
    local value = pane({
      key = "document-cache",
      handlers = {
        open = function(event)
          selected = (event.payload --[[@as {document: string}]]).document
        end,
      },
    })
    local host = surface("applet-document-cache")
    value:_connect(host)
    for _, key in ipairs({ "a", "b", "a", "a" }) do
      value:update({
        cache_key = key,
        root = ui.scope({
          key = "document",
          bindings = { { mode = "n", lhs = "<CR>", action = ui.action("applet.target.activate") } },
          child = ui.region({
            key = "body",
            revision = 1,
            child = ui.target({
              key = "open",
              action = ui.action("open", { document = key }),
              child = ui.text({ key = "text", text = "document " .. key }),
            }),
          }),
        }),
      })
      assert(value:flush())
      assert.are.same({ "document " .. key }, lines(host.buffer))
      assert.is_true(require("applet.pane.input").dispatch(value, "n", "<CR>"))
      assert.are.equal(key, selected)
    end
    assert.are.equal(2, value:_stats().region_compilations)
    assert.are.equal(1, value:_stats().region_reuses)
  end)

  it("loads document images independently when Region keys and revisions match", function()
    local source = require("applet.image.source")
    local images = new_image_system({})
    local reads = {}
    local value = pane({
      key = "document-images",
      image_system = images,
      read_image_resource = function(resource, _, done)
        reads[resource.id] = true
        done("\137PNG\r\n\26\n\0\0\0\rIHDR\0\0\0\4\0\0\0\2")
        return function() end
      end,
    })
    local host = surface("applet-document-images", true)
    value:_connect(host)
    for _, key in ipairs({ "a", "b", "a" }) do
      local image = { kind = "png_resource", id = key, revision = 1 }
      value:update({
        cache_key = key,
        root = ui.region({
          key = "body",
          revision = 1,
          child = ui.image({ key = "image", source = image, alt = "document " .. key, width = 4, height = 2 }),
        }),
      })
      assert(value:flush())
      assert.is_true(reads[key], "the selected document's image was not requested")
      local identity = source.identity(image)
      assert(
        vim.wait(1000, function()
          return images:snapshot(value).resources[identity] ~= nil
        end),
        "the selected document's image did not load"
      )
      assert(value:flush())
      assert.are.equal(identity, assert(assert(value.layout).images.image).source_identity)
    end
  end)

  for _, kind in ipairs({ "root", "region", "layer" }) do
    it("refreshes active and inactive " .. kind .. " layouts after native character widths change", function()
      local previous = vim.o.ambiwidth
      local value = pane({ key = "document-widths-" .. kind })
      local host, window = surface("applet-document-widths-" .. kind, true)
      vim.api.nvim_win_set_width(window(), 4)
      value:_connect(host)
      ---@param key string
      ---@return Applet.Tree
      local function document(key)
        local content = ui.target({
          key = key .. ":target",
          child = ui.text({ key = key .. ":text", text = "····", wrap = "word" }),
        })
        ---@type Applet.Node
        local root = content
        if kind == "region" then
          root = ui.region({ key = key .. ":body", revision = 1, child = content })
        elseif kind == "layer" then
          root = ui.container({
            key = key .. ":stage",
            width = 4,
            height = 2,
            layers = {
              ui.container({
                key = key .. ":layer",
                width = 4,
                height = 2,
                position = { mode = "absolute", row = 0, col = 0 },
                child = content,
              }),
            },
          })
        end
        return { cache_key = key, root = root }
      end
      local first, second = document("first"), document("second")
      ---@param tree Applet.Tree
      local function show(tree)
        value:update(tree)
        assert(value:flush())
      end
      local ok, err = pcall(function()
        vim.o.ambiwidth = "single"
        show(first)
        if kind ~= "layer" then
          assert.are.equal("····", lines(host.buffer)[1])
        end
        assert.are.equal(1, #assert(assert(value.layout).targets["first:target"]).rectangles)
        show(second)
        vim.o.ambiwidth = "double"
        show(first)
        if kind ~= "layer" then
          assert.are.same({ "··", "··" }, lines(host.buffer))
        end
        local expected = kind == "layer" and { { row = 0, col = 0, width = 4, height = 2 } }
          or {
            { row = 0, col = 0, width = 4, height = 1 },
            { row = 1, col = 0, width = 4, height = 1 },
          }
        assert.are.same(expected, assert(assert(value.layout).targets["first:target"]).rectangles)
        vim.o.ambiwidth = "single"
        if kind == "layer" then
          assert(value:set_position("first:layer", { zindex = 1 }))
          assert(value:flush())
        else
          show(first)
        end
        if kind ~= "layer" then
          assert.are.equal("····", lines(host.buffer)[1])
        end
        assert.are.same(
          { { row = 0, col = 0, width = 4, height = 1 } },
          assert(assert(value.layout).targets["first:target"]).rectangles
        )
      end)
      vim.o.ambiwidth = previous
      assert(ok, err)
    end)
  end

  it("validates document keys when reusing the same content root", function()
    local value = pane({ key = "document-key" })
    local host = surface("applet-document-key")
    value:_connect(host)
    local root = ui.text({ key = "body", text = "accepted" })
    value:update({ cache_key = "a", root = root })
    assert(value:flush())
    value:update({ cache_key = "", root = root })
    local committed, err = value:flush()
    assert.is_nil(committed)
    assert.are.equal("compile", assert(err).phase)
    assert.matches("tree.cache_key", assert(err).message, 1, true)
    assert.are.same({ "accepted" }, lines(host.buffer))
    value:update({ cache_key = "b", root = root })
    assert(value:flush())
  end)

  it("coalesces state and reconciles stable regions incrementally", function()
    local renders = 0
    local value = pane({
      key = "regions",
      handlers = { open = function() end },
      render = function(state)
        renders = renders + 1
        return tree(state.message, state.revision)
      end,
    })
    local host = surface("applet-regions")
    value:_connect(host)
    value:set_state({ message = "discarded", revision = 1 })
    value:set_state({ message = "current", revision = 2 })
    local coalesced_ok, coalesced_error = value:flush()
    assert(coalesced_ok, vim.inspect(coalesced_error))
    assert.are.equal(1, renders)
    assert.are.same({ "current", "", "footer" }, lines(host.buffer))
    local first_tick = vim.api.nvim_buf_get_changedtick(host.buffer)
    local initial_stats = value:_stats()
    assert.are.equal(2, initial_stats.requested_generations)
    assert.are.equal(1, initial_stats.renders)
    assert.are.equal(1, initial_stats.commits)
    value:set_state({ message = "current", revision = 2 })
    value:flush()
    assert.are.equal(first_tick, vim.api.nvim_buf_get_changedtick(host.buffer))
    assert.are.equal("rebuild", value.reconcile_state.content_result)
    assert.are.equal(initial_stats.commits, value:_stats().commits)
    assert.is_true(value:_stats().region_reuses > initial_stats.region_reuses)

    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    value:set_state({ message = "one\ntwo", revision = 3 })
    value:flush()
    assert.are.equal("regions", value.reconcile_state.content_result)
    assert.are.same({ "one", "two", "", "footer" }, lines(host.buffer))
    assert.are.equal(4, vim.api.nvim_win_get_cursor(0)[1])

    local content_tick = vim.api.nvim_buf_get_changedtick(host.buffer)
    local extmarks = value:_stats().extmark_writes
    local title_tree = tree("one\ntwo", 3)
    assert(title_tree.chrome).title = { { text = " New title " } }
    value:update(title_tree)
    value:flush()
    assert.are.equal(content_tick, vim.api.nvim_buf_get_changedtick(host.buffer))
    assert.are.equal(extmarks, value:_stats().extmark_writes)

    value:update({
      root = ui.column({
        key = "reordered",
        gap = 1,
        children = {
          ui.region({
            key = "new",
            child = ui.text({ key = "new:text", text = "new" }),
          }),
          ui.region({
            key = "message",
            child = ui.text({ key = "message:text", text = "one\ntwo" }),
          }),
        },
      }),
    })
    value:flush()
    assert.are.equal("island", value.reconcile_state.content_result)
    assert.are.same({ "new", "", "one", "two" }, lines(host.buffer))

    local function regions(middle)
      return {
        root = ui.column({
          key = "three-regions",
          children = {
            ui.region({ key = "a", child = ui.text({ key = "a:text", text = "a" }) }),
            ui.region({ key = middle, child = ui.text({ key = middle .. ":text", text = middle }) }),
            ui.region({ key = "c", child = ui.text({ key = "c:text", text = "c" }) }),
          },
        }),
      }
    end
    value:update(regions("b"))
    value:flush()
    value:update(regions("replacement"))
    value:flush()
    assert.are.equal("island", value.reconcile_state.content_result)
    assert.are.same({ "a", "replacement", "c" }, lines(host.buffer))

    local function target_after(prefix)
      return {
        root = ui.column({ key = "target-regions", children = {
          ui.region({
            key = "prefix",
            revision = prefix,
            child = ui.text({ key = "prefix:text", text = prefix }),
          }),
          ui.region({
            key = "choice",
            revision = 1,
            child = ui.target({
              key = "stable-choice",
              action = ui.action("open"),
              child = ui.text({ key = "choice:text", text = "choose" }),
            }),
          }),
        } }),
      }
    end
    value:update(target_after("before"))
    value:flush()
    vim.api.nvim_win_set_cursor(0, { 2, 2 })
    value:update(target_after("before\nand after"))
    value:flush()
    assert.are.same({ 3, 2 }, vim.api.nvim_win_get_cursor(0))

    vim.bo[host.buffer].modifiable = true
    vim.bo[host.buffer].readonly = false
    vim.api.nvim_buf_set_lines(host.buffer, 0, -1, false, { "external" })
    vim.bo[host.buffer].modifiable = false
    vim.bo[host.buffer].readonly = true
    assert.is_true(value.reconcile_state.unknown)
    value:update(ui.text({ key = "rebuilt", text = "rebuilt" }))
    value:flush()
    assert.are.equal("rebuild", value.reconcile_state.content_result)
    assert.are.same({ "rebuilt" }, lines(host.buffer))

    vim.bo[host.buffer].modifiable = true
    vim.bo[host.buffer].readonly = false
    vim.api.nvim_buf_set_lines(host.buffer, 0, -1, false, { "external again" })
    vim.bo[host.buffer].modifiable = false
    vim.bo[host.buffer].readonly = true
    value:update(ui.text({ key = "rebuilt", text = "rebuilt" }))
    value:flush()
    assert.are.equal("rebuild", value.reconcile_state.content_result)
    assert.are.same({ "rebuilt" }, lines(host.buffer))
  end)

  it("reconciles a changed prefix region while appending a sibling", function()
    local value = pane({ key = "growing-prefix" })
    local host = surface("applet-growing-prefix")
    value:_connect(host)
    value:update({
      root = ui.column({ key = "before", children = {
        ui.region({
          key = "prefix",
          child = ui.text({ key = "prefix:text", text = "old" }),
        }),
      } }),
    })
    assert(value:flush())
    value:update({
      root = ui.column({ key = "after", children = {
        ui.region({
          key = "prefix",
          child = ui.text({ key = "prefix:text", text = "new\nseparator" }),
        }),
        ui.region({
          key = "sibling",
          child = ui.text({ key = "sibling:text", text = "sibling" }),
        }),
      } }),
    })
    assert(value:flush())
    assert.are.same({ "new", "separator", "sibling" }, lines(host.buffer))
  end)

  it("does not reread a known managed buffer before an incremental splice", function()
    local value = pane({ key = "known-buffer" })
    local host = surface("applet-known-buffer")
    value:_connect(host)
    local function document(first, revision)
      return {
        root = ui.column({ key = "known-regions", children = {
          ui.region({
            key = "first", revision = revision,
            child = ui.text({ key = "first:text", text = first }),
          }),
          ui.region({
            key = "stable", revision = 1,
            child = ui.text({ key = "stable:text", text = "stable" }),
          }),
        } }),
      }
    end
    value:update(document("before", 1))
    assert(value:flush())

    local original_get_lines = vim.api.nvim_buf_get_lines
    local original_get_mark = vim.api.nvim_buf_get_extmark_by_id
    local complete_reads = 0
    local region_mark_reads = 0
    vim.api.nvim_buf_get_lines = function(buffer, first, last, strict)
      if buffer == host.buffer and first == 0 and last == -1 then
        complete_reads = complete_reads + 1
      end
      return original_get_lines(buffer, first, last, strict)
    end
    vim.api.nvim_buf_get_extmark_by_id = function(
        buffer, namespace, id, options)
      if buffer == host.buffer and namespace == value.region_namespace then
        region_mark_reads = region_mark_reads + 1
      end
      return original_get_mark(buffer, namespace, id, options)
    end
    local ok, err = pcall(function()
      value:update(document("after", 2))
      assert(value:flush())
    end)
    vim.api.nvim_buf_get_lines = original_get_lines
    vim.api.nvim_buf_get_extmark_by_id = original_get_mark

    assert(ok, err)
    assert.are.equal(0, complete_reads)
    assert.are.equal(0, region_mark_reads)
    assert.are.same({ "after", "stable" }, lines(host.buffer))
  end)

  it("appends an implicit document without rewriting its retained prefix", function()
    local value = pane({ key = "implicit-tail-splice" })
    local host = surface("applet-implicit-tail-splice")
    value:_connect(host)
    local entries = {}
    for index = 1, 100 do entries[index] = "line " .. index end
    local function document()
      local children = {}
      for index, entry in ipairs(entries) do
        children[index] = ui.text({
          key = "implicit-tail:" .. index,
          runs = { { text = entry, style = "String" } },
          wrap = "native",
        })
      end
      return ui.column({ key = "implicit-tail:document", children = children })
    end
    local function decoration_ids()
      local result = {}
      for _, mark in ipairs(get_extmarks(
          host.buffer, value.namespace, 0, -1, {})) do
        result[mark[2]] = mark[1]
      end
      return result
    end

    value:update(document())
    assert(value:flush())
    local initial = decoration_ids()
    assert.are.equal(100, vim.tbl_count(initial))
    local writes = value:_stats().extmark_writes

    local original = vim.api.nvim_buf_set_lines
    local calls = {}
    vim.api.nvim_buf_set_lines = function(buffer, first, last, strict, replacement)
      if buffer == host.buffer then
        calls[#calls + 1] = {
          first = first,
          last = last,
          replacement = vim.deepcopy(replacement),
        }
      end
      return original(buffer, first, last, strict, replacement)
    end
    entries[#entries + 1] = "line 101"
    local ok, err = pcall(function()
      value:update(document())
      assert(value:flush())
    end)
    vim.api.nvim_buf_set_lines = original

    assert(ok, err)
    assert.are.same({ {
      first = 100, last = 100, replacement = { "line 101" },
    } }, calls)
    local appended = decoration_ids()
    for row = 0, 99 do assert.are.equal(initial[row], appended[row]) end
    assert.is_true(value:_stats().extmark_writes - writes <= 2)
  end)

  it("reconciles empty implicit and explicit documents", function()
    local value = pane({ key = "empty-document-transitions" })
    local host = surface("applet-empty-document-transitions")
    value:_connect(host)
    local function implicit(text)
      return ui.column({
        key = "empty:implicit",
        children = text and {
          ui.text({ key = "empty:implicit:text", text = text }),
        } or {},
      })
    end
    local function explicit(text)
      return ui.column({
        key = "empty:explicit",
        children = {
          ui.region({
            key = "empty:first",
            child = ui.column({ key = "empty:first:body", children = {} }),
          }),
          ui.region({
            key = "empty:last",
            child = text
                and ui.text({ key = "empty:last:text", text = text })
              or ui.column({ key = "empty:last:body", children = {} }),
          }),
        },
      })
    end

    for _, document in ipairs({ implicit, explicit }) do
      value:update(document())
      assert(value:flush())
      assert.are.same({ "" }, lines(host.buffer))
      value:update(document("value"))
      assert(value:flush())
      assert.are.same({ "value" }, lines(host.buffer))
      value:update(document())
      assert(value:flush())
      assert.are.same({ "" }, lines(host.buffer))
    end
  end)

  it("preserves a free cursor position inside a replaced region", function()
    local value = pane({ key = "region-cursor" })
    local host, window = surface("applet-region-cursor", true)
    value:_connect(host)
    local function document(last)
      local lines = {}
      for index = 1, last do lines[index] = "line " .. index end
      return ui.region({
        key = "document",
        revision = last,
        child = ui.text({
          key = "document:text",
          text = table.concat(lines, "\n"),
        }),
      })
    end
    value:update(document(8))
    assert(value:flush())
    vim.api.nvim_win_set_cursor(window(), { 6, 2 })
    value:update(document(9))
    assert(value:flush())
    assert.are.same({ 6, 2 }, vim.api.nvim_win_get_cursor(window()))
  end)

  it("preserves the viewport topline inside a replaced region", function()
    local value = pane({ key = "region-topline" })
    local host, window = surface("applet-region-topline", true)
    value:_connect(host)
    local function document(prefix, revision)
      local content = {}
      for index = 1, 20 do
        content[index] = prefix .. " " .. index
      end
      return ui.region({
        key = "document",
        revision = revision,
        child = ui.text({
          key = "document:text",
          text = table.concat(content, "\n"),
        }),
      })
    end
    value:update(document("old", 1))
    assert(value:flush())
    vim.api.nvim_win_call(window(), function()
      vim.fn.winrestview({ lnum = 10, col = 0, topline = 5, leftcol = 0 })
    end)
    value:update(document("new", 2))
    assert(value:flush())
    local restored = vim.api.nvim_win_call(
      window(), function() return vim.fn.winsaveview() end)
    assert.are.equal(10, restored.lnum)
    assert.are.equal(5, restored.topline)
  end)

  it("changes Theme in place while preserving the viewport", function()
    local first = Applet.Theme.new({ groups = { accent = "String" } })
    local second = Applet.Theme.new({ groups = { accent = "Comment" } })
    local value = pane({ key = "dynamic-theme", theme = first })
    local host, window = surface("applet-dynamic-theme", true)
    value:_connect(host)
    local content = {}
    for index = 1, 20 do content[index] = ("line %02d"):format(index) end
    value:update(ui.region({
      key = "document",
      child = ui.text({
        key = "document:text",
        runs = { { text = table.concat(content, "\n"), style = "accent" } },
      }),
    }))
    assert(value:flush())
    vim.api.nvim_win_call(window(), function()
      vim.fn.winrestview({ lnum = 10, col = 0, topline = 5, leftcol = 0 })
    end)

    assert.are.equal(second, value:set_theme(second))
    assert(value:flush())
    local restored = vim.api.nvim_win_call(
      window(), function() return vim.fn.winsaveview() end)
    assert.are.equal(10, restored.lnum)
    assert.are.equal(5, restored.topline)
    local marks = get_extmarks(
      host.buffer, value.namespace, 0, -1, { details = true })
    assert.are.equal("Comment", assert(marks[1])[4].hl_group)
  end)

  it("retains decorations and region anchors for unchanged regions", function()
    local value = pane({ key = "stable-decorations" })
    local host = surface("applet-stable-decorations")
    value:_connect(host)
    local function content(first)
      return ui.column({ key = "regions", children = {
        ui.region({ key = "first", child = ui.text({
          key = "first:text", runs = { { text = first, style = "String" } },
        }) }),
        ui.region({ key = "second", child = ui.text({
          key = "second:text", runs = { { text = "second", style = "Comment" } },
        }) }),
      } })
    end
    value:update(content("first"))
    value:flush()
    local marks = get_extmarks(
      host.buffer, value.namespace, 0, -1, { details = true })
    ---@type integer?, integer?
    local first_id, second_id
    for _, mark in ipairs(marks) do
      if mark[2] == 0 then first_id = mark[1] end
      if mark[2] == 1 then second_id = mark[1] end
    end
    assert.is_number(first_id)
    assert.is_number(second_id)
    local writes = value:_stats().extmark_writes
    value:update(content("first\ncontinued"))
    value:flush()
    local second = get_extmark_by_id(
      host.buffer, value.namespace, (assert(second_id)), { details = true })
    local first = get_extmark_by_id(
      host.buffer, value.namespace, (assert(first_id)), { details = true })
    assert.are.same({ 0, 0 }, { first[1], first[2] })
    assert.are.same({ 2, 0 }, { second[1], second[2] })
    assert.are.equal(2, second[3].end_row)
    assert.are.equal(6, second[3].end_col)
    assert.are.equal(2, value:_stats().extmark_writes - writes)
  end)

  it("anchors native-wrap continuation chrome without line breaking", function()
    local value = pane({ key = "native-continuation" })
    local host, window = surface("applet-native-continuation", true)
    host.window_options = {
      wrap = true,
      linebreak = false,
      showbreak = ">>",
    }
    value:_connect(host)
    vim.api.nvim_win_set_width(window(), 5)
    value:update(ui.text({
      key = "continuation",
      text = "one two three",
      wrap = "native",
      background = "NormalFloat",
    }))
    assert(value:flush())
    assert.are.equal(5, assert(assert(value.layout).decorations[1]).col)
  end)

  it("keeps stable decoration ranges valid when their region content changes", function()
    local value = pane({ key = "changed-decoration-region" })
    local host = surface("applet-changed-decoration-region")
    value:_connect(host)
    local function content(trailer, revision)
      return ui.region({
        key = "changing",
        revision = revision,
        child = ui.text({
          key = "changing:text",
          runs = {
            { text = "marked", style = "String" },
            { text = "\n" .. trailer },
          },
        }),
      })
    end
    value:update(content("pending", 1))
    assert(value:flush())
    value:update(content("complete\nmore", 2))
    assert(value:flush())

    local marks = get_extmarks(
      host.buffer, value.namespace, 0, -1, { details = true })
    assert.are.equal(1, #marks)
    assert.are.same({ 0, 0 }, { assert(marks[1])[2], assert(marks[1])[3] })
    assert.are.equal(0, assert(marks[1])[4].end_row)
    assert.are.equal(6, assert(marks[1])[4].end_col)
  end)

  it("keeps randomized incremental reconciliation equivalent to a clean render", function()
    local incremental = pane({
      key = "incremental-model",
      handlers = { open = function() end },
    })
    local incremental_host = surface("applet-incremental-model")
    incremental_host.window = function() return nil end
    incremental:_connect(incremental_host)
    local entries, next_key, seed = {}, 1, 1234567
    local function random(limit)
      seed = (seed * 1103515245 + 12345) % 2147483648
      return (seed % limit) + 1
    end
    local function model_tree()
      local regions = {}
      for _, entry in ipairs(entries) do
        regions[#regions + 1] = ui.region({
          key = entry.key,
          revision = entry.revision,
          child = ui.target({
            key = entry.key .. ":target",
            action = ui.action("open", { key = entry.key }),
            child = ui.source({
              key = entry.key .. ":source",
              language = "lua",
              child = ui.text({
                key = entry.key .. ":text",
                runs = { { text = entry.text, style = entry.style } },
              }),
            }),
          }),
        })
      end
      return {
        root = ui.column({ key = "model", children = regions }),
        chrome = { options = { wrap = false } },
      }
    end
    for step = 1, 50 do
      local operation = random(4)
      if #entries == 0 or operation == 1 then
        entries[#entries + 1] = {
          key = "entry:" .. next_key,
          revision = 1,
          text = "value " .. next_key,
          style = next_key % 2 == 0 and "String" or "Comment",
        }
        next_key = next_key + 1
      elseif operation == 2 then
        local entry = entries[random(#entries)]
        entry.revision = entry.revision + 1
        entry.text = entry.text .. "\nstep " .. step
      elseif operation == 3 and #entries > 1 then
        table.remove(entries, random(#entries))
      elseif #entries > 1 then
        local left, right = random(#entries), random(#entries)
        entries[left], entries[right] = entries[right], entries[left]
      end
      incremental:update(model_tree())
      local ok, err = incremental:flush()
      assert(ok, vim.inspect(err))
    end

    local clean = pane({
      key = "clean-model",
      handlers = { open = function() end },
    })
    local clean_host = surface("applet-clean-model")
    clean_host.window = function() return nil end
    clean:_connect(clean_host)
    clean:update(model_tree())
    local ok, err = clean:flush()
    assert(ok, vim.inspect(err))
    assert.are.same(lines(clean_host.buffer), lines(incremental_host.buffer))
    for _, field in ipairs({
      "decorations", "targets", "target_order", "scopes", "source_ranges",
      "binding_pairs", "chrome",
    }) do
      assert.are.same(assert(clean.layout)[field], assert(incremental.layout)[field])
    end

    local function persistent_marks(value, buffer)
      local result = {}
      for _, mark in ipairs(get_extmarks(
          buffer, value.namespace, 0, -1, { details = true })) do
        result[#result + 1] = {
          row = mark[2],
          col = mark[3],
          end_row = mark[4].end_row,
          end_col = mark[4].end_col,
          group = mark[4].hl_group,
        }
      end
      return result
    end
    assert.are.same(persistent_marks(clean, clean_host.buffer),
      persistent_marks(incremental, incremental_host.buffer))
  end)

  it("retains source syntax outside changes and redetects affected paths", function()
    local value = pane({ key = "retained-source-syntax" })
    local host = surface("applet-retained-source-syntax")
    value:_connect(host)
    local function content(source_text, source_revision, tail, tail_revision)
      return {
        root = ui.column({ key = "source-regions", children = {
          ui.region({
            key = "source", revision = source_revision,
            child = ui.source({
              key = "source:lua", path = "example.lua",
              child = ui.text({ key = "source:text", text = source_text }),
            }),
          }),
          ui.region({
            key = "tail", revision = tail_revision,
            child = ui.text({ key = "tail:text", text = tail }),
          }),
        } }),
      }
    end
    value:update(content("local value = 1", 1, "before", 1))
    assert(value:flush())

    local filetype_match = vim.filetype.match
    local matches = 0
    vim.filetype.match = function(options)
      matches = matches + 1
      return filetype_match(options)
    end
    local ok, err = pcall(function()
      value:update(content("local value = 1", 1, "after", 2))
      assert(value:flush())
      assert.are.equal(0, matches)
      value:update(content("local value = 2", 2, "after", 2))
      assert(value:flush())
      value:update(ui.source({
        key = "direct:source",
        path = "direct.lua",
        child = ui.text({ key = "direct:text", text = "local direct = 1" }),
      }))
      assert(value:flush())
      matches = 0
      value:update(ui.source({
        key = "direct:source",
        path = "direct.lua",
        child = ui.text({ key = "direct:text", text = "local direct = 2" }),
      }))
      assert(value:flush())
    end)
    vim.filetype.match = filetype_match

    assert(ok, err)
    assert.are.equal(1, matches)
    assert.are.equal(1, vim.b[host.buffer].applet_source_regions)
  end)

  it("routes only declared menu mappings and keeps the cursor as selection", function()
    local choices = {}
    local value = pane({
      key = "menu",
      handlers = {
        choose = function(event) choices[#choices + 1] = event.payload.id end,
      },
    })
    local host, window = surface("applet-menu")
    value:_connect(host)
    local menu, entry = widgets.menu({
      key = "options",
      items = {
        { key = "one", label = "One", action = ui.action("choose", { id = 1 }) },
        { key = "two", label = "Two", disabled = true },
        {
          key = "three",
          label = "Three",
          detail = "third detail",
          action = ui.action("choose", { id = 3 }),
          quick_keys = { "3" },
        },
      },
      keys = {
        previous = "<Up>",
        next = "<Down>",
        activate = "<CR>",
      },
    })
    value:update({
      root = menu,
      view = { target_intent = widgets.menu_intent(entry, "open-options") },
    })
    value:flush()
    assert.is_nil(mapping(host.buffer, "n", "j"))
    assert.is_truthy(mapping(host.buffer, "n", "<Down>"))
    assert.is_truthy(mapping(host.buffer, "n", "<CR>"))
    assert.are.same({ 1, 0 }, vim.api.nvim_win_get_cursor(window()))
    vim.api.nvim_win_set_cursor(window(), { 1, 0 })

    assert.is_true(require("applet.pane.input").dispatch(value, "n", "<Down>"))
    assert.are.equal(3, vim.api.nvim_win_get_cursor(window())[1])
    assert.are.equal("options:item:three",
      assert(require("applet.pane.input").focus_target(value)).key)
    vim.api.nvim_win_set_cursor(window(), { 4, 0 })
    assert.are.equal("options:item:three",
      assert(require("applet.pane.input").focus_target(value)).key)
    assert.is_true(require("applet.pane.input").dispatch(value, "n", "<CR>"))
    assert.are.same({ 3 }, choices)
    assert.is_true(require("applet.pane.input").dispatch(value, "n", "<Up>"))
    assert.are.equal(1, vim.api.nvim_win_get_cursor(window())[1])
    vim.api.nvim_win_set_cursor(window(), { 4, 0 })
    assert.is_true(value:focus_target_intent())
    assert.are.same({ 1, 0 }, vim.api.nvim_win_get_cursor(window()))
    assert.is_true(require("applet.pane.input").dispatch(value, "n", "3"))
    assert.are.same({ 3, 3 }, choices)
    vim.api.nvim_win_set_cursor(window(), { 2, 0 })
    assert.is_true(require("applet.pane.input").move(value, {
      group = "options",
      direction = "next",
    }, 1))
    assert.are.equal(3, vim.api.nvim_win_get_cursor(window())[1])
    vim.api.nvim_win_set_cursor(window(), { 2, 0 })
    assert.is_true(require("applet.pane.input").move(value, {
      group = "options",
      direction = "previous",
    }, 1))
    assert.are.equal(1, vim.api.nvim_win_get_cursor(window())[1])
    assert.is_true(require("applet.pane.input").dispatch_action(
      value,
      ui.action("applet.target.reveal", { target = "options:item:three" }),
      nil, 1, "n", 0, 0))
    assert.are.equal(3, vim.api.nvim_win_get_cursor(window())[1])
    assert.is_true(require("applet.pane.input").contains({
      { row = 2, col = 0, width = 3, height = 1 },
    }, 2, 1))

    value:update(widgets.menu({
      key = "natural",
      items = {
        { key = "one", label = "One", action = ui.action("choose", { id = 1 }) },
        { key = "two", label = "Two", action = ui.action("choose", { id = 2 }) },
        { key = "three", label = "Three", action = ui.action("choose", { id = 3 }) },
      },
    }))
    value:flush()
    assert.is_false(value:focus_target_intent())
    assert.is_nil(mapping(host.buffer, "n", "<Down>"))
    vim.api.nvim_win_set_cursor(window(), { 1, 0 })
    vim.api.nvim_win_call(window(), function() vim.cmd("normal! j") end)
    assert.are.equal(2, vim.api.nvim_win_get_cursor(window())[1])
    assert.are.equal("natural:item:two", assert(require("applet.pane.input").focus_target(value)).key)

    value:update(ui.target({
      key = "padded",
      group = "cards",
      child = ui.text({ key = "padded:text", text = "\ncontent" }),
    }))
    value:flush()
    assert.is_true(require("applet.pane.input").reveal(value, "padded"))
    assert.are.same({ 2, 0 }, vim.api.nvim_win_get_cursor(window()))
    assert(value.layout).targets.padded.point = nil
    assert.is_true(require("applet.pane.input").reveal(value, "padded"))
    assert.are.same({ 1, 0 }, vim.api.nvim_win_get_cursor(window()))
  end)

  it("anchors grouped movement to a containing parent target", function()
    local value = pane({
      key = "nested-target-movement",
      handlers = { choose = function() end },
    })
    local host, window = surface("applet-nested-target-movement")
    value:_connect(host)
    local function card(key)
      return ui.target({
        key = key,
        group = "cards",
        child = ui.target({
          key = key .. ":action",
          action = ui.action("choose"),
          child = ui.text({ key = key .. ":text", text = key }),
        }),
      })
    end
    value:update(ui.column({
      key = "cards",
      children = { card("first"), card("second") },
    }))
    assert(value:flush())
    vim.api.nvim_win_set_cursor(window(), { 1, 0 })
    assert.are.equal("first:action",
      assert(require("applet.pane.input").focus_target(value)).key)
    assert.is_true(require("applet.pane.input").move(value, {
      group = "cards",
      direction = "next",
    }, 1))
    assert.are.same({ 2, 0 }, vim.api.nvim_win_get_cursor(window()))
  end)

  it("dispatches overlapping container interactions to the top layer", function()
    ---@type Applet.ActionEvent<Applet.Pane>?
    local chosen
    local value = pane({
      key = "layered-interaction",
      handlers = {
        choose = function(event) chosen = event.payload.value end,
      },
    })
    local host, window = surface("applet-layered-interaction", true)
    value:_connect(host)
    value:update(ui.scope({
      key = "scope",
      bindings = { {
        lhs = "<CR>",
        action = ui.action("applet.target.activate"),
      } },
      child = ui.container({
        key = "stage",
        width = 10,
        height = 2,
        child = ui.target({
          key = "lower",
          action = ui.action("choose", { value = "lower" }),
          child = ui.text({ key = "lower:text", text = "lower text" }),
        }),
        layers = {
          ui.container({
            key = "upper:container",
            position = { mode = "absolute", row = 0, col = 2, zindex = 4 },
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
    assert.are.same({ "lower", "upper" }, assert(value.layout).target_order)
    assert.are.same({ "upper", "lower" }, assert(value.layout).hit_order)
    vim.api.nvim_win_set_cursor(window(), { 1, 3 })
    assert.is_true(require("applet.pane.input").dispatch(value, "n", "<CR>"))
    assert.are.equal("upper", chosen)
  end)
end)
