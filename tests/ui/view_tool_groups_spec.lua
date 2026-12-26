local assert = require("luassert")
local Applet = require("applet")
local renderers = require("neoagent.ui.renderers")
local view_handles = require("tests.helpers.view_handles")

describe("neoagent.ui tool groups", function()
  local fixture = require("tests.helpers.view_ui")()
  local text = fixture.text
  local has_line_group = fixture.has_line_group
  local line_has_background = fixture.line_has_background
  local close_details = fixture.close_details
  local view = fixture.view
  local get_extmarks = fixture.get_extmarks
  local get_highlight = fixture.get_highlight

  it("renders bundled tools semantically, including output, diffs, and errors", function()
    local result = view({ position = "center" })
    local shell_output = {}
    for index = 1, 12 do shell_output[index] = "shell " .. index end
    result:set_messages({
      { role = "assistant", content = {
        { type = "toolCall", id = "read", name = "read_file", arguments = { path = "file.lua", offset = "2", limit = "3" } },
        { type = "toolCall", id = "read-invalid", name = "read_file",
          arguments = { path = { "file.lua" }, offset = 2, limit = { 3 } } },
        { type = "toolCall", id = "shell", name = "shell", arguments = { command = "seq 12" } },
        { type = "toolCall", id = "grep", name = "grep", arguments = { pattern = "needle", path = "lua", glob = "*.lua" } },
        { type = "toolCall", id = "find", name = "find", arguments = { pattern = "*.lua", path = "src" } },
        { type = "toolCall", id = "edit", name = "edit_file", arguments = { path = "file.lua", edits = {} } },
        { type = "toolCall", id = "edit-plain", name = "edit_file", arguments = { path = "plain.lua", edits = {} } },
        { type = "toolCall", id = "edit-error", name = "edit_file", arguments = { path = "bad.lua", edits = {} } },
        { type = "toolCall", id = "custom", name = "custom", arguments = { enabled = true, nested = { value = 1 } } },
      } },
      { role = "toolResult", toolCallId = "read", toolName = "read_file", isError = false,
        content = { { type = "text", text = "two\nthree\nfour" } } },
      { role = "toolResult", toolCallId = "read-invalid", toolName = "read_file", isError = true,
        content = { { type = "text", text = "limit must be a positive integer" } } },
      { role = "toolResult", toolCallId = "shell", toolName = "shell", isError = false,
        content = { { type = "text", text = table.concat(shell_output, "\n") } } },
      { role = "toolResult", toolCallId = "grep", toolName = "grep", isError = false,
        content = { { type = "text", text = "lua/a.lua:1:needle" } } },
      { role = "toolResult", toolCallId = "find", toolName = "find", isError = false,
        content = { { type = "text", text = "src/a.lua" } } },
      { role = "toolResult", toolCallId = "edit", toolName = "edit_file", isError = false,
        content = { { type = "text", text = "edited" } },
        details = { patch = " context\n-old\n+new", added_lines = 1, removed_lines = 1 } },
      { role = "toolResult", toolCallId = "edit-plain", toolName = "edit_file", isError = false,
        content = { { type = "text", text = "edited" } } },
      { role = "toolResult", toolCallId = "edit-error", toolName = "edit_file", isError = true,
        content = { { type = "text", text = "could not edit" } } },
      { role = "toolResult", toolCallId = "custom", toolName = "custom", isError = true,
        content = { { type = "text", text = "custom failed" } } },
      { role = "toolResult", toolCallId = "orphan", toolName = "orphan", isError = false,
        content = { { type = "text", text = "orphan result" } } },
    })
    assert(result:open())
    assert(vim.wait(1000, function() return text(result):match("orphan result") ~= nil end))
    local transcript = text(result)
    for _, expected in ipairs({
      "read file%.lua:2%-4", "read %[%d items%] %(offset=2 limit=%[%d items%]%)",
      "limit must be a positive integer", "%$ seq 12", "grep needle in lua %(%*%.lua%)", "find %*%.lua in src",
      "shell 12", "2 more lines", "%-old", "%+new", "could not edit", "custom failed",
      "enabled=true", "nested={…}", "orphan result",
    }) do assert.matches(expected, transcript) end
    assert.is_true(has_line_group(result, "NeoagentToolErrorBackground"))
    local lines = vim.api.nvim_buf_get_lines((assert(view_handles.buffer(result, "transcript"))), 0, -1, false)
    ---@type integer?, integer?
    local read_row, next_read_row
    for index, line in ipairs(lines) do
      if line:match("read file%.lua") then read_row = index - 1 end
      if line:match("read %[%d items%]") then next_read_row = index - 1 break end
    end
    local separators = 0
    for row = assert(read_row) + 1, assert(next_read_row) - 1 do
      if lines[row + 1] == "" and not line_has_background(result, row) then separators = separators + 1 end
    end
    assert.are.equal(1, separators)
  end)

  it("switches live between Pi and grouped Codex transcript styles", function()
    local result = view({ position = "center", width = 52 })
    result:set_messages({
      {
        role = "compactionSummary",
        summary = "Earlier work",
        tokens_before = 100, created_at = 1,
      },
      { role = "assistant", content = {
        { type = "thinking", thinking = "I will inspect the files." },
        { type = "text", text = "Starting the inspection." },
        { type = "toolCall", id = "read-style", name = "read_file",
          arguments = { path = "README.md" } },
        { type = "toolCall", id = "grep-style", name = "grep",
          arguments = { pattern = "Neoagent", path = "." } },
      } },
      { role = "toolResult", toolCallId = "read-style",
        toolName = "read_file", isError = false,
        content = { { type = "text", text = "contents" } } },
      { role = "toolResult", toolCallId = "grep-style",
        toolName = "grep", isError = false,
        content = { { type = "text", text = "README.md:1:Neoagent" } } },
      { role = "assistant", content = {
        { type = "text", text = "The inspection is complete." },
      } },
    })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("The inspection is complete.", 1, true) ~= nil
    end))

    local function separator_count()
      local count = 0
      for _, line in ipairs(vim.api.nvim_buf_get_lines(
        (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)) do
        if line:find("────", 1, true) then count = count + 1 end
      end
      return count
    end

    assert.are.equal("pi", result.config.style)
    assert.are.equal(0, separator_count())
    assert.is_not.matches("• read README%.md", text(result))
    assert.is_true(has_line_group(result, "NeoagentUserBackground"))
    assert.is_true(has_line_group(result, "NeoagentToolSuccessBackground"))

    assert.are.equal(renderers.codex, result:set_renderer(renderers.codex))
    assert(vim.wait(1000, function()
      return text(result):find("• read README.md", 1, true) ~= nil
    end))
    assert.are.equal(2, separator_count())
    assert.matches("• grep Neoagent in %.", text(result))
    assert.is_false(has_line_group(result, "NeoagentUserBackground"))
    assert.is_false(has_line_group(result, "NeoagentToolSuccessBackground"))

    assert.are.equal(renderers.pi, result:set_renderer(renderers.pi))
    assert(vim.wait(1000, function()
      return text(result):find("• read README.md", 1, true) == nil
    end))
    assert.are.equal(0, separator_count())
    assert.is_true(has_line_group(result, "NeoagentUserBackground"))
    assert.is_true(has_line_group(result, "NeoagentToolSuccessBackground"))
  end)

  it("groups restored Codex tools across empty reasoning and prose", function()
    local result = view({ position = "center", style = "codex" }, {
      require("neoagent.tools.shell").new(),
    })
    local messages = {
      { role = "assistant", content = { {
        type = "toolCall", id = "first", name = "shell", arguments = { command = "printf first" },
      } } },
      { role = "toolResult", toolCallId = "first", toolName = "shell", isError = false,
        content = { { type = "text", text = "first" } } },
      { role = "assistant", content = {
        { type = "thinking", thinking = "", thinkingSignature = "encrypted" },
        { type = "toolCall", id = "second", name = "shell", arguments = { command = "printf second" } },
      } },
      { role = "toolResult", toolCallId = "second", toolName = "shell", isError = false,
        content = { { type = "text", text = "second" } } },
      { role = "assistant", content = {
        { type = "thinking", thinking = " \n\t", thinkingSignature = "encrypted" },
        { type = "text", text = "\n" },
        { type = "text", text = "Final answer" },
        { type = "thinking", thinking = "", thinkingSignature = "encrypted" },
        { type = "toolCall", id = "third", name = "shell", arguments = { command = "printf third" } },
      } },
    }
    result:set_messages(messages)
    assert(result:open())
    result.transcript.pane:flush()

    local lines = vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)
    ---@type integer?, integer?, integer?, integer?
    local first, second, answer, third
    local separators = {}
    for index, line in ipairs(lines) do
      if line:find("printf first", 1, true) then first = index end
      if line:find("printf second", 1, true) then second = index end
      if line:find("Final answer", 1, true) then answer = index end
      if line:find("printf third", 1, true) then third = index end
      if line:find("────", 1, true) then
        separators[#separators + 1] = index
      end
    end
    assert.are.equal(2, #separators)
    assert.is_true(assert(first) < assert(second))
    assert.is_true(assert(second) < separators[1] and separators[1] < assert(answer))
    assert.is_true(answer < separators[2] and separators[2] < assert(third))
    assert.are.same(messages, result.messages)
  end)

  it("updates Codex separators when streamed prose becomes visible or empty", function()
    local result = view({ position = "center", style = "codex" }, {
      require("neoagent.tools.shell").new(),
    })
    result:set_messages({
      { role = "assistant", content = { {
        type = "toolCall", id = "first", name = "shell", arguments = { command = "printf first" },
      } } },
    })
    assert(result:open())
    local function lines()
      result.transcript.pane:flush()
      return vim.api.nvim_buf_get_lines(
        (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)
    end
    local function separator_count()
      local count = 0
      for _, line in ipairs(lines()) do
        if line:find("────", 1, true) then count = count + 1 end
      end
      return count
    end

    result:apply({ type = "thinking_delta", index = 0, text = "" })
    result:apply({ type = "thinking_delta", index = 0, text = " \n" })
    assert.are.equal(0, separator_count())
    result:apply({
      type = "tool_call_delta", index = 1, id = "second",
      name = "shell", arguments_delta = '{"command":"printf second"}',
    })
    assert.are.equal(0, separator_count())
    result:apply({ type = "thinking_delta", index = 0, text = "Checking" })
    assert.are.equal(2, separator_count())
    assert.are.equal(" \nChecking", assert(result.transcript.blocks[2]).text)
    local rendered = table.concat(lines(), "\n")
    local first = assert((rendered:find("printf first", 1, true)))
    local thinking = assert((rendered:find("Checking", 1, true)))
    local second = assert((rendered:find("printf second", 1, true)))
    assert.is_true(first < thinking and thinking < second)

    result:apply({ type = "message_end", message = { role = "assistant", content = {
      { type = "thinking", index = 0, thinking = "", thinkingSignature = "encrypted" },
      { type = "toolCall", index = 1, id = "second", name = "shell", arguments = { command = "printf second" } },
    } } })
    assert.are.equal(0, separator_count())
    result:apply({
      type = "tool_call_delta", index = 1, id = "third",
      name = "shell", arguments_delta = '{"command":"printf third"}',
    })
    result:apply({ type = "message_end", message = { role = "assistant", content = {
      { type = "thinking", index = 0, thinking = "", thinkingSignature = "encrypted" },
      { type = "toolCall", index = 1, id = "third", name = "shell", arguments = { command = "printf third" } },
    } } })
    assert.are.equal(0, separator_count())
    result:apply({ type = "text_delta", index = 0, text = "\n" })
    assert.are.equal(0, separator_count())
    result:apply({ type = "text_delta", index = 0, text = "Final answer" })
    assert.are.equal(1, separator_count())
    result:apply({ type = "message_end", message = { role = "assistant", content = {
      { type = "text", index = 0, text = "\nFinal answer" },
    } } })
    assert.are.equal(1, separator_count())

    local messages = vim.deepcopy(result.messages)
    result:set_messages({})
    result:set_messages(messages)
    assert.are.equal(1, separator_count())
    assert.are.same(messages, result.messages)
  end)

  it("skips empty prose when navigating card details", function()
    local result = view({ position = "center", style = "codex" })
    result:set_messages({ { role = "assistant", content = {
      { type = "text", text = "First card" },
      { type = "thinking", thinking = "", thinkingSignature = "encrypted" },
      { type = "text", text = " \n" },
      { type = "text", text = "Second card" },
    } } })
    assert(result:open())
    assert(result:show_card_details(assert(result.transcript.blocks[1]).key))
    local input = require("applet.pane.input")
    local function move(action)
      assert(input.dispatch_action(assert(result.details).pane,
        Applet.Pane.nodes.action(action), nil, 1, "n", 0, 0))
    end
    move("details.next")
    assert.are.equal("Second card", assert(assert(result.details).block).text)
    move("details.previous")
    assert.are.equal("First card", assert(assert(result.details).block).text)

    close_details(result)
    result:apply({ type = "thinking_delta", index = 1, text = "Temporary reasoning" })
    result.transcript.pane:flush()
    assert(result:show_card_details(assert(result.transcript.blocks[5]).key))
    result:apply({ type = "message_end", message = { role = "assistant", content = {
      { type = "thinking", index = 1, thinking = "", thinkingSignature = "encrypted" },
    } } })
    assert.is_nil(view_handles.window(result, "details"))
  end)

  it("renders through an injected Renderer and replaces it live", function()
    local calls = {}
    local function renderer(name, prefix)
      return {
        name = name,
        theme = Applet.Theme.new({ groups = {
          muted = "Comment",
          selected = "Visual",
        } }),
        render_block = function(_, block, opts)
          calls[#calls + 1] = {
            name = name,
            block = block,
            opts = opts,
          }
          return Applet.Pane.nodes.text({
            key = name .. ":" .. block.key,
            text = prefix .. ":" .. block.kind .. ":" .. (block.text or ""),
          })
        end,
        render_details = function(_, block)
          return Applet.Pane.nodes.text({
            key = name .. ":details:" .. block.key,
            text = "details:" .. block.kind,
          })
        end,
      }
    end
    local first = renderer("first", "one")
    local second = renderer("second", "two")
    local result = view({ position = "center", renderer = first })
    result:set_messages({ { role = "user", content = "hello" } })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("one:user:hello", 1, true) ~= nil
    end))
    assert.are.equal("first", result.renderer.name)
    assert.are.equal("user", calls[#calls].block.kind)
    assert.are.equal("hello", calls[#calls].block.text)
    assert.is_number(calls[#calls].opts.width)
    assert.is_nil(calls[#calls].opts.transcript_buf)
    assert.is_nil(calls[#calls].opts.transcript_win)
    assert.is_nil(calls[#calls].opts.namespace)

    assert.are.equal("second", result:set_renderer(second).name)
    assert(vim.wait(1000, function()
      return text(result):find("two:user:hello", 1, true) ~= nil
    end))
    assert.are.equal("second", result.renderer.name)
  end)

  it("places Codex separators against tools with prose-side spacing", function()
    local result = view({ position = "center", style = "codex" }, {
      require("neoagent.tools.update_plan").new(),
      require("neoagent.tools.shell").new(),
    })
    local plan = {
      { step = "Item 1", status = "pending" },
      { step = "Item 2", status = "pending" },
      { step = "Item 3", status = "pending" },
      { step = "Item 4", status = "pending" },
    }
    result:set_messages({
      { role = "assistant", content = { {
        type = "toolCall", id = "plan-boundary", name = "update_plan",
        arguments = { plan = plan },
      } } },
      { role = "toolResult", toolCallId = "plan-boundary",
        toolName = "update_plan", isError = false,
        content = { { type = "text", text = "Plan updated" } } },
    })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("Item 4", 1, true) ~= nil
    end))
    result:apply({ type = "message_end", message = {
      role = "assistant", content = {
        { type = "thinking", thinking = "Let me start by looking ..." },
        { type = "toolCall", id = "shell-boundary", name = "shell",
          arguments = { command = "rg -n needle" } },
      },
    } })
    result:apply({ type = "tool_end", call = {
      type = "toolCall", id = "shell-boundary", name = "shell",
      arguments = { command = "rg -n needle" },
    }, message = {
      role = "toolResult", toolCallId = "shell-boundary",
      toolName = "shell", isError = false,
      content = { { type = "text", text = "match" } },
    } })
    assert(vim.wait(1000, function()
      return text(result):find("• Ran rg -n needle", 1, true) ~= nil
    end))

    local lines = vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)
    ---@type integer?, integer?, integer?
    local item, thinking, shell
    for index, line in ipairs(lines) do
      if line:find("Item 4", 1, true) then item = index end
      if line:find("Let me start", 1, true) then thinking = index end
      if line:find("• Ran rg -n needle", 1, true) then shell = index end
    end
    assert.is_not_nil(item)
    assert.is_not_nil(thinking)
    assert.is_not_nil(shell)
    assert.matches("────", (assert(lines[assert(item) + 1])))
    assert.are.equal("", lines[assert(item) + 2])
    assert.are.equal(thinking, assert(item) + 3)
    assert.are.equal("", lines[assert(thinking) + 1])
    assert.matches("────", (assert(lines[assert(thinking) + 2])))
    assert.are.equal(shell, assert(thinking) + 3)
  end)

  it("keeps streamed parallel Codex tools on separate card rows", function()
    local result = view({ position = "center", style = "codex" }, {
      require("neoagent.tools.shell").new(),
    })
    assert(result:open())
    result:apply({
      type = "tool_call_delta", index = 0, id = "parallel-one",
      name = "shell", arguments_delta = '{"command":"printf one"}',
    })
    assert(vim.wait(1000, function()
      return text(result):find("• Running printf one", 1, true) ~= nil
    end))
    result:apply({
      type = "tool_call_delta", index = 1, id = "parallel-two",
      name = "shell", arguments_delta = '{"command":"printf two"}',
    })
    assert(vim.wait(1000, function()
      return text(result):find("• Running printf two", 1, true) ~= nil
    end))

    local function assert_separate(first_label, second_label)
      local lines = vim.api.nvim_buf_get_lines(
        (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)
      ---@type integer?, integer?
      local first, second
      for row, line in ipairs(lines) do
        if line:find(first_label, 1, true) then first = row end
        if line:find(second_label, 1, true) then second = row end
      end
      assert.is_not_nil(first)
      assert.is_not_nil(second)
      assert.is_true(first < second)
      assert.are.equal("", lines[assert(second) - 1])
    end
    assert_separate("• Running printf one", "• Running printf two")

    local calls = {
      { type = "toolCall", id = "parallel-one", name = "shell",
        arguments = { command = "printf one" } },
      { type = "toolCall", id = "parallel-two", name = "shell",
        arguments = { command = "printf two" } },
    }
    result:apply({ type = "message_end", message = {
      role = "assistant", content = calls,
    } })
    result.transcript.pane:flush()
    assert_separate("• Running printf one", "• Running printf two")

    for _, call in ipairs(calls) do
      result:apply({ type = "tool_end", call = call, message = {
        role = "toolResult", toolCallId = call.id, toolName = "shell",
        isError = false, content = { { type = "text", text = "ok" } },
      } })
    end
    assert(vim.wait(1000, function()
      return text(result):find("• Ran printf two", 1, true) ~= nil
    end))
    assert_separate("• Ran printf one", "• Ran printf two")
  end)

  it("keeps prose before parallel Codex tools as siblings finish", function()
    local result = view({ position = "center", style = "codex" }, {
      require("neoagent.tools.shell").new(),
    })
    assert(result:open())
    result:apply({
      type = "text_delta", index = 0,
      text = "Let me start by exploring the server flags.",
    })
    assert(vim.wait(1000, function()
      return text(result):find("Let me start by exploring", 1, true) ~= nil
    end))
    result:apply({
      type = "tool_call_delta", index = 1, id = "ordered-one",
      name = "shell", arguments_delta = '{"command":"rg -n cram"}',
    })
    assert(vim.wait(1000, function()
      return text(result):find("• Running rg -n cram", 1, true) ~= nil
    end))
    result:apply({
      type = "tool_call_delta", index = 2, id = "ordered-two",
      name = "shell", arguments_delta = '{"command":"rg -n swa"}',
    })
    assert(vim.wait(1000, function()
      return text(result):find("• Running rg -n swa", 1, true) ~= nil
    end))

    local calls = {
      { type = "toolCall", id = "ordered-one", name = "shell",
        arguments = { command = "rg -n cram" } },
      { type = "toolCall", id = "ordered-two", name = "shell",
        arguments = { command = "rg -n swa" } },
    }
    result:apply({ type = "message_end", message = {
      role = "assistant", content = {
        { type = "text", index = 0,
          text = "Let me start by exploring the server flags." },
        calls[1], calls[2],
      },
    } })
    result.transcript.pane:flush()
    result:apply({ type = "tool_end", call = calls[2], message = {
      role = "toolResult", toolCallId = calls[2].id,
      toolName = "shell", isError = false,
      content = { { type = "text", text = "ok" } },
    } })
    assert(vim.wait(1000, function()
      return text(result):find("• Ran rg -n swa", 1, true) ~= nil
    end))

    local function assert_order(first_label)
      local lines = vim.api.nvim_buf_get_lines(
        (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)
      ---@type integer?, integer?, integer?, integer
      local prose, first, second, prose_count = nil, nil, nil, 0
      for row, line in ipairs(lines) do
        if line:find("Let me start by exploring", 1, true) then
          prose, prose_count = row, prose_count + 1
        end
        if line:find(first_label, 1, true) then first = row end
        if line:find("• Ran rg -n swa", 1, true) then second = row end
      end
      assert.are.equal(1, prose_count)
      assert.is_not_nil(first)
      assert.is_not_nil(second)
      assert.is_true(prose < first)
      assert.is_true(first < second)
      assert.are.equal("", lines[assert(second) - 1])
    end
    assert_order("• Running rg -n cram")

    result:apply({ type = "tool_end", call = calls[1], message = {
      role = "toolResult", toolCallId = calls[1].id,
      toolName = "shell", isError = false,
      content = { { type = "text", text = "ok" } },
    } })
    assert(vim.wait(1000, function()
      return text(result):find("• Ran rg -n cram", 1, true) ~= nil
    end))
    assert_order("• Ran rg -n cram")
  end)

  it("replaces completed parallel Pi tool cards in place", function()
    local result = view({ position = "center", style = "pi" }, {
      require("neoagent.tools.shell").new(),
    })
    assert(result:open())
    result:apply({
      type = "text_delta", index = 0, text = "Inspect both caches.",
    })
    assert(vim.wait(1000, function()
      return text(result):find("Inspect both caches", 1, true) ~= nil
    end))
    local calls = {
      { type = "toolCall", id = "pi-one", name = "shell",
        arguments = { command = "printf pi-one" } },
      { type = "toolCall", id = "pi-two", name = "shell",
        arguments = { command = "printf pi-two" } },
    }
    for index, call in ipairs(calls) do
      result:apply({
        type = "tool_call_delta", index = index, id = call.id,
        name = call.name,
        arguments_delta = vim.json.encode(call.arguments),
      })
      assert(vim.wait(1000, function()
        return text(result):find("$ " .. call.arguments.command, 1, true)
          ~= nil
      end))
    end
    result:apply({ type = "message_end", message = {
      role = "assistant", content = {
        { type = "text", index = 0, text = "Inspect both caches." },
        calls[1], calls[2],
      },
    } })
    result.transcript.pane:flush()

    for index = #calls, 1, -1 do
      local call = calls[index]
      result:apply({ type = "tool_end", call = call, message = {
        role = "toolResult", toolCallId = call.id,
        toolName = "shell", isError = false,
        content = { { type = "text", text = "result " .. index } },
      } })
      assert(vim.wait(1000, function()
        return text(result):find("result " .. index, 1, true) ~= nil
      end))
    end

    local rendered = text(result)
    for _, call in ipairs(calls) do
      local _, count = rendered:gsub(
        "$ " .. vim.pesc(call.arguments.command), "")
      assert.are.equal(1, count)
    end
    local prose = assert((rendered:find("Inspect both caches", 1, true)))
    local first = assert((rendered:find("$ printf pi-one", 1, true)))
    local second = assert((rendered:find("$ printf pi-two", 1, true)))
    assert.is_true(prose < first and first < second)
  end)

  it("renders semantic presentations supplied by active tools", function()
    local tool = {
      name = "present",
      render = function(opts)
        assert.are.equal("value", opts.arguments.label)
        assert.are.equal("success", opts.state)
        assert.is_nil(opts.style)
        assert.is_nil(opts.width)
        assert.is_nil(opts.full)
        assert.is_nil(opts.spinner)
        return {
          kind = "text",
          lines = {
            "Custom presentation",
            "complete",
          },
        }
      end,
    }
    local result = view({ position = "center" }, { tool })
    result:set_messages({
      { role = "assistant", content = { {
        type = "toolCall", id = "present", name = "present",
        arguments = { label = "value" },
      } } },
      { role = "toolResult", toolCallId = "present", toolName = "present",
        isError = false, content = { { type = "text", text = "hidden" } } },
    })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("Custom presentation", 1, true) ~= nil
    end))
    assert.is_not.matches("hidden", text(result))
    assert.is_not.matches("label=value", text(result))
    assert.is_true(has_line_group(result, "NeoagentToolSuccessBackground"))
  end)

  it("composes semantic tool titles with the default output", function()
    local tool = {
      name = "present_default",
      render = function()
        return {
          kind = "text",
          title = "Presented operation",
          include_output = true,
        }
      end,
    }
    local result = view({ position = "center" }, { tool })
    result:set_messages({
      { role = "assistant", content = { {
        type = "toolCall", id = "present-default",
        name = "present_default", arguments = {},
      } } },
      { role = "toolResult", toolCallId = "present-default",
        toolName = "present_default", isError = false,
        content = { { type = "text", text = "retained output" } } },
    })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("retained output", 1, true) ~= nil
    end))
    assert.matches("Presented operation", text(result))
    assert.is_not.matches("present_default", text(result))
    assert.is_true(has_line_group(result, "NeoagentToolSuccessBackground"))
  end)

  it("applies semantic tool status to Codex-colored title markers", function()
    local tool = {
      name = "present_status",
      render = function()
        return {
          kind = "text",
          title = "Presented status",
        }
      end,
    }
    local result = view(
      { position = "center", style = "codex" }, { tool })
    result:set_messages({
      { role = "assistant", content = { {
        type = "toolCall", id = "present-status",
        name = "present_status", arguments = {},
      } } },
      { role = "toolResult", toolCallId = "present-status",
        toolName = "present_status", isError = false,
        content = { { type = "text", text = "hidden" } } },
    })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("• Presented status", 1, true) ~= nil
    end))

    ---@type integer?
    local row
    for index, line in ipairs(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)) do
      if line:find("• Presented status", 1, true) then
        row = index - 1
        break
      end
    end
    assert.is_not_nil(row)
    local groups = {}
    for _, mark in ipairs(get_extmarks(
      (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.namespace,
      { row, 0 }, { row, -1 }, { details = true, hl_name = true }
    )) do
      if mark[4].hl_group then groups[mark[4].hl_group] = true end
    end
    assert.is_true(groups.NeoagentCodexToolSuccess)
    assert.is_not.matches("hidden", text(result))
  end)

  it("falls back safely from malformed semantic presentations", function()
    local specifications = {
      { name = "missing-kind", render = function()
        return { lines = { "invalid" } }
      end },
      { name = "unknown-kind", render = function()
        return { kind = "unknown" }
      end },
      { name = "invalid-lines", render = function()
        return { kind = "text", lines = "invalid" }
      end },
      { name = "invalid-line", render = function()
        return { kind = "text", lines = { 1 } }
      end },
      { name = "output-with-lines", render = function()
        return { kind = "text", include_output = true, lines = {} }
      end },
      { name = "invalid-title", render = function()
        return { kind = "text", title = {} }
      end },
      { name = "newline-line", render = function()
        return { kind = "text", lines = { "invalid\nline" } }
      end },
      { name = "invalid-output", render = function()
        return { kind = "text", title = "invalid", include_output = "yes" }
      end },
      { name = "invalid-activity", render = function()
        return { kind = "activity", ongoing = true }
      end },
      { name = "invalid-plan", render = function()
        return { kind = "plan", plan = { { step = true } } }
      end },
      { name = "invalid-edit", render = function()
        return { kind = "edit", path = "file", rows = { {
          kind = "add", number = "one", text = "invalid",
        } } }
      end },
      { name = "plain", render = function()
        return { kind = "text", lines = { "plain presentation" } }
      end },
    }
    local tools, calls, messages = {}, {}, {}
    for _, specification in ipairs(specifications) do
      tools[#tools + 1] = specification
      calls[#calls + 1] = {
        type = "toolCall",
        id = specification.name,
        name = specification.name,
        arguments = {},
      }
      messages[#messages + 1] = {
        role = "toolResult",
        toolCallId = specification.name,
        toolName = specification.name,
        isError = false,
        content = { { type = "text", text = "fallback " .. specification.name } },
      }
    end
    table.insert(messages, 1, { role = "assistant", content = calls })

    local result = view({ position = "center" }, tools)
    result:set_messages(messages)
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("fallback unknown-kind", 1, true) ~= nil
    end))
    local transcript = text(result)
    for _, specification in ipairs(specifications) do
      if specification.name ~= "plain" then
        assert.is_not_nil((transcript:find(
          "fallback " .. specification.name, 1, true)))
      end
    end
    assert.matches("plain presentation", transcript)
    assert.is_not.matches("fallback plain", transcript)
  end)

  it("renders streamed update_plan calls as transparent spinner cards", function()
    local result = view(
      { position = "center", width = 44, style = "codex" },
      { require("neoagent.tools.update_plan").new() })
    assert(result:open())
    result:set_context({ state = "running" })
    result:apply({
      type = "tool_call_delta", index = 0, id = "plan",
      name = "update_plan", arguments_delta = '{"plan":[',
    })

    local function updating_line()
      for _, line in ipairs(vim.api.nvim_buf_get_lines(
        (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)) do
        if line:find("Updating plan", 1, true) then return line end
      end
    end
    assert(vim.wait(1000, function() return updating_line() ~= nil end))
    local initial = updating_line()
    assert.is_false(has_line_group(result, "NeoagentToolPendingBackground"))
    assert(vim.wait(1000, function()
      local current = updating_line()
      return current ~= nil and current ~= initial
    end))

    local arguments = {
      plan = { { step = "Implement the UI", status = "in_progress" } },
    }
    result:apply({ type = "message_end", message = {
      role = "assistant", content = { {
        type = "toolCall", id = "plan", name = "update_plan",
        arguments = arguments,
      } },
    } })
    result:apply({ type = "tool_start", call = {
      type = "toolCall", id = "plan", name = "update_plan", arguments = arguments,
    } })
    assert(vim.wait(1000, function() return updating_line() ~= nil end))
    result:apply({
      type = "tool_end",
      call = { type = "toolCall", id = "plan", name = "update_plan", arguments = arguments },
      message = {
        role = "toolResult", toolCallId = "plan", toolName = "update_plan",
        isError = false, content = { { type = "text", text = "Plan updated" } },
      },
    })
    assert(vim.wait(1000, function()
      return text(result):find("Updated Plan", 1, true) ~= nil
    end))
    assert.is_nil(updating_line())
  end)

  it("renders successful update_plan calls like Codex todo lists", function()
    local result = view(
      { position = "center", width = 44, style = "codex" },
      { require("neoagent.tools.update_plan").new() })
    result:set_messages({
      { role = "assistant", content = { {
        type = "toolCall", id = "plan", name = "update_plan", arguments = {
          explanation = "Implement in three focused phases.",
          plan = {
            { step = "Inspect Codex behavior", status = "completed" },
            { step = "Add the optional tool", status = "in_progress" },
            { step = "Verify the UI", status = "pending" },
          },
        },
      } } },
      { role = "toolResult", toolCallId = "plan", toolName = "update_plan",
        isError = false, content = { { type = "text", text = "Plan updated" } } },
    })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("Updated Plan", 1, true) ~= nil
    end))

    local lines = vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)
    assert.are.same({
      " • Updated Plan ",
      "  ",
      "    └ Implement in three focused phases. ",
      "      ✔ Inspect Codex behavior ",
      "      □ Add the optional tool ",
      "      □ Verify the UI ",
      "",
    }, lines)
    assert.is_not.matches("Plan updated", text(result))
    assert.is_not.matches("update_plan", text(result))
    assert.is_false(has_line_group(result, "NeoagentToolSuccessBackground"))

    local function groups(row)
      local found = {}
      for _, mark in ipairs(get_extmarks(
        (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.namespace, { row, 0 }, { row, -1 },
        { details = true, hl_name = true }
      )) do
        if mark[4].hl_group then found[mark[4].hl_group] = true end
      end
      return found
    end
    assert.is_true(groups(0).NeoagentMarkdownBold)
    assert.is_true(groups(3).NeoagentMarkdownStrike)
    assert.is_true(groups(4).NeoagentCyan)
    assert.are.equal(6, get_highlight(0, {
      name = "NeoagentCyan", link = false,
    }).ctermfg)
    assert.is_true(groups(4).NeoagentMarkdownBold)
    assert.is_true(groups(5).NeoagentMuted)
  end)

  it("keeps multiline Codex tool headers visible while hovered", function()
    local tool = require("neoagent.tools.update_plan").new()
    local plan = {
      explanation = "Workspace inspection is complete.",
      plan = {
        { step = "Inspect workspace", status = "completed" },
        { step = "Create the app", status = "completed" },
        { step = "Run local checks", status = "in_progress" },
      },
    }
    local result = view(
      { position = "center", width = 72, style = "codex" }, { tool })
    result:set_messages({
      { role = "assistant", content = { {
        type = "toolCall", id = "plan-hover", name = "update_plan",
        arguments = plan,
      } } },
      { role = "toolResult", toolCallId = "plan-hover",
        toolName = "update_plan", isError = false,
        content = { { type = "text", text = "Plan updated" } },
        details = plan,
      },
    })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("Run local checks", 1, true) ~= nil
    end))
    ---@type integer?, integer?, string?
    local header_row, last_row, header_line
    for index, line in ipairs(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)) do
      if line:find("• Updated Plan", 1, true) then
        header_row, header_line = index - 1, line
      elseif line:find("Run local checks", 1, true) then
        last_row = index - 1
      end
    end
    assert.is_not_nil(header_row)
    assert.is_not_nil(last_row)
    result:focus_transcript()
    vim.api.nvim_win_set_cursor(
      (assert(view_handles.window(result, "transcript"))), { assert(header_row) + 1, 0 })
    vim.api.nvim_exec_autocmds(
      "CursorMoved", { buffer = view_handles.buffer(result, "transcript") })

    ---@type string?, integer?, string?, integer?, string?
    local top, top_col, bottom, bottom_row, virtual_bottom
    for _, mark in ipairs(get_extmarks(
      (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.focus_namespace,
      0, -1, { details = true }
    )) do
      local details = mark[4]
      if mark[2] == header_row then
        for _, chunk in ipairs(details.virt_text or {}) do
          if chunk[1]:find("╮", 1, true) then
            top, top_col = chunk[1], details.virt_text_win_col
          end
          assert.is_nil(chunk[1]:find("╭", 1, true))
        end
      end
      for _, line in ipairs(details.virt_lines or {}) do
        for _, chunk in ipairs(line) do
          if chunk[1]:find("╰", 1, true) then
            virtual_bottom = chunk[1]
          end
        end
      end
      for _, chunk in ipairs(details.virt_text or {}) do
        if chunk[1]:find("╰", 1, true) then
          bottom, bottom_row = chunk[1], mark[2]
        end
      end
    end
    assert.are.equal(vim.fn.strdisplaywidth((assert(header_line))), top_col)
    assert.is_true(vim.fn.strchars((assert(top))) > 1)
    assert.are.equal("╮", vim.fn.strcharpart(
      top, vim.fn.strchars((assert(top))) - 1, 1))
    assert.are.equal("╰", vim.fn.strcharpart(bottom, 0, 1))
    assert.are.equal("╯", vim.fn.strcharpart(
      bottom, vim.fn.strchars((assert(bottom))) - 1, 1))
    assert.is_not_nil((assert(bottom):find("<CR> to expand", 1, true)))
    assert.is_nil(virtual_bottom)
    assert.are.equal(assert(last_row) + 1, bottom_row)
    assert.are.equal("", vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), (assert(bottom_row)), assert(bottom_row) + 1, false)[1])
    assert.is_true(vim.tbl_contains(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), (assert(header_row)), assert(last_row) + 1, false),
      "      □ Run local checks "))
  end)

  it("replaces adjacent Codex separators with tool hover outlines", function()
    local plan = {
      explanation = "Keep the boundary stable.",
      plan = {
        { step = "Inspect the plan", status = "completed" },
        { step = "Verify the hover", status = "in_progress" },
      },
    }
    local result = view(
      { position = "center", width = 72, style = "codex" }, {
        require("neoagent.tools.update_plan").new(),
        require("neoagent.tools.shell").new(),
      })
    result:set_messages({
      { role = "assistant", content = { {
        type = "toolCall", id = "hover-plan", name = "update_plan",
        arguments = plan,
      } } },
      { role = "toolResult", toolCallId = "hover-plan",
        toolName = "update_plan", isError = false,
        content = { { type = "text", text = "Plan updated" } },
        details = plan,
      },
      { role = "assistant", content = {
        { type = "text", text = "Run the follow-up command." },
      } },
      { role = "assistant", content = { {
        type = "toolCall", id = "hover-shell", name = "shell",
        arguments = { command = "printf 'one\\ntwo\\n'" },
      } } },
      { role = "toolResult", toolCallId = "hover-shell",
        toolName = "shell", isError = false,
        content = { { type = "text", text = "one\ntwo" } },
      },
      { role = "assistant", content = {
        { type = "text", text = "The command is complete." },
      } },
    })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("The command is complete.", 1, true) ~= nil
    end))

    local function card_rows(id)
      local label = id == "hover-plan" and "Inspect the plan"
        or "• Ran printf"
      local lines = vim.api.nvim_buf_get_lines(
        (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)
      ---@type integer?, integer?
      local first, separator
      for index, line in ipairs(lines) do
        if not first and line:find(label, 1, true) then first = index - 1 end
        if first and index - 1 > first and line:find("────", 1, true) then
          separator = index - 1
          break
        end
      end
      assert.is_not_nil(first)
      assert.is_not_nil(separator)
      return first, separator
    end

    local function assert_hover_replaces_separator(id)
      local first, separator = card_rows(id)
      result:focus_transcript()
      vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { assert(first) + 1, 0 })
      vim.api.nvim_exec_autocmds(
        "CursorMoved", { buffer = view_handles.buffer(result, "transcript") })

      ---@type string?, integer?, string?
      local virtual_bottom, overlay_row, overlay_text
      for _, mark in ipairs(get_extmarks(
        (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.focus_namespace, 0, -1,
        { details = true }
      )) do
        for _, line in ipairs(mark[4].virt_lines or {}) do
          for _, chunk in ipairs(line) do
            if chunk[1]:find("<CR> to expand", 1, true) then
              virtual_bottom = chunk[1]
            end
          end
        end
        for _, chunk in ipairs(mark[4].virt_text or {}) do
          if chunk[1]:find("<CR> to expand", 1, true) then
            overlay_row, overlay_text = mark[2], chunk[1]
          end
        end
      end
      assert.is_nil(virtual_bottom)
      assert.are.equal(separator, overlay_row)
      assert.are.equal(
        vim.api.nvim_win_get_width((assert(view_handles.window(result, "transcript")))),
        vim.fn.strdisplaywidth((assert(overlay_text))))
    end

    assert_hover_replaces_separator("hover-plan")
    assert_hover_replaces_separator("hover-shell")

    local _, shell_separator = card_rows("hover-shell")
    vim.api.nvim_win_set_cursor(
      (assert(view_handles.window(result, "transcript"))), { assert(shell_separator) + 3, 0 })
    vim.api.nvim_exec_autocmds(
      "CursorMoved", { buffer = view_handles.buffer(result, "transcript") })
    for _, mark in ipairs(get_extmarks(
      (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.focus_namespace, 0, -1,
      { details = true }
    )) do
      if mark[2] == shell_separator then
        for _, chunk in ipairs(mark[4].virt_text or {}) do
          assert.is_nil(chunk[1]:find("<CR> to expand", 1, true))
        end
      end
    end
    assert.matches("────", (assert(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), (assert(shell_separator)),
      assert(shell_separator) + 1, false)[1])))
  end)

  it("reuses Codex card spacing for hover outlines in tool groups", function()
    local plan = {
      plan = {
        { step = "Inspect the workspace", status = "pending" },
        { step = "Implement the app", status = "pending" },
        { step = "Run a smoke check", status = "pending" },
      },
    }
    local result = view(
      { position = "center", width = 72, style = "codex" }, {
        require("neoagent.tools.update_plan").new(),
        require("neoagent.tools.shell").new(),
      })
    result:set_messages({
      { role = "assistant", content = { {
        type = "toolCall", id = "group-plan", name = "update_plan",
        arguments = plan,
      } } },
      { role = "toolResult", toolCallId = "group-plan",
        toolName = "update_plan", isError = false,
        content = { { type = "text", text = "Plan updated" } },
        details = plan,
      },
      { role = "assistant", content = { {
        type = "toolCall", id = "group-shell", name = "shell",
        arguments = { command = "printf 'one\\ntwo\\n'" },
      } } },
      { role = "toolResult", toolCallId = "group-shell",
        toolName = "shell", isError = false,
        content = { { type = "text", text = "one\ntwo" } },
      },
    })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("• Ran printf", 1, true) ~= nil
    end))

    ---@type integer?, integer?
    local first, spacer
    for index, line in ipairs(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)) do
      if line:find("Inspect the workspace", 1, true) then first = index - 1 end
      if line:find("Run a smoke check", 1, true) then spacer = index end
    end
    assert.is_not_nil(first)
    assert.is_not_nil(spacer)
    assert.are.equal("", vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), (assert(spacer)), assert(spacer) + 1, false)[1])

    result:focus_transcript()
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { assert(first) + 1, 0 })
    vim.api.nvim_exec_autocmds(
      "CursorMoved", { buffer = view_handles.buffer(result, "transcript") })

    ---@type string?, integer?
    local virtual_bottom, overlay_row
    for _, mark in ipairs(get_extmarks(
      (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.focus_namespace, 0, -1,
      { details = true }
    )) do
      for _, line in ipairs(mark[4].virt_lines or {}) do
        for _, chunk in ipairs(line) do
          if chunk[1]:find("<CR> to expand", 1, true) then
            virtual_bottom = chunk[1]
          end
        end
      end
      for _, chunk in ipairs(mark[4].virt_text or {}) do
        if chunk[1]:find("<CR> to expand", 1, true) then
          overlay_row = mark[2]
        end
      end
    end
    assert.is_nil(virtual_bottom)
    assert.are.equal(spacer, overlay_row)
  end)

  it("renders update_plan checklists inside ordinary Pi tool cards", function()
    local result = view(
      { position = "center", width = 44 },
      { require("neoagent.tools.update_plan").new() })
    result:set_messages({
      { role = "assistant", content = { {
        type = "toolCall", id = "plan-pi", name = "update_plan",
        arguments = {
          explanation = "Keep Pi presentation.",
          plan = {
            { step = "Keep card chrome", status = "completed" },
            { step = "Use one card", status = "in_progress" },
            { step = "Verify the result", status = "pending" },
          },
        },
      } } },
      { role = "toolResult", toolCallId = "plan-pi",
        toolName = "update_plan", isError = false,
        content = { { type = "text", text = "Plan updated" } } },
    })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("[ ] Use one card", 1, true) ~= nil
    end))
    assert.matches("update_plan", text(result))
    assert.is_not.matches("Updated Plan", text(result))
    assert.matches("Keep Pi presentation", text(result))
    assert.matches("%[x%] Keep card chrome", text(result))
    assert.matches("%[ %] Verify the result", text(result))
    assert.is_not.matches("Plan updated", text(result))
    assert.is_true(has_line_group(result, "NeoagentToolSuccessBackground"))

    ---@type integer?
    local active_row
    for index, line in ipairs(vim.api.nvim_buf_get_lines(
        (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)) do
      if line:find("[ ] Use one card", 1, true) then active_row = index - 1 end
    end
    assert.is_not_nil(active_row)
    local active_groups = {}
    for _, mark in ipairs(get_extmarks(
      (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.namespace,
      { active_row, 0 }, { active_row, -1 },
      { details = true, hl_name = true }
    )) do
      if mark[4].hl_group then active_groups[mark[4].hl_group] = true end
    end
    assert.is_true(active_groups.NeoagentMarkdownBold)
    assert.is_nil(active_groups.NeoagentCyan)
    assert.is_nil(active_groups.NeoagentMarkdownItalic)

    assert.are.equal(renderers.codex, result:set_renderer(renderers.codex))
    assert(vim.wait(1000, function()
      return text(result):find("Updated Plan", 1, true) ~= nil
    end))
    assert.is_not.matches("Plan updated", text(result))
    assert.is_false(has_line_group(result, "NeoagentToolSuccessBackground"))
  end)
end)
