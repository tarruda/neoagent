local assert = require("luassert")
local config = require("neoagent.config")
local ui = require("neoagent.ui")
local view_handles = require("tests.helpers.view_handles")

describe("neoagent.ui details", function()
  local fixture = require("tests.helpers.view_ui")()
  local text = fixture.text
  local has_line_group = fixture.has_line_group
  local chrome_text = fixture.chrome_text
  local close_details = fixture.close_details
  local view = fixture.view
  local views = fixture.views
  local get_extmarks = fixture.get_extmarks
  local get_highlight = fixture.get_highlight

  it("shows escaped partial arguments before tool execution starts", function()
    local result = view({ position = "center" })
    assert(result:open())
    result:apply({
      type = "tool_call_delta", index = 0, name = "shell",
      arguments_delta = '{"command":"printf \\"ok\\"", "other":',
    })
    assert(vim.wait(1000, function() return text(result):find('printf "ok"', 1, true) ~= nil end))
    assert.is_not.matches("command", text(result))

    local escaped = "$ pwd && printf '\\nTop-level files:\\n' && find ."
    result:apply({
      type = "tool_call_delta", index = 1, name = "shell",
      arguments_delta = [=[{"command":"pwd && printf '\\nTop-level files:\\n' && find .]=],
    })
    assert(vim.wait(1000, function() return text(result):find(escaped, 1, true) ~= nil end))
    result:apply({ type = "tool_call_delta", index = 1, arguments_delta = [["}]] })
    assert(vim.wait(1000, function() return text(result):find(escaped, 1, true) ~= nil end))

    result:apply({
      type = "tool_call_delta", index = 2, name = "shell",
      arguments_delta = [=[{"command":"printf 'one\ntwo'"}]=],
    })
    assert(vim.wait(1000, function() return text(result):find("$ printf 'one\\ntwo'", 1, true) ~= nil end))

    local invalid = [=[$ bad\q1234567]=]
    result:apply({
      type = "tool_call_delta", index = 3, name = "shell",
      arguments_delta = [=[{"command":"bad\q1234567]=],
    })
    assert(vim.wait(1000, function()
      return text(result):find(invalid, 1, true) ~= nil
    end))
  end)

  it("reconstructs current history, reports failures, and docks in place", function()
    local result = view({ position = "right" })
    result:set_messages({
      { role = "user", content = "hello" },
      { role = "assistant", content = { { type = "text", text = "hi" } } },
    })
    assert(result:open())
    assert(vim.wait(1000, function() return text(result):match("hello") ~= nil end))
    local right = vim.api.nvim_win_get_config((assert(view_handles.window(result, "transcript"))))
    result:set_position("left")
    local left = vim.api.nvim_win_get_config((assert(view_handles.window(result, "transcript"))))
    assert.is_true(left.col < right.col)
    result:finish({ ok = false, error = { kind = "model", message = "broken" } })
    assert(vim.wait(1000, function() return text(result):match("broken") ~= nil end))
    assert.matches("broken", text(result))
  end)

  it("truncates card lines by default and recomputes them after resize", function()
    local result = view({ position = "center" })
    local long = "card content " .. string.rep("segment-", 30) .. "界"
    result:set_messages({
      { role = "assistant", content = {
        { type = "toolCall", id = "w", name = "write_file",
          arguments = { path = "x", content = long } },
      } },
      { role = "toolResult", toolCallId = "w", toolName = "write_file",
        isError = false, content = { { type = "text", text = "ok" } } },
    })
    assert(result:open())

    local function card_line()
      for _, line in ipairs(vim.api.nvim_buf_get_lines(
        (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)) do
        if line:find("card content", 1, true) then return line end
      end
    end

    assert(vim.wait(1000, function()
      local line = card_line()
      return line and line:find("... ", 1, true) ~= nil
    end))
    local initial_line = card_line()
    local initial_width = vim.api.nvim_win_get_width((assert(view_handles.window(result, "transcript"))))
    assert.are.equal(initial_width, vim.fn.strdisplaywidth((assert(initial_line))))
    assert.matches("%.%.%. $", (assert(initial_line)))

    vim.o.columns = 90
    vim.api.nvim_exec_autocmds("VimResized", {})
    assert(vim.wait(1000, function()
      return vim.api.nvim_win_get_width((assert(view_handles.window(result, "transcript")))) ~= initial_width
        and card_line() ~= initial_line
    end))
    local resized_line = card_line()
    local resized_width = vim.api.nvim_win_get_width((assert(view_handles.window(result, "transcript"))))
    assert.is_true(resized_width < initial_width)
    assert.are.equal(resized_width, vim.fn.strdisplaywidth((assert(resized_line))))
    assert.matches("%.%.%. $", (assert(resized_line)))

    result:focus_transcript()
    ---@type integer?
    local card_row
    for row, line in ipairs(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)) do
      if line == resized_line then card_row = row break end
    end
    assert.is_not_nil(card_row)
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { card_row, 0 })
    assert.is_true(result:show_card_details())
    assert.is_true(vim.tbl_contains(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "details"))), 0, -1, false), long))
    close_details(result)
  end)

  it("allows configured card wrapping", function()
    local result = view({ position = "center", wrap_cards = true })
    local long = "wrapped card " .. string.rep("content-", 30)
    result:set_messages({ { role = "user", content = long } })
    assert(result:open())
    assert(vim.wait(1000, function()
      return vim.tbl_contains(vim.api.nvim_buf_get_lines(
        (assert(view_handles.buffer(result, "transcript"))), 0, -1, false), " " .. long .. " ")
    end))
    assert.is_true(vim.fn.strdisplaywidth(" " .. long .. " ")
      > vim.api.nvim_win_get_width((assert(view_handles.window(result, "transcript")))))
    assert.is_true(vim.wo[view_handles.window(result, "transcript")].wrap)
  end)

  it("keeps read output compact while details show every returned line", function()
    local result = view({ position = "center" })
    local lines = {}
    for index = 1, 15 do lines[index] = "line " .. index end
    result:set_messages({
      { role = "assistant", content = { {
        type = "toolCall", id = "read", name = "read_file", arguments = { path = "README.md" },
      } } },
      { role = "toolResult", toolCallId = "read", toolName = "read_file", isError = false,
        content = { { type = "text", text = table.concat(lines, "\n") } } },
    })
    assert(result:open())
    assert(vim.wait(1000, function() return text(result):match("5 more lines") ~= nil end))
    local collapsed = vim.api.nvim_buf_get_lines((assert(view_handles.buffer(result, "transcript"))), 0, -1, false)
    assert.is_true(vim.tbl_contains(collapsed, " line 10 "))
    assert.is_false(vim.tbl_contains(collapsed, " line 11 "))
    result:focus_transcript()
    ---@type integer?
    local title_row
    for row, line in ipairs(collapsed) do
      if line:find("read README.md", 1, true) then title_row = row break end
    end
    assert.is_not_nil(title_row)
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { title_row, 0 })
    assert.is_true(result:show_card_details())
    assert.is_true(vim.tbl_contains(
      vim.api.nvim_buf_get_lines((assert(view_handles.buffer(result, "details"))), 0, -1, false), "line 15"))
    assert.matches("5 more lines", text(result))
    close_details(result)
  end)

  for _, checkpoint in ipairs({ false, true }) do
    it("keeps a single-line " .. (checkpoint and "checkpoint" or "compaction") .. " visible on hover", function()
      local result = view({ position = "center", width = 100, style = "codex" })
      ---@type Neoagent.TranscriptMessage
      local message
      if checkpoint then
        message = { role = "compactionCheckpoint", tokens_before = 12345, created_at = 1 }
      else
        message = { role = "compactionSummary", summary = "", tokens_before = 12345, created_at = 1 }
      end
      result:set_messages({
        message,
        { role = "assistant", content = { { type = "text", text = "Retained answer" } } },
      })
      assert(result:open())
      result.transcript.pane:flush()
      local buffer = assert(view_handles.buffer(result, "transcript"))
      local window = assert(view_handles.window(result, "transcript"))
      local label = checkpoint and "[checkpoint]" or "[compaction]"
      local lines = vim.api.nvim_buf_get_lines(buffer, 0, -1, false)
      ---@type integer?
      local card_row
      for index, line in ipairs(lines) do
        if line:find("12,345 tokens", 1, true) then
          card_row = index
          break
        end
      end
      assert.is_not_nil(card_row)
      local row = assert(card_row)
      local title = assert(lines[row])
      assert.matches("12,345 tokens", title)
      result:focus_transcript()
      vim.api.nvim_win_set_cursor(window, { row, 0 })
      vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buffer })

      local hint
      for _, mark in ipairs(get_extmarks(
        buffer, result.transcript.pane.focus_namespace, { row - 1, 0 }, { row - 1, -1 }, { details = true }
      )) do
        local chunks = mark[4].virt_text or {}
        local overlay = table.concat(vim.tbl_map(function(chunk)
          return chunk[1]
        end, chunks))
        local column = mark[4].virt_text_win_col or mark[3]
        assert.is_true(
          column >= vim.fn.strdisplaywidth(title) - 1 or column + vim.fn.strdisplaywidth(overlay) <= 1,
          "Hover decoration overwrites the compaction text"
        )
        if overlay:find("to expand", 1, true) then
          hint = overlay
        end
      end
      assert.are.equal("[<CR> to expand]", hint)
      assert.is_true(title:find(label, 1, true) ~= nil)
      assert.are.same(lines, vim.api.nvim_buf_get_lines(buffer, 0, -1, false))
      assert.is_true(result:show_card_details())
      local details = table.concat(
        vim.api.nvim_buf_get_lines(assert(view_handles.buffer(result, "details")), 0, -1, false), "\n")
      assert.is_true(details:find(label, 1, true) ~= nil)
      assert.matches("12,345 tokens", details)
      close_details(result)
    end)
  end

  it("shows bounded no-wrap compaction summaries and expands full details", function()
    local summary = {}
    for index = 1, 24 do
      summary[index] = "summary line " .. index
    end
    summary[1] = summary[1] .. " " .. string.rep("wide-content-", 30)
    local result = view({ position = "center", wrap_cards = true })
    result:set_messages({ {
      role = "compactionSummary",
      summary = table.concat(summary, "\n"),
      tokens_before = 12345, created_at = 1,
    }, {
      role = "assistant",
      content = { { type = "text", text = "retained suffix" } },
    } })
    assert(result:open())
    assert(vim.wait(1000, function()
      local transcript = text(result)
      return transcript:find("Compacted from 12,345 tokens", 1, true) ~= nil
        and transcript:find("summary line 1", 1, true) ~= nil
    end))
    assert.matches("%[compaction%]", text(result))
    assert.matches("%[%.%.%. %d+ more lines%]", text(result))
    assert.is_not.matches("summary line 24", text(result))
    assert.matches("retained suffix", text(result))
    assert.is_true(has_line_group(result, "NeoagentUserBackground"))

    ---@type integer?, integer?
    local first, last
    for _, mark in ipairs(get_extmarks(
      (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.namespace, 0, -1,
      { details = true, hl_name = true })) do
      if mark[4].line_hl_group == "NeoagentUserBackground" then
        first = math.min(first or mark[2], mark[2])
        last = math.max(last or mark[2], mark[2])
      end
    end
    assert.is_not_nil(first)
    assert.is_not_nil(last)
    assert.are.equal(20, assert(last) - assert(first) + 1)
    local width = vim.api.nvim_win_get_width((assert(view_handles.window(result, "transcript"))))
    for _, line in ipairs(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), (assert(first)), assert(last) + 1, false)) do
      assert.is_true(vim.fn.strdisplaywidth(line) <= width)
    end
    assert.are.equal(20, vim.api.nvim_win_text_height((assert(view_handles.window(result, "transcript"))), {
      start_row = first, end_row = last,
    }).all)

    result:focus_transcript()
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { assert(first) + 1, 0 })
    assert.is_true(result:show_card_details())
    local details = table.concat(
      vim.api.nvim_buf_get_lines((assert(view_handles.buffer(result, "details"))), 0, -1, false), "\n")
    assert.matches("summary line 1", details)
    assert.matches("summary line 24", details)
    assert.is_not.matches("summary line 24", text(result))
    close_details(result)
  end)

  it("outlines only the card beneath the focused transcript cursor", function()
    local result = view({ position = "center" })
    result:set_messages({
      { role = "user", content = "outlined card" },
      { role = "assistant", content = { { type = "text", text =
        "plain prose\nsecond line\nthird line" } } },
    })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("plain prose", 1, true) ~= nil
    end))
    result:focus_transcript()
    ---@type integer?, integer?
    local card_row, prose_row
    for row, line in ipairs(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)) do
      if line:find("outlined card", 1, true) then card_row = row end
      if line:find("plain prose", 1, true) then prose_row = row end
    end
    assert.is_not_nil(card_row)
    assert.is_not_nil(prose_row)
    local function outline()
      local parts = {}
      for _, mark in ipairs(get_extmarks(
        (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.focus_namespace, 0, -1, { details = true }
      )) do
        for _, chunk in ipairs(mark[4].virt_text or {}) do
          parts[#parts + 1] = chunk[1]
        end
      end
      return table.concat(parts, "\n")
    end

    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { card_row, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = view_handles.buffer(result, "transcript") })
    assert.matches("╭", outline())
    assert.matches("╯", outline())
    assert.is_nil((outline():find("│", 1, true)))

    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { prose_row, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = view_handles.buffer(result, "transcript") })
    assert.matches("╭", outline())
    assert.matches("╯", outline())
    assert.is_nil((outline():find("│", 1, true)))

    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { assert(prose_row) + 3, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = view_handles.buffer(result, "transcript") })
    assert.are.equal("", outline())
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { card_row, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = view_handles.buffer(result, "transcript") })
    result:focus_input()
    assert(vim.wait(1000, function() return outline() == "" end))
  end)

  it("shows the expand hint in the tool bottom border while hovered", function()
    local result = view({ position = "center" })
    result:set_messages({
      { role = "assistant", content = {
        { type = "toolCall", id = "c1", name = "read_file", arguments = { path = "x" } },
      } },
      { role = "toolResult", toolCallId = "c1", toolName = "read_file", isError = false,
        content = { { type = "text", text = "content" } } },
    })
    assert(result:open())
    result.transcript.pane:flush()
    result:focus_transcript()
    ---@type integer?
    local row
    for index, line in ipairs(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)) do
      if line:find("read x", 1, true) then row = index break end
    end
    assert.is_not_nil(row)
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { row, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = view_handles.buffer(result, "transcript") })
    local function expand_hints()
      local found = {}
      for _, mark in ipairs(get_extmarks(
        (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.focus_namespace, 0, -1, { details = true }
      )) do
        for _, chunk in ipairs(mark[4].virt_text or {}) do
          if chunk[1]:find("<CR> to expand", 1, true) then
            found[#found + 1] = chunk[1]
          end
        end
      end
      return found
    end
    local bottom = expand_hints()
    assert.are.equal(1, #bottom)
    assert.matches("^╰", bottom[1])
    assert.matches("╯$", bottom[1])
    local count = vim.api.nvim_buf_line_count((assert(view_handles.buffer(result, "transcript"))))
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { count, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = view_handles.buffer(result, "transcript") })
    assert.are.equal(0, #expand_hints())
  end)

  it("omits expand hints when card details are disabled", function()
    local result = view({
      position = "center",
      mappings = { card_details = false },
    })
    result:set_messages({ { role = "assistant", content = {
      { type = "text", text = "response" },
      { type = "toolCall", id = "c1", name = "read_file",
        arguments = { path = "x" } },
    } } })
    assert(result:open())
    result.transcript.pane:flush()
    result:focus_transcript()
    local function overlay_text()
      local chunks = {}
      for _, mark in ipairs(get_extmarks(
        (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.focus_namespace, 0, -1,
        { details = true }
      )) do
        for _, chunk in ipairs(mark[4].virt_text or {}) do
          chunks[#chunks + 1] = chunk[1]
        end
      end
      return table.concat(chunks, "\n")
    end
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { 1, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", {
      buffer = view_handles.buffer(result, "transcript"),
    })
    assert.is_nil((overlay_text():find("to expand", 1, true)))
    ---@type integer?
    local tool_row
    for row, line in ipairs(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false
    )) do
      if line:find("read x", 1, true) then tool_row = row break end
    end
    assert.is_not_nil(tool_row)
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { tool_row, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", {
      buffer = view_handles.buffer(result, "transcript"),
    })
    assert.is_nil((overlay_text():find("to expand", 1, true)))
  end)

  it("shows the first configured card-details mapping in expand hints", function()
    local result = view({
      position = "center",
      mappings = { card_details = { "g?", "<CR>" } },
    })
    result:set_messages({ { role = "assistant", content = {
      { type = "text", text = "response" },
    } } })
    assert(result:open())
    result.transcript.pane:flush()
    result:focus_transcript()
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { 1, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", {
      buffer = view_handles.buffer(result, "transcript"),
    })
    local overlay = {}
    for _, mark in ipairs(get_extmarks(
      (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.focus_namespace, 0, -1,
      { details = true }
    )) do
      for _, chunk in ipairs(mark[4].virt_text or {}) do
        overlay[#overlay + 1] = chunk[1]
      end
    end
    local value = table.concat(overlay, "\n")
    assert.is_not_nil((value:find("g? to expand", 1, true)))
    assert.is_nil((value:find("<CR> to expand", 1, true)))
  end)

  it("keeps text-card bottom hints within narrow transcript windows", function()
    local result = view({ position = "center", width = 24 })
    result:set_messages({ { role = "assistant", content = {
      { type = "text", text = "response" },
    } } })
    assert(result:open())
    result.transcript.pane:flush()
    result:focus_transcript()
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { 1, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", {
      buffer = view_handles.buffer(result, "transcript"),
    })
    ---@type string?
    local bottom
    for _, mark in ipairs(get_extmarks(
      (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.focus_namespace, 0, -1,
      { details = true }
    )) do
      for _, chunk in ipairs(mark[4].virt_text or {}) do
        if chunk[1]:find("to expand", 1, true) then bottom = chunk[1] end
      end
    end
    assert.is_not_nil(bottom)
    assert.is_true(vim.fn.strdisplaywidth((assert(bottom)))
      <= vim.api.nvim_win_get_width((assert(view_handles.window(result, "transcript")))))
    assert.matches("^╰", (assert(bottom)))
    assert.matches("╯$", (assert(bottom)))
    assert.is_nil((assert(bottom):find("word", 1, true)))
  end)

  it("wraps prose but not ordinary tool details", function()
    local result = view({ position = "center" })
    local thinking = "trace " .. string.rep("unwrapped-thinking ", 20)
    local output = "content " .. string.rep("unwrapped-output ", 20)
    result:set_messages({
      { role = "assistant", content = {
        { type = "thinking", thinking = thinking },
        { type = "toolCall", id = "c1", name = "read_file", arguments = { path = "x" } },
      } },
      { role = "toolResult", toolCallId = "c1", toolName = "read_file", isError = false,
        content = { { type = "text", text = output } } },
    })
    assert(result:open())
    result.transcript.pane:flush()
    result:focus_transcript()
    local function open_details(row)
      vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { row, 0 })
      assert.is_true(result:show_card_details())
      return view_handles.window(result, "details")
    end
    local function window_title(win)
      local chunks = vim.api.nvim_win_get_config(win).title or {}
      return table.concat(vim.tbl_map(function(chunk) return chunk[1] end, chunks))
    end
    ---@type integer?, integer?
    local thinking_row, tool_row
    local lines = vim.api.nvim_buf_get_lines((assert(view_handles.buffer(result, "transcript"))), 0, -1, false)
    for index, line in ipairs(lines) do
      if line:find("trace", 1, true) then thinking_row = index end
      if line:find("read x", 1, true) then tool_row = index end
    end
    assert.is_not_nil(thinking_row)
    assert.is_not_nil(tool_row)
    local thinking_win = open_details(thinking_row)
    assert.matches("Thinking", window_title(thinking_win))
    assert.is_true(vim.wo[thinking_win].wrap)
    assert.is_true(vim.tbl_contains(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "details"))), 0, -1, false), thinking))
    close_details(result)
    local tool_win = open_details(tool_row)
    assert.matches("Tool call", window_title(tool_win))
    assert.is_false(vim.wo[tool_win].wrap)
    assert.is_true(vim.tbl_contains(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "details"))), 0, -1, false), output))
    close_details(result)
  end)

  it("wraps expanded shell tool calls at the window boundary", function()
    local result = view({ position = "center" }, {
      require("neoagent.tools.shell").new(),
    })
    local command = "printf " .. string.rep("long-command-argument ", 20)
    result:set_messages({ { role = "assistant", content = { {
      type = "toolCall",
      id = "wrapped-shell",
      name = "shell",
      arguments = { command = command },
    } } } })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("printf", 1, true) ~= nil
    end))

    assert.is_true(result:show_card_details((assert(result.transcript.blocks[1])).key))
    local window = view_handles.window(result, "details")
    assert.is_true(vim.wo[window].wrap)
    assert.is_false(vim.wo[window].linebreak)
    assert.is_false(vim.wo[window].breakindent)
    close_details(result)
  end)

  it("sizes prose details from native wrapped screen lines", function()
    local result = view({ position = "center" })
    local source = string.rep("wrapped content ", 39) .. "end"
    result:set_messages({ { role = "assistant", content = {
      { type = "text", text = source },
    } } })
    assert(result:open())
    result.transcript.pane:flush()
    result:focus_transcript()
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { 1, 0 })
    assert.is_true(result:show_card_details())
    local text_height = vim.api.nvim_win_text_height(
      (assert(view_handles.window(result, "details"))), {}).all
    local available = math.max(1,
      vim.o.lines - vim.o.cmdheight - 4)
    assert.are.same({ source }, vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "details"))), 0, -1, false))
    assert.is_true(text_height > 1)
    assert.are.equal(math.min(available, text_height),
      vim.api.nvim_win_get_height((assert(view_handles.window(result, "details")))))
    close_details(result)
  end)

  it("reflows and recenters open prose details after an editor resize", function()
    local result = view({ position = "center" })
    result:set_messages({ { role = "assistant", content = {
      { type = "text", text = string.rep("resized content ", 40) },
    } } })
    assert(result:open())
    result.transcript.pane:flush()
    result:focus_transcript()
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { 1, 0 })
    assert.is_true(result:show_card_details())
    local initial_width = vim.api.nvim_win_get_width((assert(view_handles.window(result, "details"))))
    vim.o.columns = 70
    vim.api.nvim_exec_autocmds("VimResized", {})
    assert(vim.wait(1000, function()
      if not view_handles.window(result, "details")
          or not vim.api.nvim_win_is_valid((assert(view_handles.window(result, "details")))) then
        return false
      end
      local current = vim.api.nvim_win_get_config((assert(view_handles.window(result, "details"))))
      return current.width < initial_width
        and current.col == math.max(0,
          math.floor((vim.o.columns - assert(current.width)) / 2))
    end))
    local config = vim.api.nvim_win_get_config((assert(view_handles.window(result, "details"))))
    assert.are.equal(math.max(0,
      math.floor((vim.o.columns - assert(config.width)) / 2)), config.col)
    local text_height = vim.api.nvim_win_text_height(
      (assert(view_handles.window(result, "details"))), {}).all
    assert.are.equal(math.min(
      vim.o.lines - vim.o.cmdheight - 4, text_height), config.height)
    close_details(result)
  end)

  it("refreshes streaming card details and cleans up an externally closed float", function()
    local result = view({ position = "center" })
    result:set_messages({ { role = "assistant", content = { {
      type = "toolCall", id = "streaming-shell", name = "shell",
      arguments = { command = "long-running-command" },
    } } } })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("$ long-running-command", 1, true) ~= nil
    end))
    result:focus_transcript()
    ---@type integer?
    local row
    for index, line in ipairs(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)) do
      if line:find("$ long-running-command", 1, true) then row = index break end
    end
    assert.is_not_nil(row)
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { row, 0 })
    assert.is_true(result:show_card_details())
    local window, buffer = view_handles.window(result, "details"), view_handles.buffer(result, "details")
    local output = {}
    for index = 1, 15 do output[index] = "streamed line " .. index end
    result:apply({
      type = "tool_update",
      call = { type = "toolCall", id = "streaming-shell", name = "shell", arguments = {} },
      result = { content = { { type = "text", text = table.concat(output, "\n") } } },
    })
    assert(vim.wait(1000, function()
      return table.concat(vim.api.nvim_buf_get_lines((assert(buffer)), 0, -1, false), "\n")
        :find("streamed line 15", 1, true) ~= nil
    end))
    assert.is_true(vim.api.nvim_win_get_height((assert(window))) > 1)
    assert.are.equal(window, view_handles.window(result, "details"))
    assert.are.equal(buffer, view_handles.buffer(result, "details"))
    vim.api.nvim_win_set_cursor((assert(window)), { 8, 0 })
    output[#output + 1] = "streamed line 16"
    result:apply({
      type = "tool_update",
      call = { type = "toolCall", id = "streaming-shell", name = "shell", arguments = {} },
      result = { content = { { type = "text", text = table.concat(output, "\n") } } },
    })
    assert(vim.wait(1000, function()
      return table.concat(vim.api.nvim_buf_get_lines((assert(buffer)), 0, -1, false), "\n")
        :find("streamed line 16", 1, true) ~= nil
    end))
    assert.are.equal(8, vim.api.nvim_win_get_cursor((assert(window)))[1])

    vim.api.nvim_win_close((assert(window)), true)
    assert(vim.wait(1000, function()
      return view_handles.window(result, "details") == nil and view_handles.buffer(result, "details") == nil
        and not vim.api.nvim_buf_is_valid((assert(buffer)))
    end))
  end)

  it("centers idle status before context information is available", function()
    local result = view({ position = "center" })
    assert(result:open())
    local footer = vim.api.nvim_win_get_config((assert(view_handles.window(result, "transcript")))).footer
    local offset = 0
    ---@type integer?
    local idle_offset
    for _, chunk in ipairs(footer) do
      if chunk[1] == " Idle " then
        idle_offset = offset
        break
      end
      offset = offset + vim.fn.strdisplaywidth(chunk[1])
    end
    local width = vim.api.nvim_win_get_width((assert(view_handles.window(result, "transcript"))))
    assert.are.equal(math.floor((width - vim.fn.strdisplaywidth(" Idle ")) / 2), idle_offset)
  end)

  it("matches Codex user cards to its adaptive terminal background", function()
    vim.api.nvim_set_hl(0, "Normal", { bg = 0x202020 })
    vim.api.nvim_set_hl(0, "NeoagentCodexUserBackground", {})
    local result = view({ position = "center", style = "codex" })
    result:set_messages({ { role = "user", content = "Codex prompt" } })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("Codex prompt", 1, true) ~= nil
    end))
    assert.is_true(has_line_group(result, "NeoagentCodexUserBackground"))
    assert.is_false(has_line_group(result, "NeoagentUserBackground"))
    assert.are.equal(0x3a3a3a, get_highlight(0, {
      name = "NeoagentCodexUserBackground", link = false,
    }).bg)

    vim.api.nvim_set_hl(0, "Normal", { bg = 0xf0f0f0 })
    vim.api.nvim_set_hl(0, "NeoagentCodexUserBackground", {})
    require("neoagent.ui.render").define_highlights()
    assert.are.equal(0xe6e6e6, get_highlight(0, {
      name = "NeoagentCodexUserBackground", link = false,
    }).bg)

    vim.api.nvim_set_hl(0, "Normal", {})
    vim.api.nvim_set_hl(0, "NeoagentCodexUserBackground", {})
    require("neoagent.ui.render").define_highlights()
    assert.is_nil(get_highlight(0, {
      name = "NeoagentCodexUserBackground", link = false,
    }).bg)
  end)

  it("uses card backgrounds, inherits the editor background, and animates active states", function()
    local result = view({ position = "center" })
    result:set_messages({ { role = "user", content = "hello" } })
    assert(result:open())
    assert.matches("NormalFloat:Normal", vim.wo[view_handles.window(result, "transcript")].winhl)
    assert.matches("NormalFloat:Normal", vim.wo[view_handles.window(result, "input")].winhl)
    assert.is_not_nil(get_highlight(0, { name = "NeoagentUserBackground", link = false }).bg)
    result:set_context({
      state = "compacting",
      thinking = "high",
      context_usage = { used = 250, total = 1000, percent = 25 },
      inference_stats = {
        prompt_tokens_per_second = 73.75,
        generation_tokens_per_second = 48.07,
      },
      provider_status = "5h 80% left · weekly 60% left",
      steering = { "check the tests" },
    })
    assert(vim.wait(1000, function()
      return chrome_text((assert(view_handles.window(result, "transcript"))), "title")
        == " no model · think: high "
    end))
    local title = chrome_text((assert(view_handles.window(result, "transcript"))), "title")
    assert.are.equal(" no model · think: high ", title)
    assert.matches("think: high", title)
    assert.is_nil((title:find("ctx ", 1, true)))
    assert.is_nil((title:find("Neoagent", 1, true)))
    assert.is_nil((title:find("compacting", 1, true)))
    local function transcript_footer()
      local value = vim.api.nvim_win_get_config((assert(view_handles.window(result, "transcript")))).footer
      if type(value) == "table" then
        value = table.concat(vim.tbl_map(function(chunk) return chunk[1] end, value))
      end
      return value
    end
    local function input_footer()
      local value = vim.api.nvim_win_get_config((assert(view_handles.window(result, "input")))).footer
      if type(value) == "table" then
        value = table.concat(vim.tbl_map(function(chunk) return chunk[1] end, value))
      end
      return value
    end
    local transcript_config = vim.api.nvim_win_get_config((assert(view_handles.window(result, "transcript"))))
    assert.are.equal("left", transcript_config.footer_pos)
    local activity_border = transcript_config.footer[1][1]
    local accent_chunks = vim.tbl_filter(function(chunk)
      return chunk[2] == "NeoagentAccent"
    end, transcript_config.footer)
    assert.are.equal(1, #accent_chunks)
    assert.is_true(vim.tbl_contains(result.spinner_frames, accent_chunks[1][1]))
    local footer_offset = 0
    ---@type integer?
    local context_start
    local before_context = {}
    for _, chunk in ipairs(transcript_config.footer) do
      if chunk[1]:find("ctx ", 1, true) then
        context_start = footer_offset
        break
      end
      before_context[#before_context + 1] = chunk[1]
      footer_offset = footer_offset + vim.fn.strdisplaywidth(chunk[1])
    end
    assert.are.equal(math.floor(vim.api.nvim_win_get_width((assert(view_handles.window(result, "transcript")))) / 2), context_start)
    assert.matches("Compacting%.%.%. $", table.concat(before_context))
    local function resized_footer(columns, width)
      vim.o.columns = columns
      vim.api.nvim_exec_autocmds("VimResized", {})
      assert(vim.wait(1000, function()
        return vim.api.nvim_win_get_width((assert(view_handles.window(result, "transcript")))) == width
          and vim.fn.strdisplaywidth(transcript_footer()) == width
      end))
      return transcript_footer()
    end
    local narrow_text = resized_footer(28, 24)
    assert.are.equal(24, vim.fn.strdisplaywidth(narrow_text))
    assert.matches("^…", narrow_text)
    assert.matches("…$", narrow_text)
    local near_text = resized_footer(36, 32)
    assert.are.equal(32, vim.fn.strdisplaywidth(near_text))
    assert.matches("Compacting%.%.%.", near_text)
    vim.o.columns = 120
    vim.api.nvim_exec_autocmds("VimResized", {})
    assert(vim.wait(1000, function()
      return vim.api.nvim_win_get_width((assert(view_handles.window(result, "transcript")))) > 32
        and transcript_footer():find("Compacting...", 1, true) ~= nil
        and transcript_footer():find("ctx 250/1k (25.0%)", 1, true) ~= nil
        and transcript_footer():find("tg 48.1 t/s", 1, true) ~= nil
        and transcript_footer():find("pp ", 1, true) == nil
        and vim.fn.strdisplaywidth(transcript_footer())
          == vim.api.nvim_win_get_width((assert(view_handles.window(result, "transcript"))))
    end))
    assert.matches("Compacting%.%.%.", transcript_footer())
    assert.is_nil(transcript_footer():find("think:", 1, true))
    assert.is_not_nil(transcript_footer():find(
      "ctx 250/1k (25.0%)", 1, true
    ))
    assert.is_not_nil(transcript_footer():find("tg 48.1 t/s", 1, true))
    assert.is_nil(transcript_footer():find("pp ", 1, true))
    assert.is_nil(transcript_footer():find("weekly 60% left", 1, true))
    assert.are.equal(vim.api.nvim_win_get_width((assert(view_handles.window(result, "transcript")))),
      vim.fn.strdisplaywidth(transcript_footer()))
    local input_config = vim.api.nvim_win_get_config((assert(view_handles.window(result, "input"))))
    assert.is_nil(input_config.title)
    assert.are.equal("center", input_config.footer_pos)
    assert.are.equal(" <C-g>? help ", input_footer())
    assert(vim.wait(1000, function()
      return text(result):find("Steering: check the tests", 1, true) ~= nil
        and text(result):find("<A-Up> to edit queued messages", 1, true) ~= nil
    end))
    result:apply({
      type = "message_end",
      message = { role = "user", content = "check the tests" },
    })
    result:set_context({ steering = {} })
    assert(vim.wait(1000, function()
      local lines = vim.api.nvim_buf_get_lines((assert(view_handles.buffer(result, "transcript"))), 0, -1, false)
      return vim.tbl_contains(lines, " check the tests ")
        and text(result):find("Steering:", 1, true) == nil
    end))
    result:set_context({ provider_status = false })
    assert.are.equal(" <C-g>? help ", input_footer())
    assert.is_nil(transcript_footer():find("5h 80% left", 1, true))
    assert.is_not_nil(transcript_footer():find("ctx 250/1k (25.0%)", 1, true))
    assert.matches("Compacting%.%.%.", transcript_footer())
    assert.is_nil(text(result):match("Compacting%.%.%."))
    local first = transcript_footer()
    assert(vim.wait(1000, function()
      local current = transcript_footer()
      return current and current ~= first
    end))
    result:set_context({ state = "running" })
    assert(vim.wait(1000, function()
      return transcript_footer():find("Working...", 1, true) ~= nil
    end))
    assert.are.equal(activity_border, vim.api.nvim_win_get_config((assert(view_handles.window(result, "transcript")))).footer[1][1])
    assert.is_nil(text(result):match("Working%.%.%."))
    result:set_context({ state = "idle", steering = {} })
    assert(vim.wait(1000, function()
      local footer_text = transcript_footer()
      return footer_text and footer_text:find("Working", 1, true) == nil
        and footer_text:find("Idle", 1, true) ~= nil
        and footer_text:find("think:", 1, true) == nil
        and footer_text:find("ctx 250/1k (25.0%)", 1, true) ~= nil
        and text(result):find("Steering:", 1, true) == nil
    end))
    assert.are.equal(activity_border, vim.api.nvim_win_get_config((assert(view_handles.window(result, "transcript")))).footer[1][1])
  end)

  it("scrolls the transcript after submit and when leaving it", function()
    ---@param overrides? Neoagent.UIConfigInput
    ---@return Neoagent.View, fun(): integer
    local function scrolling_view(overrides)
      local submissions = 0
      ---@type Neoagent.View?
      local result
      result = ui.new({
        config = config.setup({ ui = vim.tbl_extend("force", { position = "center" }, overrides or {}) }).ui,
        on_submit = function()
          submissions = submissions + 1
          assert(result):submission_accepted("send")
          return true
        end,
      })
      assert(result)
      views[#views + 1] = result
      local lines = {}
      for index = 1, 40 do lines[index] = "line " .. index end
      result:set_messages({ {
        role = "assistant",
        content = { { type = "text", text = table.concat(lines, "\n") } },
      } })
      assert(result:open())
      assert(vim.wait(1000, function()
        return text(result):find("line 40", 1, true) ~= nil
      end))
      return result, function() return submissions end
    end

    local function submit(result)
      result:set_input("send")
      result:focus_input()
      vim.cmd("stopinsert")
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)
    end

    local result, submissions = scrolling_view()
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { 2, 0 })
    submit(result)
    assert(vim.wait(1000, function() return submissions() == 1 end))
    assert.are.equal(vim.api.nvim_buf_line_count((assert(view_handles.buffer(result, "transcript")))),
      vim.api.nvim_win_get_cursor((assert(view_handles.window(result, "transcript"))))[1])

    result:focus_transcript()
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { 3, 0 })
    result:focus_input()
    assert.are.equal(vim.api.nvim_buf_line_count((assert(view_handles.buffer(result, "transcript")))),
      vim.api.nvim_win_get_cursor((assert(view_handles.window(result, "transcript"))))[1])
    result:close()

    local fixed, fixed_submissions = scrolling_view({
      scroll_on_submit = false,
      scroll_on_transcript_leave = false,
    })
    vim.api.nvim_win_set_cursor((assert(view_handles.window(fixed, "transcript"))), { 2, 0 })
    submit(fixed)
    assert(vim.wait(1000, function() return fixed_submissions() == 1 end))
    assert.are.equal(2, vim.api.nvim_win_get_cursor((assert(view_handles.window(fixed, "transcript"))))[1])

    fixed:focus_transcript()
    vim.api.nvim_win_set_cursor((assert(view_handles.window(fixed, "transcript"))), { 3, 0 })
    fixed:focus_input()
    assert.are.equal(3, vim.api.nvim_win_get_cursor((assert(view_handles.window(fixed, "transcript"))))[1])
  end)

  it("scrolls the transcript after it is hidden and shown again", function()
    local lines = {}
    for index = 1, 40 do lines[index] = "line " .. index end
    local messages = { {
      role = "assistant",
      content = { { type = "text", text = table.concat(lines, "\n") } },
    } }
    local function open_at_line(overrides, line)
      local result = view(vim.tbl_extend("force", { position = "center" }, overrides or {}))
      result:set_messages(messages)
      assert(result:open())
      assert(vim.wait(1000, function()
        return text(result):find("line 40", 1, true) ~= nil
      end))
      vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { line, 0 })
      result:close()
      assert(result:open())
      return result
    end

    local result = open_at_line(nil, 2)
    assert.are.equal(vim.api.nvim_buf_line_count((assert(view_handles.buffer(result, "transcript")))),
      vim.api.nvim_win_get_cursor((assert(view_handles.window(result, "transcript"))))[1])

    local fixed = open_at_line({ scroll_on_reopen = false }, 3)
    assert.are.equal(3, vim.api.nvim_win_get_cursor((assert(view_handles.window(fixed, "transcript"))))[1])
  end)

  it("places auto UI over another editor window", function()
    local origin = vim.api.nvim_get_current_win()
    vim.cmd("vsplit")
    local other = vim.api.nvim_get_current_win()
    vim.api.nvim_set_current_win(origin)
    local result = view({ position = "auto", margin = 1 })
    assert(result:open(origin))
    local other_pos = vim.api.nvim_win_get_position(other)
    local cfg = vim.api.nvim_win_get_config((assert(view_handles.window(result, "transcript"))))
    assert.is_true(cfg.col >= other_pos[2])
    assert.is_true(cfg.width <= vim.api.nvim_win_get_width(other))
  end)

  it("keeps indexed assistant text deltas in separate live blocks", function()
    local result = view({ position = "center" })
    assert(result:open())
    result:apply({ type = "text_delta", index = 0, phase = "commentary", text = "checking" })
    result:apply({ type = "text_delta", index = 1, phase = "final_answer", text = "done" })
    result:apply({ type = "message_end", message = {
      role = "assistant",
      content = {
        { type = "text", index = 0, phase = "commentary", text = "checking" },
        { type = "text", index = 1, phase = "final_answer", text = "done" },
      },
    } })
    assert(vim.wait(1000, function()
      return text(result):find(" checking \n\n done ", 1, true) ~= nil
    end))
  end)

  it("defers transcript updates during Visual selection and responds to resize", function()
    local result = view({ position = "center" })
    result:set_messages({
      { role = "user", content = "select this\nsecond line" },
      { role = "assistant", content = { { type = "text", text = "existing" } } },
    })
    assert(result:open())
    assert(vim.wait(1000, function() return text(result):match("second line") ~= nil end))
    result:focus_transcript()
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { 2, 0 })
    vim.cmd("normal! Vj")
    local mode = vim.api.nvim_get_mode().mode
    local cursor = vim.api.nvim_win_get_cursor((assert(view_handles.window(result, "transcript"))))
    local anchor = vim.fn.getpos("v")
    result:apply({ type = "text_delta", text = "streamed later" })
    local next_tick = false
    vim.schedule(function() next_tick = true end)
    assert(vim.wait(1000, function() return next_tick end))
    assert.is_nil(text(result):match("streamed later"))
    assert.are.equal(mode, vim.api.nvim_get_mode().mode)
    assert.are.same(cursor, vim.api.nvim_win_get_cursor((assert(view_handles.window(result, "transcript")))))
    assert.are.same(anchor, vim.fn.getpos("v"))

    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "x", false)
    result:focus_input()
    vim.api.nvim_exec_autocmds("SafeState", {})
    assert(vim.wait(1000, function() return text(result):match("streamed later") ~= nil end))
    local old_width = vim.api.nvim_win_get_width((assert(view_handles.window(result, "transcript"))))
    vim.o.columns = 90
    vim.api.nvim_exec_autocmds("VimResized", {})
    assert(vim.wait(1000, function()
      return vim.api.nvim_win_get_width((assert(view_handles.window(result, "transcript")))) ~= old_width
    end))
  end)
end)
