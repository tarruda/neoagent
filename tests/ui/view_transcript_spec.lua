local assert = require("luassert")
local view_handles = require("tests.helpers.view_handles")

describe("neoagent.ui transcript", function()
  local fixture = require("tests.helpers.view_ui")()
  local text = fixture.text
  local has_line_group = fixture.has_line_group
  local chrome_text = fixture.chrome_text
  local close_details = fixture.close_details
  local continuation_cells = fixture.continuation_cells
  local view = fixture.view
  local get_extmarks = fixture.get_extmarks
  local get_highlight = fixture.get_highlight

  it("renders recovery warnings with warning styling between streamed blocks", function()
    local result = view()
    assert(result:open())
    result:apply({ type = "thinking_delta", text = "Original reasoning." })
    result:apply({ type = "warning", message = "Provider bug. Trying one follow-up request." })
    result:apply({ type = "thinking_delta", index = 1, text = "Continued reasoning." })
    result:apply({ type = "message_end", message = { role = "assistant", content = {
      { type = "thinking", thinking = "Original reasoning." },
      { type = "thinking", index = 1, thinking = "Continued reasoning." },
    } } })
    result:finish({ ok = true })
    assert(vim.wait(1000, function()
      return text(result):find("Warning: Provider bug.", 1, true) ~= nil
    end))
    local rendered = text(result)
    local first = assert((rendered:find("Original reasoning.", 1, true)))
    local warning = assert((rendered:find("Warning: Provider bug.", 1, true)))
    local continued = assert((rendered:find("Continued reasoning.", 1, true)))
    assert.is_true(first < warning and warning < continued)
    local highlighted = false
    for _, mark in ipairs(get_extmarks(
        (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.namespace,
        0, -1, { details = true, hl_name = true })) do
      if mark[4].hl_group == "NeoagentWarning" then highlighted = true end
    end
    assert.is_true(highlighted)
    assert.are.equal("DiagnosticWarn", get_highlight(0, { name = "NeoagentWarning", link = true }).link)
  end)

  it("uses configured border characters in the transcript footer", function()
    local cases = {
      { border = {
        "a", "b", "c", "d", "e", { "B", "NeoagentBorder" }, "g", "h",
      }, expected = "B" },
      { border = "double", expected = "═" },
      { border = "solid", expected = " " },
    }
    for _, case in ipairs(cases) do
      local result = view({ border = case.border })
      assert(result:open())
      local border = {}
      for _, chunk in ipairs(vim.api.nvim_win_get_config(
        (assert(view_handles.window(result, "transcript")))).footer or {}) do
        if chunk[2] == "NeoagentBorder" then border[#border + 1] = chunk[1] end
      end
      local rendered = table.concat(border)
      assert.is_true(#rendered > 0)
      assert.are.equal(case.expected, vim.fn.strcharpart(rendered, 0, 1))
    end
  end)

  it("shows one inference phase and retains generation speed while idle", function()
    local result = view({ position = "center" })
    assert(result:open())
    local function footer()
      return chrome_text((assert(view_handles.window(result, "transcript"))), "footer")
    end

    result:set_context({
      state = "running",
      inference_stats = { prompt_tokens_per_second = 73.75 },
    })
    assert(vim.wait(1000, function()
      return footer():find("pp 73.8 t/s", 1, true) ~= nil
        and footer():find("tg ", 1, true) == nil
    end))

    result:set_context({
      inference_stats = {
        prompt_tokens_per_second = 73.75,
        generation_tokens_per_second = 48.07,
      },
    })
    assert(vim.wait(1000, function()
      return footer():find("tg 48.1 t/s", 1, true) ~= nil
        and footer():find("pp ", 1, true) == nil
    end))

    result:set_context({ state = "idle" })
    assert(vim.wait(1000, function()
      return footer():find("Idle", 1, true) ~= nil
        and footer():find("tg 48.1 t/s", 1, true) ~= nil
        and footer():find("pp ", 1, true) == nil
    end))
  end)

  it("shows only the configured help mapping in the input footer", function()
    local result = view({ mappings = {
      help = { "g?", "<C-g>?" },
    } })
    assert(result:open())
    assert.are.equal(" g? help ", chrome_text((assert(view_handles.window(result, "input"))), "footer"))
    vim.o.columns = 12
    vim.api.nvim_exec_autocmds("VimResized", {})
    assert(vim.wait(1000, function()
      return vim.fn.strdisplaywidth(chrome_text((assert(view_handles.window(result, "input"))), "footer"))
        <= vim.api.nvim_win_get_width((assert(view_handles.window(result, "input"))))
    end))

    result.config.mappings.help = string.rep("g", 200)
    result:_refresh_input_footer()
    assert.is_true(vim.fn.strdisplaywidth(
      chrome_text((assert(view_handles.window(result, "input"))), "footer")) < 200)

    result.config.mappings.focus_input = false
    assert.is_not.matches("Focus input", result:mapping_help())
  end)

  it("keeps the compact help footer across focused surfaces", function()
    local result = view({ position = "center" })
    result:set_messages({
      { role = "user", content = "first" },
      { role = "assistant", content = {
        { type = "text", text = "latest" },
      } },
    })
    assert(result:open())
    local function footer()
      local value = vim.api.nvim_win_get_config((assert(view_handles.window(result, "input")))).footer
      if type(value) == "table" then
        value = table.concat(vim.tbl_map(function(chunk) return chunk[1] end, value))
      end
      return value
    end
    assert(vim.wait(1000, function() return footer() == " <C-g>? help " end))

    vim.cmd("stopinsert")
    vim.api.nvim_exec_autocmds("InsertLeave", { buffer = view_handles.buffer(result, "input") })
    assert(vim.wait(1000, function() return footer() == " <C-g>? help " end))

    result:focus_transcript()
    ---@type integer?
    local row
    for index, line in ipairs(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)) do
      if line:find("first", 1, true) then row = index break end
    end
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { row, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", {
      buffer = view_handles.buffer(result, "transcript"),
    })
    assert(vim.wait(1000, function() return footer() == " <C-g>? help " end))
  end)

  it("opens ordinary focusable buffers and preserves the draft across close", function()
    local origin = vim.api.nvim_get_current_win()
    local result = view({ position = "center" })
    assert(result:open())
    assert.is_true(result:is_open())
    assert.are.equal(view_handles.window(result, "input"), vim.api.nvim_get_current_win())
    assert.are.equal("nofile", vim.bo[view_handles.buffer(result, "transcript")].buftype)
    assert.is_false(vim.bo[view_handles.buffer(result, "transcript")].modifiable)
    result:set_input("one\ntwo")
    result:focus_transcript()
    assert.are.equal(view_handles.window(result, "transcript"), vim.api.nvim_get_current_win())
    result:focus_input()
    assert.are.equal(view_handles.window(result, "input"), vim.api.nvim_get_current_win())
    result:close()
    assert.are.equal(origin, vim.api.nvim_get_current_win())
    assert.are.equal("one\ntwo", result:get_input())
    assert(result:open())
    assert.are.equal("one\ntwo", result:get_input())
  end)

  it("bounds interaction tracking to the live Applet", function()
    local listener_count = vim.on_key()
    local result = view({ position = "center" })
    assert.are.equal(listener_count, vim.on_key())
    assert(result:open())
    assert.are.equal(listener_count + 1, vim.on_key())
    result:close()
    assert.are.equal(listener_count, vim.on_key())
    assert(result:open())
    assert.are.equal(listener_count + 1, vim.on_key())
    result:destroy()
    assert.are.equal(listener_count, vim.on_key())
  end)

  it("closes both windows when either one is closed externally", function()
    local result = view({ position = "center" })
    assert(result:open())
    local transcript, input = view_handles.window(result, "transcript"), view_handles.window(result, "input")
    vim.api.nvim_win_close((assert(input)), true)
    assert(vim.wait(1000, function()
      return not vim.api.nvim_win_is_valid((assert(transcript))) and not vim.api.nvim_win_is_valid((assert(input)))
    end), vim.inspect({
      transcript_valid = vim.api.nvim_win_is_valid((assert(transcript))),
      input_valid = vim.api.nvim_win_is_valid((assert(input))),
      transcript_win = view_handles.window(result, "transcript"),
      input_win = view_handles.window(result, "input"),
      messages = vim.api.nvim_exec2("messages", { output = true }).output,
    }))
    assert.is_false(result:is_open())

    assert(result:open())
    transcript, input = view_handles.window(result, "transcript"), view_handles.window(result, "input")
    vim.api.nvim_win_close((assert(transcript)), true)
    assert(vim.wait(1000, function()
      return not vim.api.nvim_win_is_valid((assert(transcript))) and not vim.api.nvim_win_is_valid((assert(input)))
    end), vim.inspect({
      transcript_valid = vim.api.nvim_win_is_valid((assert(transcript))),
      input_valid = vim.api.nvim_win_is_valid((assert(input))),
      transcript_win = view_handles.window(result, "transcript"),
      input_win = view_handles.window(result, "input"),
      messages = vim.api.nvim_exec2("messages", { output = true }).output,
    }))
    assert.is_false(result:is_open())
  end)

  it("reconciles finalized reasoning blocks with streamed thinking", function()
    local result = view({ position = "center" })
    assert(result:open())
    result:apply({ type = "thinking_delta", index = 0, text = "first" })
    result:apply({ type = "thinking_delta", index = 1, text = "second" })
    result:apply({ type = "message_end", message = {
      role = "assistant",
      content = {
        { type = "thinking", index = 0, thinking = "first summary" },
        { type = "thinking", index = 1, thinking = "second summary" },
      },
    } })

    assert(vim.wait(1000, function()
      return text(result):find("second summary", 1, true) ~= nil
    end))
    local transcript = text(result)
    assert.matches("first summary", transcript)
    assert.matches("second summary", transcript)
    assert.matches("first summary.-" .. "\n" .. ".-second summary", transcript)
  end)

  it("can hide historical and streaming thinking from the transcript", function()
    local result = view({ position = "center", show_thinking = false })
    result:set_messages({ {
      role = "assistant",
      content = {
        { type = "thinking", thinking = "historical private trace" },
        { type = "text", text = "historical visible answer" },
      },
    } })
    assert(result:open())
    result:apply({ type = "thinking_delta", text = "streaming private trace" })
    result:apply({ type = "message_end", message = {
      role = "assistant",
      content = { { type = "thinking", thinking = "final private trace" } },
    } })

    result.transcript.pane:flush()
    local transcript = text(result)
    assert.matches("historical visible answer", transcript)
    assert.is_not.matches("historical private trace", transcript)
    assert.is_not.matches("streaming private trace", transcript)
    assert.is_not.matches("final private trace", transcript)
    assert.are.equal("final private trace",
      assert(assert(assert(result.messages[2]).content)[1]).thinking)
  end)

  it("uses structural spacing for provider prose ending in linefeeds", function()
    local result = view({ position = "center" })
    assert(result:open())
    result:set_messages({ {
      role = "assistant",
      content = {
        { type = "thinking", thinking = "considering\n" },
        { type = "text", text = "done\n\n" },
      },
    } })

    result.transcript.pane:flush()
    assert.are.same({ " considering ", "", " done ", "" },
      vim.api.nvim_buf_get_lines((assert(view_handles.buffer(result, "transcript"))), 0, -1, false))
  end)

  it("omits whitespace-only prose between thinking and tools", function()
    local result = view({ position = "center" })
    assert(result:open())
    result:set_messages({ {
      role = "assistant",
      content = {
        { type = "thinking", thinking = "considering" },
        { type = "text", text = "\n\n" },
        { type = "toolCall", id = "c1", name = "read_file", arguments = { path = "x" } },
      },
    } })

    result.transcript.pane:flush()
    assert.are.same({ " considering ", "", "", " read x ", "", "" },
      vim.api.nvim_buf_get_lines((assert(view_handles.buffer(result, "transcript"))), 0, -1, false))
  end)

  it("clips thinking cards to the latest lines and reveals full traces", function()
    local result = view({ position = "center" })
    local trace = {}
    for index = 1, 14 do trace[index] = "trace " .. index end
    result:set_messages({ {
      role = "assistant",
      content = { { type = "thinking", thinking = table.concat(trace, "\n") } },
    } })
    assert(result:open())
    assert(vim.wait(1000, function()
      local transcript = text(result)
      return transcript:find(" trace 14 ", 1, true) ~= nil
        and transcript:find(" trace 1 ", 1, true) == nil
    end))
    local collapsed = vim.api.nvim_buf_get_lines((assert(view_handles.buffer(result, "transcript"))), 0, -1, false)
    assert.is_true(vim.tbl_contains(collapsed, " trace 14 "))
    assert.is_false(vim.tbl_contains(collapsed, " trace 1 "))
    assert.is_false(has_line_group(result, "NeoagentUserBackground"))
    assert.is_false(has_line_group(result, "NeoagentToolPendingBackground"))

    result:focus_transcript()
    ---@type integer?
    local row
    for index, line in ipairs(collapsed) do
      if line:find("trace 14", 1, true) then row = index break end
    end
    assert.is_not_nil(row)
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { row, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = view_handles.buffer(result, "transcript") })
    ---@type string?
    local badge
    for _, mark in ipairs(get_extmarks(
      (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.focus_namespace, 0, -1, { details = true }
    )) do
      for _, chunk in ipairs(mark[4].virt_text or {}) do
        if chunk[1]:find("[thinking:", 1, true) then badge = chunk[1] end
      end
    end
    assert.are.equal("[thinking: 28 words, 4 lines above..., <CR> to expand]", badge)
    assert.is_true(result:show_card_details())
    local details = vim.api.nvim_buf_get_lines((assert(view_handles.buffer(result, "details"))), 0, -1, false)
    assert.is_true(vim.tbl_contains(details, "trace 1"))
    assert.is_true(vim.tbl_contains(details, "trace 14"))
    close_details(result)
  end)

  it("shows the thinking badge only while hovered", function()
    local result = view({ position = "center" })
    local trace = {}
    for index = 1, 14 do trace[index] = "trace " .. index end
    result:set_messages({ { role = "assistant", content = {
      { type = "thinking", thinking = table.concat(trace, "\n") },
    } } })
    assert(result:open())
    result.transcript.pane:flush()
    local function buffer_text()
      return table.concat(vim.api.nvim_buf_get_lines(
        (assert(view_handles.buffer(result, "transcript"))), 0, -1, false), "\n")
    end
    assert.is_nil((buffer_text():find("thinking:", 1, true)))
    result:focus_transcript()
    ---@type integer?
    local row
    local lines = vim.api.nvim_buf_get_lines((assert(view_handles.buffer(result, "transcript"))), 0, -1, false)
    for index, line in ipairs(lines) do
      if line:find("trace 14", 1, true) then row = index break end
    end
    assert.is_not_nil(row)
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { row, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = view_handles.buffer(result, "transcript") })
    ---@type string?, integer?
    local badge, badge_col
    for _, mark in ipairs(get_extmarks(
      (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.focus_namespace, 0, -1, { details = true }
    )) do
      for _, chunk in ipairs(mark[4].virt_text or {}) do
        if chunk[1]:find("[thinking:", 1, true) then
          badge = chunk[1]
          badge_col = mark[4].virt_text_win_col
        end
      end
    end
    assert.are.equal("[thinking: 28 words, 4 lines above..., <CR> to expand]", badge)
    local width = vim.api.nvim_win_get_width((assert(view_handles.window(result, "transcript"))))
    assert.are.equal(width - 1 - #badge, badge_col)
    assert.is_nil((buffer_text():find("thinking:", 1, true)))
    local count = vim.api.nvim_buf_line_count((assert(view_handles.buffer(result, "transcript"))))
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { count, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = view_handles.buffer(result, "transcript") })
    for _, mark in ipairs(get_extmarks(
      (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.focus_namespace, 0, -1, { details = true }
    )) do
      for _, chunk in ipairs(mark[4].virt_text or {}) do
        assert.is_nil(chunk[1]:find("[thinking:", 1, true))
      end
    end
  end)

  it("scrolls thinking cards to the latest streamed lines", function()
    local result = view({ position = "center" })
    assert(result:open())
    for index = 1, 25 do
      result:apply({ type = "thinking_delta", text = "line " .. index .. "\n" })
    end
    assert(vim.wait(1000, function()
      local transcript = text(result)
      return transcript:find("line 25", 1, true) ~= nil
        and transcript:find("line 15", 1, true) == nil
    end))
  end)

  it("keeps long text card lines intact for soft wrapping", function()
    local result = view({ position = "center" })
    local long = "soft wrap " .. string.rep("segment ", 30)
    result:set_messages({ { role = "assistant", content = {
      { type = "text", text = long },
    } } })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("segment segment segment", 1, true) ~= nil
    end))
    local lines = vim.api.nvim_buf_get_lines((assert(view_handles.buffer(result, "transcript"))), 0, -1, false)
    assert.is_true(vim.tbl_contains(lines, " " .. long .. " "))
    assert.is_true(vim.wo[view_handles.window(result, "transcript")].wrap)
  end)

  it("soft-wraps long user card lines", function()
    local result = view({ position = "center" })
    local long = "user wrap " .. string.rep("segment ", 30)
    result:set_messages({ { role = "user", content = long } })
    assert(result:open())
    assert(vim.wait(1000, function()
      return text(result):find("segment segment segment", 1, true) ~= nil
    end))
    local lines = vim.api.nvim_buf_get_lines((assert(view_handles.buffer(result, "transcript"))), 0, -1, false)
    assert.is_true(vim.tbl_contains(lines, " " .. long .. " "))
  end)

  it("uses each card background behind soft-wrap continuation glyphs", function()
    vim.o.showbreak = "↪"
    vim.api.nvim_set_hl(0, "Normal", {
      fg = 0xffffff,
      bg = 0x000000,
    })
    vim.api.nvim_set_hl(0, "NonText", {
      fg = 0xffffff,
      bg = 0x120034,
    })
    vim.api.nvim_set_hl(0, "NeoagentUserBackground", {
      bg = 0x880022,
    })
    vim.api.nvim_set_hl(0, "NeoagentToolSuccessBackground", {
      bg = 0x006622,
    })
    local result = view({ position = "center", wrap_cards = true })
    result:set_messages({
      {
        role = "user",
        content = string.rep("userwrap ", 20),
      },
      {
        role = "assistant",
        content = { {
          type = "toolCall",
          id = "wrapped-tool",
          name = "read_file",
          arguments = { path = "wrapped.txt" },
        } },
      },
      {
        role = "toolResult",
        toolCallId = "wrapped-tool",
        toolName = "read_file",
        isError = false,
        content = { {
          type = "text",
          text = string.rep("toolwrap ", 20),
        } },
      },
    })
    assert(result:open())
    assert(result.transcript.pane:flush())
    local user = assert(assert(continuation_cells("userwrap", "↪")[1])).attributes
    local tool = assert(assert(continuation_cells("toolwrap", "↪")[1])).attributes
    assert.are.equal(0xffffff, user.foreground)
    assert.are.equal(0x880022, user.background)
    assert.are.equal(0xffffff, tool.foreground)
    assert.are.equal(0x006622, tool.background)
  end)

  it("places the bottom rule below a wrapped text card last line", function()
    local result = view({ position = "center" })
    local long = "ending " .. string.rep("word ", 60)
    result:set_messages({ { role = "assistant", content = {
      { type = "text", text = "short\n" .. long },
    } } })
    assert(result:open())
    result.transcript.pane:flush()
    result:focus_transcript()
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { 1, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = view_handles.buffer(result, "transcript") })
    ---@type string?
    local bottom
    for _, mark in ipairs(get_extmarks(
      (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.focus_namespace, 0, -1, { details = true }
    )) do
      for _, chunk in ipairs(mark[4].virt_text or {}) do
        if chunk[1]:find("╰", 1, true) then bottom = chunk[1] end
      end
    end
    assert.is_not_nil(bottom)
    assert.matches("╯$", (assert(bottom)))
  end)

  it("keeps highlighted assistant content across the complete card", function()
    local result = view({ position = "center" })
    local response = {}
    for index = 1, 105 do response[index] = "line " .. index end
    response[#response + 1] = "**bold end**"
    result:set_messages({ { role = "assistant", content = {
      { type = "text", text = table.concat(response, "\n") },
    } } })
    assert(result:open())
    assert(vim.wait(1000, function()
      local transcript = text(result)
      return transcript:find("bold end", 1, true) ~= nil
        and transcript:find(" line 1 ", 1, true) ~= nil
    end))
  end)

  it("never enters insert mode in the transcript or card details", function()
    local result = view({ position = "center" })
    result:set_messages({ { role = "assistant", content = {
      { type = "text", text = "content" },
    } } })
    assert(result:open())
    result.transcript.pane:flush()
    result:focus_transcript()
    vim.api.nvim_feedkeys("i", "x", false)
    assert.are.equal("n", vim.api.nvim_get_mode().mode)
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { 1, 0 })
    assert.is_true(result:show_card_details())
    assert.are.equal(view_handles.window(result, "details"), vim.api.nvim_get_current_win())
    vim.api.nvim_feedkeys("i", "x", false)
    assert.are.equal("n", vim.api.nvim_get_mode().mode)
    close_details(result)
  end)

  it("leaves Insert mode when read-only windows receive direct focus", function()
    local executable = vim.env.NEOAGENT_NVIM or "nvim"
    for _, surface in ipairs({ "transcript", "provider" }) do
      local result = vim.system({
        executable, "--headless", "--noplugin", "-u", "tests/minimal_init.lua",
        "-c", "luafile tests/helpers/read_only_focus.lua",
      }, {
        text = true,
        env = { NEOAGENT_FOCUS_SURFACE = surface },
      }):wait(5000)
      local output = (result.stderr or "") .. (result.stdout or "")
      assert.are.equal(0, result.code,
        surface .. " focus failed: " .. output)
    end
  end)

  it("shows text-card expansion below complete content without a word count", function()
    local result = view({ position = "center" })
    local response = {}
    for index = 1, 60 do response[index] = "response line " .. index end
    result:set_messages({ { role = "assistant", content = {
      { type = "text", text = table.concat(response, "\n") },
    } } })
    assert(result:open())
    result.transcript.pane:flush()
    result:focus_transcript()
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { 1, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = view_handles.buffer(result, "transcript") })
    ---@type integer?
    local hint_row
    local decorations = {}
    for _, mark in ipairs(get_extmarks(
      (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.focus_namespace, 0, -1, { details = true }
    )) do
      for _, chunk in ipairs(mark[4].virt_text or {}) do
        decorations[#decorations + 1] = chunk[1]
        if chunk[1]:find("<CR> to expand", 1, true) then
          hint_row = mark[2]
        end
      end
    end
    ---@type integer?
    local last_content_row
    for row, line in ipairs(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false
    )) do
      if line:find("response line 60", 1, true) then
        last_content_row = row - 1
      end
    end
    assert.is_not_nil(last_content_row)
    assert.are.equal(assert(last_content_row) + 1, hint_row)
    local decoration_text = table.concat(decorations)
    assert.is_not_nil((decoration_text:find("<CR> to expand", 1, true)))
    assert.is_nil((decoration_text:find("word", 1, true)))
  end)

  it("shows complete assistant cards and expands to unpadded text", function()
    local result = view({ position = "center" })
    local response = {}
    for index = 1, 105 do response[index] = "response line " .. index end
    result:set_messages({ { role = "assistant", content = {
      { type = "text", text = table.concat(response, "\n") },
    } } })
    assert(result:open())
    assert(vim.wait(1000, function()
      local transcript = text(result)
      return transcript:find(" response line 105 ", 1, true) ~= nil
        and transcript:find(" response line 1 ", 1, true) ~= nil
    end))
    local lines = vim.api.nvim_buf_get_lines((assert(view_handles.buffer(result, "transcript"))), 0, -1, false)
    assert.is_true(vim.tbl_contains(lines, " response line 105 "))
    assert.is_true(vim.tbl_contains(lines, " response line 1 "))
    result:focus_transcript()
    ---@type integer?
    local row
    for index, line in ipairs(lines) do
      if line:find("response line 105", 1, true) then row = index break end
    end
    assert.is_not_nil(row)
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { row, 0 })
    assert.is_true(result:show_card_details())
    local details = vim.api.nvim_buf_get_lines((assert(view_handles.buffer(result, "details"))), 0, -1, false)
    assert.is_true(vim.tbl_contains(details, "response line 1"))
    assert.is_false(vim.tbl_contains(details, " response line 1 "))
    close_details(result)
  end)

  it("keeps complete assistant cards after a height change", function()
    local result = view({ position = "center" })
    local response = {}
    for index = 1, 60 do response[index] = "response line " .. index end
    result:set_messages({ { role = "assistant", content = {
      { type = "text", text = table.concat(response, "\n") },
    } } })
    assert(result:open())
    assert(vim.wait(1000, function()
      local transcript = text(result)
      return transcript:find(" response line 1 ", 1, true) ~= nil
        and transcript:find(" response line 60 ", 1, true) ~= nil
    end))
    vim.o.lines = 60
    vim.api.nvim_exec_autocmds("VimResized", {})
    assert(vim.wait(1000, function()
      local transcript = text(result)
      return vim.api.nvim_win_get_height((assert(view_handles.window(result, "transcript")))) > 40
        and transcript:find(" response line 1 ", 1, true) ~= nil
        and transcript:find(" response line 60 ", 1, true) ~= nil
    end))
  end)

  it("uses singular labels for a single clipped thinking or tool line", function()
    local result = view({ position = "center" })
    local lines = {}
    for index = 1, 11 do lines[index] = "trace " .. index end
    result:set_messages({
      { role = "assistant", content = {
        { type = "thinking", thinking = table.concat(lines, "\n") },
        { type = "toolCall", id = "w", name = "write_file",
          arguments = { path = "x", content = table.concat(lines, "\n") } },
      } },
      { role = "toolResult", toolCallId = "w", toolName = "write_file",
        isError = false, content = { { type = "text", text = "ok" } } },
    })
    assert(result:open())
    assert(vim.wait(1000, function()
      local transcript = text(result)
      return transcript:find("[... 1 more line]", 1, true) ~= nil
        and transcript:find("trace 2", 1, true) ~= nil
    end))
    result:focus_transcript()
    ---@type integer?
    local row
    for index, line in ipairs(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)) do
      if line:find("trace 2", 1, true) then row = index break end
    end
    assert.is_not_nil(row)
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { row, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = view_handles.buffer(result, "transcript") })
    ---@type string?
    local badge
    for _, mark in ipairs(get_extmarks(
      (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.focus_namespace, 0, -1, { details = true }
    )) do
      for _, chunk in ipairs(mark[4].virt_text or {}) do
        if chunk[1]:find("[thinking:", 1, true) then badge = chunk[1] end
      end
    end
    assert.are.equal("[thinking: 22 words, 1 line above..., <CR> to expand]", badge)
  end)

  it("rests a borderless overflow banner on width-clipped thinking cards", function()
    local result = view({ position = "center" })
    result:set_messages({ { role = "assistant", content = {
      { type = "thinking", thinking = string.rep("x", 300) .. "\nshort" },
    } } })
    assert(result:open())
    result.transcript.pane:flush()
    local function buffer_text()
      return table.concat(vim.api.nvim_buf_get_lines(
        (assert(view_handles.buffer(result, "transcript"))), 0, -1, false), "\n")
    end
    local function outline_marks()
      return get_extmarks(
        (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.focus_namespace, 0, -1, { details = true })
    end
    assert.is_true(buffer_text():find("short", 1, true) ~= nil)
    assert.is_nil((buffer_text():find("thinking:", 1, true)))
    ---@type string?, string?, integer?, integer?
    local badge, ellipsis, badge_col, ellipsis_col
    for _, mark in ipairs(outline_marks()) do
      for _, chunk in ipairs(mark[4].virt_text or {}) do
        if chunk[1]:find("[thinking:", 1, true) then
          badge = chunk[1]
          badge_col = mark[4].virt_text_win_col or 0
        elseif chunk[1] == "..." then
          ellipsis = chunk[1]
          ellipsis_col = mark[4].virt_text_win_col or 0
        end
      end
      assert.is_nil(mark[4].virt_lines)
    end
    assert.are.equal("[thinking: 2 words]", badge)
    assert.are.equal("...", ellipsis)
    assert.are.equal(badge_col, ellipsis_col)
    local width = vim.api.nvim_win_get_width((assert(view_handles.window(result, "transcript"))))
    assert.are.equal(width - 1 - #badge, assert(badge_col) + 3)
    local borders = table.concat(vim.tbl_map(function(mark)
      return table.concat(vim.tbl_map(function(chunk) return chunk[1] end,
        mark[4].virt_text or {}))
    end, outline_marks()))
    assert.is_nil((borders:find("╭", 1, true)))
    assert.is_nil((borders:find("╰", 1, true)))

    result:focus_transcript()
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { 1, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = view_handles.buffer(result, "transcript") })
    ---@type string?, string?
    local hover_badge, hover_border
    for _, mark in ipairs(outline_marks()) do
      for _, chunk in ipairs(mark[4].virt_text or {}) do
        if chunk[1]:find("[thinking:", 1, true) then hover_badge = chunk[1] end
        if chunk[1]:find("╭", 1, true) then hover_border = chunk[1] end
      end
    end
    assert.are.equal("[thinking: 2 words, <CR> to expand]", hover_badge)
    assert.are.equal("╭", hover_border)
    result:focus_input()
    ---@type string?, string?
    local resting_badge, resting_border
    for _, mark in ipairs(outline_marks()) do
      for _, chunk in ipairs(mark[4].virt_text or {}) do
        if chunk[1]:find("[thinking:", 1, true) then resting_badge = chunk[1] end
        if chunk[1]:find("╭", 1, true) then resting_border = chunk[1] end
      end
    end
    assert.are.equal("[thinking: 2 words]", resting_badge)
    assert.is_nil(resting_border)
  end)

  it("keeps clipped thinking badges hover-only when every line fits", function()
    local result = view({ position = "center" })
    local trace = {}
    for index = 1, 14 do trace[index] = "trace " .. index end
    result:set_messages({ { role = "assistant", content = {
      { type = "thinking", thinking = table.concat(trace, "\n") },
    } } })
    assert(result:open())
    result.transcript.pane:flush()
    local marks = get_extmarks(
      (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.focus_namespace, 0, -1, { details = true })
    assert.are.same({}, marks)
    result:focus_transcript()
    ---@type integer?
    local row
    for index, line in ipairs(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(result, "transcript"))), 0, -1, false)) do
      if line:find("trace 14", 1, true) then row = index break end
    end
    assert.is_not_nil(row)
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { row, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = view_handles.buffer(result, "transcript") })
    ---@type string?
    local badge
    for _, mark in ipairs(get_extmarks(
      (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.focus_namespace, 0, -1, { details = true }
    )) do
      for _, chunk in ipairs(mark[4].virt_text or {}) do
        if chunk[1]:find("[thinking:", 1, true) then badge = chunk[1] end
      end
    end
    assert.are.equal("[thinking: 28 words, 4 lines above..., <CR> to expand]", badge)
  end)

  it("badges long thinking traces on hover", function()
    local result = view({ position = "center" })
    result:set_messages({ { role = "assistant", content = {
      { type = "thinking", thinking = string.rep("x", 300) .. "\nshort" },
    } } })
    assert(result:open())
    assert(vim.wait(1000, function()
      local transcript = text(result)
      return transcript:find("short", 1, true) ~= nil
        and transcript:find("thinking:", 1, true) == nil
    end))
    result:focus_transcript()
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { 1, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = view_handles.buffer(result, "transcript") })
    ---@type string?, string?
    local badge, ellipsis
    for _, mark in ipairs(get_extmarks(
      (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.focus_namespace, 0, -1, { details = true }
    )) do
      for _, chunk in ipairs(mark[4].virt_text or {}) do
        if chunk[1]:find("[thinking:", 1, true) then badge = chunk[1] end
        if chunk[1] == "..." then ellipsis = chunk[1] end
      end
    end
    assert.are.equal("[thinking: 2 words, <CR> to expand]", badge)
    assert.are.equal("...", ellipsis)
  end)

  it("truncates long traces for the right-aligned thinking badge on hover", function()
    local result = view({ position = "center" })
    local trace = "Let me read the README and key source files to understand the project"
      .. " structure and how they fit"
    result:set_messages({ { role = "assistant", content = {
      { type = "thinking", thinking = trace .. "\nline two" },
    } } })
    assert(result:open())
    result.transcript.pane:flush()
    local function buffer_lines()
      return vim.api.nvim_buf_get_lines((assert(view_handles.buffer(result, "transcript"))), 0, -1, false)
    end
    local function outline_marks()
      return get_extmarks(
        (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.focus_namespace, 0, -1, { details = true })
    end
    result:focus_transcript()
    ---@type integer?
    local first_row
    local lines = buffer_lines()
    for row, line in ipairs(lines) do
      if line:find("Let me read", 1, true) then first_row = row - 1 break end
    end
    assert.is_not_nil(first_row)
    for _, line in ipairs(buffer_lines()) do
      assert.is_nil((line:find("thinking:", 1, true)))
    end
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { assert(first_row) + 1, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = view_handles.buffer(result, "transcript") })
    ---@type string?, integer?, string?, integer?
    local header, header_col, ellipsis, ellipsis_col
    for _, mark in ipairs(outline_marks()) do
      for _, chunk in ipairs(mark[4].virt_text or {}) do
        if chunk[1]:find("[thinking:", 1, true) then
          header = chunk[1]
          header_col = mark[4].virt_text_win_col or 0
        elseif chunk[1] == "..." then
          ellipsis = chunk[1]
          ellipsis_col = mark[4].virt_text_win_col or 0
        end
      end
    end
    assert.are.equal("[thinking: 20 words, <CR> to expand]", header)
    local width = vim.api.nvim_win_get_width((assert(view_handles.window(result, "transcript"))))
    assert.are.equal(width - 1 - #header, header_col)
    assert.are.equal("...", ellipsis)
    assert.are.equal(assert(header_col) - 3, ellipsis_col)
    local borders = table.concat(vim.tbl_map(function(mark)
      return table.concat(vim.tbl_map(function(chunk) return chunk[1] end,
        mark[4].virt_text or {}))
    end, outline_marks()))
    for _, mark in ipairs(outline_marks()) do
      assert.is_nil(mark[4].virt_lines)
    end
    assert.matches("╭", borders)
    assert.matches("╰", borders)
    assert.is_nil((borders:find("│", 1, true)))
    for _, line in ipairs(buffer_lines()) do
      assert.is_nil((line:find("thinking:", 1, true)))
    end
    local count = vim.api.nvim_buf_line_count((assert(view_handles.buffer(result, "transcript"))))
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { count, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = view_handles.buffer(result, "transcript") })
    for _, mark in ipairs(outline_marks()) do
      for _, chunk in ipairs(mark[4].virt_text or {}) do
        assert.is_nil(chunk[1]:find("thinking:", 1, true))
      end
    end
  end)

  it("keeps short traces intact with the thinking badge on hover", function()
    local result = view({ position = "center" })
    result:set_messages({ { role = "assistant", content = {
      { type = "thinking", thinking = "line one\nline two" },
    } } })
    assert(result:open())
    result.transcript.pane:flush()
    result:focus_transcript()
    ---@type integer?
    local first_row
    local lines = vim.api.nvim_buf_get_lines((assert(view_handles.buffer(result, "transcript"))), 0, -1, false)
    for row, line in ipairs(lines) do
      if line:find("line one", 1, true) then first_row = row - 1 break end
    end
    assert.is_not_nil(first_row)
    vim.api.nvim_win_set_cursor((assert(view_handles.window(result, "transcript"))), { assert(first_row) + 1, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = view_handles.buffer(result, "transcript") })
    ---@type string?, string?
    local header, ellipsis
    for _, mark in ipairs(get_extmarks(
      (assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.focus_namespace, 0, -1, { details = true }
    )) do
      for _, chunk in ipairs(mark[4].virt_text or {}) do
        if chunk[1]:find("[thinking:", 1, true) then header = chunk[1] end
        if chunk[1] == "..." then ellipsis = chunk[1] end
      end
    end
    assert.are.equal("[thinking: 4 words, <CR> to expand]", header)
    assert.is_nil(ellipsis)
  end)

  it("reconciles provider-indexed partial tools without duplicate execution cards", function()
    local result = view({ position = "center" })
    assert(result:open())
    result:apply({ type = "thinking_delta", text = "considering" })
    result:apply({ type = "text_delta", text = "I'll edit." })
    result:apply({ type = "tool_call_delta", index = 2, name = "write", arguments_delta = '{"path":"a' })
    assert(vim.wait(1000, function() return text(result):match("write a") ~= nil end))
    assert.is_not.matches('"path"', text(result))
    assert.is_true(has_line_group(result, "NeoagentToolPendingBackground"))
    result:apply({ type = "tool_call_delta", index = 2, id = "c1", name = "write_file", arguments_delta = '.txt"}' })
    result:apply({ type = "message_end", message = {
      role = "assistant",
      content = {
        { type = "thinking", thinking = "considering" },
        { type = "thinking", index = 1, thinking = "unstreamed reasoning" },
        { type = "text", text = "I'll edit." },
        { type = "toolCall", id = "c1", name = "write_file", arguments = { path = "a.txt" } },
      },
    } })
    result:apply({ type = "tool_start", call = { type = "toolCall", id = "c1", name = "write_file", arguments = { path = "a.txt" } } })
    result:apply({ type = "tool_update", call = { type = "toolCall", id = "c1", name = "write_file", arguments = {} }, result = { content = { { type = "text", text = "working" } } } })
    result:apply({
      type = "tool_end",
      call = { type = "toolCall", id = "c1", name = "write_file", arguments = { path = "a.txt" } },
      message = {
        role = "toolResult", toolCallId = "c1", toolName = "write_file",
        content = { { type = "text", text = "written" } }, isError = false,
      },
    })
    result:apply({ type = "message_end", message = {
      role = "toolResult", toolCallId = "c1", toolName = "write_file",
      content = { { type = "text", text = "written" } }, isError = false,
    } })
    assert(vim.wait(1000, function() return text(result):match("write a.txt") ~= nil end))
    local transcript = text(result)
    assert.matches("considering", transcript)
    assert.matches("unstreamed reasoning", transcript)
    assert.matches("I'll edit", transcript)
    assert.is_not.matches("written", transcript)
    assert.are.equal(1, select(2, transcript:gsub("write a.txt", "")))
    assert.is_true(has_line_group(result, "NeoagentToolSuccessBackground"))
    assert.is_false(has_line_group(result, "NeoagentToolPendingBackground"))
    local marks = get_extmarks((assert(view_handles.buffer(result, "transcript"))), result.transcript.pane.namespace, 0, -1, {})
    assert.is_true(#marks >= 3)
  end)

  it("settles unresolved Tool presentation on terminal completion", function()
    local result = view({ position = "center" })
    assert(result:open())
    result:apply({ type = "message_end", message = {
      role = "assistant",
      content = { {
        type = "toolCall", id = "pending", name = "write_file",
        arguments = { path = "file.txt" },
      } },
    } })
    result:apply({
      type = "tool_start",
      call = { type = "toolCall", id = "pending", name = "write_file",
        arguments = { path = "file.txt" } },
    })
    result:apply({
      type = "tool_update",
      call = { type = "toolCall", id = "pending", name = "write_file", arguments = {} },
      result = { content = { { type = "text", text = "partial" } } },
    })
    local block = assert(result.transcript.calls.pending)
    assert.is_true(result.transcript.animated_blocks[block])

    result:finish({
      ok = false,
      error = { kind = "cancelled", message = "Operation cancelled" },
    })

    assert.are.equal("cancelled", block.state)
    assert.is_true(block.finished)
    assert.is_nil(block.update)
    assert.is_nil(result.transcript.animated_blocks[block])

    result:set_messages({ { role = "assistant", content = { {
      type = "toolCall", id = "failed", name = "read_file",
      arguments = { path = "file.txt" },
    } } } })
    local failed = assert(result.transcript.calls.failed)
    result:finish({
      ok = false,
      error = { kind = "model", message = "request failed" },
    })
    assert.are.equal("error", failed.state)
    assert.is_true(failed.finished)
    assert.is_nil(result.transcript.animated_blocks[failed])
  end)

  it("renders attachments, structured arguments, and unannounced tool events", function()
    local result = view({ position = "center" })
    local attachments = require("tests.helpers.attachments").new()
    result:set_files(attachments.files)
    result:set_messages({
      { role = "user", content = {
        { type = "text", text = "look" },
        attachments.image("png"),
      } },
      { role = "assistant", content = {
        { type = "thinking", thinking = "inspect it" },
        { type = "toolCall", id = "history", name = "inspect", arguments = { "one", "two" } },
      } },
      { role = "toolResult", toolCallId = "history", toolName = "inspect", content = {
        attachments.image("jpg", "image/jpeg"),
      } },
    })
    assert(result:open())
    result:apply({ type = "message_end", message = {
      role = "assistant",
      content = { { type = "toolCall", id = "complete", name = "replace", arguments = {
        values = { "first", string.rep("x", 5000) },
      } } },
    } })
    result:apply({ type = "tool_start", call = { type = "toolCall", id = "start-only", name = "read", arguments = { path = "x" } } })
    result:apply({ type = "tool_end", call = { type = "toolCall", id = "end-only", name = "write", arguments = {} }, message = {
      role = "toolResult", toolCallId = "end-only", toolName = "write",
      content = { { type = "text", text = "done" } }, isError = false,
    } })
    assert(vim.wait(1000, function()
      local rendered = text(result)
      return rendered:find("Image · JPEG · 3 B", 1, true) ~= nil
        and rendered:match("values=%[2 items%]") ~= nil
    end))
    local transcript = text(result)
    assert.matches("inspect it", transcript)
    assert.matches("Image · PNG", transcript)
    assert.matches("Image · JPEG", transcript)
    assert.matches("1=one", transcript)
    assert.is_not.matches('"values"', transcript)
    assert.matches("read x", transcript)
    assert.matches("write …", transcript)
  end)
end)
