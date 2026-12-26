local install_agent = require("tests.helpers.install_agent")
local fs = require("neoagent.fs")
local assert = require("luassert")
local fake_model = require("tests.helpers.fake_model")
local view_handles = require("tests.helpers.view_handles")
local neoagent = require("neoagent")

describe("neoagent default agent profiles", function()
  local fixture = require("tests.helpers.agent_ui")()
  local current_view = fixture.current_view
  local current_session = fixture.current_session
  local is_idle = fixture.is_idle
  local window_title = fixture.window_title
  local model_options = fixture.model_options
  local configured_provider = fixture.configured_provider
  local provider_runtime = fixture.provider_runtime
  local profile_runtime = fixture.profile_runtime
  local accept_entry = fixture.accept_entry
  local setup_model = fixture.setup_model
  local setup_bundled_model = fixture.setup_bundled_model
  local request_prompt = fixture.request_prompt
  local controlled_run = fixture.controlled_run
  local paths = fixture.paths

  it("cycles model thinking profiles and applies them at request time", function()
    local model = fake_model.new({ { result = fake_model.assistant({ { type = "text", text = "done" } }) } })
    setup_model(model, {
      default_thinking_level = "medium",
      providers = { fake = { api = "fake-api", models = { test = { thinking = {
        off = {},
        low = { body = { reasoning_effort = "low" } },
        medium = { body = { reasoning_effort = "medium" } },
        high = function() return { body = { reasoning_effort = "high" } } end,
      } } } } },
    })
    assert.are.same({ "off", "low", "medium", "high" }, assert(neoagent.available_thinking_levels()))
    assert.are.equal("medium", neoagent.get_thinking_level())
    assert.are.equal("high", neoagent.cycle_thinking_level())
    assert.are.equal("high", neoagent.get_thinking_level())
    assert.are.equal("off", neoagent.cycle_thinking_level())
    assert.are.equal("low", neoagent.set_thinking_level("low"))
    assert.is_nil((neoagent.set_thinking_level("minimal")))
    assert.is_nil((neoagent.set_thinking_level("unknown" --[[@as Neoagent.ThinkingLevel]])))
    local run = assert(neoagent.send("think"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return run:is_done() end))
    assert.are.equal("low", assert(model.requests[1]).thinking_level)
  end)

  it("resets thinking to the configured default when switching models", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local models = {
      deep = fake_model.new({}),
      gpt = fake_model.new({}),
    }
    setup_model(models.deep, {
      persistence = { enabled = true, workspace_settings = true, directory = directory },
      default_model = { provider = "fake", model = "deep" },
      default_thinking_level = "medium",
      providers = { fake = { api = "fake-api", models = {
        deep = { thinking = { medium = {}, max = {} } },
        gpt = { thinking = { medium = {}, xhigh = {} } },
      } } },
      _apis = { ["fake-api"] = function(resolved) return models[resolved.model_id] end },
    })
    assert(neoagent.open())
    assert.are.equal("max", neoagent.set_thinking_level("max"))

    assert(neoagent.set_model("fake", "gpt"))
    assert.are.equal("medium", neoagent.get_thinking_level())
    assert.is_nil(assert(current_session():state()).thinking_level)
    local settings = require("neoagent.workspace_settings").new({
      directory = directory,
      root = vim.fn.getcwd(),
    })
    assert.are.same({}, settings:load())
  end)

  it("constructs Neo and Chat Agents from their Profiles", function()
    ---@type Neoagent.TestControlledInteraction?
    local captured
    local model = fake_model.new({})
    local configured = {
      workspace_trust = false,
      default_registry = false,
      shell_timeout = 42,
      persistence = { enabled = false },
      default_model = { provider = "fake", model = "test" },
      providers = { fake = { api = "fake-api", models = { test = {} } } },
      _apis = { ["fake-api"] = function() return model end },
      agent_instructions = false,
      skills = false,
      _interaction = function(options)
        captured = options
        accept_entry(options, "accepted")
        return controlled_run(options)
      end,
    }
    neoagent._setup(configured, profile_runtime(configured))
    assert(neoagent.open())
    assert.matches("^ Pi ·", window_title((assert(view_handles.window(current_view(), "transcript")))))
    assert(neoagent.send("inspect"))
    assert(vim.wait(1000, function() return captured ~= nil end))
    assert.are.same({ "read", "bash", "edit", "write" },
      vim.tbl_map(function(tool) return tool.name end, assert(assert(captured).tools)))
    local shell
    for _, tool in ipairs(assert(assert(captured).tools)) do
      if tool.name == "bash" then shell = tool break end
    end
    assert(shell)
    assert.matches("Defaults to 42", shell.input_schema.properties.timeout.description)
    assert.matches("<tools>", (assert(assert(captured).system_prompt)))
    for _, name in ipairs({ "read", "bash", "edit", "write" }) do
      assert.is_truthy((assert(assert(captured).system_prompt):find("- " .. name .. ":", 1, true)))
    end
    assert.is_nil((assert(assert(captured).system_prompt):find("- grep:", 1, true)))
    assert.is_nil((assert(assert(captured).system_prompt):find("- find:", 1, true)))
    assert.is_nil((assert(assert(captured).system_prompt):find("read_agent_documentation", 1, true)))
    assert.matches("Neoagent configuration", (assert(assert(captured).system_prompt)))

    assert.is_nil((assert(assert(captured).system_prompt):find("Main documentation:", 1, true)))
    assert.is_truthy((request_prompt(assert(captured)):find("<cwd>\n" .. vim.fn.getcwd() .. "\n</cwd>", 1, true)))
    assert.is_true(neoagent.stop())
    assert(vim.wait(1000, is_idle))

    local applet = neoagent.applet()
    assert(applet:new("chat"))
    assert(vim.wait(1000, function()
      return window_title((assert(view_handles.window(current_view(), "transcript")))):match("^ Chat ·") ~= nil
    end))
    assert.is_nil(neoagent.get_session())
    assert(neoagent.send("hello"))
    assert(vim.wait(1000, function()
      return captured ~= nil and captured.prompt == "hello"
    end))
    assert.are.equal(2, #applet:agents())
    assert.are.equal("Chat", assert(applet:active_agent()):config().name)
    assert.are.same({}, assert(assert(captured).tools))
    assert.are.equal("", assert(captured).system_prompt)
    assert.has_error(function() neoagent.setup({}) end)
    assert.is_true(neoagent.stop())
    assert(vim.wait(1000, is_idle))
    assert.are.equal("Pi", assert(applet:select(
      assert(applet:agents()[1]):id())):config().name)
  end)

  it("honors an explicit tool list exactly", function()
    ---@type Neoagent.TestControlledInteraction?
    local captured
    local model = fake_model.new({})
    local tools = {
      require("neoagent.tools.read_file").new(),
      require("neoagent.tools.write_file").new(),
      require("neoagent.tools.edit_file").new(),
      require("neoagent.tools.shell").new(),
    }
    local configured = {
      workspace_trust = false,
      default_registry = false,
      persistence = { enabled = false },
      default_model = { provider = "fake", model = "test" },
      providers = { fake = { api = "fake-api", models = { test = {} } } },
      _apis = { ["fake-api"] = function() return model end },
      agent_instructions = false,
      skills = false,
      tools = tools,
      _interaction = function(options)
        captured = options
        accept_entry(options, "accepted")
        return controlled_run(options)
      end,
    }
    neoagent._setup(configured, profile_runtime(configured))
    assert(neoagent.send("chat"))
    assert(vim.wait(1000, function() return captured ~= nil end))
    assert.matches("operating inside pi", (assert(assert(captured).system_prompt)))
    assert.are.same({ "read_file", "write_file", "edit_file", "shell" },
      vim.tbl_map(function(tool) return tool.name end, assert(assert(captured).tools)))
    assert.is_nil((assert(assert(captured).system_prompt):find("read_agent_documentation", 1, true)))
    assert.is_true(neoagent.stop())
  end)

  it("replaces the active toolset atomically between Runs", function()
    local calls = {}
    local executed = {}
    local host_execute = function()
      executed[#executed + 1] = "host"
      return { content = {} }
    end
    local sandbox_execute = function()
      executed[#executed + 1] = "sandbox"
      return { content = {} }
    end
    local host = {
      name = "host_tool",
      description = "Host tool",
      input_schema = { type = "object", properties = {} },
      execute = function() error("unused") end,
    }
    local sandboxed = {
      name = "sandbox_tool",
      description = "Sandbox tool",
      input_schema = { type = "object", properties = {} },
      execute = function() error("unused") end,
    }
    setup_model(fake_model.new({}), {
      tools = { host },
      _interaction = function(options)
        calls[#calls + 1] = options
        local tools, execute = options.tools, options.execute_tool
        assert(tools)
        assert(execute)
        local tool = tools[1]
        assert(tool)
        local invocation = require("neoagent.async").run(function(run)
          return execute(tool, {}, {
            model = options.model, run = run, context = options.context,
            call = { type = "toolCall", id = "selected", name = tool.name, arguments = {} },
            execute_tool = execute,
            on_update = function() end,
          })
        end)
        assert(vim.wait(1000, function() return invocation:is_done() end))
        assert.is_nil(assert(invocation:result()).error)
        return controlled_run(options)
      end,
    })
    local agent = neoagent.default()
    assert(assert(agent):set_toolset({ tools = { host }, execute_tool = host_execute }))
    local initial = assert(agent):get_toolset()
    assert(initial.tools[1]).name = "changed copy"
    assert.are.equal("host_tool", assert(assert(agent):get_toolset().tools[1]).name)

    local previous = assert(agent):set_toolset({
      tools = { sandboxed },
      execute_tool = sandbox_execute,
    })
    assert.are.equal("host_tool", assert(assert(previous).tools[1]).name)
    assert.are.equal(initial.execute_tool, assert(previous).execute_tool)
    assert.are.equal("host_tool", assert(assert(assert(agent):config().tools)[1]).name)

    assert(neoagent.send("use sandbox tools"))
    assert(vim.wait(1000, function() return calls[1] ~= nil end))
    assert.are.equal("sandbox_tool", calls[1].tools[1].name)
    assert.are.same({ "sandbox" }, executed)
    local changed, err = assert(agent):set_toolset(assert(previous))
    assert.is_nil(changed)
    assert.are.equal("agent", assert(err).kind)
    assert.are.equal("sandbox_tool", assert(assert(agent):get_toolset().tools[1]).name)
    assert.is_true(neoagent.stop())
    assert(vim.wait(1000, function() return not assert(agent):is_running() end))

    assert(assert(agent):set_toolset(assert(previous)))
    assert(neoagent.send("use host tools"))
    assert(vim.wait(1000, function() return calls[2] ~= nil end))
    assert.are.equal("host_tool", calls[2].tools[1].name)
    assert.are.same({ "sandbox", "host" }, executed)
    assert.is_true(neoagent.stop())
    assert(vim.wait(1000, function() return not assert(agent):is_running() end))
    local malformed_list = { tools = "invalid" }
    ---@cast malformed_list Neoagent.AgentToolset<Neoagent.AgentToolEnvironment>
    assert.has_error(function() assert(agent):set_toolset(malformed_list) end,
      "toolset.tools must be a list")
    local stable = assert(agent):get_toolset()
    local malformed_toolset = { tools = { {
      name = "incomplete", description = "missing execution", input_schema = {},
    } } }
    ---@cast malformed_toolset Neoagent.AgentToolset<Neoagent.AgentToolEnvironment>
    assert.has_error(function()
      assert(agent):set_toolset(malformed_toolset)
    end, "tool[1].execute must be a function")
    assert.are.same(stable.tools, assert(agent):get_toolset().tools)
  end)

  it("releases a prepared provider lease when turn preparation fails", function()
    local model = fake_model.new({})
    local service = {
      id = "fake",
      name = "Fake",
      state = function() return false end,
      operations = {},
    }
    local options = model_options(model, {
      system_prompt = function() error("prompt preparation failed") end,
    })
    local runtime = provider_runtime(
      "fake", configured_provider(options, "fake"), service)
    local users = {}
    local unsubscribe = require("neoagent.provider_service").subscribe(
      service, function(value) users[#users + 1] = value.users end)
    local agent = neoagent.new(options, {
      runtimes = { fake = runtime },
    })
    install_agent(agent)

    local run, err = agent:send("must not be accepted")

    assert.is_nil(run)
    assert.matches("prompt preparation failed", assert(err).message)
    assert.are.same({}, agent:get_session():messages())
    assert.are.same({ 1, 0 }, users)
    unsubscribe()
  end)

  it("toggles built-in sandbox execution while Chat or Neo is active", function()
    ---@type Neoagent.TestControlledInteraction[]
    local interactions = {}
    local child_starts = 0
    local tool = require("neoagent.tools.read_file").new()
    setup_bundled_model(fake_model.new({}), {
      _interaction = function(options)
        interactions[#interactions + 1] = options
        accept_entry(options, "accepted-" .. #interactions)
        return controlled_run(options)
      end,
    })
    local dispatch = require("neoagent.sandbox.platform")
    local original_select = dispatch.select
    dispatch.select = function()
      return {
        name = "test",
        exec = function() error("must not execute") end,
        create_worker = function(request)
          child_starts = child_starts + 1
          return require("neoagent.rpc.worker_lease").new(request)
        end,
      }, {
        ok = true,
        platform = "test",
        capabilities = {},
      }
    end
    local ok, err = pcall(function()
      local window = neoagent.applet()
      assert(window:update_draft_options({ tools = { tool } }, assert(window:draft())))
      assert(neoagent.open())
      assert(neoagent.send("switch execution without changing tools"))
      assert(vim.wait(1000, function() return interactions[1] ~= nil end))
      local neo = window:agents()[1]
      local stable = assert(neo):get_toolset()
      assert.is_nil(assert(assert(stable.tools[1]).input_schema.properties).options)
      local running = assert(interactions[1])
      local function execute()
        ---@type Neoagent.ToolResult?
        local value
        local executor = assert(running.execute_tool)
        local loop = require("neoagent.agent_loop").run({
          model = fake_model.new({
            { result = fake_model.assistant({ {
              type = "toolCall", id = "inspect", name = "read_file", arguments = {
                path = "README.md",
                offset = 1,
                limit = 1,
              },
            } }, "toolUse") },
            { result = fake_model.assistant({}) },
          }),
          messages = {}, tools = running.tools, context = assert(running.context),
          commit_message = function() return true end,
          execute_tool = function(selected, arguments, ctx)
            value = executor(selected, arguments, ctx)
            return value
          end,
        })
        assert(vim.wait(1000, function() return loop:is_done() end))
        assert.is_true(assert(loop:result()).ok)
        local content = assert(assert(value).content[1])
        assert(content.type == "text")
        return content.text
      end
      assert.matches("Neoagent", execute())
      assert.are.equal(0, child_starts)
      local status = assert(neoagent.toggle_sandbox())
      assert.is_true(status.active)
      assert.matches("Neoagent", execute())
      assert.are.equal(1, child_starts)
      local unchanged = assert(neoagent.set_sandbox_enabled(true))
      assert.is_true(unchanged.active)
      status = assert(neoagent.toggle_sandbox())
      assert.is_false(status.enabled)
      assert.matches("Neoagent", execute())
      assert.are.equal(1, child_starts)
      assert.are.same(stable.tools, assert(neo):get_toolset().tools)
      assert.are.equal(stable.execute_tool,
        assert(neo):get_toolset().execute_tool)
      assert.is_true(neoagent.stop())
      assert(vim.wait(1000, function() return not assert(neo):is_running() end))

      assert(window:new("chat"))
      assert(neoagent.send("chat stays tool-free"))
      assert(vim.wait(1000, function() return interactions[2] ~= nil end))
      local chat = window:active_agent()
      assert.are.equal("Chat", assert(chat):config().name)
      assert.are.same({}, assert(chat):get_toolset().tools)
      local toggled, toggle_err = neoagent.toggle_sandbox()
      assert.is_nil(toggled)
      assert.are.equal("sandbox", assert(toggle_err).kind)
      assert.is_true(neoagent.stop())
      assert(vim.wait(1000, function() return not assert(chat):is_running() end))

      assert.are.equal(neo, window:select(assert(neo)))
      assert.is_true(assert(neoagent.toggle_sandbox()).active)
      assert.are.same(stable.tools, assert(neo):get_toolset().tools)
    end)
    dispatch.select = original_select
    assert(ok, err)
  end)

  it("refreshes execution facts between turns after sandbox toggles", function()
    ---@type Neoagent.TestControlledInteraction?
    local captured
    setup_bundled_model(fake_model.new({}), {
      tools = { {
        name = "inspect",
        description = "Inspect",
        input_schema = {
          type = "object",
          properties = {},
          additionalProperties = false,
        },
        execute = function() error("unused") end,
      } },
      _interaction = function(options)
        captured = options
        accept_entry(options, "accepted")
        return controlled_run(options)
      end,
    })
    local dispatch = require("neoagent.sandbox.platform")
    local original_select = dispatch.select
    dispatch.select = function()
      return {
        name = "test",
        exec = function() error("must not execute") end,
        create_worker = function() error("must not start") end,
      }, { ok = true, platform = "test", capabilities = {} }
    end
    local ok, err = pcall(function()
      assert(neoagent.send("inspect"))
      assert(vim.wait(1000, function() return captured ~= nil end))
      local stable_prompt = request_prompt(assert(captured))
      assert.matches("Host execution", stable_prompt)
      assert.matches("Sandbox escalation is inactive", stable_prompt)
      assert.is_true(neoagent.stop())
      assert(vim.wait(1000, is_idle))

      local previous_capture = captured
      assert(neoagent.toggle_sandbox())
      assert(neoagent.send("inspect"))
      assert(vim.wait(1000, function()
        return captured ~= previous_capture
      end))
      local changed_prompt = request_prompt(assert(captured))
      assert.are_not.equal(stable_prompt, changed_prompt)
      assert.matches("Native sandbox: test", changed_prompt)
      assert.matches("Network: restricted", changed_prompt)
      assert.is_nil((changed_prompt:find("sandbox_permissions", 1, true)))
      assert.is_true(neoagent.stop())
      assert(vim.wait(1000, is_idle))
    end)
    dispatch.select = original_select
    assert(ok, err)
  end)

  it("blocks tools after failed activation until sandboxing is explicitly disabled", function()
    local executions = 0
    local tool = {
      name = "inspect",
      description = "Inspect",
      input_schema = {
        type = "object",
        properties = {},
        additionalProperties = false,
      },
      execute = function()
        executions = executions + 1
        return { content = { { type = "text", text = "host" } } }
      end,
    }
    setup_bundled_model(fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "ready" } }),
    } }), { tools = { tool } })
    local dispatch = require("neoagent.sandbox.platform")
    local original_select = dispatch.select
    dispatch.select = function()
      return nil, {
        ok = false,
        stage = "probe",
        message = "native isolation unavailable",
      }
    end
    local notifications = {}
    local original_notify = vim.notify
    vim.notify = function(message, level)
      notifications[#notifications + 1] = { message, level }
    end
    local ok, err = pcall(function()
      assert(neoagent.open())
      local run = assert(neoagent.send("initialize sandbox controls"))
      assert(type(run) == "table")
      assert(vim.wait(1000, function() return run:is_done() end))
      local toolset = assert(neoagent.default()):get_toolset()
      local function execute()
        local loop = require("neoagent.agent_loop").run({
          model = fake_model.new({
            { result = fake_model.assistant({ {
              type = "toolCall", id = "inspect", name = "inspect", arguments = {},
            } }, "toolUse") },
            { result = fake_model.assistant({}) },
          }),
          messages = {}, tools = toolset.tools, execute_tool = toolset.execute_tool,
          commit_message = function() return true end,
        })
        assert(vim.wait(1000, function() return loop:is_done() end))
        local completed = assert(loop:result())
        assert(completed.ok)
        local tool_result = assert(completed.new_messages[2])
        assert(tool_result.role == "toolResult")
        return tool_result.isError
      end
      local status = assert(neoagent.toggle_sandbox())
      assert.is_true(status.enabled)
      assert.is_false(status.active)
      assert.are.equal("inspect",
        assert(assert(neoagent.default()):get_toolset().tools[1]).name)
      assert.matches("tool execution is blocked",
        notifications[#notifications][1])
      assert.are.equal(vim.log.levels.WARN,
        notifications[#notifications][2])
      assert.is_true(execute())
      assert.are.equal(0, executions)
      status = assert(neoagent.toggle_sandbox())
      assert.is_false(status.enabled)
      assert.is_false(execute())
      assert.are.equal(1, executions)
      dispatch.select = function() error("sandbox probe exploded") end
      local failed, failure = neoagent.toggle_sandbox()
      assert.is_nil(failed)
      assert.are.equal("sandbox", assert(failure).kind)
      assert.matches("sandbox probe exploded", assert(failure).message)
      assert.is_true(neoagent.sandbox_info().enabled)
      assert.is_false(neoagent.sandbox_info().active)
      assert.is_true(execute())
      assert.are.equal(1, executions)
    end)
    vim.notify = original_notify
    dispatch.select = original_select
    assert(ok, err)
  end)

  it("composes AGENTS.md and skill metadata into the agent prompt", function()
    local root = vim.fn.tempname()
    local skill_root = root .. "/skills"
    local agents_path = root .. "/AGENTS.md"
    local skill_path = skill_root .. "/review/SKILL.md"
    paths[#paths + 1] = root
    vim.fn.mkdir(vim.fs.dirname(skill_path), "p")
    vim.fn.writefile({ "Always run the focused tests." }, agents_path)
    vim.fn.writefile({
      "---", "name: review", "description: Review Lua changes", "---",
      "PRIVATE SKILL BODY", "",
    }, skill_path)
    local invalid_path = skill_root .. "/invalid/SKILL.md"
    vim.fn.mkdir(vim.fs.dirname(invalid_path), "p")
    vim.fn.writefile({ "missing frontmatter" }, invalid_path)
    ---@type Neoagent.TestControlledInteraction?
    local captured
    setup_model(fake_model.new({}), {
      agent_instructions = {
        global_files = { agents_path }, project_filenames = {},
      },
      skills = { global_dirs = { skill_root }, project_dirs = {} },
      tools = { {
        name = "inspect_files",
        description = "Read a file",
        input_schema = { type = "object", properties = {} },
        capabilities = { read_files = true },
        execute = function() error("unused") end,
      } },
      system_prompt = function(context)
        assert.are.equal(1, #context.agent_instructions)
        assert.are.equal(1, #context.skills)
        return "Custom base for " .. context.prompt
      end,
      _interaction = function(options)
        captured = options
        return controlled_run(options)
      end,
    })
    local notifications = {}
    local original_notify = vim.notify
    vim.notify = function(message, level)
      notifications[#notifications + 1] = { message = message, level = level }
    end
    local ok, run = pcall(neoagent.send, "inspect")
    vim.notify = original_notify
    assert(ok)
    assert(run)
    assert(vim.wait(1000, function() return captured ~= nil end))
    assert.matches("missing YAML frontmatter", notifications[1].message)
    assert.are.equal(vim.log.levels.WARN, notifications[1].level)
    local prompt = request_prompt(assert(captured))
    assert.matches("^Custom base for inspect", prompt)
    assert.matches("Always run the focused tests", prompt)
    assert.matches("<name>review</name>", prompt)
    assert.matches("Review Lua changes", prompt)
    assert.matches(vim.pesc(vim.uv.fs_realpath(skill_path)), prompt)
    assert.is_nil((prompt:find("PRIVATE SKILL BODY", 1, true)))
    assert.is_true(neoagent.stop())
    assert(vim.wait(1000, is_idle))

    local previous_capture = captured
    setup_model(fake_model.new({}), {
      agent_instructions = false,
      skills = { global_dirs = { skill_root }, project_dirs = {} },
      tools = {},
      system_prompt = "Tool-free chat",
      _interaction = function(options)
        captured = options
        return controlled_run(options)
      end,
    })
    assert(neoagent.send("chat"))
    assert(vim.wait(1000, function()
      return captured ~= previous_capture and assert(captured).prompt == "chat"
    end))
    assert.matches("^Tool%-free chat", (assert(assert(captured).system_prompt)))
    assert.is_true(neoagent.stop())
    assert(vim.wait(1000, is_idle))
  end)
end)
