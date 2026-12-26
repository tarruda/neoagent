local assert = require("luassert")
local renderers = require("neoagent.ui.renderers")
local view_handles = require("tests.helpers.view_handles")

describe("neoagent.ui tool cards", function()
  local fixture = require("tests.helpers.view_ui")()
  local text = fixture.text
  local has_line_group = fixture.has_line_group
  local close_details = fixture.close_details
  local view = fixture.view
  local get_extmarks = fixture.get_extmarks
  local get_highlight = fixture.get_highlight

  it("uses compact Codex activity cards while retaining mutation bodies", function()
    local result = view({ position = "center", style = "codex" }, {
      require("neoagent.tools.read_file").new(),
      require("neoagent.tools.shell").new(),
      require("neoagent.tools.write_file").new(),
      require("neoagent.tools.edit_file").new(),
    })
    result:set_messages({
      { role = "assistant", content = {
        { type = "toolCall", id = "read-activity", name = "read_file",
          arguments = { path = "README.md" } },
        { type = "toolCall", id = "shell-activity", name = "shell",
          arguments = { command = "printf output" } },
        { type = "toolCall", id = "write-running", name = "write_file",
          arguments = { path = "pending.lua", content = "return false" } },
        { type = "toolCall", id = "write-body", name = "write_file",
          arguments = { path = "new.lua", content = "return true" } },
        { type = "toolCall", id = "edit-body", name = "edit_file",
          arguments = { path = "existing.lua", edits = {} } },
      } },
      { role = "toolResult", toolCallId = "read-activity",
        toolName = "read_file", isError = false,
        content = { { type = "text", text = "file contents" } } },
      { role = "toolResult", toolCallId = "shell-activity",
        toolName = "shell", isError = false,
        content = { { type = "text", text = "command output" } } },
      { role = "toolResult", toolCallId = "write-body",
        toolName = "write_file", isError = false,
        content = { { type = "text", text = "Successfully wrote new.lua" } } },
      { role = "toolResult", toolCallId = "edit-body",
        toolName = "edit_file", isError = false,
        content = { { type = "text", text = "Successfully edited existing.lua" } },
        details = { patch = " context\n-old\n+new", added_lines = 1, removed_lines = 1 } },
    })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("+new", 1, true) ~= nil
    end))
    assert.matches("• Read README%.md", text(result))
    assert.matches("• Ran printf output", text(result))
    assert.is_not.matches("file contents", text(result))
    assert.matches("└ command output", text(result))
    assert.matches("• Writing pending%.lua", text(result))
    assert.matches("return false", text(result))
    assert.matches("• Written new%.lua", text(result))
    assert.matches("return true", text(result))
    assert.matches("• Edited existing%.lua", text(result))
    assert.matches("%-old", text(result))
    assert.matches("%+new", text(result))
    assert.is_not.matches("• Added", text(result))
    assert.is_false(has_line_group(result, "NeoagentToolSuccessBackground"))

    local successful = {}
    for index, line in ipairs(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)) do
      if line:find("• Read README.md", 1, true)
          or line:find("• Written new.lua", 1, true)
          or line:find("• Edited existing.lua", 1, true) then
        successful[#successful + 1] = index - 1
      end
    end
    assert.are.equal(3, #successful)
    for _, row in ipairs(successful) do
      local groups = {}
      for _, mark in ipairs(get_extmarks(
        (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.namespace,
        { row, 0 }, { row, -1 }, { details = true, hl_name = true }
      )) do
        if mark[4].hl_group then groups[mark[4].hl_group] = true end
      end
      assert.is_true(groups.NeoagentCodexToolSuccess)
    end
  end)

  it("renders successful Codex edits as numbered patch previews", function()
    local result = view({ position = "center", style = "codex" }, {
      require("neoagent.tools.edit_file").new(),
    })
    result:set_messages({
      { role = "assistant", content = { {
        type = "toolCall", id = "patch-edit", name = "edit_file",
        arguments = { path = "existing.lua", edits = {} },
      } } },
      { role = "toolResult", toolCallId = "patch-edit",
        toolName = "edit_file", isError = false,
        content = { {
          type = "text", text = "Successfully edited existing.lua",
        } },
        details = {
          added_lines = 1,
          removed_lines = 1,
          patch = table.concat({
            "@@ -1,3 +1,3 @@",
            " line one",
            "-line two",
            "+line two changed",
            " line three",
          }, "\n"),
        },
      },
    })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("Edited existing.lua", 1, true) ~= nil
    end))

    local lines = vim.tbl_map(function(line)
      return (line:gsub("%s+$", ""))
    end, vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false))
    assert.are.same({
      " • Edited existing.lua (+1 -1)",
      "",
      "    1  line one",
      "    2 -line two",
      "    2 +line two changed",
      "    3  line three",
      "",
    }, lines)

    local function groups(row)
      local found = {}
      for _, mark in ipairs(get_extmarks(
        (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.namespace,
        { row, 0 }, { row, -1 }, { details = true, hl_name = true }
      )) do
        if mark[4].hl_group then found[mark[4].hl_group] = true end
      end
      return found
    end
    assert.is_true(groups(0).NeoagentCodexToolSuccess)
    assert.is_true(groups(0).NeoagentMarkdownBold)
    assert.is_true(groups(0).NeoagentGreen)
    assert.is_true(groups(0).NeoagentRed)
    assert.is_true(groups(3).NeoagentRed)
    assert.is_true(groups(4).NeoagentGreen)
    assert.are.equal(2, get_highlight(0, {
      name = "NeoagentGreen", link = false,
    }).ctermfg)
    assert.are.equal(1, get_highlight(0, {
      name = "NeoagentRed", link = false,
    }).ctermfg)
  end)

  it("renders Codex write source without default output styling", function()
    local result = view({ position = "center", style = "codex" }, {
      require("neoagent.tools.write_file").new(),
    })
    result:set_messages({
      { role = "assistant", content = { {
        type = "toolCall", id = "plain-write", name = "write_file",
        arguments = {
          path = "demo.lua",
          content = "local value = true\nreturn value",
        },
      } } },
      { role = "toolResult", toolCallId = "plain-write",
        toolName = "write_file", isError = false,
        content = { { type = "text", text = "Successfully wrote demo.lua" } },
      },
    })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("local value = true", 1, true) ~= nil
    end))

    local function source_groups()
      ---@type integer?
      local source_row
      for index, line in ipairs(vim.api.nvim_buf_get_lines(
        (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)) do
        if line:find("local value = true", 1, true) then
          source_row = index - 1
        end
      end
      assert.is_not_nil(source_row)
      local groups = {}
      for _, mark in ipairs(get_extmarks(
        (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.namespace,
        { source_row, 0 }, { source_row, -1 },
        { details = true, hl_name = true }
      )) do
        if mark[4].hl_group then groups[mark[4].hl_group] = true end
      end
      return groups
    end
    local groups = source_groups()
    assert.is_nil(groups.NeoagentToolOutput)

    assert.are.equal(renderers.pi, result:set_renderer(renderers.pi))
    assert(vim.wait(1000, function()
      return has_line_group(result, "NeoagentToolSuccessBackground")
    end))
    groups = source_groups()
    assert.is_true(groups.NeoagentToolOutput)
  end)

  it("limits and highlights streamed Codex write previews", function()
    local result = view({ position = "center", style = "codex" }, {
      require("neoagent.tools.write_file").new(),
    })
    assert(result:open())
    result:apply({
      type = "tool_call_delta", index = 0, name = "write_file",
      arguments_delta = '{"path":"/tmp/demo.lua"',
    })
    assert(vim.wait(1000, function()
      return text(result):find(
        "• Writing /tmp/demo.lua", 1, true) ~= nil
    end))
    result:apply({
      type = "tool_call_delta", index = 0,
      arguments_delta = ',"content":"local one = 1\\nlocal two = 2\\n'
        .. 'local three = 3\\nlocal four = 4\\nreturn four"}',
    })
    assert(vim.wait(1000, function()
      return text(result):find("local three = 3", 1, true) ~= nil
    end))

    local transcript = text(result)
    assert.matches("• Writing /tmp/demo%.lua", transcript)
    assert.matches("local one = 1", transcript)
    assert.matches("local two = 2", transcript)
    assert.matches("local three = 3", transcript)
    assert.is_not.matches("local four = 4", transcript)
    assert.is_not.matches("return four", transcript)
    assert.matches("%[%.%.%. 2 more lines%]", transcript)

    ---@type integer?, integer?, integer?
    local header_row, source_row, omitted_row
    for index, line in ipairs(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false
    )) do
      if line:find("• Writing /tmp/demo.lua", 1, true) then
        header_row = index - 1
      elseif line:find("local one = 1", 1, true) then
        source_row = index
      elseif line:find("[... 2 more lines]", 1, true) then
        omitted_row = index
      end
    end
    assert.is_not_nil(header_row)
    assert.is_not_nil(source_row)
    assert.is_not_nil(omitted_row)
    vim.api.nvim_win_call((assert(view_handles.window(result, "transcript"))), function()
      assert.are.equal("", vim.fn.synIDattr(
        vim.fn.synID(assert(header_row) + 1, 3, 1), "name"))
      assert.are.equal("luaStatement", vim.fn.synIDattr(
        vim.fn.synID((assert(source_row)), 2, 1), "name"))
      assert.are.equal("", vim.fn.synIDattr(
        vim.fn.synID((assert(omitted_row)), 2, 1), "name"))
    end)

    result:apply({
      type = "tool_call_delta", index = 1, name = "write_file",
      arguments_delta = '{"path":"/tmp/demo.py",'
        .. '"content":"def greet():\\n    return True"}',
    })
    assert(vim.wait(1000, function()
      return text(result):find("def greet():", 1, true) ~= nil
    end))
    ---@type integer?
    local python_row
    for index, line in ipairs(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false
    )) do
      if line:find("def greet():", 1, true) then python_row = index end
    end
    assert.is_not_nil(python_row)
    vim.api.nvim_win_call((assert(view_handles.window(result, "transcript"))), function()
      assert.are.equal("luaStatement", vim.fn.synIDattr(
        vim.fn.synID((assert(source_row)), 2, 1), "name"))
      assert.are.equal("pythonStatement", vim.fn.synIDattr(
        vim.fn.synID((assert(python_row)), 2, 1), "name"))
    end)

    result:focus_transcript()
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { assert(header_row) + 1, 0 })
    assert.is_true(result:show_card_details())
    local details = table.concat(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "details"))), 0, -1, false), "\n")
    assert.matches("local four = 4", details)
    assert.matches("return four", details)
    close_details(result)
  end)

  it("scopes Codex write detail syntax to the file contents", function()
    local result = view({ position = "center", style = "codex" }, {
      require("neoagent.tools.write_file").new(),
    })
    result:set_messages({
      { role = "assistant", content = { {
        type = "toolCall", id = "syntax-write", name = "write_file",
        arguments = {
          path = "demo.lua",
          content = "local value = true\nreturn value",
        },
      } } },
      { role = "toolResult", toolCallId = "syntax-write",
        toolName = "write_file", isError = false,
        content = { { type = "text", text = "Successfully wrote demo.lua" } },
      },
    })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("• Written demo.lua", 1, true) ~= nil
    end))

    ---@type integer?
    local header_row
    for index, line in ipairs(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)) do
      if line:find("• Written demo.lua", 1, true) then
        header_row = index - 1
      end
    end
    assert.is_not_nil(header_row)
    result:focus_transcript()
    vim.api.nvim_win_set_cursor(
      (assert(view_handles.window(result, "transcript"))), { assert(header_row) + 1, 0 })
    assert.is_true(result:show_card_details())
    assert.are.equal("neoagent", vim.bo[view_handles.buffer(result, "details")].filetype)

    local lines = vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "details"))), 0, -1, false)
    ---@type integer?, integer?
    local detail_header, source_row
    for index, line in ipairs(lines) do
      if line:find("• Written demo.lua", 1, true) then
        detail_header = index
      elseif line == "local value = true" then
        source_row = index
      end
    end
    assert.is_not_nil(detail_header)
    assert.is_not_nil(source_row)
    vim.api.nvim_win_call((assert(view_handles.window(result, "details"))), function()
      local header = vim.fn.synIDattr(
        vim.fn.synID((assert(detail_header)), 3, 1), "name")
      local source = vim.fn.synIDattr(
        vim.fn.synID((assert(source_row)), 1, 1), "name")
      assert.are.equal("", header)
      assert.are.equal("luaStatement", source)
    end)
    close_details(result)
  end)

  it("keeps source syntax from spilling comment styles across later cards", function()
    local result = view({ position = "center", style = "codex" })
    local filler = {}
    for index = 1, 60 do filler[index] = "filler " .. index end
    result:set_messages({
      { role = "assistant", content = { {
        type = "toolCall", id = "js-write", name = "write_file",
        arguments = {
          path = "app.js",
          content = "// entry\nfunction main() {\n  return 1\n}\n",
        },
      } } },
      { role = "toolResult", toolCallId = "js-write", toolName = "write_file",
        isError = false, content = { { type = "text", text = "wrote app.js" } } },
      { role = "assistant", content = { {
        type = "toolCall", id = "html-write", name = "write_file",
        arguments = {
          path = "app.html",
          content = "<!DOCTYPE html>\n<html><head><meta charset=\"utf-8\"><title>app</title>\n<style>body{margin:0}</style>\n",
        },
      } } },
      { role = "toolResult", toolCallId = "html-write", toolName = "write_file",
        isError = false, content = { { type = "text", text = "wrote app.html" } } },
      { role = "assistant", content = { {
        type = "toolCall", id = "snippet", name = "shell",
        arguments = { command = "printf '/**'" },
      } } },
      { role = "toolResult", toolCallId = "snippet", toolName = "shell",
        isError = false, content = { { type = "text", text = "/**" } } },
      { role = "assistant", content = { {
        type = "text", text = table.concat(filler, "\n"),
      } } },
      { role = "assistant", content = { {
        type = "text", text = "Done! plain text after the preview.",
      } } },
    })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("Done! plain text", 1, true) ~= nil
    end))

    ---@type integer?
    local done_row
    for index, line in ipairs(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)) do
      if line:find("Done! plain text", 1, true) then done_row = index end
    end
    assert.is_not_nil(done_row)
    vim.api.nvim_win_call((assert(view_handles.window(result, "transcript"))), function()
      assert.are.equal("", vim.fn.synIDattr(
        vim.fn.synID((assert(done_row)), 2, 1), "name"))
    end)
  end)

  it("renders multiline Codex shell commands as continuation rows", function()
    local result = view({ position = "center", width = 64, style = "codex" }, {
      require("neoagent.tools.shell").new(),
    })
    result:set_messages({
      { role = "assistant", content = { {
        type = "toolCall", id = "multiline-shell", name = "shell",
        arguments = { command = "set -eu\nprintf '%s\\n' done" },
      } } },
    })
    assert(result:open())

    local lines = vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)
    ---@type integer?
    local activity
    for index, line in ipairs(lines) do
      if line:find("• Running", 1, true) then activity = index break end
    end
    assert.is_not_nil(activity)
    assert.are.same({
      " • Running set -eu ",
      "   │ printf '%s\\n' done ",
    }, vim.list_slice(lines, activity, assert(activity) + 1))
  end)

  it("clips long Codex shell command lines without wrapping", function()
    local result = view({ position = "center", width = 52, style = "codex" }, {
      require("neoagent.tools.shell").new(),
    })
    result:set_messages({
      { role = "assistant", content = { {
        type = "toolCall", id = "long-shell", name = "shell",
        arguments = {
          command = "printf one two three four five six seven eight nine ten",
        },
      } } },
    })
    assert(result:open())

    local lines = vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)
    ---@type integer?
    local activity
    for index, line in ipairs(lines) do
      if line:find("• Running printf", 1, true) then activity = index break end
    end
    assert.is_not_nil(activity)
    assert.matches("%.%.%. $", assert(lines[assert(activity)]))
    assert.are.equal("", lines[assert(activity) + 1])
  end)

  it("summarizes Codex shell commands and output with official gutters", function()
    local result = view({ position = "center", width = 72, style = "codex" }, {
      require("neoagent.tools.shell").new(),
    })
    local output = table.concat(vim.tbl_map(tostring, vim.fn.range(1, 10)), "\n")
    local ansi = "\27[31m1\27[0m\n"
      .. table.concat(vim.tbl_map(tostring, vim.fn.range(2, 10)), "\n")
    result:set_messages({
      { role = "assistant", content = {
        { type = "toolCall", id = "summary-output", name = "shell",
          arguments = { command = table.concat({
            "git status --short &&",
            "git log -1 --format='%h %s%n%n%b' &&",
            "printf done",
            "printf hidden",
          }, "\n") } },
        { type = "toolCall", id = "summary-empty", name = "shell",
          arguments = { command = "true" } },
        { type = "toolCall", id = "summary-long", name = "shell",
          arguments = { command = table.concat({
            "printf one two three four five six seven eight nine ten",
            string.rep("x", 200),
          }, " ") } },
      } },
      { role = "toolResult", toolCallId = "summary-output",
        toolName = "shell", isError = false,
        content = { { type = "text", text = output } },
        details = { ansi = ansi } },
      { role = "toolResult", toolCallId = "summary-empty",
        toolName = "shell", isError = false,
        content = { { type = "text", text = "" } } },
    })
    assert(result:open())

    local lines = vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)
    ---@type integer?
    local first
    for index, line in ipairs(lines) do
      if line:find("• Ran git status", 1, true) then first = index break end
    end
    assert.is_not_nil(first)
    assert.are.same({
      " • Ran git status --short && ",
      "   │ git log -1 --format='%h %s%n%n%b' && ",
      "   │ printf done ",
      "   │ … +1 lines ",
      "  ",
      "   └ 1 ",
      "     2 ",
      "     … +6 lines ",
      "     9 ",
      "     10 ",
    }, vim.list_slice(lines, first, assert(first) + 9))
    assert.is_not.matches("ctrl %+ t", text(result))

    ---@type integer?
    local empty
    for index, line in ipairs(lines) do
      if line:find("• Ran true", 1, true) then empty = index break end
    end
    assert.is_not_nil(empty)
    assert.are.same({
      " • Ran true ",
      "  ",
      "   └ (no output) ",
    }, vim.list_slice(lines, empty, assert(empty) + 2))

    ---@type integer?
    local long
    for index, line in ipairs(lines) do
      if line:find("• Running printf one", 1, true) then
        long = index
        break
      end
    end
    assert.is_not_nil(long)
    assert.matches("%.%.%. $", assert(lines[assert(long)]))
    assert.are.equal("", lines[assert(long) + 1])
    assert.is_true(vim.fn.strdisplaywidth((assert(lines[assert(long)]))) <= 72)

    local plain_index = assert(first) + 6
    local plain_row = plain_index - 1
    local plain_col = assert((assert(lines[plain_index]):find("2", 1, true))) - 1
    local groups, normal_start, ansi_group = {}, nil, nil
    for _, mark in ipairs(get_extmarks(
      (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.namespace,
      { assert(first) + 4, 0 }, { plain_row, -1 },
      { details = true, hl_name = true }
    )) do
      local group = mark[4].hl_group
      if group then
        groups[group] = true
        if mark[2] == plain_row and group == "Normal" then
          normal_start = mark[3]
        end
        if tostring(group):match("^NeoagentAnsi") then
          ansi_group = group
        end
      end
    end
    assert.are.equal(plain_col, normal_start)
    assert.is_nil(groups.NeoagentToolOutput)
    assert.is_nil(groups.NeoagentMarkdownItalic)
    assert.is_not_nil(ansi_group)
    assert.are.equal(0xcd0000, get_highlight(0, {
      name = ansi_group, link = false,
    }).fg)

    result:focus_transcript()
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { first, 0 })
    assert.is_true(result:show_card_details())
    local details = table.concat(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "details"))), 0, -1, false), "\n")
    assert.matches("1\n2\n3\n4\n5\n6\n7\n8\n9\n10", details)
    assert.is_not.matches("… %+6 lines", details)
    close_details(result)
  end)

  it("collapses Codex search cards and expands their results", function()
    local result = view({ position = "center", width = 64, style = "codex" }, {
      require("neoagent.tools.grep").new(),
      require("neoagent.tools.find").new(),
    })
    result:set_messages({
      { role = "assistant", content = {
        { type = "toolCall", id = "grep-compact", name = "grep",
          arguments = { pattern = "needle", path = "lua", glob = "*.lua" } },
        { type = "toolCall", id = "find-compact", name = "find",
          arguments = { pattern = "*.lua", path = "src" } },
      } },
      { role = "toolResult", toolCallId = "grep-compact",
        toolName = "grep", isError = false,
        content = { { type = "text",
          text = "lua/a.lua:1:needle\nlua/b.lua:2:needle" } } },
      { role = "toolResult", toolCallId = "find-compact",
        toolName = "find", isError = false,
        content = { { type = "text", text = "src/a.lua\nsrc/b.lua" } } },
    })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("• Found *.lua in src", 1, true) ~= nil
    end))
    assert.matches("• Searched needle in lua %(%*%.lua%)", text(result))
    assert.is_not.matches("lua/a%.lua:1:needle", text(result))
    assert.is_not.matches("src/a%.lua", text(result))

    local function expand(label, expected)
      ---@type integer?
      local row
      for index, line in ipairs(vim.api.nvim_buf_get_lines(
        (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)) do
        if line:find(label, 1, true) then row = index - 1 break end
      end
      assert.is_not_nil(row)
      local title_groups = {}
      for _, mark in ipairs(get_extmarks(
        (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.namespace,
        { row, 0 }, { row, -1 }, { details = true, hl_name = true }
      )) do
        if mark[4].hl_group then
          title_groups[mark[4].hl_group] = true
        end
      end
      assert.is_true(title_groups.NeoagentCodexToolSuccess)
      result:focus_transcript()
      vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { assert(row) + 1, 0 })
      vim.api.nvim_exec_autocmds(
        "CursorMoved", { buffer = view_handles.buffer(result, "transcript") })
      ---@type string?
      local hint
      for _, mark in ipairs(get_extmarks(
        (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.focus_namespace,
        { row, 0 }, { row, -1 }, { details = true }
      )) do
        for _, chunk in ipairs(mark[4].virt_text or {}) do
          if chunk[1] == "[<CR> to expand]" then hint = chunk[1] end
        end
      end
      assert.are.equal("[<CR> to expand]", hint)
      assert.is_true(result:show_card_details())
      local details = table.concat(vim.api.nvim_buf_get_lines(
        (assert(view_handles.buffer(result, "details"))), 0, -1, false), "\n")
      assert.matches(expected, details)
      local groups = {}
      for _, mark in ipairs(get_extmarks(
        (assert(view_handles.buffer(result, "details"))), assert(result.details).pane.namespace, 0, -1,
        { details = true, hl_name = true }
      )) do
        if mark[4].hl_group then groups[mark[4].hl_group] = true end
      end
      assert.is_true(groups.Normal)
      assert.is_nil(groups.NeoagentToolOutput)
      close_details(result)
    end

    expand("• Searched needle", "lua/a%.lua:1:needle")
    expand("• Found *.lua", "src/a%.lua")
  end)

  it("expands one-line Codex read cards with source syntax", function()
    local path = "src/" .. string.rep("nested/", 8) .. "file.lua"
    local result = view(
      { position = "center", width = 52, style = "codex" },
      { require("neoagent.tools.read_file").new() })
    result:set_messages({
      { role = "assistant", content = { {
        type = "toolCall", id = "read-compact", name = "read_file",
        arguments = { path = path },
      } } },
      { role = "toolResult", toolCallId = "read-compact",
        toolName = "read_file", isError = false,
        content = { { type = "text", text =
          "local value = true\nreturn value\n\n"
            .. "[602 more lines in file. Use offset=1904 to continue.]" } },
        details = { truncation = { outputLines = 2 } },
      },
    })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("• Read src/", 1, true) ~= nil
    end))
    assert.is_not.matches("local value", text(result))

    ---@type integer?, string?
    local row, line
    for index, candidate in ipairs(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)) do
      if candidate:find("• Read src/", 1, true) then
        row, line = index - 1, candidate
        break
      end
    end
    assert.is_not_nil(row)
    assert.matches("%.%.%. $", (assert(line)))
    result:focus_transcript()
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { assert(row) + 1, 0 })
    vim.api.nvim_exec_autocmds(
      "CursorMoved", { buffer = view_handles.buffer(result, "transcript") })

    local badge = "[<CR> to expand]"
    local badge_col = vim.api.nvim_win_get_width((assert(view_handles.window(result, "transcript"))))
      - 1 - vim.fn.strdisplaywidth(badge)
    local overlays = {}
    for _, mark in ipairs(get_extmarks(
      (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.focus_namespace,
      { row, 0 }, { row, -1 }, { details = true }
    )) do
      local col = mark[4].virt_text_win_col
      for _, chunk in ipairs(mark[4].virt_text or {}) do
        overlays[chunk[1]] = col
      end
    end
    assert.are.equal(badge_col, overlays[badge])
    assert.are.equal(badge_col - 4, overlays[" ..."])

    assert.is_true(result:show_card_details())
    local details = vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "details"))), 0, -1, false)
    assert.is_true(vim.tbl_contains(details, "local value = true"))
    assert.is_true(vim.tbl_contains(details, "return value"))
    ---@type integer?, integer?, integer?
    local detail_header, source_row, continuation_row
    for index, candidate in ipairs(details) do
      if candidate:find("• Read src/", 1, true) then
        detail_header = index
      elseif candidate == "local value = true" then
        source_row = index
      elseif candidate:find("602 more lines", 1, true) then
        continuation_row = index
      end
    end
    assert.is_not_nil(detail_header)
    assert.is_not_nil(source_row)
    assert.is_not_nil(continuation_row)
    vim.api.nvim_win_call((assert(view_handles.window(result, "details"))), function()
      assert.are.equal("", vim.fn.synIDattr(
        vim.fn.synID((assert(detail_header)), 3, 1), "name"))
      assert.are.equal("luaStatement", vim.fn.synIDattr(
        vim.fn.synID((assert(source_row)), 1, 1), "name"))
      assert.are.equal("", vim.fn.synIDattr(
        vim.fn.synID((assert(continuation_row)), 2, 1), "name"))
    end)
    local groups = {}
    for _, mark in ipairs(get_extmarks(
        (assert(view_handles.buffer(result, "details"))), assert(result.details).pane.namespace, 0, -1,
      { details = true, hl_name = true }
    )) do
      if mark[4].hl_group then groups[mark[4].hl_group] = true end
    end
    assert.is_nil(groups.Normal)
    assert.is_nil(groups.NeoagentToolOutput)
    close_details(result)
  end)

  it("shows Codex shell previews with state-colored bullets", function()
    local result = view({ position = "center", style = "codex" }, {
      require("neoagent.tools.shell").new(),
    })
    result:set_messages({
      { role = "assistant", content = {
        { type = "toolCall", id = "shell-pending", name = "shell",
          arguments = { command = "printf pending" } },
        { type = "toolCall", id = "shell-success", name = "shell",
          arguments = { command = "printf success" } },
        { type = "toolCall", id = "shell-error", name = "shell",
          arguments = { command = "false" } },
      } },
      { role = "toolResult", toolCallId = "shell-success",
        toolName = "shell", isError = false,
        content = { { type = "text", text = "plain red output" } },
        details = { ansi = "plain \27[31mred\27[0m output" } },
      { role = "toolResult", toolCallId = "shell-error",
        toolName = "shell", isError = true,
        content = { { type = "text", text = "failed output" } } },
    })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("• Ran false", 1, true) ~= nil
    end))

    local lines = vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)
    local rows = {}
    for index, line in ipairs(lines) do
      if line:find("• Running printf pending", 1, true) then
        rows.pending = index - 1
      elseif line:find("• Ran printf success", 1, true) then
        rows.success = index - 1
      elseif line:find("• Ran false", 1, true) then
        rows.error = index - 1
      end
    end
    assert.is_not_nil(rows.pending)
    assert.is_not_nil(rows.success)
    assert.is_not_nil(rows.error)
    assert.matches("└ plain red output", text(result))
    assert.matches("└ failed output", text(result))

    local function groups(row)
      local found = {}
      for _, mark in ipairs(get_extmarks(
        (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.namespace,
        { row, 0 }, { row, -1 }, { details = true, hl_name = true }
      )) do
        if mark[4].hl_group then found[mark[4].hl_group] = true end
      end
      return found
    end
    assert.is_true(groups(rows.pending).NeoagentMuted)
    assert.is_true(groups(rows.success).NeoagentCodexToolSuccess)
    assert.is_true(groups(rows.error).NeoagentCodexToolError)
    local success = get_highlight(0, {
      name = "NeoagentCodexToolSuccess", link = false,
    })
    local failure = get_highlight(0, {
      name = "NeoagentCodexToolError", link = false,
    })
    assert.are.equal(2, success.ctermfg)
    assert.are.equal(0x00cd00, success.fg)
    assert.is_true(success.bold)
    assert.are.equal(1, failure.ctermfg)
    assert.are.equal(0xcd0000, failure.fg)
    assert.is_true(failure.bold)

    result:focus_transcript()
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), {
      rows.success + 1, 0,
    })
    assert.is_true(result:show_card_details())
    assert.is_true(vim.tbl_contains(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "details"))), 0, -1, false), "plain red output"))
    local detail_groups, ansi_group = {}, nil
    for _, mark in ipairs(get_extmarks(
        (assert(view_handles.buffer(result, "details"))), assert(result.details).pane.namespace, 0, -1,
      { details = true, hl_name = true }
    )) do
      local group = mark[4].hl_group
      if group then
        detail_groups[group] = true
        if tostring(group):match("^NeoagentAnsi") then
          ansi_group = group
        end
      end
    end
    assert.is_true(detail_groups.Normal)
    assert.is_nil(detail_groups.NeoagentToolOutput)
    assert.is_not_nil(ansi_group)
    assert.are.equal(0xcd0000, get_highlight(0, {
      name = ansi_group, link = false,
    }).fg)
    close_details(result)
  end)

  it("shows inline expand hints for one-line pending Codex tools", function()
    local result = view(
      { position = "center", width = 52, style = "codex" },
      { require("neoagent.tools.shell").new() })
    result:set_messages({
      { role = "assistant", content = { {
        type = "toolCall", id = "pending-short", name = "shell",
        arguments = { command = "true" },
      } } },
    })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("• Running true", 1, true) ~= nil
    end))
    result:focus_transcript()

    local lines = vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)
    ---@type integer?
    local row
    for index, line in ipairs(lines) do
      if line:find("• Running true", 1, true) then
        row = index - 1
        break
      end
    end
    assert.is_not_nil(row)
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { assert(row) + 1, 0 })
    vim.api.nvim_exec_autocmds(
      "CursorMoved", { buffer = view_handles.buffer(result, "transcript") })

    local badge = "[<CR> to expand]"
    local width = vim.api.nvim_win_get_width((assert(view_handles.window(result, "transcript"))))
    local badge_col = width - 1 - vim.fn.strdisplaywidth(badge)
    local overlays, decoration = {}, {}
    for _, mark in ipairs(get_extmarks(
      (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.focus_namespace,
      { row, 0 }, { row, -1 }, { details = true }
    )) do
      local col = mark[4].virt_text_win_col
      for _, chunk in ipairs(mark[4].virt_text or {}) do
        overlays[chunk[1]] = col
        decoration[#decoration + 1] = chunk[1]
      end
    end
    assert.is_true(vim.fn.strdisplaywidth((assert(lines[assert(row) + 1]))) <= badge_col)
    assert.are.equal(badge_col, overlays[badge])
    assert.is_nil(overlays[" ..."])
    local joined = table.concat(decoration)
    assert.is_nil((joined:find("╭", 1, true)))
    assert.is_nil((joined:find("╰", 1, true)))
  end)

  it("renders shell ANSI colors and leaves other escapes visible", function()
    local terminal_red = vim.g.terminal_color_1
    vim.g.terminal_color_1 = "#123456"
    local result = view({ position = "center" })
    result:set_messages({
      { role = "assistant", content = {
        { type = "toolCall", id = "shell-ansi", name = "shell",
          arguments = { command = "printf colors" } },
      } },
      { role = "toolResult", toolCallId = "shell-ansi", toolName = "shell",
        isError = false,
        content = { { type = "text", text =
          "[Non-text output escaped]\nplain \\x1B[1;31mred\\x1B[0m \\x1B]0;title\\x07tail" } },
        details = { ansi = table.concat({
          "plain \27[1;31mred\27[0m \27]0;title\\x07tail\n",
          "\27[1;3;4;7;9;31;44mattributes\ncontinued",
          "\27[22;23;24;27;29;39;49m plain\n",
          "\27[91;104mbright\27[0m ",
          "\27[38;5;196;48;5;244mindexed\27[0m ",
          "\27[38;2;1;2;3;48;2;4;5;6mtruecolor\27[m ",
          "\27[?25l \27[31ma\27]ignoredb\27[0m",
        }) },
      },
    })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("plain red", 1, true) ~= nil
    end))

    local transcript = text(result)
    assert.is_not.matches("Non%-text output escaped", transcript)
    assert.is_not.matches("\\x1B%[1;31m", transcript)
    assert.matches("plain red \\x1B%]0;title\\x07tail", transcript)
    assert.matches("attributes", transcript)
    assert.matches("continued plain", transcript)
    assert.matches("bright indexed truecolor \\x1B%[%?25l", transcript)
    assert.matches("a\\x1B%]ignoredb", transcript)

    ---@type [integer, integer, integer, vim.api.keyset.set_extmark]?
    local colored
    for _, mark in ipairs(get_extmarks(
      (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.namespace, 0, -1,
      { details = true, hl_name = true }
    )) do
      if mark[4].hl_group and tostring(mark[4].hl_group):match("^NeoagentAnsi") then
        colored = mark
        break
      end
    end
    assert.is_not_nil(colored)
    assert.are.equal(7, assert(colored)[3])
    assert.are.equal(10, assert(colored)[4].end_col)
    local highlight = get_highlight(0, {
      name = tostring(assert(colored)[4].hl_group),
      link = false,
    })
    vim.g.terminal_color_1 = terminal_red
    assert.is_true(highlight.bold)
    assert.are.equal(0x123456, highlight.fg)
  end)
end)
