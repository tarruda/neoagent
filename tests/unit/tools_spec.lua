local assert = require("luassert")
local async = require("neoagent.async")
local fs = require("neoagent.fs")
local Workspace = require("neoagent.workspace")
local attachment_fixture = require("tests.helpers.attachments")
local attachments = attachment_fixture.new()

---@return string, Neoagent.Workspace
local function fixture()
  local root = vim.fn.tempname()
  vim.fn.mkdir(root, "p")
  local workspace = Workspace.new({ root = root, cwd = root })
  return workspace.root, workspace
end

---@class Neoagent.TestToolFilesystemOverrides
---@field create_temp? fun(prefix?: string, directory?: string): string?, string?
---@field read? fun(path: string): string?, string?
---@field read_chunks? fun(path: string, on_chunk: fun(data: string, offset: integer), chunk_size?: integer): true?, unknown
---@field mkdirp? fun(path?: string): true?, unknown
---@field write_all? fun(path: string, data: string, flags?: string, mode?: integer): true?, string?
---@field atomic_replace? fun(path: string, data: string, policy: Neoagent.AtomicPolicy): true?, Neoagent.FileIdentity|string|nil, Neoagent.AtomicFailureStage?

---@param overrides Neoagent.TestToolFilesystemOverrides
---@return Neoagent.ToolFilesystem
local function filesystem(overrides)
  local function unexpected() error("unexpected filesystem operation") end
  return {
    create_temp = overrides.create_temp or unexpected,
    read = overrides.read or unexpected,
    read_chunks = overrides.read_chunks,
    mkdirp = overrides.mkdirp or unexpected,
    write_all = overrides.write_all or unexpected,
    atomic_replace = overrides.atomic_replace or unexpected,
  }
end

---@param values {code: integer, signal?: integer, stdout?: string, stderr?: string, output?: string, timed_out?: boolean}
---@return Neoagent.SubprocessResult
local function process_result(values)
  return {
    code = values.code, signal = values.signal or 0,
    stdout = values.stdout or "", stderr = values.stderr or "",
    output = values.output or (values.stdout or "") .. (values.stderr or ""),
    timed_out = values.timed_out or false,
    started_at_ns = 0,
    finished_at_ns = 1,
    duration_ms = 0.000001,
  }
end

---@param options Neoagent.SubprocessRunOptions?
---@param data string
local function emit(options, data)
  assert(assert(options).on_output)({ stream = "stdout", data = data })
end

---@class Neoagent.TestToolCapabilities
---@field context? {workspace: Neoagent.Workspace, files: Neoagent.Files}
---@field on_update? fun(value: Neoagent.ToolResult)
---@field dependencies? Neoagent.ToolDependencyOverrides

---@param workspace Neoagent.Workspace
---@param updates? Neoagent.ToolResult[]
---@param capabilities? {fs?: Neoagent.TestToolFilesystemOverrides, run?: (fun(spec: Neoagent.SubprocessSpec, opts: Neoagent.SubprocessRunOptions): Neoagent.SubprocessResult), observe_output?: fun(output: string)}
---@return Neoagent.TestToolCapabilities
local function ctx(workspace, updates, capabilities)
  local dependencies = capabilities and {
    fs = capabilities.fs and filesystem(capabilities.fs) or nil,
    subprocesses = capabilities.run and { run = capabilities.run } or nil,
    observe_output = capabilities.observe_output,
  } or nil
  return {
    context = { workspace = workspace, files = attachments.files },
    on_update = function(value) if updates then updates[#updates + 1] = value end end,
    dependencies = dependencies,
  }
end

-- Dependency overrides stay in this test composition; production Tools expose
-- their process-local operation for the fixed worker dispatcher.
---@param tool Neoagent.Tool<unknown>
---@param arguments Neoagent.JsonObject
---@param context Neoagent.ToolContext<unknown>
---@param overrides Neoagent.ToolDependencyOverrides
---@return Neoagent.ToolResult
---@async
local function execute_with(tool, arguments, context, overrides)
  local common = require("neoagent.tools.common")
  local invocation = require("neoagent.tools.invocation")
  local prepared = assert(invocation.prepare(tool, arguments, context))
  local implementation = require("neoagent.tools." .. tool.name)
  local dependencies = implementation._dependencies(overrides)
  local call = common.call(context)
  local result = implementation.run(invocation.request(prepared, call), call, dependencies)
  return result
end

---@param tool Neoagent.Tool<unknown>
---@param arguments Neoagent.JsonObject
---@param context Neoagent.TestToolCapabilities?
---@return Neoagent.ToolResult
local function execute(tool, arguments, context)
  local run = async.run(function()
    local tool_context = context --[[@as Neoagent.ToolContext<unknown>]]
    if context and context.dependencies then
      return execute_with(tool, arguments, tool_context, context.dependencies)
    end
    return tool.execute(arguments, tool_context)
  end)
  assert(vim.wait(3000, function() return run:is_done() end))
  local result = assert(run:result())
  if result.ok == false then error(assert(result.error).message) end
  return result --[[@as Neoagent.ToolResult]]
end

---@param value Neoagent.ToolResult
---@return string
local function result_text(value)
  local block = value.content[1]
  return block and block.type == "text" and block.text or ""
end

-- The fake magick script needs an absolute interpreter: vim.o.shell may
-- resolve to a relative name in restricted environments.
---@return string
local function shebang_shell()
  local shell = vim.fn.exepath(vim.o.shell)
  return shell ~= "" and shell or vim.o.shell
end

describe("neoagent bundled tools", function()
  ---@type string[]
  local roots = {}
  before_each(function() attachments = attachment_fixture.new() end)
  after_each(function()
    for _, root in ipairs(roots) do vim.fn.delete(root, "rf") end
    roots = {}
  end)

  it("returns fresh exact presets", function()
    local tools = require("neoagent.tools")
    local coding = tools.coding()
    local read_only = tools.read_only()
    assert.are.same({
      "read", jit.os == "Windows" and "powershell" or "bash", "edit", "write",
    }, vim.tbl_map(function(t) return t.name end, coding))
    assert.are.same({ "read_file", "grep", "find" }, vim.tbl_map(function(t) return t.name end, read_only))
    assert.are.same({
      "read_file", "write_file", "edit_file", "shell", "grep", "find",
      "read_agent_documentation", "update_plan", "exec_command", "write_stdin",
    }, vim.tbl_map(function(t) return t.name end, tools.all()))
    assert.is_true(coding[1].capabilities.read_files)
    assert.are_not.equal(coding[1], tools.coding()[1])
  end)

  it("exposes update_plan without adding it to the default coding preset", function()
    local tools = require("neoagent.tools")
    assert.is_false(vim.tbl_contains(
      vim.tbl_map(function(tool) return tool.name end, tools.coding()),
      "update_plan"))
    assert.are.equal("update_plan", tools.update_plan().name)
    assert.are_not.equal(tools.update_plan(), tools.update_plan())
    assert.is_true(vim.tbl_contains(
      vim.tbl_map(function(tool) return tool.name end, tools.all()),
      "update_plan"))
  end)

  it("matches Codex update_plan payloads and results", function()
    local tool = require("neoagent.tools.update_plan").new()
    assert.matches("Updates the task plan", tool.description)
    assert.are.same({ "plan" }, tool.input_schema.required)
    local properties = assert(tool.input_schema.properties)
    local plan_schema = assert(properties.plan)
    local item_schema = assert(plan_schema.items)
    local item_properties = assert(item_schema.properties)
    assert.are.same({ "step", "status" },
      item_schema.required)
    assert.are.same({ "pending", "in_progress", "completed" },
      assert(item_properties.status).enum)
    assert.is_false(tool.input_schema.additionalProperties)
    assert.is_false(item_schema.additionalProperties)

    local arguments = {
      explanation = "Implementation is underway.",
      plan = {
        { step = "Inspect Codex behavior", status = "completed" },
        { step = "Add the optional tool", status = "in_progress" },
        { step = "Verify the UI", status = "pending" },
      },
    }
    local result = tool.execute(arguments)
    assert.are.equal("Plan updated", assert(result.content[1]).text)
    local details = assert(result.details)
    assert.are.same(arguments, details)
    assert.are_not.equal(arguments, details)
    arguments.plan[1].step = "mutated"
    assert.are.equal("Inspect Codex behavior", assert(assert(details.plan)[1]).step)

    assert.are.same({}, assert(tool.execute({ plan = {} }).details).plan)
    assert.has_no_error(function()
      tool.execute({ plan = {
        { step = "one", status = "in_progress" },
        { step = "two", status = "in_progress" },
      } })
    end)

    local presentation = assert(tool.render({
      state = "success",
      arguments = {
        explanation = "Implementation is underway.",
        plan = {},
      },
    }))
    assert.are.same({
      kind = "plan",
      explanation = "Implementation is underway.",
      plan = {},
    }, presentation)
    assert.are.same({ kind = "plan" }, tool.render({
      state = "running", arguments = { plan = {} },
    }))
    assert.is_nil(tool.render())
    assert.is_nil(tool.render({ state = "error", arguments = { plan = {} } }))
    assert.is_nil(tool.render({ state = "success", arguments = {} }))
  end)

  it("provides renderer-neutral activity data for bundled tools", function()
    local cases = {
      { module = "read_file", arguments = { path = "file.lua" },
        active = "Reading", complete = "Read", value = "file.lua",
        operation = "read" },
      { module = "write_file", arguments = { path = "file.lua" },
        active = "Writing", complete = "Written", value = "file.lua",
        operation = "write" },
      { module = "edit_file", arguments = { path = "file.lua" },
        active = "Editing", complete = "Edited", value = "file.lua",
        operation = "edit" },
      { module = "grep",
        arguments = { pattern = "needle", path = "lua", glob = "*.lua" },
        active = "Searching", complete = "Searched",
        value = "needle in lua (*.lua)", operation = "search" },
      { module = "find", arguments = { pattern = "*.lua", path = "src" },
        active = "Finding", complete = "Found",
        value = "*.lua in src", operation = "search" },
      { module = "shell", arguments = { command = "make test" },
        active = "Running", complete = "Ran", value = "make test",
        operation = "command" },
    }
    for _, case in ipairs(cases) do
      local tool = require("neoagent.tools." .. case.module).new()
      assert.is_nil(tool.render())
      local semantic = assert(tool.render({
        state = "running", arguments = case.arguments,
      }))
      assert.are.equal("activity", semantic.kind)
      assert.are.equal(case.active, semantic.ongoing)
      assert.are.equal(case.complete, semantic.complete)
      assert.are.equal(case.value, semantic.subject)
      assert.are.equal(case.operation, semantic.operation)
      if case.module == "shell" then
        assert.are.equal(case.arguments.command, semantic.command)
      else
        assert.is_nil(semantic.command)
      end
    end
  end)

  it("derives renderer-neutral edit rows from tool results", function()
    local tool = require("neoagent.tools.edit_file").new()
    local patch = table.concat({
      "@@ -1,8 +1,8 @@",
      " one", "-two", "+a long\tchanged line", " three", " four",
      " five", " six", " seven", " eight has wrapped content",
      "@@ -20 +20 @@",
      "-old tail", "+new tail",
    }, "\n")
    local semantic = assert(tool.render({
      state = "success", arguments = { path = "wrapped.lua" },
      result = { details = {
        patch = patch,
        patch_truncated = true,
        added_lines = 50,
        removed_lines = 40,
      } },
    }))
    assert.are.equal("edit", semantic.kind)
    assert.are.equal(50, semantic.added)
    assert.are.equal(40, semantic.removed)
    assert.is_true(semantic.truncated)
    assert.are.equal("separator", semantic.rows[10].kind)
    assert.are.equal("delete", semantic.rows[11].kind)
    assert.are.equal(20, semantic.rows[11].number)
    assert.are.equal("old tail", semantic.rows[11].text)
    assert.are.equal("new tail", semantic.rows[12].text)

    local failed = assert(tool.render({
      state = "error",
      arguments = { path = "failed.lua" },
      result = { details = { patch = patch } },
    }))
    assert.are.equal("activity", failed.kind)
    assert.are.equal("edit", failed.operation)
    assert.are.equal("Editing", failed.ongoing)
    assert.are.equal("Edited", failed.complete)
    assert.are.equal("failed.lua", failed.subject)
    assert.are.equal("activity", assert(tool.render({
      state = "success", arguments = {}, result = { details = { patch = patch } },
    })).kind)
    assert.are.equal("activity", assert(tool.render({
      state = "success", arguments = { path = "unchanged.lua" }, result = { details = {} },
    })).kind)
    for _, patch in ipairs({ false, "" }) do
      local preview = assert(tool.render({
        state = "success", arguments = { path = "missing-preview.lua" },
        result = { content = { { type = "text", text = "Edit applied; preview unavailable" } },
          details = { patch = patch, added_lines = 2, removed_lines = 1 } },
      }))
      assert.are.equal("activity", preview.kind)
      assert.are.equal("missing-preview.lua", preview.subject)
      assert.is_nil(preview.rows, "unavailable patches must not fabricate a change preview")
    end
    assert.are.equal("activity", assert(tool.render({
      state = "success", arguments = { path = "incomplete.lua" },
      result = { details = { patch = patch, added_lines = 2 } },
    })).kind, "a partial preview must not be reported as a complete change count")
  end)

  it("derives independent current plans from Session conversations", function()
    local tool = require("neoagent.tools.update_plan").new()
    local first_session, second_session = {}, {}
    local first = { plan = {
      { step = "First session", status = "in_progress" },
    } }
    local second = { explanation = "Restored", plan = {
      { step = "Old state", status = "completed" },
      { step = "Latest state", status = "pending" },
    } }

    tool.on_messages({
      { role = "assistant", content = { {
        type = "toolCall", id = "first", name = "update_plan",
        arguments = first,
      } } },
      { role = "toolResult", toolCallId = "first", toolName = "update_plan",
        isError = false, content = { { type = "text", text = "Plan updated" } } },
    }, { session_id = first_session })
    assert.are.same(first, tool.current({ session_id = first_session }))
    assert.is_nil(tool.current({ session_id = second_session }))

    tool.on_messages({
      { role = "assistant", content = { {
        type = "toolCall", id = "old", name = "update_plan",
        arguments = first,
      } } },
      { role = "toolResult", toolCallId = "old", toolName = "update_plan",
        isError = false, content = { { type = "text", text = "Plan updated" } } },
      { role = "assistant", content = { {
        type = "toolCall", id = "failed", name = "update_plan",
        arguments = { plan = { { step = "Ignored", status = "pending" } } },
      } } },
      { role = "toolResult", toolCallId = "failed", toolName = "update_plan",
        isError = true, content = { { type = "text", text = "denied" } } },
      { role = "assistant", content = { {
        type = "toolCall", id = "latest", name = "update_plan",
        arguments = second,
      } } },
      { role = "toolResult", toolCallId = "latest", toolName = "update_plan",
        isError = false, content = { { type = "text", text = "Plan updated" } },
        details = second },
    }, { session_id = second_session })

    assert.are.same(first, tool.current({ session_id = first_session }))
    assert.are.same(second, tool.current({ session_id = second_session }))
    local copy = tool.current({ session_id = second_session })
    copy.plan[2].step = "mutated"
    assert.are.equal("Latest state",
      tool.current({ session_id = second_session }).plan[2].step)

    tool.on_messages({}, { session_id = second_session })
    assert.is_nil(tool.current({ session_id = second_session }))
  end)

  it("accepts incremental plan messages without retaining caller-owned arguments", function()
    local tool = require("neoagent.tools.update_plan").new()
    local observe = tool.on_message
    assert(type(observe) == "function")
    local context = { session_id = {} }
    local arguments = { plan = { { step = "Accepted", status = "in_progress" } } }
    observe({ role = "user", content = "ignored" }, {})
    observe({ role = "assistant", content = {
      { type = "toolCall", id = "plan", name = "update_plan", arguments = arguments },
    } }, context)
    arguments.plan[1].step = "mutated"
    observe({ role = "toolResult", toolCallId = "plan", toolName = "update_plan", content = {} }, context)
    assert.are.equal("Accepted", tool.current(context).plan[1].step)
    observe({ role = "compactionCheckpoint", tokens_before = 100, created_at = 1 }, context)
    assert.are.equal("Accepted", tool.current(context).plan[1].step)
    observe({ role = "toolResult", toolCallId = "unknown", toolName = "update_plan",
      isError = true, content = {} }, context)
    assert.are.equal("Accepted", tool.current(context).plan[1].step)
  end)

  it("rejects update_plan payloads that Codex cannot deserialize", function()
    local tool = require("neoagent.tools.update_plan").new()
    assert.has_error(function() tool.execute(nil) end)
    for _, arguments in ipairs({
      { "array" },
      {},
      { plan = "pending" },
      { plan = {}, explanation = 1 },
      { plan = {}, unknown = true },
      { plan = { { "array item" } } },
      { plan = { { status = "pending" } } },
      { plan = { { step = "missing status" } } },
      { plan = { { step = "invalid", status = "cancelled" } } },
      { plan = { { step = "extra", status = "pending", unknown = true } } },
    }) do
      assert.has_error(function() tool.execute(arguments) end)
    end
  end)

  it("reports write_file parent and write failures", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    assert.error_matches(function()
      execute(require("neoagent.tools.write_file").new(), {
        path = "x.txt", content = "data",
      }, ctx(workspace, nil, {
        fs = { mkdirp = function() return nil, "permission denied" end },
      }))
    end, "Could not create parent directory")
    assert.error_matches(function()
      execute(require("neoagent.tools.write_file").new(), {
        path = "x.txt", content = "data",
      }, ctx(workspace, nil, {
        fs = {
          mkdirp = function() return true end,
          atomic_replace = function() return nil, "read-only" end,
        },
      }))
    end, "Could not write file")
  end)

  it("reports fd failures for non-directory search paths", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    assert.error_matches(function()
      execute(require("neoagent.tools.find").new(), {
        pattern = "x",
      }, ctx(workspace, nil, {
        run = function()
          return process_result({ code = 1, stdout = "", stderr = "not a directory" })
        end,
      }))
    end, "find path is not a directory")
  end)

  it("uses injected filesystem and process operations", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local files = {
      [root .. "/read.txt"] = "injected read",
      [root .. "/edit.txt"] = "before",
    }
    local operations = {}
    local injected_fs = {
      create_temp = function() return root .. "/shell.log" end,
      read = function(path)
        operations[#operations + 1] = { "read", path }
        return files[path], files[path] and nil or "missing"
      end,
      mkdirp = function(path)
        operations[#operations + 1] = { "mkdirp", path }
        return true
      end,
      write_all = function(path, data, flags)
        operations[#operations + 1] = { "write", path, data }
        files[path] = flags == "a" and (files[path] or "") .. data or data
        return true
      end,
      atomic_replace = function(path, data, policy)
        operations[#operations + 1] = { "replace", path, data, policy }
        files[path] = data
        return true
      end,
    }
    local commands = {}
    local injected_run = function(spec, opts)
      local command = spec.argv
      commands[#commands + 1] = { command = command, spec = spec, opts = opts }
      if command[1] == "rg" then
        return process_result({ code = 1, signal = 0, stdout = "", stderr = "", output = "" })
      elseif command[1] == "fd" then
        emit(opts, "found.lua\n")
        return process_result({
          code = 0,
          signal = 0,
          stdout = "",
          stderr = "",
          output = "",
        })
      end
      if opts.capture == false and opts.on_output then
        emit(opts, "injected")
      end
      return process_result({
        code = 0,
        signal = 0,
        stdout = "injected",
        stderr = "",
        output = "injected",
      })
    end
    local context = ctx(workspace, nil, {
      fs = injected_fs,
      run = injected_run,
    })

    local read = execute(require("neoagent.tools.read_file").new(), {
      path = "read.txt",
    }, context)
    assert.are.equal("injected read", assert(read.content[1]).text)
    execute(require("neoagent.tools.write_file").new(), {
      path = "nested.txt",
      content = "written",
    }, context)
    execute(require("neoagent.tools.edit_file").new(), {
      path = "edit.txt",
      edits = { { oldText = "before", newText = "after" } },
    }, context)
    local shell = execute(require("neoagent.tools.shell").new(), {
      command = "ignored",
    }, context)
    local grep = execute(require("neoagent.tools.grep").new(), {
      pattern = "ignored",
    }, context)
    local found = execute(require("neoagent.tools.find").new(), {
      pattern = "*.lua",
    }, context)

    assert.are.equal("written", files[root .. "/nested.txt"])
    assert.are.equal("after", files[root .. "/edit.txt"])
    assert.are.equal("injected", assert(shell.content[1]).text)
    assert.are.equal("No matches found", assert(grep.content[1]).text)
    assert.are.equal("found.lua", assert(found.content[1]).text)
    assert.are.equal("mkdirp", operations[2][1])
    local expected_shell = vim.fn.split(vim.o.shell)
    expected_shell[1] = vim.fn.exepath((assert(expected_shell[1])))
    vim.list_extend(expected_shell, vim.fn.split(vim.o.shellcmdflag))
    expected_shell[#expected_shell + 1] = "ignored"
    assert.are.same(expected_shell, commands[1].command)
    assert.are.equal("rg", commands[2].command[1])
    assert.are.equal("fd", commands[3].command[1])
  end)

  for _, executable in ipairs({ "sh", vim.fn.exepath("sh") }) do
    it("resolves " .. executable .. " and passes each command flag as a separate argument", function()
      local root, workspace = fixture()
      roots[#roots + 1] = root
      local command
      local original, flags = vim.o.shell, vim.o.shellcmdflag
      vim.o.shell, vim.o.shellcmdflag = executable, "/s /c"
      local ok, value = pcall(execute,
        require("neoagent.tools.shell").new(), {
          command = "echo ok",
        }, ctx(workspace, nil, {
          run = function(spec, opts)
            local argv = spec.argv
            command = argv
            emit(opts, "ok")
            return process_result({ code = 0, signal = 0 })
          end,
        }))
      vim.o.shell, vim.o.shellcmdflag = original, flags
      assert.is_true(ok, tostring(value))
      assert.are.same({
        vim.fn.exepath("sh"), "/s", "/c", "echo ok",
      }, command)
    end)
  end

  it("streams every ImageMagick invocation through stdin and stdout", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local magick = root .. "/magick"
    assert(fs.write_all(magick, "placeholder\n", "w"))
    assert(vim.uv.fs_chmod(magick, 493))
    local old_path = vim.env.PATH
    vim.env.PATH = root .. ":" .. old_path

    local png = "\137PNG\r\n\26\ninjected"
    local converted = "\137PNG\r\n\26\nconverted"
    local calls = {}
    local run = function(spec, opts)
      local command = spec.argv
      calls[#calls + 1] = { command = command, spec = spec, opts = opts }
      if command[2] == "identify" then
        return process_result({
          code = 0,
          signal = 0,
          stdout = assert(opts.input).chunks[1] == png and "3000 1000" or "2000 667",
          stderr = "",
          output = assert(opts.input).chunks[1] == png and "3000 1000" or "2000 667",
        })
      end
      return process_result({
        code = 0,
        signal = 0,
        stdout = converted,
        stderr = "",
        output = converted,
      })
    end
    local result = execute(require("neoagent.tools.read_file").new(), {
      path = "image.png",
    }, ctx(workspace, nil, {
      fs = {
        read = function(path)
          assert.are.equal(root .. "/image.png", path)
          return png
        end,
      },
      run = run,
    }))
    vim.env.PATH = old_path

    assert.are.equal(converted, attachments.read(assert(result.content[2])))
    assert.matches("Resized from 3000x1000 to 2000x667", (assert(assert(result.content[1]).text)))
    assert.are.equal(3, #calls)
    for _, call in ipairs(calls) do
      assert.are.equal("magick", call.command[1])
      assert.is_truthy(call.command[#call.command]:find(":-", 1, true))
      assert.is_truthy(call.opts.input)
      assert.are.equal(30000, call.spec.timeout_ms)
      assert.is_not_nil(call.opts.capture)
      local command = table.concat(call.command, " ")
      assert.matches("%-limit memory 128MiB", command)
      assert.matches("%-limit map 256MiB", command)
      assert.matches("%-limit disk 0", command)
      assert.matches("%-limit area 40000000", command)
    end
  end)

  it("returns the on-demand Neoagent extensibility guide", function()
    local tool = require("neoagent.tools.read_agent_documentation").new()
    assert.matches("Use this only when the user asks about Neoagent", tool.description)
    assert.are.same({}, tool.input_schema.properties)
    local original = vim.env.MYVIMRC
    local init = vim.fn.tempname() .. "/init.lua"
    vim.env.MYVIMRC = init
    local result = execute(tool, {}, nil)
    vim.env.MYVIMRC = original
    local text = assert(result.content[1]).text
    assert.matches("# Neoagent API map", (assert(text)))
    assert.matches("neoagent%-agent%-api", (assert(text)))
    assert.matches("Agent options use decorate_tool", (assert(text)))
    assert.matches("chat%.run and chat%.continue accept execute_tool", (assert(text)))
    assert.matches("neoagent%-sandbox", (assert(text)))
    assert.matches("architecture.md", (assert(text)))
    assert.is_truthy((assert(text):find("Active Neovim configuration: " .. init, 1, true)))
    local root = assert(text):match("Plugin root: ([^\n]+)")
    assert.is_truthy(root and vim.uv.fs_stat(root .. "/lua/neoagent/agent.lua"))
    local help = table.concat(vim.fn.readfile(assert(root) .. "/doc/neoagent.txt"), "\n")
    for tag in assert(text):gmatch("[ ,](neoagent%-[%a%-]+)") do
      assert.is_truthy(help:find("*" .. tag .. "*", 1, true), tag)
    end

    vim.env.MYVIMRC = nil
    text = assert(execute(tool, {}, nil).content[1]).text
    vim.env.MYVIMRC = original
    assert.is_truthy((assert(text):find(vim.fn.stdpath("config") .. "/init.lua", 1, true)))
  end)

  it("writes and reads disk without consulting buffers", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local write = require("neoagent.tools.write_file")
    local read = require("neoagent.tools.read_file")
    assert.has_error(function()
      execute(write.new(), { path = "missing-context.txt", content = "" })
    end, "Tool requires a workspace in ctx.context.workspace")
    local workspace_only = ctx(workspace)
    assert(workspace_only.context).files = nil
    local result = execute(write.new(), {
      path = "workspace-only.txt",
      content = "no attachment store",
    }, workspace_only)
    assert.matches("Successfully wrote", result_text(result))
    result = execute(read.new(), { path = "workspace-only.txt", offset = 1 }, workspace_only)
    assert.are.equal("no attachment store", result_text(result))
    assert(fs.write_all(root .. "/image.png", "\137PNG\r\n\26\nraw"))
    assert.has_error(function()
      execute(read.new(), { path = "image.png", offset = 1 }, workspace_only)
    end, "Tool image result requires a writable attachment store")
    result = execute(write.new(), { path = "nested/file.txt", content = "one\ntwo\nthree" }, ctx(workspace))
    assert.matches("Successfully wrote 13 bytes", (assert(assert(result.content[1]).text)))
    result = execute(read.new(), { path = "nested/file.txt", offset = 2, limit = 1 }, ctx(workspace))
    assert.matches("two", (assert(assert(result.content[1]).text)))
    assert.matches("offset=3", (assert(assert(result.content[1]).text)))
  end)

  it("validates and bounds text reads", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local read = require("neoagent.tools.read_file")
    assert.has_error(function() execute(read.new(), { path = "" }, ctx(workspace)) end)
    assert.has_error(function() execute(read.new(), { path = "missing" }, {}) end)
    assert.has_error(function() execute(read.new(), { path = "missing" }, ctx(workspace)) end)
    assert.has_error(function() execute(read.new(), { path = "missing", offset = 0 }, ctx(workspace)) end)
    assert.has_error(function() execute(read.new(), { path = "missing", limit = 1.5 }, ctx(workspace)) end)

    assert(fs.write_all(root .. "/short.txt", "one\ntwo", "w"))
    assert.are.equal("one\ntwo", assert(execute(read.new(), { path = "short.txt" }, ctx(workspace)).content[1]).text)
    assert.has_error(function() execute(read.new(), { path = "short.txt", offset = 3 }, ctx(workspace)) end)
    assert.has_error(function() execute(read.new(), { path = "." }, ctx(workspace)) end)

    assert(fs.write_all(root .. "/wide.txt", string.rep("x", 51 * 1024), "w"))
    local wide = execute(read.new(), { path = "wide.txt" }, ctx(workspace))
    assert.matches("exceeds 50.0KB limit", (assert(assert(wide.content[1]).text)))

    local lines = {}
    for index = 1, 2001 do lines[index] = "line " .. index end
    assert(fs.write_all(root .. "/long.txt", table.concat(lines, "\n"), "w"))
    local long = execute(read.new(), { path = "long.txt" }, ctx(workspace))
    assert.matches("Showing lines 1%-2000 of 2001", (assert(assert(long.content[1]).text)))
    assert.matches("offset=2001", (assert(assert(long.content[1]).text)))
  end)

  it("gives Pi an oversized-line recovery hint independent of command Tool names", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    assert(fs.write_all(root .. "/wide.txt", string.rep("x", 60 * 1024)))
    local tool = require("neoagent.tools.pi.read").new()
    local result = execute(tool, { path = "wide.txt" }, ctx(workspace))
    assert.are.equal("read", tool.name)
    assert.matches("Use a command Tool to inspect it in chunks", assert(assert(result.content[1]).text), 1, true)
  end)

  it("streams text reads without loading the complete file", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local chunks = { "zero\none", "\ntwo\nthree" }
    local streamed = 0
    local result = execute(require("neoagent.tools.read_file").new(), {
      path = "streamed.txt", offset = 2, limit = 2,
    }, ctx(workspace, nil, {
      fs = {
        read = function() error("complete file read was used") end,
        read_chunks = function(path, on_chunk)
          assert.are.equal(root .. "/streamed.txt", path)
          local offset = 0
          for _, chunk in ipairs(chunks) do
            streamed = streamed + 1
            on_chunk(chunk, offset)
            offset = offset + #chunk
          end
          return true
        end,
      },
    }))

    assert.are.equal(2, streamed)
    assert.matches("^one\ntwo", (assert(assert(result.content[1]).text)))
    assert.matches("1 more lines in file", (assert(assert(result.content[1]).text)))
    assert.matches("offset=4", (assert(assert(result.content[1]).text)))
  end)

  it("stores supported image snapshots when ImageMagick is absent", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local png = "\137PNG\r\n\26\nraw"
    assert(fs.write_all(root .. "/image.png", png, "w"))
    local old_path = vim.env.PATH
    vim.env.PATH = "/nonexistent"
    local result = execute(require("neoagent.tools.read_file").new(), { path = "image.png" }, ctx(workspace))
    vim.env.PATH = old_path
    assert.are.equal("image/png", assert(result.content[2]).mime_type)
    assert(vim.uv.fs_unlink(root .. "/image.png"))
    assert.are.equal(png, attachments.read(assert(result.content[2])))
    assert.matches("unavailable", (assert(assert(result.content[1]).text)))
  end)

  for _, filename in ipairs({ "ordinary.png", "line\nbreak.png", "tab\tname.png" }) do
    it("commits image tool results for the POSIX filename " .. vim.inspect(filename), function()
      if jit.os == "Windows" then return end
      local root, workspace = fixture()
      roots[#roots + 1] = root
      local png = vim.base64.decode("iVBORw0KGgoAAAANSUhEUgAAACAAAAAQCAIAAAD4YuoOAAAAIklEQVR4nGP4z8BAEiJR+X9SlY9aMGrBqAWjFoxaMCAWAABQpv4QX+h4RQAAAABJRU5ErkJggg==")
      assert(fs.write_all(root .. "/" .. filename, png))
      local fake = require("tests.helpers.fake_model")
      local model = fake.new({
        { result = fake.assistant({ { type = "toolCall", id = "read-1", name = "read_file",
          arguments = { path = filename } } }, "toolUse") },
        { result = fake.assistant({ { type = "text", text = "Finished." } }) },
      })
      local session = assert(require("neoagent.session").new({ files = attachments.files }))
      local run = require("neoagent.chat").run(session, "Inspect the image.", {
        model = model, tools = { require("neoagent.tools.read_file").new() },
        context = { files = session:files(), workspace = workspace },
      })
      if not vim.wait(5000, function() return run:is_done() end) then
        run:cancel()
        error("Image tool did not settle")
      end
      assert.is_true(assert(run:result()).ok)
      local result = assert(session:messages()[3])
      assert(result.role == "toolResult")
      assert.is_false(result.isError, vim.inspect(result.content))
      local image = assert(result.content[2])
      assert(image.type == "image")
      if filename == "ordinary.png" then assert.are.equal(filename, image.filename)
      else assert.is_nil(image.filename) end
      assert.is_not_nil((session:files().inspect(image.file_id)))
    end)
  end

  for _, suffix in ipairs({ "x.png", "xx.png" }) do
    local filename = string.rep("界", 169) .. suffix
    it("commits image tool results with a " .. #filename .. "-byte display filename", function()
      local root, workspace = fixture()
      roots[#roots + 1] = root
      local png = vim.base64.decode("iVBORw0KGgoAAAANSUhEUgAAACAAAAAQCAIAAAD4YuoOAAAAIklEQVR4nGP4z8BAEiJR+X9SlY9aMGrBqAWjFoxaMCAWAABQpv4QX+h4RQAAAABJRU5ErkJggg==")
      local fake = require("tests.helpers.fake_model")
      local model = fake.new({
        { result = fake.assistant({ { type = "toolCall", id = "read-1", name = "read_file",
          arguments = { path = filename } } }, "toolUse") },
        { result = fake.assistant({ { type = "text", text = "Finished." } }) },
      })
      local session = assert(require("neoagent.session").new({ files = attachments.files }))
      local capabilities = ctx(workspace, nil, { fs = {
        read_chunks = function(path, consume)
          assert.are.equal(workspace:resolve(filename), path)
          consume(png, 0)
          return true
        end,
      } })
      local run = require("neoagent.chat").run(session, "Inspect the image.", {
        model = model, tools = { require("neoagent.tools.read_file").new() },
        execute_tool = function(tool, arguments, execution)
          local tool_context = {
            model = execution.model, run = execution.run, execute_tool = execution.execute_tool,
            call = execution.call, on_update = execution.on_update,
            context = capabilities.context,
          }
          return execute_with(
            tool,
            arguments,
            tool_context,
            assert(capabilities.dependencies)
          )
        end,
      })
      if not vim.wait(5000, function() return run:is_done() end) then
        run:cancel()
        assert(vim.wait(1000, function() return run:is_done() end))
        error("Image tool did not settle")
      end
      assert.is_true(assert(run:result()).ok)
      local result = assert(session:messages()[3])
      assert(result.role == "toolResult")
      assert.is_false(result.isError, vim.inspect(result.content))
      local image = assert(result.content[2])
      assert(image.type == "image")
      if suffix == "x.png" then assert.are.equal(filename, image.filename)
      else assert.is_nil(image.filename) end
      assert.are.equal(image.bytes, #attachments.read(image))
      assert.are.same(result, assert(model.requests[2]).messages[3])
    end)
  end

  it("detects every supported image signature", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local cases = {
      { name = "photo.jpg", data = "\255\216\255" .. string.rep("x", 9), mime = "image/jpeg" },
      { name = "animation.gif", data = "GIF89a" .. string.rep("x", 6), mime = "image/gif" },
      { name = "bitmap.bmp", data = "BM" .. string.rep("x", 10), mime = "image/bmp" },
      { name = "picture.webp", data = "RIFF1234WEBP", mime = "image/webp" },
    }
    local old_path = vim.env.PATH
    vim.env.PATH = "/nonexistent"
    for _, case in ipairs(cases) do
      assert(fs.write_all(root .. "/" .. case.name, case.data, "w"))
      local result = execute(require("neoagent.tools.read_file").new(),
        { path = case.name }, ctx(workspace))
      assert.are.equal(case.mime, assert(result.content[2]).mime_type)
      assert.are.equal(case.data, attachments.read(assert(result.content[2])))
    end
    vim.env.PATH = old_path
  end)

  it("reports fallback read failures and ImageMagick timeouts", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local read = require("neoagent.tools.read_file")
    local read_ok, read_err = pcall(execute, read.new(), { path = "missing.txt" },
      ctx(workspace, nil, { fs = {
        read = function() return nil, "read denied" end,
      } }))
    assert.is_false(read_ok)
    assert.matches("read denied", tostring(read_err))

    local png = "\137PNG\r\n\26\nraw"
    assert(fs.write_all(root .. "/image.png", png, "w"))
    local magick = root .. "/magick"
    assert(fs.write_all(magick, "placeholder\n", "w"))
    assert(vim.uv.fs_chmod(magick, 493))
    local old_path = vim.env.PATH
    vim.env.PATH = root
    local process_ok, process_err = pcall(execute, read.new(), { path = "image.png" },
      ctx(workspace, nil, { run = function()
        return process_result({ code = 0, timed_out = true })
      end }))
    vim.env.PATH = old_path
    assert.is_false(process_ok)
    assert.matches("ImageMagick timed out", tostring(process_err))
  end)

  it("fails image ingestion when managed storage cannot publish the snapshot", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local png = "\137PNG\r\n\26\nraw"
    assert(fs.write_all(root .. "/image.png", png, "w"))
    local context = ctx(workspace)
    local puts = 0
    attachments.files.put = function()
      puts = puts + 1
      return nil, require("neoagent.files").error("synthetic publication failure")
    end
    local old_path = vim.env.PATH
    vim.env.PATH = "/nonexistent"
    local ok, err = pcall(execute, require("neoagent.tools.read_file").new(), { path = "image.png" }, context)
    vim.env.PATH = old_path
    assert.is_false(ok)
    assert.matches("synthetic publication failure", tostring(err))
    assert.are.equal(1, puts)
  end)

  it("bounds image input and fallback payloads", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local png = "\137PNG\r\n\26\n" .. string.rep("x", 16)
    assert(fs.write_all(root .. "/image.png", png, "w"))
    local read = require("neoagent.tools.read_file")

    local ok, err = pcall(execute,
      read.new({ max_image_input_bytes = 12 }),
      { path = "image.png" }, ctx(workspace))
    assert.is_false(ok)
    assert.matches("image input exceeds 12 bytes", tostring(err))

    local short_png = "\137PNG\r\n\26\nraw"
    assert(fs.write_all(root .. "/short.png", short_png, "w"))
    ok, err = pcall(execute,
      read.new({ max_image_input_bytes = 10 }),
      { path = "short.png" }, ctx(workspace))
    assert.is_false(ok)
    assert.matches("image input exceeds 10 bytes", tostring(err))

    local old_path = vim.env.PATH
    vim.env.PATH = root
    ok, err = pcall(execute,
      read.new({ max_image_output_bytes = 16 }),
      { path = "image.png" }, ctx(workspace))
    assert.is_false(ok)
    assert.matches("image output exceeds 16 bytes", tostring(err))

    local magick = root .. "/magick"
    assert(fs.write_all(magick, "placeholder\n", "w"))
    assert(vim.uv.fs_chmod(magick, 493))
    ok, err = pcall(execute,
      read.new({ max_image_output_bytes = 16 }),
      { path = "image.png" }, ctx(workspace, nil, {
        run = function(spec)
          local argv = spec.argv
          if argv[2] == "identify" then
            return process_result({ code = 0, stdout = "10 10", stderr = "" })
          end
          return process_result({ code = 2, stdout = "", stderr = "failed" })
        end,
      }))
    vim.env.PATH = old_path
    assert.is_false(ok)
    assert.matches("image output exceeds 16 bytes", tostring(err))
  end)

  it("rejects image output budgets above the artifact transport limit", function()
    local maximum = require("neoagent.tools.limits").MAX_ARTIFACT_BYTES
    assert.has_no_error(function()
      require("neoagent.tools.read_file").new({ max_image_output_bytes = maximum })
    end)
    assert.error_matches(function()
      require("neoagent.tools.read_file").new({ max_image_output_bytes = maximum + 1 })
    end, "max_image_output_bytes must not exceed")
  end)

  it("rejects excessive image dimensions and converted payloads", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local png = "\137PNG\r\n\26\nraw"
    assert(fs.write_all(root .. "/image.png", png, "w"))
    local read = require("neoagent.tools.read_file")
    local magick = root .. "/magick"
    assert(fs.write_all(magick, "placeholder\n", "w"))
    assert(vim.uv.fs_chmod(magick, 493))
    local old_path = vim.env.PATH
    vim.env.PATH = root .. ":" .. old_path
    ---@type Neoagent.SubprocessRunOptions?
    local seen_options
    ---@type Neoagent.SubprocessSpec?
    local seen_spec
    local identify_output = "100 100"
    local identify_code = 0
    local capability = {
      run = function(spec, opts)
        local argv = spec.argv
        seen_options = opts
        seen_spec = spec
        if argv[2] == "identify" then
          return process_result({
            code = identify_code,
            signal = 0,
            stdout = identify_output,
            stderr = identify_code == 0 and "" or "identify failed",
          })
        end
        return process_result({ code = 0, signal = 0, stdout = string.rep("x", 20), stderr = "" })
      end,
    }

    local pixel_ok, pixel_err = pcall(execute,
      read.new({ max_image_pixels = 9999 }),
      { path = "image.png" }, ctx(workspace, nil, capability))
    local payload_ok, payload_err = pcall(execute,
      read.new({ max_image_output_bytes = 8 }),
      { path = "image.png" }, ctx(workspace, nil, capability))
    identify_output = "invalid"
    local inspect_ok, inspect_err = pcall(execute, read.new(),
      { path = "image.png" }, ctx(workspace, nil, capability))
    identify_code = 2
    local identify_ok, identify_err = pcall(execute, read.new(),
      { path = "image.png" }, ctx(workspace, nil, capability))
    vim.env.PATH = old_path

    assert.is_false(pixel_ok)
    assert.matches("image dimensions exceed 9999 pixels", tostring(pixel_err))
    assert.are.equal(30000, assert(seen_spec).timeout_ms)
    assert.is_not_nil(assert(seen_options).capture)
    assert.is_false(payload_ok)
    assert.matches("image output exceeds 8 bytes", tostring(payload_err))
    assert.is_false(inspect_ok)
    assert.matches("could not inspect image dimensions", tostring(inspect_err))
    assert.is_false(identify_ok)
    assert.matches("identify failed", tostring(identify_err))
  end)

  it("resizes images with ImageMagick and falls back on conversion failure", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local png = "\137PNG\r\n\26\nraw"
    assert(fs.write_all(root .. "/image.png", png, "w"))
    local magick = root .. "/magick"
    assert(fs.write_all(magick, table.concat({
      "#!" .. shebang_shell(),
      'if [ "$1" = identify ]; then',
      "  input=$(cat)",
      "  case \"$input\" in *converted*) printf '2000 667' ;; *) printf '3000 1000' ;; esac",
      "  exit 0",
      "fi",
      "printf converted",
      "cat",
    }, "\n"), "w"))
    assert(vim.uv.fs_chmod(magick, 493))
    local old_path = vim.env.PATH
    vim.env.PATH = root .. ":" .. old_path
    local result = execute(require("neoagent.tools.read_file").new(), { path = "image.png" }, ctx(workspace))
    assert.matches("Resized from 3000x1000 to 2000x667", (assert(assert(result.content[1]).text)))
    assert.are.equal("converted" .. png, attachments.read(assert(result.content[2])))

    assert(fs.write_all(magick, table.concat({
      "#!" .. shebang_shell(),
      "if [ \"$1\" = identify ]; then printf '3000 1000'; exit 0; fi",
      "printf failure >&2",
      "exit 2",
    }, "\n"), "w"))
    assert(vim.uv.fs_chmod(magick, 493))
    result = execute(require("neoagent.tools.read_file").new(), { path = "image.png" }, ctx(workspace))
    vim.env.PATH = old_path
    assert.matches("resize failed", (assert(assert(result.content[1]).text)))
    assert.are.equal(png, attachments.read(assert(result.content[2])))
  end)

  it("re-encodes oversized images as bounded JPEG payloads by default", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local png = "\137PNG\r\n\26\nraw"
    assert(fs.write_all(root .. "/image.png", png, "w"))
    local magick = root .. "/magick"
    assert(fs.write_all(magick, table.concat({
      "#!" .. shebang_shell(),
      'if [ "$1" = identify ]; then',
      "  input=$(cat)",
      "  case \"$input\" in *bounded*) printf '1600 1600' ;; *) printf '3000 3000' ;; esac",
      "  exit 0",
      "fi",
      'case " $* " in',
      "  *' -quality '*) printf 'bounded jpeg' ;;",
      "  *) dd if=/dev/zero bs=3600000 count=1 2>/dev/null ;;",
      "esac",
    }, "\n"), "w"))
    assert(vim.uv.fs_chmod(magick, 493))
    local old_path = vim.env.PATH
    vim.env.PATH = root .. ":" .. old_path
    local result = execute(require("neoagent.tools.read_file").new(), { path = "image.png" }, ctx(workspace))
    vim.env.PATH = old_path

    assert.are.equal("image/jpeg", assert(result.content[2]).mime_type)
    assert.are.equal("bounded jpeg", attachments.read(assert(result.content[2])))
    assert.matches("Resized from 3000x3000 to 1600x1600", (assert(assert(result.content[1]).text)))
  end)

  it("applies exact and tolerant edits while preserving BOM and CRLF", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local path = root .. "/edit.txt"
    assert(fs.write_all(path, "\239\187\191one  \r\nsmart \226\128\156quote\226\128\157\r\nlast\r\n", "w"))
    local result = execute(require("neoagent.tools.edit_file").new(), {
      path = "edit.txt",
      edits = {
        { oldText = "one", newText = "ONE" },
        { oldText = 'smart "quote"', newText = "smart quote" },
      },
    }, ctx(workspace))
    local changed = assert(fs.read(path))
    assert.are.equal("\239\187\191", changed:sub(1, 3))
    assert.matches("ONE  \r\nsmart quote\r\nlast", changed)
    assert.is_nil((changed:gsub("\r\n", ""):find("\n", 1, true)))
    assert.is_true(#assert(result.details).patch > 0)
  end)

  it("rejects oversized edit input before changing the file", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local path = root .. "/large.txt"
    local limits = require("neoagent.tools.limits")
    local previous = limits.MAX_EDIT_INPUT_BYTES
    local original = "old\n" .. string.rep("x", 1021)
    assert(fs.write_all(path, original))
    limits.MAX_EDIT_INPUT_BYTES = 1024
    local ok, failure = pcall(execute, require("neoagent.tools.edit_file").new(), {
      path = "large.txt", edits = { { oldText = "old", newText = "new" } },
    }, ctx(workspace))
    limits.MAX_EDIT_INPUT_BYTES = previous
    assert.is_false(ok)
    assert.matches("exceeds 1024 bytes", tostring(failure), 1, true)
    assert.are.equal(original, fs.read(path))
  end)

  it("bounds edit patches before replacing very long lines", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local path = root .. "/large.txt"
    local original = string.rep("a", 265000)
      .. "OLD_MARKER"
      .. string.rep("b", 265000)
      .. "\n"
    assert(fs.write_all(path, original, "w"))

    local result = execute(require("neoagent.tools.edit_file").new(), {
      path = "large.txt",
      edits = { { oldText = "OLD_MARKER", newText = "NEW_MARKER" } },
    }, ctx(workspace))

    local details = assert(result.details)
    assert.is_true(details.patch_truncated)
    assert.is_true(details.patch_bytes > 1024 * 1024)
    assert.is_true(#details.patch <= 256 * 1024)
    assert.matches("NEW_MARKER", assert(fs.read(path)), 1, true)
    local presentation = assert(require("neoagent.tools.edit_file").new().render({
      state = "success", arguments = { path = "large.txt" }, result = result,
    }))
    assert.are.equal("edit", presentation.kind)
    ---@cast presentation Neoagent.ToolEditPresentation
    assert.are.same({}, presentation.rows)
    assert.are.equal(1, presentation.added)
    assert.are.equal(1, presentation.removed)
    assert.is_true(presentation.truncated)
  end)

  it("keeps complete edit counts when a many-line patch fits the byte limit", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local path = root .. "/many-lines.txt"
    local old, new = {}, {}
    for index = 1, 1500 do
      old[index] = "old line " .. index
      new[index] = "new line " .. index
    end
    local original = table.concat(old, "\n") .. "\n"
    local replacement = table.concat(new, "\n") .. "\n"
    assert(fs.write_all(path, original, "w"))

    local result = execute(require("neoagent.tools.edit_file").new(), {
      path = "many-lines.txt",
      edits = { { oldText = original, newText = replacement } },
    }, ctx(workspace))

    local details = assert(result.details)
    assert.is_nil(details.patch_truncated)
    assert.are.equal(1500, details.added_lines)
    assert.are.equal(1500, details.removed_lines)
    local presentation = assert(require("neoagent.tools.edit_file").new().render({
      state = "success",
      arguments = { path = "many-lines.txt" },
      result = result,
    }))
    assert.are.equal("edit", presentation.kind)
    ---@cast presentation Neoagent.ToolEditPresentation
    assert.are.equal(1500, presentation.added)
    assert.are.equal(1500, presentation.removed)
    assert.is_false(presentation.truncated)
    assert.are.equal(replacement, assert(fs.read(path)))
  end)

  it("preserves original bytes outside fuzzy edit spans", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local cases = {
      {
        before = "keep “exact”  \nchange “this”\n",
        edits = { { oldText = 'change "this"', newText = "replacement" } },
        after = "keep “exact”  \nreplacement\n",
      },
      {
        before = "const text = “hello”; // keep “comment”  \n",
        edits = { { oldText = "“hello” ", newText = "“world”" } },
        after = "const text = “world”; // keep “comment”  \n",
      },
      {
        before = "“keep” first  \n  “second”\nlast “keep”  \n",
        edits = {
          { oldText = 'first\n  "second"', newText = "joined" },
          { oldText = "last", newText = "LAST" },
        },
        after = "“keep” joined\nLAST “keep”  \n",
      },
      {
        before = 'pick "one"\npick “one”\nchange “this”\n',
        edits = {
          { oldText = 'pick "one"', newText = "picked" },
          { oldText = 'change "this"', newText = "changed" },
        },
        after = "picked\npick “one”\nchanged\n",
      },
      {
        before = "keep 😀\n“start”\n\nwith\194\160space — end  ",
        edits = {
          { oldText = '"start"', newText = "start" },
          { oldText = "with space - end", newText = "finish" },
        },
        after = "keep 😀\nstart\n\nfinish  ",
      },
    }
    for _, case in ipairs(cases) do
      local path = root .. "/edit.txt"
      assert(fs.write_all(path, case.before, "w"))
      execute(require("neoagent.tools.edit_file").new(), {
        path = "edit.txt", edits = case.edits,
      }, ctx(workspace))
      assert.are.equal(case.after, assert(fs.read(path)))
    end
  end)

  it("rejects empty fuzzy needles and overlapping original edit spans", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local path = root .. "/edit.txt"
    local before = "“one”  \ntwo"
    assert(fs.write_all(path, before, "w"))
    for _, edits in ipairs({
      { { oldText = "\t", newText = "insert" } },
      { { oldText = '"one"\ntwo', newText = "joined" }, { oldText = "two", newText = "TWO" } },
    }) do
      assert.has_error(function()
        execute(require("neoagent.tools.edit_file").new(), { path = "edit.txt", edits = edits }, ctx(workspace))
      end)
      assert.are.equal(before, assert(fs.read(path)))
    end
  end)

  it("rejects overlapping occurrences of an edit without changing the file", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    for _, case in ipairs({ { "aaa", "aa" }, { "ababa", "aba" } }) do
      local path = root .. "/edit.txt"
      assert(fs.write_all(path, case[1], "w"))
      assert.error_matches(function()
        execute(require("neoagent.tools.edit_file").new(), {
          path = "edit.txt", edits = { { oldText = case[2], newText = "X" } },
        }, ctx(workspace))
      end, "Each oldText must be unique")
      assert.are.equal(case[1], assert(fs.read(path)))
    end
  end)

  it("atomically replaces user files under a regular-file policy", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local write = require("neoagent.tools.write_file")
    local edit = require("neoagent.tools.edit_file")
    local existing = root .. "/existing.txt"
    local edited = root .. "/edited.txt"
    assert(fs.write_all(existing, "old", "w", 420))
    assert(fs.write_all(edited, "before", "w", 420))
    assert(vim.uv.fs_chmod(existing, 384))
    assert(vim.uv.fs_chmod(edited, 416))

    execute(write.new(), { path = "existing.txt", content = "new" }, ctx(workspace))
    execute(edit.new(), {
      path = "edited.txt",
      edits = { { oldText = "before", newText = "after" } },
    }, ctx(workspace))

    assert.are.equal("new", assert(fs.read(existing)))
    assert.are.equal("after", assert(fs.read(edited)))
    assert.are.equal(384, bit.band(assert(vim.uv.fs_stat(existing)).mode, 511))
    assert.are.equal(416, bit.band(assert(vim.uv.fs_stat(edited)).mode, 511))

    execute(write.new(), { path = "created.txt", content = "created" }, ctx(workspace))
    local created = root .. "/created.txt"
    local created_mode = bit.band(assert(vim.uv.fs_stat(created)).mode, 511)
    assert.are.equal(384, bit.band(created_mode, 384))
    assert.are.equal(0, bit.band(created_mode, bit.bnot(420)))

    local link = root .. "/link.txt"
    assert(vim.uv.fs_symlink(existing, link))
    assert.error_matches(function()
      execute(write.new(), { path = "link.txt", content = "blocked" }, ctx(workspace))
    end, "symbolic link")
    assert.are.equal("new", assert(fs.read(existing)))

    local original_rename = vim.uv.fs_rename
    vim.uv.fs_rename = function() return nil, "rename failed" end
    local replaced, replace_err = pcall(execute, write.new(), {
      path = "existing.txt", content = "blocked",
    }, ctx(workspace))
    vim.uv.fs_rename = original_rename
    assert.is_false(replaced)
    assert.matches("rename failed", tostring(replace_err))
    assert.are.equal("new", assert(fs.read(existing)))
    assert.are.same({}, vim.fn.glob(existing .. ".*.tmp", false, true))
  end)

  it("rejects write paths containing NUL without changing existing bytes", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local path = root .. "/victim.txt"
    assert(fs.write_all(path, "preserve write bytes", "w"))

    local ok, err = pcall(execute, require("neoagent.tools.write_file").new(), {
      path = "victim.txt\0suffix",
      content = "replacement",
    }, ctx(workspace))

    assert.is_false(ok)
    assert.matches("NUL", tostring(err), 1, true)
    assert.are.equal("preserve write bytes", assert(fs.read(path)))
  end)

  it("rejects oversized paths before local file mutations", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local path = root .. "/existing.txt"
    assert(fs.write_all(path, "original bytes"))
    local oversized = string.rep("./", 600000) .. "existing.txt"
    for _, invocation in ipairs({
      { tool = require("neoagent.tools.write_file").new(), arguments = { path = oversized, content = "changed" } },
      { tool = require("neoagent.tools.edit_file").new(), arguments = {
        path = oversized, edits = { { oldText = "original", newText = "changed" } },
      } },
    }) do
      local ok, err = pcall(execute, invocation.tool, invocation.arguments, ctx(workspace))
      assert.is_false(ok, "oversized path must fail before changing the target")
      assert.matches("path must not exceed", tostring(err), 1, true)
      assert.are.equal("original bytes", assert(fs.read(path)))
    end
  end)

  it("applies the aggregate Tool request budget to local file mutations", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local oversized = string.rep("x", require("neoagent.tools.limits").MAX_INPUT_BYTES + 1)
    local dependencies = ctx(workspace, nil, {
      fs = {
        mkdirp = function() return true end,
        atomic_replace = function() return true end,
        read = function() return oversized end,
      },
    })

    for _, invocation in ipairs({
      {
        tool = require("neoagent.tools.write_file").new(),
        arguments = { path = "large.txt", content = oversized },
      },
      {
        tool = require("neoagent.tools.edit_file").new(),
        arguments = {
          path = "large.txt",
          edits = { { oldText = oversized, newText = "replacement" } },
        },
      },
    }) do
      local ok, err = pcall(execute, invocation.tool, invocation.arguments, dependencies)
      assert.is_false(ok)
      assert.matches("aggregate request limit", tostring(err), 1, true)
    end
  end)

  it("rejects edit paths containing NUL without changing existing bytes", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local path = root .. "/victim.txt"
    assert(fs.write_all(path, "preserve edit bytes", "w"))

    local ok, err = pcall(execute, require("neoagent.tools.edit_file").new(), {
      path = "victim.txt\0suffix",
      edits = { { oldText = "preserve", newText = "replace" } },
    }, ctx(workspace))

    assert.is_false(ok)
    assert.matches("NUL", tostring(err), 1, true)
    assert.are.equal("preserve edit bytes", assert(fs.read(path)))
  end)

  it("rejects duplicate, overlapping, and no-op edits", function()
    local edit = require("neoagent.tools.edit_file")
    assert.has_error(function() edit.apply("one", { { old_text = "missing", new_text = "two" } }, "f") end)
    assert.has_error(function() edit.apply("one", { { old_text = "", new_text = "two" } }, "f") end)
    assert.has_error(function() edit.apply("x x", { { old_text = "x", new_text = "y" } }, "f") end)
    assert.has_error(function()
      edit.apply("abcdef", {
        { old_text = "abc", new_text = "x" }, { old_text = "bc", new_text = "y" },
      }, "f")
    end)
    assert.has_error(function() edit.apply("x", { { old_text = "x", new_text = "x" } }, "f") end)

    local root, workspace = fixture()
    roots[#roots + 1] = root
    assert.has_error(function()
      execute(edit.new(), { path = "missing", edits = {} }, ctx(workspace))
    end)
    assert.has_error(function()
      execute(edit.new(), {
        path = "missing",
        edits = { { oldText = 1, newText = "replacement" } },
      }, ctx(workspace))
    end)
  end)

  it("reports edit reads and replacements and falls back when diffing fails", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local edit = require("neoagent.tools.edit_file")
    assert.error_matches(function()
      execute(edit.new(), {
        path = "missing", edits = { { oldText = "one", newText = "two" } },
      }, ctx(workspace, nil, {
        fs = { read = function() return nil, "read denied" end },
      }))
    end, "read denied")
    assert.error_matches(function()
      execute(edit.new(), {
        path = "file", edits = { { oldText = "one", newText = "two" } },
      }, ctx(workspace, nil, {
        fs = {
          read = function() return "one" end,
          atomic_replace = function() return nil, "replace denied" end,
        },
      }))
    end, "replace denied")

    assert(fs.write_all(root .. "/fallback.txt", "one", "w"))
    local original_diff = vim.diff
    vim.diff = function() error("diff unavailable") end
    local ok, value = pcall(execute, edit.new(), {
      path = "fallback.txt",
      edits = { { oldText = "one", newText = "two" } },
    }, ctx(workspace))
    vim.diff = original_diff
    assert.is_true(ok, tostring(value))
    assert.are.equal("--- fallback.txt\n+++ fallback.txt",
      assert(value.details).patch)
  end)

  it("runs shell with updates and returns non-zero output as an error result", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local updates = {}
    local result = execute(require("neoagent.tools.shell").new(), {
      command = "printf out; printf err >&2; exit 3",
    }, ctx(workspace, updates))
    assert.is_true(result.isError)
    assert.are.equal(3, assert(result.details).exit_code)
    assert.matches("out", (assert(assert(result.content[1]).text)))
    assert.matches("err", (assert(assert(result.content[1]).text)))
    assert.is_true(#updates >= 1)
  end)

  it("does not publish leading output outside the truncated shell tail", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local leading = "write failed: permission denied\n"
    local full_output = leading .. string.rep("x", 128 * 1024)
    local result = execute(require("neoagent.tools.shell").new(), {
      command = "ignored",
    }, ctx(workspace, nil, {
      fs = {
        create_temp = function() return nil, "spill disabled" end,
      },
      run = function(_, opts)
        emit(opts, full_output)
        return process_result({ code = 1 })
      end,
    }))

    local content = result_text(result)
    assert.are_not.equal("", content)
    assert.is_nil((content:find("permission denied", 1, true)))
    assert.is_nil(assert(result.details).diagnostic_output)
  end)


  it("defaults shell commands to no lifetime timeout and accepts an override", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local timeouts = {}
    local context = ctx(workspace, nil, {
      run = function(spec)
        timeouts[#timeouts + 1] = spec.timeout_ms
        return process_result({ code = 0, signal = 0 })
      end,
    })
    local shell = require("neoagent.tools.shell")

    execute(shell.new(), { command = "default" }, context)
    execute(shell.new(), { command = "override", timeout = 2.5 }, context)
    execute(shell.new(), { command = "immediate", timeout = 0.0001 }, context)

    ---@type integer?
    local unbounded = -1
    execute(shell.new({ default_timeout = false }), { command = "unbounded" },
      ctx(workspace, nil, {
        run = function(spec)
          unbounded = spec.timeout_ms
          return process_result({ code = 0, signal = 0 })
        end,
      }))

    assert.are.same({ 2500, 1 }, timeouts)
    assert.is_nil(unbounded)
  end)

  it("rejects shell defaults beyond the subprocess timeout range", function()
    local shell = require("neoagent.tools.shell")
    for _, timeout in ipairs({ 2147483.648, 30 * 24 * 60 * 60 }) do
      assert.has_error(function()
        shell.new({ default_timeout = timeout })
      end)
    end
  end)

  it("rejects oversized shell request timeouts before calling its execution dependency", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local invoked = false
    local tool = require("neoagent.tools.shell").new()
    local context = ctx(workspace, nil, {
      run = function()
        invoked = true
        return process_result({ code = 0 })
      end,
    })
    assert.has_error(function()
      execute(tool, { command = "ignored", timeout = 2147483.648 }, context)
    end)
    assert.is_false(invoked)
  end)

  it("runs shell commands with the largest supported default and request timeout", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local shell = require("neoagent.tools.shell")
    for _, result in ipairs({
      execute(shell.new({ default_timeout = 2147483.647 }), { command = "printf bounded" }, ctx(workspace)),
      execute(shell.new(), { command = "printf bounded", timeout = 2147483.647 }, ctx(workspace)),
    }) do
      assert.is_false(result.isError)
      assert.are.equal("bounded", result_text(result))
    end
  end)

  it("rejects oversized shell timeouts in prepared worker requests", function()
    local shell = require("neoagent.tools.shell")
    assert.has_error(function()
      shell.validate_request({ argv = { "sh", "-c", "true" }, timeout_ms = 2147483648 })
    end)
    assert.are.equal(2147483647, shell.validate_request({
      argv = { "sh", "-c", "true" }, timeout_ms = 2147483647,
    }).timeout_ms)
  end)

  it("escapes non-text shell bytes in updates and the final result", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local updates = {}
    local result = execute(require("neoagent.tools.shell").new(), {
      command = "ignored",
    }, ctx(workspace, updates, {
      run = function(_, opts)
        emit(opts, "plain\0\27\255\195(tail\n")
        return process_result({ code = 0, signal = 0 })
      end,
    }))

    assert.is_false(result.isError)
    assert.matches("Non%-text output escaped", (assert(assert(result.content[1]).text)))
    assert.matches("plain\\x00\\x1B\\xFF\\xC3%(tail", (assert(assert(result.content[1]).text)))
    assert.is_true(require("neoagent.util").is_valid_utf8(assert(result.content[1]).text))
    assert.is_nil((assert(assert(result.content[1]).text):find("\0", 1, true)))
    assert.is_true(#updates >= 1)
    for _, update in ipairs(updates) do
      assert.is_true(require("neoagent.util").is_valid_utf8(update.content[1].text))
      assert.is_nil(update.content[1].text:find("\0", 1, true))
    end
  end)

  it("preserves a safe ANSI display copy for shell renderers", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local updates = {}
    local ansi = "plain \27[1;31mred\27[0m \27]0;title\7tail\n"
    local result = execute(require("neoagent.tools.shell").new(), {
      command = "ignored",
    }, ctx(workspace, updates, {
      run = function(_, opts)
        emit(opts, ansi)
        return process_result({ code = 2, signal = 0 })
      end,
    }))

    assert.matches("plain \\x1B%[1;31mred\\x1B%[0m", (assert(assert(result.content[1]).text)))
    local result_ansi = assert(result.details).ansi
    assert.is_string(result_ansi)
    ---@cast result_ansi string
    assert.matches("plain \27%[1;31mred\27%[0m \27%]0;title\\x07tail",
      result_ansi)
    assert.matches("Command exited with status 2", result_ansi)
    assert.is_true(#updates >= 1)
    assert.are.equal(result_ansi, updates[#updates].details.ansi)
  end)

  it("bounds expanded non-text output and saves the original bytes", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local truncate = require("neoagent.tools.truncate")
    local max_bytes = truncate.MAX_BYTES
    truncate.MAX_BYTES = 50
    local original = "\27[31m" .. string.rep("\0", 20) .. "\27[0m"
    local ok, result = pcall(execute, require("neoagent.tools.shell").new(), {
      command = "ignored",
    }, ctx(workspace, nil, {
      run = function(_, opts)
        emit(opts, original)
        return process_result({ code = 0, signal = 0 })
      end,
    }))
    truncate.MAX_BYTES = max_bytes

    assert.is_true(ok, tostring(result))
    assert.is_false(result.isError)
    assert.is_true(assert(assert(result.details).truncation).truncated)
    assert.are.equal("bytes", assert(assert(result.details).truncation).truncatedBy)
    local output_path = assert(result.details).output_path
    assert(type(output_path) == "string")
    assert.are.equal(original, assert(fs.read(output_path)))
    assert.is_true(#assert(assert(result.content)[1]).text < 200)
    vim.fn.delete(output_path)
  end)

  it("keeps bounded shell output and saves the complete result", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local result = execute(require("neoagent.tools.shell").new(), {
      command = "i=1; while [ \"$i\" -le 2100 ]; do printf '%s\\n' \"$i\"; i=$((i + 1)); done",
    }, ctx(workspace))
    assert.is_false(result.isError)
    assert.matches("Output truncated", (assert(assert(result.content[1]).text)))
    local output_path = assert(result.details).output_path
    assert(type(output_path) == "string")
    assert.is_not_nil(vim.uv.fs_stat(output_path))
    vim.fn.delete(output_path)
    assert.has_error(function()
      execute(require("neoagent.tools.shell").new(), { command = "true", timeout = 0 }, ctx(workspace))
    end)
    assert.has_error(function()
      execute(require("neoagent.tools.shell").new(), {
        command = "true", timeout = math.huge,
      }, ctx(workspace))
    end)
  end)

  it("spills shell output incrementally through the injected filesystem", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local spill_path = root .. "/full.log"
    local files = {}
    local writes = {}
    local injected_fs = {
      create_temp = function(prefix)
        assert.are.equal("neoagent-shell-", prefix)
        return spill_path
      end,
      write_all = function(path, data, flags, mode)
        writes[#writes + 1] = { path = path, data = data, flags = flags, mode = mode }
        files[path] = flags == "a" and (files[path] or "") .. data or data
        return true
      end,
    }
    local expected = {}
    local injected_run = function(_, opts)
      assert.is_false(opts.capture)
      for index = 1, 2101 do
        local chunk = tostring(index) .. "\n"
        expected[#expected + 1] = chunk
        emit(opts, chunk)
      end
      return process_result({
        code = 0,
        signal = 0,
        stdout = "",
        stderr = "",
        output = "",
        timed_out = false,
      })
    end
    local result = execute(require("neoagent.tools.shell").new(), {
      command = "ignored",
    }, ctx(workspace, nil, {
      fs = injected_fs,
      run = injected_run,
    }))

    assert.is_false(result.isError)
    assert.are.equal(spill_path, assert(result.details).output_path)
    assert.are.equal(table.concat(expected), files[spill_path])
    assert.are.equal("w", writes[1].flags)
    assert.are.equal(384, writes[1].mode)
    assert.is_true(#writes > 1)
    for index = 2, #writes do
      assert.are.equal("a", writes[index].flags)
    end
  end)

  it("keeps a bounded shell tail when spill creation or writing fails", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    for _, failure in ipairs({ "create failed", "write failed" }) do
      local injected_fs = {
        create_temp = function()
          if failure == "create failed" then return nil, failure end
          return root .. "/partial.log"
        end,
        write_all = function() return nil, failure end,
      }
      local injected_run = function(_, opts)
        assert.is_false(opts.capture)
        emit(opts, string.rep("x", 120 * 1024 - 5) .. "\27[31m")
        return process_result({
          code = 0,
          signal = 0,
          stdout = "",
          stderr = "",
          output = "",
          timed_out = false,
        })
      end
      local result = execute(require("neoagent.tools.shell").new(), {
        command = "ignored",
      }, ctx(workspace, nil, {
        fs = injected_fs,
        run = injected_run,
      }))

      assert.is_false(result.isError)
      assert.matches(failure, (assert(assert(result.content[1]).text)))
      local ansi = assert(result.details).ansi
      assert.is_string(ansi)
      ---@cast ansi string
      assert.matches(failure, ansi)
      assert.is_true(#assert(result.content[1]).text < 52 * 1024)
      assert.is_nil(assert(result.details).output_path)
      assert.are.equal(120 * 1024, assert(assert(result.details).truncation).totalBytes)
      assert.are.equal("bytes", assert(assert(result.details).truncation).truncatedBy)
    end
  end)

  it("times out and cancels shell processes", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local timed_out = execute(require("neoagent.tools.shell").new(), {
      command = "sleep 2", timeout = 0.05,
    }, ctx(workspace))
    assert.is_true(timed_out.isError)
    assert.matches("timed out", (assert(assert(timed_out.content[1]).text)))

    local ansi_timeout = execute(require("neoagent.tools.shell").new(), {
      command = "ignored",
    }, ctx(workspace, nil, {
      run = function(_, opts)
        emit(opts, "\27[31mwaiting\27[0m")
        return process_result({ code = 124, signal = 15, timed_out = true })
      end,
    }))
    local timeout_ansi = assert(ansi_timeout.details).ansi
    assert.is_string(timeout_ansi)
    ---@cast timeout_ansi string
    assert.matches("Command timed out", timeout_ansi)

    local run = async.run(function()
      return require("neoagent.tools.shell").new().execute({ command = "sleep 2" }, ctx(workspace))
    end)
    vim.defer_fn(function() run:cancel() end, 50)
    assert(vim.wait(3000, function() return run:is_done() end))
    local run_result = assert(run:result())
    assert.is_false(run_result.ok)
    assert.are.equal("cancelled", assert(run_result.error).kind)
  end)

  it("searches with rg and fd and treats no matches as success", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    assert(fs.write_all(root .. "/one.lua", "needle\n", "w"))
    assert(fs.write_all(root .. "/two.txt", "other\n", "w"))
    local grep = execute(require("neoagent.tools.grep").new(), { pattern = "needle" }, ctx(workspace))
    assert.matches("one.lua:1:needle", (assert(assert(grep.content[1]).text)))
    local none = execute(require("neoagent.tools.grep").new(), { pattern = "absent" }, ctx(workspace))
    assert.are.equal("No matches found", assert(none.content[1]).text)
    local found = execute(require("neoagent.tools.find").new(), { pattern = "*.lua" }, ctx(workspace))
    assert.matches("one.lua", (assert(assert(found.content[1]).text)))
    assert.are.equal(0, assert(assert(found.details).truncation).linesTruncated)
    local no_files = execute(
      require("neoagent.tools.find").new(), { pattern = "*.missing" }, ctx(workspace))
    assert.are.equal("No files found", assert(no_files.content[1]).text)
  end)

  it("applies search options and reports bounded results", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    assert(fs.write_all(root .. "/one.lua", "Needle[\ncontext\nNeedle[\n", "w"))
    assert(fs.write_all(root .. "/two.lua", "Needle[\n", "w"))
    assert(fs.write_all(root .. "/ignored.txt", "Needle[\n", "w"))
    local grep_tool = require("neoagent.tools.grep")
    local grep = execute(grep_tool.new(), {
      pattern = "needle[", ignoreCase = true, literal = true, glob = "*.lua", context = 1, limit = 1,
    }, ctx(workspace))
    assert.matches("%.lua:1:Needle%[", (assert(assert(grep.content[1]).text)))
    assert.matches("Results truncated", (assert(assert(grep.content[1]).text)))
    assert.is_nil((assert(assert(grep.content[1]).text):find("ignored.txt", 1, true)))
    assert.has_error(function() execute(grep_tool.new(), { pattern = "x", context = -1 }, ctx(workspace)) end)
    assert.has_error(function() execute(grep_tool.new(), { pattern = "x", glob = true }, ctx(workspace)) end)
    assert.has_error(function() execute(grep_tool.new(), { pattern = "x", limit = 0 }, ctx(workspace)) end)

    local find_tool = require("neoagent.tools.find")
    assert.has_error(function() execute(find_tool.new(), { pattern = "*", limit = 0 }, ctx(workspace)) end)
    local found = execute(find_tool.new(), { pattern = "*.lua", limit = 1 }, ctx(workspace))
    assert.matches("Results truncated", (assert(assert(found.content[1]).text)))
  end)

  it("lets explicit zero grep context override ripgrep configuration", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    assert(fs.write_all(root .. "/one.lua", "before\nneedle\nafter\n", "w"))
    local config = root .. "/ripgrep.conf"
    assert(fs.write_all(config, "--context=1\n", "w"))
    local previous = vim.env.RIPGREP_CONFIG_PATH
    vim.env.RIPGREP_CONFIG_PATH = config
    local executed, grep = pcall(execute, require("neoagent.tools.grep").new(), {
      pattern = "needle",
      context = 0,
      limit = 1,
    }, ctx(workspace))
    vim.env.RIPGREP_CONFIG_PATH = previous
    assert.is_true(executed, tostring(grep))
    ---@cast grep Neoagent.ToolResult
    local output = assert(assert(grep.content[1]).text)
    assert.is_string(output)
    ---@cast output string
    assert.matches("one%.lua:2:needle", output)
    assert.is_nil((output:find("before", 1, true)))
    assert.is_nil((output:find("after", 1, true)))
    assert.is_false(assert(assert(grep.details).truncation).truncated)
  end)

  it("reports ripgrep process failures with captured diagnostics", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local ok, err = pcall(execute, require("neoagent.tools.grep").new(),
      { pattern = "needle" }, ctx(workspace, nil, { run = function(_, opts)
        assert(opts)
        assert(opts.on_output)
        opts.on_output({ stream = "stderr", data = "rg denied\n" })
        return process_result({ code = 2 })
      end }))
    assert.is_false(ok)
    assert.matches("rg exited with status 2: rg denied", tostring(err))
  end)

  it("bounds search output while the process is running", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local calls = 0
    local run = function(spec, opts)
      local command = spec.argv
      calls = calls + 1
      assert.is_false(opts.capture)
      assert.is_function(opts.on_output)
      local prefix = command[1] == "rg" and "file.lua:1:" or ""
      for index = 1, 1000 do
        local entry_prefix = prefix
        if command[1] == "fd" and index % 2 == 1 then entry_prefix = "./" end
        emit(opts, entry_prefix .. "result-" .. index .. "\n")
      end
      return process_result({ code = 0, signal = 0, stdout = "", stderr = "", output = "" })
    end
    local context = ctx(workspace, nil, { run = run })

    local grep = execute(require("neoagent.tools.grep").new(), {
      pattern = "result", limit = 2,
    }, context)
    local found = execute(require("neoagent.tools.find").new(), {
      pattern = "*", limit = 2,
    }, context)

    assert.are.equal(2, calls)
    assert.matches("showing 2 of at least 1000 lines", (assert(assert(grep.content[1]).text)))
    assert.matches("showing 2 of at least 1000 entries", (assert(assert(found.content[1]).text)))
    assert.is_true(#assert(grep.content[1]).text < 1024)
    assert.is_true(#assert(found.content[1]).text < 1024)
    assert.are.equal(0, assert(assert(found.details).truncation).linesTruncated)
    assert.matches("^result%-1\nresult%-2", (assert(assert(found.content[1]).text)))
  end)

  it("ignores empty search chunks and reports truncated matching lines", function()
    local root, workspace = fixture()
    roots[#roots + 1] = root
    local result = execute(require("neoagent.tools.grep").new(), {
      pattern = "result",
    }, ctx(workspace, nil, {
      run = function(_, opts)
        emit(opts, "")
        emit(opts, "file.lua:1:" .. string.rep("x", 3000) .. "\n")
        return process_result({ code = 0 })
      end,
    }))
    assert.are.equal(1, assert(result.details).lines_truncated)
    local text = assert(result.content[1]).text
    assert.is_string(text)
    ---@cast text string
    assert.matches("file.lua:1:", text)
  end)
end)
