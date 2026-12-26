local fs = require("neoagent.fs")
local assert = require("luassert")
local fake_model = require("tests.helpers.fake_model")
local view_handles = require("tests.helpers.view_handles")
local neoagent = require("neoagent")

describe("neoagent default agent file updates", function()
  local fixture = require("tests.helpers.agent_ui")()
  local current_view = fixture.current_view
  local current_session = fixture.current_session
  local setup_model = fixture.setup_model
  local setup_session = fixture.setup_session
  local paths = fixture.paths

  it("reloads unmodified buffers after successful disk mutations", function()
    local root = vim.fn.tempname()
    paths[#paths + 1] = root
    vim.fn.mkdir(root, "p")
    local path = root .. "/file.txt"
    vim.fn.writefile({ "old" }, path)
    vim.cmd("edit " .. vim.fn.fnameescape(path))
    local buffer = vim.api.nvim_get_current_buf()
    local model = fake_model.new({
      { result = fake_model.assistant({ {
        type = "toolCall", id = "write", name = "write",
        arguments = { path = path, content = "new" },
      } }, "toolUse") },
      { result = fake_model.assistant({ { type = "text", text = "done" } }) },
    })
    setup_model(model, { tools = require("neoagent.tools").coding() })
    assert(neoagent.open())
    local run = assert(neoagent.send("change it"))
    assert(type(run) == "table")
    assert(vim.wait(1500, function() return run:is_done() end))
    assert(vim.wait(1000, function() return vim.api.nvim_buf_get_lines(buffer, 0, -1, false)[1] == "new" end))
  end)

  for _, name in ipairs({ "write", "edit" }) do
    for _, literal in ipairs({ false, true }) do
      it("refreshes the prepared " .. name .. " target with literal dollars=" .. tostring(literal), function()
        local fs = require("neoagent.fs")
        local root = vim.fn.tempname()
        paths[#paths + 1] = root
        local directory = root .. (literal and "/$NEOAGENT_REFRESH_LITERAL" or "/target")
        assert(fs.mkdirp(directory))
        local path = directory .. "/file.txt"
        assert(fs.write_all(path, "old\n"))
        vim.cmd("edit " .. vim.fn.fnameescape(path))
        local buffer = vim.api.nvim_get_current_buf()
        local saved_target = vim.env.NEOAGENT_REFRESH_TARGET
        local saved_literal = vim.env.NEOAGENT_REFRESH_LITERAL
        vim.env.NEOAGENT_REFRESH_TARGET = directory
        vim.env.NEOAGENT_REFRESH_LITERAL = "wrong-directory"
        local succeeded, failure = pcall(function()
          local arguments = name == "write"
            and { path = "$NEOAGENT_REFRESH_TARGET/file.txt", content = "new\n" }
            or { path = "$NEOAGENT_REFRESH_TARGET/file.txt", edits = { { oldText = "old", newText = "new" } } }
          local model = fake_model.new({
            { result = fake_model.assistant({ {
              type = "toolCall", id = "change", name = name, arguments = arguments,
            } }, "toolUse") },
            { result = fake_model.assistant({ { type = "text", text = "done" } }) },
          })
          setup_model(model, { tools = require("neoagent.tools").coding() })
          assert(neoagent.open())
          local run = assert(neoagent.send("change the selected file"))
          assert(type(run) == "table")
          assert(vim.wait(3000, function() return run:is_done() end))
          assert.are.equal("new\n", fs.read(path))
          assert(vim.wait(1000, function()
            return vim.api.nvim_buf_get_lines(buffer, 0, -1, false)[1] == "new"
          end), "the modified file's buffer was not refreshed")
        end)
        vim.env.NEOAGENT_REFRESH_TARGET = saved_target
        vim.env.NEOAGENT_REFRESH_LITERAL = saved_literal
        vim.api.nvim_buf_delete(buffer, { force = true })
        assert.is_true(succeeded, tostring(failure))
      end)
    end
  end

  for _, cancellation in ipairs({ "agent", "tool" }) do
    it("reconciles acknowledged writes when " .. cancellation .. " cancellation stops cleanup", function()
      local async = require("neoagent.async")
      local fs = require("neoagent.fs")
      local root = vim.fn.tempname()
      paths[#paths + 1] = root
      assert(fs.mkdirp(root))
      local path = root .. "/acknowledged.txt"
      assert(fs.write_all(path, "old\n"))
      vim.cmd("edit " .. vim.fn.fnameescape(path))
      local buffer = vim.api.nvim_get_current_buf()
      local cleanup_started = false
      local later_calls = 0
      local observed = false
      ---@type Neoagent.Run<unknown, unknown>?
      local tool_run
      local tool = {
        name = "acknowledged_write", description = "Write and wait for cleanup",
        input_schema = { type = "object", properties = {} },
        ---@async
        execute = function(_, ctx)
          if cleanup_started then
            later_calls = later_calls + 1
            error("must not start another Tool after cancellation")
          end
          assert(fs.write_all(path, "acknowledged\n"))
          tool_run = ctx.run
          pcall(async.await, function()
            cleanup_started = true
            return function() end
          end)
          return {
            content = { { type = "text", text = "write acknowledged" } },
            details = { changed_paths = { path } },
          }
        end,
        on_messages = function(messages)
          for _, message in ipairs(messages) do
            if message.role == "toolResult" and message.toolCallId == "written" then
              observed = true
            end
          end
        end,
      }
      local model = fake_model.new({ {
        result = fake_model.assistant({
          { type = "toolCall", id = "written", name = tool.name, arguments = {} },
          { type = "toolCall", id = "later", name = tool.name, arguments = {} },
        }, "toolUse"),
      } })
      setup_model(model, { tools = { tool } })
      assert(neoagent.open())
      local run = assert(neoagent.send("write the file"))
      assert(type(run) == "table")
      assert(vim.wait(3000, function() return cleanup_started end))
      if cancellation == "agent" then run:cancel() else assert(tool_run):cancel() end
      assert(vim.wait(3000, function() return run:is_done() end))
      assert.are.equal("cancelled", assert(assert(run:result()).error).kind)
      local messages = current_session():messages()
      assert.are.equal("written", assert(messages[#messages]).toolCallId)
      assert.are.equal("acknowledged\n", fs.read(path))
      assert.are.equal(0, later_calls)
      assert.are.equal(1, #model.requests)
      assert(vim.wait(1000, function()
        return vim.api.nvim_buf_get_lines(buffer, 0, -1, false)[1] == "acknowledged"
      end), "acknowledged mutation did not refresh its buffer")
      assert.is_true(observed, "Tool message hooks did not observe the committed result")
      local displayed = current_view().messages
      assert.are.equal("written", assert(displayed[#displayed]).toolCallId)
      vim.api.nvim_buf_delete(buffer, { force = true })
    end)
  end

  it("releases cancelled activity ownership when committed results cannot be reloaded", function()
    local async = require("neoagent.async")
    local cleanup_started = false
    local tool = {
      name = "complete", description = "Complete before cleanup",
      input_schema = { type = "object", properties = {} },
      ---@async
      execute = function()
        pcall(async.await, function()
          cleanup_started = true
          return function() end
        end)
        return { content = { { type = "text", text = "completed" } } }
      end,
    }
    local model = fake_model.new({
      { result = fake_model.assistant({ {
        type = "toolCall", id = "completed", name = tool.name, arguments = {},
      } }, "toolUse") },
      { result = fake_model.assistant({ { type = "text", text = "recovered" } }) },
    })
    local agent = setup_model(model, { tools = { tool } })
    local run = assert(agent:send("complete the work"))
    assert(type(run) == "table")
    assert(vim.wait(3000, function() return cleanup_started end))
    local session = agent:get_session()
    local path = session.path
    local presenter = agent:presenter()
    local notify = presenter.notify
    local notifications = {}
    presenter.notify = function(_, value)
      notifications[#notifications + 1] = value.message
    end
    session.path = function()
      return nil, require("neoagent.util").error("storage", "cancelled Session read failed")
    end
    local checked, failure = pcall(function()
      run:cancel()
      assert(vim.wait(3000, function() return run:is_done() and not agent:is_running() end))
      assert.are.equal("cancelled", assert(assert(run:result()).error).kind)
      assert.are.equal("cancelled", assert(agent:snapshot().result).status)
      local result = session:messages()[3]
      assert(result)
      assert.are.equal("completed", result.toolCallId)
      assert.is_false(result.isError)
      assert.matches("failed to publish Agent completion: cancelled Session read failed",
        table.concat(notifications, "\n"), 1, true)
    end)
    session.path = path
    presenter.notify = notify
    run:cancel()
    assert.is_true(checked, tostring(failure))
    local resumed = assert(agent:send("continue after the read recovers"))
    assert(type(resumed) == "table")
    assert(vim.wait(3000, function() return resumed:is_done() and not agent:is_running() end))
    assert.is_true(assert(resumed:result()).ok)
    assert.are.equal(2, #model.requests)
  end)

  it("refreshes buffers from semantic custom tool results", function()
    local root = vim.fn.tempname()
    paths[#paths + 1] = root
    vim.fn.mkdir(root, "p")
    local path = root .. "/file.txt"
    vim.fn.writefile({ "old" }, path)
    vim.cmd("edit " .. vim.fn.fnameescape(path))
    local buffer = vim.api.nvim_get_current_buf()
    local tool = {
      name = "replace_disk_file",
      description = "Replace a file on disk",
      input_schema = { type = "object", properties = {}, additionalProperties = false },
      execute = function()
        vim.fn.writefile({ "new" }, path)
        return {
          content = { { type = "text", text = "replaced" } },
          details = { changed_paths = { path } },
        }
      end,
    }
    local model = fake_model.new({
      { result = fake_model.assistant({ {
        type = "toolCall", id = "replace", name = tool.name, arguments = {},
      } }, "toolUse") },
      { result = fake_model.assistant({ { type = "text", text = "done" } }) },
    })
    setup_model(model, { tools = { tool } })
    assert(neoagent.open())

    local run = assert(neoagent.send("change it"))
    assert(type(run) == "table")

    assert(vim.wait(1500, function() return run:is_done() end))
    assert(vim.wait(1000, function()
      return vim.api.nvim_buf_get_lines(buffer, 0, -1, false)[1] == "new"
    end))

    local failed_tool = {
      name = "failed_disk_replacement",
      description = "Report a failed disk replacement",
      input_schema = {
        type = "object", properties = {}, additionalProperties = false,
      },
      execute = function()
        vim.fn.writefile({ "failed on disk" }, path)
        return {
          content = { { type = "text", text = "replacement failed" } },
          isError = true,
          details = { changed_paths = { path } },
        }
      end,
    }
    local failed_model = fake_model.new({
      { result = fake_model.assistant({ {
        type = "toolCall", id = "failed-replace",
        name = failed_tool.name, arguments = {},
      } }, "toolUse") },
      { result = fake_model.assistant({ { type = "text", text = "done" } }) },
    })
    local failed_agent = setup_model(failed_model, { tools = { failed_tool } })
    local failed_run = assert(failed_agent:send("attempt the replacement"))
    assert(type(failed_run) == "table")
    assert(vim.wait(1500, function() return failed_run:is_done() end))

    assert.are.equal("failed on disk", assert(vim.fn.readfile(path)[1]))
    assert.are.equal("failed on disk",
      vim.api.nvim_buf_get_lines(buffer, 0, -1, false)[1])
  end)

  it("never discards a modified buffer after an agent disk edit", function()
    local root = vim.fn.tempname()
    paths[#paths + 1] = root
    vim.fn.mkdir(root, "p")
    local path = root .. "/file.txt"
    vim.fn.writefile({ "disk" }, path)
    vim.cmd("edit " .. vim.fn.fnameescape(path))
    local buffer = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(buffer, 0, -1, false, { "local unsaved" })
    local model = fake_model.new({
      { result = fake_model.assistant({ {
        type = "toolCall", id = "write", name = "write",
        arguments = { path = path, content = "agent disk" },
      } }, "toolUse") },
      { result = fake_model.assistant({ { type = "text", text = "done" } }) },
    })
    setup_model(model, { tools = require("neoagent.tools").coding() })
    assert(neoagent.open())
    local run = assert(neoagent.send("change it"))
    assert(type(run) == "table")
    assert(vim.wait(1500, function() return run:is_done() end))
    assert.are.equal("local unsaved", vim.api.nvim_buf_get_lines(buffer, 0, -1, false)[1])
    assert.is_true(vim.bo[buffer].modified)
  end)

  it("rebuilds tool state from a resumed Session conversation", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local store = require("neoagent.storage").new({
      directory = directory,
      cwd = vim.fn.getcwd(),
    })
    local plan = { explanation = "Restored from history", plan = {
      { step = "Resume the plan", status = "in_progress" },
    } }
    assert(store:append({ role = "user", content = "continue", timestamp = 1 }))
    assert(store:append({
      role = "assistant",
      content = { {
        type = "toolCall", id = "plan", name = "update_plan",
        arguments = plan,
      } },
      timestamp = 2,
    }))
    assert(store:append({
      role = "toolResult", toolCallId = "plan", toolName = "update_plan",
      content = { { type = "text", text = "Plan updated" } },
      details = plan, timestamp = 3,
    }))

    local tool = require("neoagent.tools.update_plan").new()
    local session_ids = {}
    local on_messages = tool.on_messages
    tool.on_messages = function(messages, ctx)
      session_ids[#session_ids + 1] = ctx.session_id
      return on_messages(messages, ctx)
    end
    setup_session(fake_model.new({}), store, {
      persistence = { enabled = true, directory = directory },
      tools = { tool },
      ui = { style = "codex" },
    })
    assert(neoagent.default()):snapshot()
    local resumed_id = session_ids[#session_ids]
    assert.are.same(plan, tool.current({ session_id = resumed_id }))
    assert(neoagent.open())
    assert(vim.wait(1000, function()
      local lines = vim.api.nvim_buf_get_lines(
        (assert(view_handles.buffer(current_view(), "transcript"))), 0, -1, false)
      return table.concat(lines, "\n"):find("Updated Plan", 1, true) ~= nil
    end))

    setup_model(fake_model.new({}), {
      persistence = { enabled = true, directory = directory },
      tools = { tool },
      ui = { style = "codex" },
    })
    assert(neoagent.default()):snapshot()
    local fresh_id = session_ids[#session_ids]
    assert.are_not.equal(resumed_id, fresh_id)
    assert.is_nil(tool.current({ session_id = fresh_id }))
    assert.are.same(plan, tool.current({ session_id = resumed_id }))
  end)
end)
