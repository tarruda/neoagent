local install_agent = require("tests.helpers.install_agent")
local fs = require("neoagent.fs")
local assert = require("luassert")
local fake_model = require("tests.helpers.fake_model")
local neoagent = require("neoagent")

describe("neoagent default agent provider lifetime", function()
  local fixture = require("tests.helpers.agent_ui")()
  local current_view = fixture.current_view
  local model_options = fixture.model_options
  local setup_model = fixture.setup_model
  local setup_session = fixture.setup_session
  local controlled_run = fixture.controlled_run
  local paths = fixture.paths

  it("cancels a pending turn before a provider unsubscribe can process events", function()
    ---@type Neoagent.AgentRun?
    local pending
    local drained = false
    local service = {
      id = "fake", name = "Fake", state = function() return false end, operations = {},
      subscribe = function()
        return function()
          local run = pending
          if run then
            drained = vim.wait(1000, function() return run:is_done() end)
          end
        end
      end,
    }
    local model = fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "Unexpected" } }),
    } })
    local agent = setup_model(model, {
      providers = { fake = {
        api = "fake-api", models = { test = {} }, service = function() return service end,
      } },
    })
    local run = assert(agent:send("Never start"))
    assert(type(run) == "table")
    pending = run
    agent:destroy()
    assert.is_true(drained)
    assert.are.equal(0, #model.requests)
    assert.are.same({}, agent:get_session():messages())
    assert.is_true(run:is_cancelled())
  end)

  it("cancels an active interaction Run when destroyed", function()
    local cancelled = {}
    local started = false
    ---@type Neoagent.TestControlledInteraction?
    local captured
    local agent = setup_model(fake_model.new({}), {
      _interaction = function(options)
        captured = options
        started = true
        return controlled_run(options, function() cancelled.run = true end)
      end,
    })
    local events = 0
    local unsubscribe = agent:subscribe(function(update)
      if update.type == "event" then
        events = events + 1
        if events == 1 then
          agent:destroy()
          assert(assert(captured).on_event)({
            type = "provider_status", text = "stale after destruction",
          })
        end
      end
    end)
    local run = assert(agent:send("wait"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return started end))
    assert.is_true(agent:is_running())
    assert(assert(captured).on_event)({
      type = "provider_status", text = "destroy now",
    })

    assert(vim.wait(1000, function()
      return run:is_done() and not agent:is_running()
    end))
    assert.are.same({ run = true }, cancelled)
    assert.are.equal(1, events)
    assert.is_false(agent:is_running())
    unsubscribe()
  end)

  it("releases provider use when storage fails while publishing the initial context", function()
    local service = {
      id = "fake", name = "Fake", state = function() return false end, operations = {},
    }
    local users = {}
    local unsubscribe = require("neoagent.provider_service").subscribe(
      service, function(value) users[#users + 1] = value.users end)
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local store = require("neoagent.storage").new({ directory = directory, cwd = vim.fn.getcwd() })
    local leaf_id, reads = store.leaf_id, 0
    function store:leaf_id()
      if reads > 0 then
        reads = reads - 1
        if reads == 0 then error("context unavailable") end
      end
      return leaf_id(self)
    end
    local model = fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "Recovered" } }),
    } })
    local agent = setup_session(model, store, {
      providers = { fake = {
        api = "fake-api", models = { test = {} }, service = function() return service end,
      } },
      system_prompt = function(context)
        -- Read the starting leaf successfully, then fail the context read.
        if context.prompt == "first" then reads = 2 end
        return "Instructions"
      end,
    })
    local ok, run = pcall(agent.send, agent, "first")
    local settled = vim.wait(1000, function() return not agent:is_running() end)
    unsubscribe()
    if not settled then
      agent:destroy()
      assert(vim.wait(1000, function() return not agent:is_running() end))
    end
    assert.is_true(settled, vim.inspect(users))
    assert(ok, run)
    assert(type(run) == "table")
    assert.matches("context unavailable", assert(assert(run:result()).error).message)
    assert.are.same({ 1, 0 }, users)
    assert.are.same({}, agent:get_session():messages())
    assert.are.equal(0, #model.requests)
    local next_run = assert(agent:send("next"))
    assert(type(next_run) == "table")
    assert(vim.wait(1000, function() return next_run:is_done() and not agent:is_running() end))
    assert.is_true(assert(next_run:result()).ok)
  end)

  it("defers provider destruction until a cancelled Tool settles", function()
    local service = {
      id = "fake", name = "Fake", state = function() return false end,
      operations = {},
    }
    local users = {}
    local destroyed_with_users
    local unsubscribe = require("neoagent.provider_service").subscribe(
      service, function(value) users[#users + 1] = value.users end)
    service.destroy = function()
      destroyed_with_users = users[#users]
    end
    local model = fake_model.new({ { result = fake_model.assistant({ {
      type = "toolCall", id = "wait", name = "wait", arguments = {},
    } }, "toolUse") } })
    local tool_started = false
    ---@async
    local function execute_wait()
      tool_started = true
      return require("neoagent.async").await(function()
        return function() end
      end)
    end
    local agent = setup_model(model, {
      providers = { fake = {
        api = "fake-api", models = { test = {} },
        service = function() return service end,
      } },
      tools = { {
        name = "wait", description = "Wait", input_schema = {},
        execute = execute_wait,
      } },
    })
    local run = assert(agent:send("wait for the Tool"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function()
      return tool_started and users[#users] == 1
    end))

    agent:destroy()

    assert(vim.wait(1000, function()
      return run:is_done() and not agent:is_running()
        and destroyed_with_users ~= nil
    end))
    assert.are.same({ 1, 2, 1, 0 }, users)
    assert.are.equal(0, destroyed_with_users)
    unsubscribe()
  end)

  it("reports credential failures while enumerating models", function()
    local options = model_options(fake_model.new({}))
    options.default_model = nil
    assert(options.providers).fake.api_key = function()
      error("private credential resolver failure")
    end
    local original_notify = vim.notify
    ---@type {[1]: string, [2]?: integer}[]
    local notifications = {}
    vim.notify = function(message, level)
      notifications[#notifications + 1] = { message, level }
    end
    local value = neoagent.new(options)
    install_agent(value)

    local prepared, prepare_err = value:prepare()
    local selected = value:select_model()

    vim.notify = original_notify
    assert.is_nil(prepared)
    assert.matches("Failed to resolve the provider environment credential",
      assert(prepare_err).message)
    assert.is_not_matches("private credential resolver failure",
      assert(prepare_err).message)
    assert.is_nil(selected)
    assert.matches("Failed to resolve the provider environment credential",
      assert(notifications[#notifications])[1])
    assert.are.equal(vim.log.levels.ERROR,
      assert(notifications[#notifications])[2])
  end)

  it("falls back from invalid workspace and session preferences", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local settings = require("neoagent.workspace_settings").new({
      directory = directory,
      root = vim.fn.getcwd(),
    })
    assert(settings:write({
      default_model = "invalid",
      agents = { pi = {
        default_thinking_level = "extreme",
      } },
      ui_position = "corner",
    }))
    local model = fake_model.new({})
    model.provider, model.id = "fake", "test"
    local extra = {
      persistence = { enabled = true, directory = directory },
      default_thinking_level = "low",
      providers = { fake = { api = "fake-api", models = { test = { thinking = {
        off = {}, low = {}, high = {},
      } } } } },
    }
    setup_model(model, extra)
    assert(neoagent.available_thinking_levels())
    assert.are.equal("test", assert(neoagent.get_model()).id)
    assert.are.equal("low", neoagent.get_thinking_level())
    assert(neoagent.open())
    assert.are.equal("center", current_view().position)

    assert(settings:write({ agents = "invalid" }))
    setup_model(model, extra)
    assert(neoagent.available_thinking_levels())
    assert.are.equal("test", assert(neoagent.get_model()).id)
    assert(settings:write({ agents = { pi = "invalid" } }))
    setup_model(model, extra)
    assert(neoagent.available_thinking_levels())
    assert.are.equal("test", assert(neoagent.get_model()).id)

    vim.fn.writefile({ "{" }, settings.settings_path)
    setup_model(model, extra)
    assert(neoagent.available_thinking_levels())
    assert.are.equal("test", assert(neoagent.get_model()).id)

    assert(settings:write({}))
    local store = require("neoagent.storage").new({ directory = directory, cwd = vim.fn.getcwd() })
    assert(store:append({ role = "user", content = "fallback", timestamp = 1 }, {
      model = { provider = "missing", model = "gone" },
    }))
    setup_session(model, store, extra)
    assert.are.equal("test", assert(neoagent.get_model()).id)
  end)
end)
