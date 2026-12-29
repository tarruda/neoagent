local fs = require("neoagent.fs")
local assert = require("luassert")
local compositions = require("neoagent.profiles")
---@type fun(context: Neoagent.ProfileAgentContext): Neoagent.Agent
local original_agent = compositions.create_agent
---@type fun(context: Neoagent.ProfileAppletContext): Neoagent.AgentApplet
local original_applet = compositions.create_applet
local async = require("neoagent.async")
local fake_model = require("tests.helpers.fake_model")
local presentation = require("tests.helpers.presentation")
local switcher_ui = require("tests.helpers.switcher")
local view_handles = require("tests.helpers.view_handles")

describe("neoagent Agent-owned Applets", function()
  local neoagent = require("neoagent")
  ---@type Neoagent.NeoagentApplet
  local applet
  ---@type string[]
  local paths

  before_each(function()
    package.loaded["neoagent"] = nil
    neoagent = require("neoagent")
    paths = {}
  end)

  after_each(function()
    compositions.create_agent, compositions.create_applet = original_agent, original_applet
    if applet and not applet:is_destroyed() then
      applet:destroy()
    end
    for _, path in ipairs(paths) do vim.fn.delete(path, "rf") end
  end)

  ---@param model Neoagent.Model
  ---@param extra Neoagent.ConfigInput<Neoagent.AgentToolEnvironment>?
  local function configuration(model, extra)
    ---@type Neoagent.ConfigInput<Neoagent.AgentToolEnvironment>
    local options = {
      workspace_trust = false,
      default_registry = false,
      persistence = { enabled = false },
      default_model = { provider = "fake", model = "test" },
      providers = {
        fake = { api = "fake-api", models = { test = {} } },
      },
      _apis = { ["fake-api"] = function(resolved)
        model.api = model.api or resolved.api
        model.provider = model.provider or resolved.provider_id
        model.id = model.id or resolved.model_id
        model.input = model.input or resolved.model.input or { "text" }
        return model
      end },
      tools = {},
      agent_instructions = false,
      skills = false,
      ui = { position = "center" },
    }
    return vim.tbl_deep_extend("force", options, extra or {}) --[[@as Neoagent.ConfigInput<Neoagent.AgentToolEnvironment>]]
  end

  ---@param model Neoagent.Model
  ---@param extra Neoagent.ConfigInput<Neoagent.AgentToolEnvironment>?
  local function setup(model, extra)
    applet = neoagent.setup(configuration(model, extra))
    return applet
  end

  ---@param keys Neoagent.UIMapping
  local function feed(keys)
    keys = type(keys) == "table" and keys[1] or keys
    assert(type(keys) == "string")
    vim.api.nvim_feedkeys(
      vim.api.nvim_replace_termcodes(keys, true, false, true), "x", false)
  end

  ---@param value string
  local function submit(value)
    local view = applet:view()
    assert(view)
    view:set_input(value)
    view:focus_input()
    feed(view.config.mappings.submit)
  end

  ---@generic T
  ---@param values T[]
  ---@param predicate fun(value: T): unknown
  ---@return T?
  local function find(values, predicate)
    for _, value in ipairs(values) do
      if predicate(value) then return value end
    end
  end

  it("keeps setup and the initial toggle Agent-free until submission", function()
    local model = fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "created" } }),
    } })
    setup(model)

    assert.is_true(applet._neoagent_applet)
    assert.are.same({}, applet:agents())
    assert.is_nil(applet:active_agent())
    assert.is_nil(neoagent.default())
    assert(applet:toggle())

    local draft = applet:foreground_applet()
    assert(draft)
    assert.is_nil(draft:agent())
    assert.are.same({}, applet:agents())

    submit("   ")
    assert.are.same({}, applet:agents())
    assert.are.equal("   ", draft:get_input())

    submit("first message")
    assert(vim.wait(1000, function()
      return #applet:agents() == 1
        and assert(applet:agents()[1]):get_session() ~= nil
    end, 5))
    local agent = applet:agents()[1]
    assert.are.equal(agent, applet:active_agent())
    assert.are.equal(draft, assert(agent):applet())
    assert.are.equal("pi", assert(agent):profile_id())
    assert.are.equal("Pi", assert(agent):label())
    assert(vim.wait(1000, function()
      return not assert(agent):is_running()
    end, 5))
  end)

  it("admits one first submission during reentrant Agent construction", function()
    local model = fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "created" } }),
    } })
    setup(model)
    assert(applet:toggle())
    local draft = applet:foreground_applet()
    assert(draft)
    local profile = applet:profile("pi")
    assert(profile)
    ---@type fun(context: Neoagent.ProfileAgentContext): Neoagent.Agent
    local create_agent = compositions.create_agent
    assert(create_agent)
    local constructions = 0
    ---@type fun(context: Neoagent.ProfileAgentContext): Neoagent.Agent
    compositions.create_agent = function(context)
      constructions = constructions + 1
      if constructions == 1 then
        assert(draft:view()):_submit(draft:get_input())
      end
      return create_agent(context)
    end

    submit("first prompt")
    assert.are.equal(1, constructions)
    assert(vim.wait(1000, function()
      local agent = draft:agent()
      return agent and not agent:is_running()
    end))

    assert.are.equal(1, #applet:agents())
    assert.are.equal(1, #model.requests)
    assert.are.equal("first prompt", assert(assert(draft:agent()):get_session():messages()[1]).content)
  end)

  it("submits an unchanged first prompt once while acceptance is pending", function()
    ---@type Neoagent.AwaitCallbacks<boolean>?
    local pending
    local model = fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "created" } }),
    } })
    applet = neoagent._setup(configuration(model), {
      interaction = function(options)
        return async.run(function()
          async.await(function(done) pending = done end)
          return require("neoagent.chat").run(
            options.session, options.prompt, options):await()
        end, { on_event = options.on_event, on_done = options.on_done })
      end,
    })
    assert(applet:toggle())
    local draft = applet:foreground_applet()
    assert(draft)
    submit("first prompt")
    assert(vim.wait(1000, function() return pending ~= nil end))
    local agent = draft:agent()
    assert(agent)
    local view = draft:view()
    assert.are.equal("first prompt", assert(view):get_input())
    assert.are.same({}, agent:get_session():messages())

    for _ = 1, 3 do assert(view):_submit(assert(view):get_input()) end

    assert.are.same({}, agent:snapshot().context.steering)
    assert.are.equal("first prompt", assert(view):get_input())
    assert(pending).resolve(true)
    assert(vim.wait(1000, function() return not agent:is_running() end))
    assert.are.equal("", assert(view):get_input())
    assert.are.equal(1, #model.requests)
    assert.are.same({ "user", "assistant" }, vim.tbl_map(function(message)
      return message.role
    end, agent:get_session():messages()))
  end)

  it("publishes and clears the first prompt before saving input history", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local model = fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "created" } }),
    } })
    setup(model, { persistence = {
      enabled = true, directory = directory, workspace_settings = false,
    } })
    assert(applet:toggle())
    local draft = applet:foreground_applet()
    assert(draft)
    local view = draft:view()
    draft:input_history()
    local history = assert(draft.history_stores[draft.workspace_root])
    local add = assert(history).add
    ---@type {input: string, messages: Neoagent.TranscriptMessage[], committed: Neoagent.ProjectionMessage[], steering?: string[]}?
    local observed
    assert(history).add = function(self, text)
      if not observed then
        local agent = draft:agent()
        assert(agent)
        observed = {
          input = assert(view):get_input(),
          messages = vim.deepcopy(assert(view).messages),
          committed = agent:get_session():messages(),
        }
        -- A storage lock can process another Enter while saving history.
        for _ = 1, 3 do assert(view):_submit(assert(view):get_input()) end
        observed.steering = agent:snapshot().context.steering
      end
      return add(self, text)
    end

    submit("first prompt")
    assert(vim.wait(1000, function()
      local agent = draft:agent()
      return observed ~= nil and agent and not agent:is_running()
    end))

    assert.are.equal("first prompt", assert(assert(observed).committed[1]).content)
    assert.are.equal("", assert(observed).input)
    assert.are.equal(1, #assert(observed).messages)
    assert.are.equal("first prompt", assert(assert(observed).messages[1]).content)
    assert.are.same({}, assert(observed).steering)
    assert.are.equal(1, #model.requests)
  end)

  it("keeps the top-level Provider Shell independent from draft construction", function()
    local service = {
      id = "fake",
      name = "Fake service",
      operations = {},
      state = function()
        return { blocks = { {
          type = "status",
          text = "Provider ready",
          level = "success",
        } } }
      end,
    }
    setup(fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "bound" } }),
    } }), {
      providers = { fake = {
        service = function() return service end,
      } },
    })
    assert(applet:toggle())
    assert.are.same({}, applet:agents())
    local draft = applet:foreground_applet()
    assert(draft)
    local view = draft:view()
    assert(view)
    view:focus_input()

    feed(view.config.mappings.toggle_provider_shell)

    assert.are.same({}, applet:agents())
    assert.is_nil(draft:agent())
    assert.is_nil(rawget(draft, "ensure_agent"))
    assert(vim.wait(1000, function()
      return applet:provider_shell_open()
    end, 5))
    local shell = applet:provider_shell()
    assert(shell)
    local provider = assert(shell:view():pane("provider")):native()
    assert.matches("Provider ready", table.concat(
      vim.api.nvim_buf_get_lines((assert(provider.buffer)), 0, -1, false), "\n"))
    assert(applet:set_provider_shell(false))

    submit("bind provider controls")
    assert(vim.wait(1000, function()
      local agent = applet:active_agent()
      return agent and not agent:is_running()
    end, 5))
    view:focus_input()
    feed(view.config.mappings.toggle_provider_shell)
    assert(vim.wait(1000, function()
      return applet:provider_shell_open()
    end, 5))
    local agent = applet:active_agent()
    assert(agent)
    assert.are.equal(draft, agent:applet())
    assert.is_table(agent:get_session())
    assert.is_false(agent:is_running())
    assert.are.equal(shell, applet:provider_shell())
  end)

  it("retains the exact draft across construction failure and commits its label once", function()
    setup(fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "created" } }),
    } }))
    assert(applet:toggle())
    local draft = applet:foreground_applet()
    assert(draft)
    local profile = applet:profile("pi")
    assert(profile)
    ---@type fun(context: Neoagent.ProfileAgentContext): Neoagent.Agent
    local create_agent = compositions.create_agent
    assert(create_agent)
    ---@type fun(context: Neoagent.ProfileAgentContext): Neoagent.Agent
    compositions.create_agent = function()
      error("construction failed")
    end

    submit("preserved draft")
    assert.are.same({}, applet:agents())
    assert.are.equal("preserved draft", draft:get_input())
    assert.is_nil(draft:agent())

    compositions.create_agent = create_agent
    submit("preserved draft")
    assert(vim.wait(1000, function()
      return #applet:agents() == 1
    end, 5))
    assert.are.equal("Pi", assert(applet:agents()[1]):label())
    assert.are.equal(draft, assert(applet:agents()[1]):applet())
  end)

  it("rolls back a provisional Agent when work fails before acceptance", function()
    applet = neoagent._setup(configuration(fake_model.new({})), {
      interaction = function() error("interaction failed before acceptance") end,
    })
    assert(applet:toggle())
    local draft = applet:foreground_applet()
    assert(draft)

    submit("retained until durable acceptance")

    assert(vim.wait(1000, function()
      return draft:agent() == nil and #applet:agents() == 0
    end))
    assert.are.equal("retained until durable acceptance", draft:get_input())
    assert.is_nil(draft.binding_restore)
  end)

  it("rejects a provisional Agent even when its final context cannot be read", function()
    local model = fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "created" } }),
    } })
    local restore = function() end
    setup(model, {
      system_prompt = function(ctx)
        if ctx.prompt == "first" then
          local session = ctx.session
          local leaf_id, reads = session.leaf_id, 0
          function session:leaf_id()
            reads = reads + 1
            if reads == 2 then error("initial context unavailable") end
            if reads > 2 then error("store still offline") end
            return leaf_id(self)
          end
          restore = function() session.leaf_id = leaf_id end
        end
        return "Instructions"
      end,
    })
    local draft = applet:draft()
    assert(draft)
    local first = assert(draft:send("first"))
    assert(type(first) == "table")
    assert(vim.wait(1000, function() return first:is_done() end))
    restore()
    assert.matches("initial context unavailable", assert(assert(first:result()).error).message)
    assert.are.equal(0, #applet:agents())
    assert.is_nil(draft:agent())
    assert.are.equal("first", draft:get_input())

    draft:set_input("second")
    local retry = assert(draft:send("second"))
    assert(type(retry) == "table")
    assert(vim.wait(1000, function() return retry:is_done() end))
    assert.is_true(assert(retry:result()).ok)
    assert.are.equal(1, #model.requests)
    assert.are.equal("", draft:get_input())
  end)

  it("keeps the Agent bound when context fails after the first prompt commits", function()
    setup(fake_model.new({}))
    local draft = applet:draft()
    assert(draft)
    local run = assert(draft:send("first"))
    assert(type(run) == "table")
    local agent = draft:agent()
    assert(agent)
    local session = agent:get_session()
    local leaf_id = session.leaf_id
    function session:leaf_id()
      if #self:messages() > 0 then error("store offline after acceptance") end
      return leaf_id(self)
    end
    local finished = vim.wait(1000, function() return run:is_done() end)
    session.leaf_id = leaf_id
    assert(finished)
    assert.matches("store offline after acceptance", assert(assert(run:result()).error).message)
    assert.are.equal("first", assert(session:messages()[1]).content)
    assert.is_false(agent:is_destroyed())
    assert.are.equal(agent, draft:agent())
    assert.are.equal(agent, applet:agents()[1])
    assert.are.equal("", draft:get_input())
  end)

  it("rolls back a failed Agent bind without consuming draft resources", function()
    setup(fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "created" } }),
    } }))
    assert(applet:toggle())
    local draft = applet:foreground_applet()
    assert(draft)
    local view = draft:view()
    local presenter = draft:presenter()
    local dialogs = draft:dialogs()
    local profile = applet:profile("pi")
    assert(profile)
    ---@type fun(context: Neoagent.ProfileAgentContext): Neoagent.Agent
    local create_agent = compositions.create_agent
    assert(create_agent)
    ---@type Neoagent.Agent?
    local rejected
    ---@type fun(context: Neoagent.ProfileAgentContext): Neoagent.Agent
    compositions.create_agent = function(context)
      rejected = create_agent(context)
      rejected.snapshot = function() error("snapshot failed") end
      return rejected
    end

    submit("retained through bind")

    assert(vim.wait(1000, function()
      return rejected ~= nil and rejected:is_destroyed()
    end))
    assert.is_true(assert(rejected):is_destroyed())
    assert.is_false(draft:is_destroyed())
    assert.is_nil(draft:agent())
    assert.are.equal(view, draft:view())
    assert.are.equal(presenter, draft:presenter())
    assert.are.equal(dialogs, draft:dialogs())
    assert.are.equal("retained through bind", draft:get_input())
    assert.are.same({}, applet:agents())

    compositions.create_agent = create_agent
    submit("retained through bind")
    assert(vim.wait(1000, function()
      local accepted = applet:agents()[1]
      assert(accepted)
      local record = accepted and applet:record(accepted)
      return #applet:agents() == 1
        and record and record.draft_rollback == nil
    end, 5))
    local accepted = applet:agents()[1]
    assert(accepted)
    assert.are.equal(draft, assert(accepted):applet())
    assert.is_nil(assert(applet:record(accepted)).draft_rollback)
    assert.is_nil(draft.binding_restore)
  end)

  it("retains draft ownership when activity registration rejects construction", function()
    setup(fake_model.new({}))
    assert(applet:toggle())
    local draft = applet:foreground_applet()
    assert(draft)
    local view = draft:view()
    local presenter = draft:presenter()
    local dialogs = draft:dialogs()
    local profile = applet:profile("pi")
    assert(profile)
    ---@type fun(context: Neoagent.ProfileAgentContext): Neoagent.Agent
    local create_agent = compositions.create_agent
    assert(create_agent)
    ---@type Neoagent.Agent?
    local rejected
    ---@type fun(context: Neoagent.ProfileAgentContext): Neoagent.Agent
    compositions.create_agent = function(context)
      rejected = create_agent(context)
      rejected.subscribe_activity = function()
        error("activity registration failed")
      end
      return rejected
    end

    draft:set_input("retained registration draft")
    local run, err = draft:send("retained registration draft")

    assert.is_nil(run)
    assert.matches("activity registration failed", assert(err).message)
    assert.is_true(assert(rejected):is_destroyed())
    assert.is_false(draft:is_destroyed())
    assert.is_nil(draft:agent())
    assert.are.equal(view, draft:view())
    assert.are.equal(presenter, draft:presenter())
    assert.are.equal(dialogs, draft:dialogs())
    assert.are.equal("retained registration draft", draft:get_input())
    assert.are.same({}, applet:agents())
  end)

  it("restores the exact draft when initial Agent preparation fails", function()
    local model = fake_model.new({})
    function model:stream() error("model construction failed") end
    local failing = true
    setup(model, { _apis = { ["fake-api"] = function()
      if failing then error("model construction failed") end
      return model
    end } })
    assert(applet:toggle())
    local draft = applet:foreground_applet()
    assert(draft)

    submit("retry me")
    assert(vim.wait(1000, function()
      return #applet:agents() == 0
    end, 5))
    assert.are.equal(draft, applet:retained_draft("pi"))
    assert.is_nil(draft:agent())
    assert.are.equal("retry me", draft:get_input())

    failing = false
    submit("retry me")
    assert(vim.wait(1000, function()
      return #applet:agents() == 1
    end, 5))
    assert.are.equal(draft, assert(applet:agents()[1]):applet())
  end)

  it("commits an unbound window position into the constructed Agent", function()
    setup(fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "created" } }),
    } }))
    assert(applet:toggle())
    local draft = applet:foreground_applet()
    assert(draft)
    assert.are.equal("left", applet:set_position("left"))
    assert.are.equal("left", draft.position)

    submit("positioned")
    assert(vim.wait(1000, function()
      local agent = applet:active_agent()
      return agent and not agent:is_running()
    end, 5))
    local agent = applet:active_agent()
    assert(agent)
    assert.are.equal("left", draft.position)
    assert.are.equal("left", assert(draft:view()).position)
    assert.are.equal("left", agent:snapshot().context.position)
  end)

  it("presents Profile context and Workspace history before construction", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local root = require("neoagent.fs").canonical(vim.fn.getcwd())
    local history = require("neoagent.input_history").new({
      directory = directory,
      root = root,
    })
    assert(history:add("earlier prompt"))
    setup(fake_model.new({}), {
      persistence = {
        enabled = true,
        workspace_settings = false,
        directory = directory,
      },
    })

    assert(applet:toggle())

    local view = applet:view()
    assert(view)
    assert.are.equal("fake/test", view.context.model)
    assert.are.equal("medium", view.context.thinking)
    assert.are.same({ "earlier prompt" }, applet:input_history())
    assert.are.same({}, applet:agents())
  end)

  it("selects the first available model when no preference is configured", function()
    local model = fake_model.new({})
    local options = configuration(model)
    options.default_model = nil
    options.providers = {
      zeta = { api = "fake-api", models = { second = {} } },
      alpha = { api = "fake-api", models = { first = {} } },
    }
    applet = neoagent.setup(options)

    assert(applet:toggle())

    assert.are.equal("alpha/first", assert(applet:view()).context.model)
    assert.are.same({}, applet:agents())

    applet:destroy()
    options.providers = {}
    applet = neoagent.setup(options)
    assert(applet:toggle())
    assert.are.equal("no model", assert(applet:view()).context.model)
    assert.are.same({}, applet:agents())
  end)

  it("persists a draft model only when its first message is accepted", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local settings = require("neoagent.workspace_settings").new({
      directory = directory,
      root = vim.fn.getcwd(),
    })
    assert(settings:write({
      default_model = { provider = "fake", model = "test" },
      agents = { pi = {
      } },
    }))
    local response = fake_model.assistant({ { type = "text", text = "saved" } })
    response.message.model = "other"
    setup(fake_model.new({ { result = response } }), {
      persistence = {
        enabled = true,
        workspace_settings = true,
        directory = directory,
      },
      providers = {
        fake = { api = "fake-api", models = { test = {}, other = {} } },
      },
    })
    assert(applet:toggle())

    assert.are.same({ provider = "fake", model = "other" },
      applet:set_model("fake", "other"))
    assert.are.same({ provider = "fake", model = "test" },
      assert(settings:load()).default_model)
    assert.are.same({}, applet:agents())

    submit("remember this model")

    assert(vim.wait(1000, function()
      local agent = applet:active_agent()
      return agent and not agent:is_running()
    end, 5))
    local agent = applet:active_agent()
    assert(agent)
    assert.are.same({ provider = "fake", model = "other" },
      assert(settings:load()).default_model)
    assert.are.same({ provider = "fake", model = "other" },
      assert(agent:get_session():state()).model)
  end)

  it("persists an explicit draft thinking level on first acceptance", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local settings = require("neoagent.workspace_settings").new({
      directory = directory,
      root = vim.fn.getcwd(),
    })
    assert(settings:write({
      default_model = { provider = "fake", model = "test" },
      agents = { pi = {
        default_thinking_level = "medium",
      } },
    }))
    setup(fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "saved" } }),
    } }), {
      persistence = {
        enabled = true,
        workspace_settings = true,
        directory = directory,
      },
      providers = { fake = { api = "fake-api", models = { test = {
        thinking = { medium = {}, xhigh = {} },
      } } } },
    })
    assert(applet:toggle())

    assert.are.equal("xhigh", applet:set_thinking_level("xhigh"))
    assert.are.equal("medium",
      assert(assert(settings:load()).agents.pi).default_thinking_level)

    submit("remember this thinking level")

    assert(vim.wait(1000, function()
      local agent = applet:active_agent()
      return agent and not agent:is_running()
    end, 5))
    local agent = applet:active_agent()
    assert(agent)
    assert.are.equal("xhigh", assert(agent:get_session():state()).thinking_level)
    local stored = assert(require("neoagent.storage").open(
      assert(assert(agent:get_session():metadata()).path),
      require("neoagent.workspace_storage").new(settings:metadata().directory)))
    assert.are.equal("xhigh", stored:state().thinking_level)
    assert.are.equal("xhigh", assert(assert(stored:entries()[1]).request).thinking_level)
    assert.are.equal("xhigh",
      assert(assert(settings:load()).agents.pi).default_thinking_level)
  end)

  it("restores workspace preferences into the first lazy Profile draft", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local settings = require("neoagent.workspace_settings").new({
      directory = directory,
      root = vim.fn.getcwd(),
    })
    assert(settings:write({
      default_model = { provider = "fake", model = "remembered" },
      agents = { pi = {
        default_thinking_level = "high",
      } },
      ui_position = "left",
    }))
    setup(fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "bound" } }),
    } }), {
      persistence = {
        enabled = true,
        workspace_settings = true,
        directory = directory,
      },
      providers = {
        fake = {
          api = "fake-api",
          models = { test = {}, remembered = { thinking = { high = {} } } },
        },
      },
    })

    assert(applet:toggle())

    local draft = applet:foreground_applet()
    assert(draft)
    assert.are.same({}, applet:agents())
    assert.are.equal("fake/remembered", assert(applet:view()).context.model)
    assert.are.equal("high", assert(applet:view()).context.thinking)
    assert.are.equal("left", assert(applet:view()).position)
    assert.are.same({}, assert(applet:get_draft_options(draft)))

    submit("bind remembered preferences")
    assert(vim.wait(1000, function()
      local agent = applet:active_agent()
      return agent and not agent:is_running()
    end, 5))
    local agent = applet:active_agent()
    assert(agent)
    assert.is_table(agent:get_session())
    assert.are.equal("fake/remembered", agent:snapshot().context.model)
    assert.are.equal("high", agent:get_thinking_level())
  end)

  it("warns and falls back from unsafe Workspace model preferences", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local settings = require("neoagent.workspace_settings").new({
      directory = directory,
      root = vim.fn.getcwd(),
    })
    assert(settings:write({
      default_model = { provider = "", model = "bad\nmodel" },
      agents = { pi = {
      } },
    }))
    ---@type [string, integer?][]
    local notifications = {}
    local original_notify = vim.notify
    vim.notify = function(message, level)
      notifications[#notifications + 1] = { message, level }
    end
    local ok, err = pcall(function()
      setup(fake_model.new({}), {
        persistence = {
          enabled = true,
          workspace_settings = true,
          directory = directory,
        },
      })
      assert(applet:toggle())
    end)
    vim.notify = original_notify

    assert(ok, err)
    assert.are.equal("fake/test", assert(applet:view()).context.model)
    local warning = assert(find(notifications, function(entry)
      return entry[1]:find("workspace default_model is invalid", 1, true)
    end))
    assert.are.equal(vim.log.levels.WARN, warning[2])
  end)

  it("rejects an unsupported workspace setting without applying it", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local settings = require("neoagent.workspace_settings").new({
      directory = directory,
      root = vim.fn.getcwd(),
    })
    assert(settings:write({ controllers = { Neo = {
      default_model = { provider = "fake", model = "obsolete" },
    } } }))
    ---@type [string, integer?][]
    local notifications = {}
    local original_notify = vim.notify
    vim.notify = function(message, level)
      notifications[#notifications + 1] = { message, level }
    end

    local ok, err = pcall(function()
      setup(fake_model.new({}), {
        persistence = {
          enabled = true,
          workspace_settings = true,
          directory = directory,
        },
      })
      assert(applet:toggle())
    end)
    vim.notify = original_notify

    assert(ok, err)
    assert.are.equal("fake/test", assert(applet:view()).context.model)
    local warning = assert(find(notifications, function(entry)
      return entry[1]:find(settings.settings_path, 1, true) ~= nil
    end))
    assert.matches("unsupported workspace setting", warning[1])
    assert.matches("update or delete", warning[1])
    assert.are.equal(vim.log.levels.WARN, warning[2])
  end)

  it("reports malformed workspace settings without blocking the first toggle", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local settings = require("neoagent.workspace_settings").new({
      directory = directory,
      root = vim.fn.getcwd(),
    })
    assert(settings:write({}))
    assert(require("neoagent.fs").write_all(
      settings.settings_path, "{]", "w", 384))
    ---@type [string, integer?][]
    local notifications = {}
    local original_notify = vim.notify
    vim.notify = function(message, level)
      notifications[#notifications + 1] = { message, level }
    end

    local ok, err = pcall(function()
      setup(fake_model.new({}), {
        persistence = {
          enabled = true,
          workspace_settings = true,
          directory = directory,
        },
      })
      assert(applet:toggle())
    end)
    vim.notify = original_notify

    assert(ok, err)
    assert.are.equal("fake/test", assert(applet:view()).context.model)
    local warning = assert(find(notifications, function(entry)
      return entry[1]:find(settings.settings_path, 1, true) ~= nil
    end))
    assert.matches("Invalid workspace settings", warning[1])
    assert.matches("outdated", warning[1])
    assert.matches("update or delete", warning[1])
    assert.are.equal(vim.log.levels.WARN, warning[2])
  end)

  it("stages draft controls without constructing an Agent", function()
    setup(fake_model.new({}), {
      providers = {
        fake = { api = "fake-api", models = {
          test = { thinking = { off = {}, medium = {}, high = {} } },
          other = { thinking = { off = {}, medium = {}, high = {} } },
        } },
      },
    })

    assert.are.equal("draft text", applet:set_input("draft text"))
    assert.are.equal("draft text", applet:get_input())
    assert.are.equal("left", applet:set_position("left"))
    assert.are.equal("pi", applet:set_transcript_style("pi"))
    assert.are.equal(require("neoagent.ui.renderers").codex,
      applet:set_renderer(require("neoagent.ui.renderers").codex))
    assert.are.same({ provider = "fake", model = "other" },
      applet:set_model("fake", "other"))
    assert.are.same({ "off", "medium", "high" },
      applet:available_thinking_levels())
    local missing, missing_err = applet:set_model("fake", "missing")
    assert.is_nil(missing)
    assert.matches("Unknown model: fake/missing", assert(missing_err).message)
    local unsupported, unsupported_err = applet:set_thinking_level("low")
    assert.is_nil(unsupported)
    assert.matches("is not supported by fake/other", assert(unsupported_err).message)
    assert.are.equal("high", applet:cycle_thinking_level())

    local draft = applet:retained_draft("pi")
    assert(draft)
    assert.are.same({
      default_model = { provider = "fake", model = "other" },
      default_thinking_level = "high",
      ui = { position = "left", style = "pi", renderer = require("neoagent.ui.renderers").codex },
    }, assert(applet:get_draft_options(draft)))
    assert.are.equal("fake/other", assert(draft:view()).context.model)
    assert.are.equal("high", assert(draft:view()).context.thinking)
    assert.are.same({}, applet:agents())
  end)

  it("constructs from a direct first send without opening a draft", function()
    setup(fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "created" } }),
    } }))

    local run = assert(applet:send("direct first message"))
    assert(type(run) == "table")

    assert(vim.wait(1000, function()
      return run:is_done() and #applet:agents() == 1
    end, 5))
    assert.are.equal("direct first message",
      assert(assert(applet:agents()[1]):get_session():messages()[1]).content)
  end)

  it("selects a model into an unbound Profile draft", function()
    setup(fake_model.new({}), {
      providers = {
        fake = { api = "fake-api", models = { test = {}, other = {} } },
      },
    })

    assert(applet:select_model())
    assert(applet:open())
    local _, request = presentation.active(applet)
    ---@type string?
    local selected
    assert(request.kind == "select")
    for _, item in ipairs(assert(request.items)) do
      if item.label == "fake/other" then selected = item.id break end
    end
    assert(selected)
    presentation.choose(applet, selected)

    local draft = applet:retained_draft("pi")
    assert(draft)
    assert(vim.wait(1000, function()
      local options = applet:get_draft_options(draft)
      return options and options.default_model
        and options.default_model.model == "other"
    end, 5))
    assert.are.equal("fake/other", assert(draft:view()).context.model)
    assert.are.same({}, applet:agents())
  end)

  it("selects history and resumes a stored session from an unbound draft", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local session = assert(require("neoagent.profile_sessions").new({
      profile_id = "pi",
      workspace = vim.fn.getcwd(),
      persistence = { enabled = true, directory = directory },
    }))
    assert(session:append({
      role = "user", content = "stored", timestamp = 1,
    }))
    local root = require("neoagent.fs").canonical(vim.fn.getcwd())
    local history = require("neoagent.input_history").new({
      directory = directory,
      root = root,
    })
    assert(history:add("earlier prompt"))
    setup(fake_model.new({}), {
      persistence = {
        enabled = true,
        workspace_settings = false,
        directory = directory,
      },
    })
    assert(applet:toggle())
    local draft = applet:foreground_applet()
    assert(draft)

    assert(draft:select_input_history())
    local _, history_request = presentation.active(applet)
    presentation.choose(applet, assert(assert(history_request.items)[1]).id)
    assert(vim.wait(1000, function()
      return draft:get_input() == "earlier prompt"
    end, 5))

    assert(applet:resume())
    local _, resume_request = presentation.active(applet)
    presentation.choose(applet, assert(assert(resume_request.items)[1]).id)
    assert(vim.wait(1000, function()
      local agent = applet:active_agent()
      return agent and agent:get_session()
        and assert(agent:get_session():messages()[1]).content == "stored"
    end, 5))
    assert.is_true(applet:is_open())
  end)

  it("resumes through the stored Profile and reuses one live Session owner", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local session = assert(require("neoagent.profile_sessions").new({
      profile_id = "pi",
      workspace = vim.fn.getcwd(),
      persistence = { enabled = true, directory = directory },
    }))
    assert(session:append({
      role = "user", content = "owned once", timestamp = 1,
    }, { model = { provider = "fake", model = "test" } }))
    setup(fake_model.new({}), {
      persistence = { enabled = true, directory = directory },
    })
    assert(applet:new("chat"))
    assert(applet:profile("pi")).label = "Renamed Neo"

    local first = applet:resume(assert(session:metadata()).path)
    assert(first)
    assert(type(first) == "table")

    assert.are.equal("pi", first:profile_id())
    assert.are.equal("Renamed Neo", first:label())
    assert.are.equal(session:id(), first:get_session():id())
    assert.are.equal(1, #applet:agents())
    assert(first:applet()):close()

    local duplicate = applet:resume(assert(session:metadata()).path)
    assert(duplicate)

    assert.are.equal(first, duplicate)
    assert.are.equal(1, #applet:agents())
    assert.are.equal(first, applet:active_agent())

    assert.is_true(applet:destroy_agent(first))
    local resumed = assert(applet:resume(assert(session:metadata()).path))
    assert(type(resumed) == "table")
    assert.are_not.equal(first, resumed)
    assert.are.equal(session:id(), resumed:get_session():id())
    assert.are.equal(1, #applet:agents())
  end)

  it("rejects Profile-free and unavailable Sessions", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local unassigned = require("neoagent.storage").new({
      directory = directory,
      cwd = vim.fn.getcwd(),
      metadata = { foreign = "unassigned" },
    })
    assert(unassigned:append({
      role = "user", content = "unassigned", timestamp = 1,
    }))
    local unavailable = assert(require("neoagent.profile_sessions").new({
      profile_id = "removed-profile",
      workspace = vim.fn.getcwd(),
      persistence = { enabled = true, directory = directory },
    }))
    assert(unavailable:append({
      role = "user", content = "unavailable", timestamp = 2,
    }))
    local unassigned_before = assert(require("neoagent.fs").read(
      unassigned:metadata().path))
    setup(fake_model.new({}), {
      persistence = { enabled = true, directory = directory },
    })

    local direct, direct_err = applet:resume(unassigned:metadata().path)
    assert.is_nil(direct)
    assert.are.equal("profile", assert(direct_err).kind)
    direct, direct_err = applet:resume(assert(unavailable:metadata()).path)
    assert.is_nil(direct)
    assert.are.equal("profile", assert(direct_err).kind)
    assert.matches("removed%-profile", assert(direct_err).message)
    assert.are.same({}, applet:agents())

    assert.is_nil((applet:resume()))
    assert.are.same({}, applet:agents())
    assert.are.equal(unassigned_before,
      assert(require("neoagent.fs").read(unassigned:metadata().path)))
  end)

  it("copies complete Sessions into independent same- and cross-Profile Agents", function()
    local selected_response = fake_model.assistant({
      { type = "text", text = "one" },
    })
    selected_response.message.provider = "fake"
    selected_response.message.model = "selected"
    local models = {
      default = fake_model.new({}),
      selected = fake_model.new({
        { result = selected_response },
      }),
    }
    models.default.provider, models.default.id = "fake", "default"
    models.selected.provider, models.selected.id = "fake", "selected"
    setup(models.default, {
      default_model = { provider = "fake", model = "default" },
      providers = { fake = { api = "fake-api", models = {
        default = {},
        selected = {},
      } } },
      _apis = { ["fake-api"] = function(resolved)
        return models[resolved.model_id]
      end },
    })
    assert(applet:toggle())
    assert(neoagent.set_model("fake", "selected"))
    submit("copy source")
    assert(vim.wait(1000, function()
      local agent = applet:active_agent()
      return agent and not agent:is_running()
    end, 5))
    local source = applet:active_agent()
    assert(source)
    local source_snapshot = source:get_session():snapshot()
    assert(source_snapshot)

    assert(applet:copy_session())
    local _, request = presentation.active(applet)
    assert.are.equal("profile:pi", assert(assert(request.items)[1]).id)
    presentation.choose(applet, "profile:pi")
    assert(vim.wait(1000, function() return #applet:agents() == 2 end, 5))
    local duplicate = applet:active_agent()
    assert(duplicate)
    assert.are.equal("pi", duplicate:profile_id())
    assert.are.equal(models.selected, rawget(assert(duplicate:get_model()), "_model"))
    assert.are_not.equal(assert(source):get_session():id(), duplicate:get_session():id())
    assert.are.same(source_snapshot.entries, duplicate:get_session():entries())
    assert.are.equal(source_snapshot.leaf_id, duplicate:get_session():leaf_id())
    assert.are.same(source_snapshot, assert(source):get_session():snapshot())
    assert.are.equal(assert(source):get_session():id(),
      assert(assert(assert(duplicate:get_session():metadata()).data).neoagent.derivation).sourceSessionId)

    assert(applet:select(source))
    assert(applet:copy_session())
    _, request = presentation.active(applet)
    presentation.choose(applet, "profile:chat")
    assert(vim.wait(1000, function() return #applet:agents() == 3 end, 5))
    local chat = applet:active_agent()
    assert(chat)
    assert.are.equal("chat", chat:profile_id())
    assert.are.equal(models.default, rawget(assert(chat:get_model()), "_model"))
    assert.are.equal("selected", assert(assert(chat:get_session():state()).model).model)
    assert.are.same(source_snapshot.entries, chat:get_session():entries())
    assert.are.same(source_snapshot, assert(source):get_session():snapshot())
  end)

  require("tests.helpers.async_test")("enforces copy visibility, content, activity, and cancellation boundaries", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local empty_source = assert(require("neoagent.profile_sessions").new({
      profile_id = "pi",
      workspace = vim.fn.getcwd(),
      persistence = { enabled = false },
    }))
    local empty = assert(require("neoagent.profile_sessions").derive(
      empty_source, {
        kind = "copy",
        source_profile_id = "pi",
        target_profile_id = "pi",
        workspace = vim.fn.getcwd(),
        persistence = { enabled = true, directory = directory },
      }))
    ---@type Neoagent.AwaitCallbacks<string>?
    local pending
    local model = fake_model.new({})
    model.id = "test"
    function model:stream(opts)
      return async.run(function()
        local text = async.await(function(done)
          pending = done
          return function() end
        end)
        return fake_model.assistant({ { type = "text", text = text } })
      end, {
        on_event = opts.on_event,
        on_done = opts.on_done,
        error_kind = "model",
      })
    end
    setup(model, {
      persistence = { enabled = true, directory = directory },
    })
    assert(applet:toggle())

    local copied, err = applet:copy_session()
    assert.is_nil(copied)
    assert.are.equal("session", assert(err).kind)
    assert.matches("bound Agent", assert(err).message)

    local source = applet:resume(assert(empty:metadata()).path)
    assert(source)
    assert(type(source) == "table")
    local notices = {}
    local presenter = source:presenter()
    local notify = presenter.notify
    function presenter:notify(request, level)
      notices[#notices + 1] = type(request) == "table" and request.message or request
      return notify(self, request, level)
    end
    copied, err = applet:copy_session()
    assert.is_nil(copied)
    assert.matches("accepted user message", assert(err).message)

    submit("running source")
    assert(vim.wait(1000, function() return pending ~= nil end, 5))
    copied, err = applet:copy_session()
    assert.is_nil(copied)
    assert.matches("running", assert(err).message)
    assert(pending).resolve("finished")
    assert(vim.wait(1000, function() return not source:is_running() end, 5))
    local source_session = source:get_session()
    local path = source_session.path
    source_session.path = function()
      return nil, require("neoagent.util").error("session", "copy path is unavailable")
    end
    copied, err = applet:copy_session()
    source_session.path = path
    assert.is_nil(copied)
    assert.matches("copy path is unavailable", assert(err).message)
    local snapshot = source_session.snapshot
    source_session.snapshot = function()
      return nil, require("neoagent.util").error("session", "copy snapshot is unavailable")
    end
    copied, err = applet:copy_session()
    source_session.snapshot = snapshot
    assert.is_nil(copied)
    assert.matches("copy snapshot is unavailable", assert(err).message)
    local before = assert(source_session:snapshot())

    assert(applet:copy_session())
    presentation.cancel(applet)
    assert(vim.wait(1000, function()
      return source:presenter():snapshot().active == nil
    end, 5))
    assert.are.equal(1, #applet:agents())
    assert.are.same(before, source:get_session():snapshot())

    assert(applet:select_fork())
    presentation.cancel(applet)
    assert(vim.wait(1000, function()
      return source:presenter():snapshot().active == nil
    end, 5))
    assert.are.equal(1, #applet:agents())
    assert.are.same(before, source:get_session():snapshot())

    pending = nil
    assert(applet:copy_session())
    local active_run = assert(source:send("run during Profile selection"))
    assert(type(active_run) == "table")
    assert(vim.wait(1000, function() return pending ~= nil end, 5))
    local forked, fork_err = applet:select_fork()
    assert.is_nil(forked)
    assert.matches("running", assert(fork_err).message)
    presentation.choose(applet, "profile:pi")
    assert(vim.wait(1000, function()
      return source:presenter():snapshot().active == nil
        and vim.tbl_contains(notices, "neoagent: Cannot copy while the Agent is running")
    end, 5))
    local copy_pending = assert(pending)
    ---@cast copy_pending Neoagent.AwaitCallbacks<string>
    copy_pending.resolve("finished again")
    assert(vim.wait(1000, function()
      return active_run:is_done() and not source:is_running()
    end, 5))
    assert.are.equal(1, #applet:agents())

    assert(applet:copy_session())
    snapshot = source_session.snapshot
    source_session.snapshot = function()
      return nil, require("neoagent.util").error("session", "current copy snapshot is unavailable")
    end
    presentation.choose(applet, "profile:pi")
    assert(vim.wait(1000, function()
      return source:presenter():snapshot().active == nil
        and vim.tbl_contains(notices, "neoagent: current copy snapshot is unavailable")
    end, 5))
    source_session.snapshot = snapshot
    assert.are.equal(1, #applet:agents())

    assert(applet:select_fork())
    pending = nil
    active_run = assert(source:send("run during fork selection"))
    assert(vim.wait(1000, function()
      return pending ~= nil
    end, 5))
    local _, fork_request = presentation.active(applet)
    presentation.choose(applet, assert(assert(fork_request.items)[1]).id)
    assert(vim.wait(1000, function()
      return source:presenter():snapshot().active == nil
        and vim.tbl_contains(notices, "neoagent: Cannot derive a Session while its Agent is running")
    end, 5))
    local fork_pending = assert(pending)
    ---@cast fork_pending Neoagent.AwaitCallbacks<string>
    fork_pending.resolve("finished fork race")
    assert(vim.wait(1000, function()
      return active_run:is_done() and not source:is_running()
    end, 5))
    assert.are.equal(1, #applet:agents())

    assert(applet:copy_session())
    assert(source:get_session():append({
      role = "user", content = "changed during Profile selection",
    }))
    presentation.choose(applet, "profile:pi")
    assert(vim.wait(1000, function()
      return source:presenter():snapshot().active == nil
        and vim.tbl_contains(notices, "neoagent: Source Session changed while selecting a Profile")
    end, 5))
    assert.are.equal(1, #applet:agents())

    assert(applet:close())
    copied, err = applet:copy_session()
    assert.is_nil(copied)
    assert.matches("visible bound Agent", assert(err).message)
  end)

  it("uses target Profile defaults on the next turn of a cross-Profile copy", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local settings = require("neoagent.workspace_settings").new({
      directory = directory,
      root = vim.fn.getcwd(),
    })
    assert(settings:write({
      agents = { chat = {
        default_model = { provider = "fake", model = "target" },
      } },
    }))
    local source_response = fake_model.assistant({
      { type = "text", text = "source reply" },
    })
    source_response.message.provider = "fake"
    source_response.message.model = "source"
    local target_response = fake_model.assistant({
      { type = "text", text = "target reply" },
    })
    target_response.message.provider = "fake"
    target_response.message.model = "target"
    local models = {
      source = fake_model.new({ { result = source_response } }),
      target = fake_model.new({ { result = target_response } }),
    }
    models.source.provider, models.source.id = "fake", "source"
    models.target.provider, models.target.id = "fake", "target"
    setup(models.source, {
      persistence = {
        enabled = true,
        workspace_settings = true,
        directory = directory,
      },
      default_model = { provider = "fake", model = "source" },
      providers = { fake = { api = "fake-api", models = {
        source = {},
        target = {},
      } } },
      _apis = { ["fake-api"] = function(resolved)
        return models[resolved.model_id]
      end },
    })
    assert(applet:toggle())
    submit("source turn")
    assert(vim.wait(1000, function()
      local agent = applet:active_agent()
      return agent and not agent:is_running()
    end, 5))
    local source = applet:active_agent()
    assert(source)
    local before = assert(assert(source):get_session():snapshot())
    local settings_before = assert(settings:load())

    assert(applet:copy_session())
    presentation.choose(applet, "profile:chat")
    assert(vim.wait(1000, function()
      local agent = applet:active_agent()
      return #applet:agents() == 2 and agent
        and agent:profile_id() == "chat"
    end, 5))
    local chat = applet:active_agent()
    assert(chat)
    assert.are.equal(models.target, rawget(assert(chat:get_model()), "_model"))
    assert.are.equal("source", assert(assert(chat:get_session():state()).model).model)
    assert.are.same(settings_before, assert(settings:load()))

    local source_user = assert(find(chat:get_session():entries(), function(entry)
        return entry.type == "message" and entry.message.role == "user"
      end))
    assert(chat:branch(source_user.id))
    assert.are.equal(models.target, rawget(assert(chat:get_model()), "_model"))

    submit("target turn")
    assert(vim.wait(1000, function() return not chat:is_running() end, 5))
    assert.are.equal("target", assert(assert(chat:get_session():state()).model).model)
    assert.are.equal(1, #models.target.requests)
    assert.are.equal("target turn",
      assert(assert(models.target.requests[1]).messages[#assert(models.target.requests[1]).messages]).content)
    assert.are.same(before, assert(source):get_session():snapshot())
  end)

  it("cancels pending attachment imports on destruction without publishing a derived Agent", function()
    setup(fake_model.new({ { result = fake_model.assistant({ { type = "text", text = "ready" } }) } }))
    assert(applet:toggle())
    local sent = assert(applet:send("synthetic source"))
    assert(type(sent) == "table")
    assert(vim.wait(1000, function() return sent:is_done() end))
    local source = applet:active_agent()
    assert(source)
    local session = source:get_session()
    local image = require("tests.helpers.attachments").new(session:files()).image("image")
    assert(session:append({ role = "user", content = { image } }))
    local snapshot = assert(session:snapshot())
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local target = assert(applet:draft("pi"))
    assert(applet:update_draft_options({ persistence = { enabled = true, directory = directory, workspace_settings = false } }, target))
    local created, create_agent = 0, compositions.create_agent
    assert(create_agent)
    ---@type fun(context: Neoagent.ProfileAgentContext): Neoagent.Agent
    compositions.create_agent = function(...)
      created = created + 1
      return create_agent(...)
    end
    local closed = 0
    ---@type Neoagent.AwaitCallbacks<string>?
    local pending
    session:files().open = function(_, maximum)
      return require("neoagent.files").reader({ file_id = image.file_id, bytes = image.bytes }, maximum, function()
        return async.await(function(done) pending = done end)
      end, function() closed = closed + 1; return true end)
    end
    local operation = applet:fork()
    assert(operation)
    assert(vim.wait(1000, function() return pending ~= nil end))
    assert.is_true(applet.derivations[operation])
    applet:destroy()
    assert(pending).resolve("image")
    assert(vim.wait(1000, function() return operation:is_done() and next(applet.derivations) == nil end))
    assert.is_false(assert(operation:result()).ok)
    assert.are.equal(1, closed)
    assert.are.equal(0, created)
    assert.are.same(snapshot, session:snapshot())
    assert.are.same({}, require("neoagent.storage").list(directory, vim.fn.getcwd()))
  end)

  it("reports a durable Session when its derived Agent cannot be built", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local response = fake_model.assistant({ { type = "text", text = "source" } })
    response.message.provider = "fake"
    response.message.model = "test"
    local model = fake_model.new({ { result = response } })
    setup(model, {
      persistence = { enabled = true, directory = directory },
    })
    assert(applet:toggle())
    submit("durable source")
    assert(vim.wait(1000, function()
      local agent = applet:active_agent()
      return agent and not agent:is_running()
    end, 5))
    local source = applet:active_agent()
    assert(source)
    local source_snapshot = source:get_session():snapshot()
    assert(source_snapshot)
    local profile = applet:profile("pi")
    assert(profile)
    ---@type fun(context: Neoagent.ProfileAppletContext): Neoagent.AgentApplet
    local create_applet = compositions.create_applet
    assert(create_applet)
    ---@type fun(context: Neoagent.ProfileAppletContext): Neoagent.AgentApplet
    compositions.create_applet = function()
      error("derived draft construction failed")
    end

    local missing_draft, draft_err = applet:fork()
    compositions.create_applet = create_applet
    assert.is_nil(missing_draft)
    assert.matches("derived draft construction failed", assert(draft_err).message)
    assert.are.equal(1, #require("neoagent.profile_sessions").list({
      enabled = true,
      directory = directory,
    }, vim.fn.getcwd()))
    assert.are.equal(source, applet:select(source))

    ---@type fun(context: Neoagent.ProfileAgentContext): Neoagent.Agent
    local create_agent = compositions.create_agent
    assert(create_agent)
    ---@type fun(context: Neoagent.ProfileAgentContext): Neoagent.Agent
    compositions.create_agent = function()
      error(require("neoagent.util").error("agent", "derived construction failed", "synthetic host unavailable"), 0)
    end

    local derived = applet:fork()
    assert(derived)
    assert(vim.wait(1000, function() return derived:is_done() end))
    local result = derived:result()
    assert(result)
    assert(result.ok == false)
    local err = result.error
    ---@cast err Neoagent.PublishedSessionError

    compositions.create_agent = create_agent
    assert.is_string(assert(err).session_path)
    assert.is_true(assert(err).session_created)
    assert.matches("derived construction failed: synthetic host unavailable", tostring(err.detail))
    assert.is_truthy((assert(assert(err).message):find(assert(err).session_path, 1, true)))
    assert(vim.uv.fs_stat(assert(err).session_path))
    assert.are.same(source_snapshot, assert(source):get_session():snapshot())
    local listed = require("neoagent.profile_sessions").list({
      enabled = true,
      directory = directory,
    }, vim.fn.getcwd())
    assert.is_not_nil(find(listed, function(item)
      return item.path == assert(err).session_path
    end))

    local resumed = assert(applet:resume(assert(err).session_path))
    assert(type(resumed) == "table")
    assert.are_not.equal(assert(source):get_session():id(), resumed:get_session():id())
  end)

  it("reports and reuses a derived Agent after activation failure", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local response = fake_model.assistant({ {
      type = "text", text = "source",
    } })
    response.message.provider = "fake"
    response.message.model = "test"
    setup(fake_model.new({ { result = response } }), {
      persistence = { enabled = true, directory = directory },
    })
    assert(applet:toggle())
    submit("durable activation source")
    assert(vim.wait(1000, function()
      local agent = applet:active_agent()
      return agent and not agent:is_running()
    end, 5))
    local source = applet:active_agent()
    assert(source)
    local activate = applet._activate
    ---@type Neoagent.Agent?
    local registered
    function applet:_activate(surface, agent)
      if agent and agent ~= source then
        registered = agent
        return nil, require("neoagent.util").error("ui", "derived activation rejected")
      end
      return activate(self, surface, agent)
    end

    local derived = applet:fork()
    assert(derived)
    assert(vim.wait(1000, function() return derived:is_done() end))
    local result = derived:result()
    assert(result)
    assert(result.ok == false)
    local err = result.error
    ---@cast err Neoagent.PublishedSessionError
    applet._activate = activate

    assert.matches("derived activation rejected", tostring(assert(err).detail))
    assert.is_true(assert(err).session_created)
    assert.is_string(assert(err).session_path)
    assert.are.equal(assert(registered):id(), assert(err).agent_id)
    assert.is_false(assert(registered):is_destroyed())
    assert.are.equal(registered, assert(applet:record((assert(registered)))).agent)

    local resumed = assert(applet:resume(assert(err).session_path))
    assert(type(resumed) == "table")
    assert.are.equal(registered, resumed)
    assert.are.equal(registered, applet:active_agent())
  end)

  it("retains Profile drafts independently for each Workspace", function()
    local first = vim.fn.tempname()
    local second = vim.fn.tempname()
    paths[#paths + 1], paths[#paths + 2] = first, second
    vim.fn.mkdir(first, "p")
    vim.fn.mkdir(second, "p")
    setup(fake_model.new({}))

    local first_draft = applet:draft("pi", first)
    assert(first_draft)
    assert.are.equal("first", first_draft:set_input("first"))
    local second_draft = applet:draft("pi", second)
    assert(second_draft)
    assert.are.equal("second", second_draft:set_input("second"))

    assert.are_not.equal(first_draft, second_draft)
    assert.are.equal(first_draft, applet:retained_draft("pi", first))
    assert.are.equal(second_draft, applet:retained_draft("pi", second))
    assert.are.equal("first", first_draft:get_input())
    assert.are.equal("second", second_draft:get_input())
  end)

  it("keeps sandbox controls scoped to the selected Profile draft", function()
    setup(fake_model.new({}))
    assert(applet:new("chat"))
    local chat = applet:foreground_applet()
    assert(chat)
    assert.are.equal("chat", chat.profile)

    local status, err = neoagent.set_sandbox_enabled(true)

    assert.is_nil(status)
    assert.are.equal("sandbox", assert(err).kind)
    assert.is_false(assert(applet:_resolve("chat")).config.sandbox.enabled)
    assert.is_true(assert(assert(assert(applet:profile("pi")).defaults).sandbox).enabled)
    assert.are.same({}, applet:agents())
  end)

  it("stages Codex draft sandbox controls and binds the selected state", function()
    local model = fake_model.new({ { result = fake_model.assistant({ { type = "text", text = "ready" } }) } })
    model.api = "openai-codex-responses"
    model.compact = function()
      error("unexpected native compaction")
    end
    setup(model, {
      providers = { fake = { api = "openai-codex-responses", base_url = "https://example.test",
        models = { test = {} } } },
      _apis = { ["openai-codex-responses"] = function() return model end },
    })
    assert(applet:new("codex"))
    assert.are.equal("codex", assert(applet:foreground_applet()).profile)
    assert.is_true(neoagent.sandbox_info().enabled)
    assert.is_true(assert(neoagent.set_sandbox_enabled(true)).enabled)
    assert.is_true(neoagent.sandbox_info().enabled)
    assert.is_false(assert(neoagent.set_sandbox_enabled(false)).enabled)
    assert.is_false(neoagent.sandbox_info().enabled)
    assert.is_true(assert(neoagent.set_sandbox_enabled(true)).enabled)
    assert(applet:send("bind the selected sandbox"))
    assert(vim.wait(1000, function()
      local agent = applet:agents()[1]
      local record = agent and applet:record(agent)
      return record and record.draft_rollback == nil
    end, 5))
    local agent = applet:agents()[1]
    assert(agent)
    assert.are.equal("codex", agent:profile_id())
    assert.is_true(assert(agent:get_toolset().sandbox):status().enabled)
  end)

  it("does not commit one Pi draft's sandbox choice into its Profile", function()
    setup(fake_model.new({}))
    assert(applet:new("pi"))
    assert.is_false(assert(neoagent.set_sandbox_enabled(false)).enabled)

    applet:send("host draft")
    assert(vim.wait(1000, function()
      local agent = applet:agents()[1]
      local record = agent and applet:record(agent)
      return #applet:agents() == 1
        and record and record.draft_rollback == nil
    end, 5))
    local first = applet:agents()[1]
    assert(first)
    assert.is_false(assert(first:get_toolset().sandbox):status().enabled)

    assert(applet:new("pi"))
    assert.is_true(neoagent.sandbox_info().enabled)
    assert.is_true(assert(assert(assert(applet:profile("pi")).defaults).sandbox).enabled)
  end)

  it("inspects static sandbox state without allocating a draft", function()
    setup(fake_model.new({}))
    local profile = applet:profile("pi")
    assert(profile)
    ---@type fun(context: Neoagent.ProfileAppletContext): Neoagent.AgentApplet
    local create_applet = compositions.create_applet
    assert(create_applet)
    local created = 0
    ---@type fun(context: Neoagent.ProfileAppletContext): Neoagent.AgentApplet
    compositions.create_applet = function(context)
      created = created + 1
      return create_applet(context)
    end

    assert.is_true(neoagent.sandbox_info().enabled)
    assert.are.equal(0, created)
    assert.are.same({}, applet:agents())

    assert.is_false(assert(neoagent.set_sandbox_enabled(false)).enabled)
    assert.are.equal(1, created)
  end)

  it("keeps independently subscribed Agents alive while selecting Applets", function()
    ---@type Neoagent.AwaitCallbacks<string>?
    local pending
    local calls = 0
    local model = fake_model.new({})
    model.id = "test"
    function model:stream(opts)
      calls = calls + 1
      if calls == 1 then
        return async.run(function(run)
          local value = async.await(function(done)
            pending = done
            return function() end
          end)
          run:emit({ type = "text_delta", text = value })
          return fake_model.assistant({ { type = "text", text = value } })
        end, {
          on_event = opts.on_event,
          on_done = opts.on_done,
          error_kind = "model",
        })
      end
      return async.run(function()
        return fake_model.assistant({ { type = "text", text = "chat reply" } })
      end, { on_event = opts.on_event, on_done = opts.on_done, error_kind = "model" })
    end
    setup(model)
    assert(applet:toggle())
    submit("alpha")
    assert(vim.wait(1000, function() return pending ~= nil end, 5))
    local alpha = applet:active_agent()
    assert(alpha)
    local alpha_applet = alpha:applet()

    assert(applet:new("chat"))
    submit("beta")
    assert(vim.wait(1000, function() return #applet:agents() == 2 end, 5))
    local chat = applet:active_agent()
    assert(chat)
    local chat_applet = chat:applet()
    assert.are_not.equal(alpha_applet, chat_applet)
    assert.is_false(assert(alpha_applet):is_open())
    assert.is_true(assert(chat_applet):is_open())
    assert(chat_applet):set_input("chat draft")

    assert(pending).resolve("alpha reply")
    assert(vim.wait(1000, function() return not alpha:is_running() end, 5))
    assert.are.equal(chat, applet:active_agent())
    assert.are.equal("chat draft", assert(chat_applet):get_input())

    assert.are.equal(alpha, applet:select(alpha:id()))
    assert.is_true(assert(alpha_applet):is_open())
    assert.is_false(assert(chat_applet):is_open())
    assert.are.equal("alpha reply",
      assert(assert(assert(alpha:get_session():messages()[2]).content)[1]).text)
    assert.are.equal(chat, applet:select(chat:id()))
    assert.are.equal("chat draft", assert(chat_applet):get_input())
  end)

  it("restores the last Agent with its completed background state", function()
    ---@type Neoagent.AwaitCallbacks<string>?
    local pending
    local model = fake_model.new({})
    model.id = "test"
    function model:stream(opts)
      return async.run(function()
        local value = async.await(function(done)
          pending = done
          return function() end
        end)
        return fake_model.assistant({ { type = "text", text = value } })
      end, {
        on_event = opts.on_event,
        on_done = opts.on_done,
        error_kind = "model",
      })
    end
    setup(model)
    assert(applet:toggle())
    submit("continue closed")
    assert(vim.wait(1000, function() return pending ~= nil end, 5))
    local agent = applet:active_agent()
    assert(agent)
    local owned = agent:applet()
    assert(owned)
    local view = owned:view()
    assert(view)

    assert.is_false((applet:toggle()))
    assert.is_nil(applet:foreground_applet())
    assert.is_true(agent:is_running())
    assert(pending).resolve("completed while closed")
    assert(vim.wait(1000, function() return not agent:is_running() end, 5))

    assert.is_true((applet:toggle()))
    assert.are.equal(agent, applet:active_agent())
    assert.are.equal(owned, applet:foreground_applet())
    assert.are.equal(view, assert(owned):view())
    assert.matches("completed while closed", table.concat(
      vim.api.nvim_buf_get_lines((assert(view_handles.buffer(view, "transcript"))), 0, -1, false), "\n"))
  end)

  it("restores the last Agent after an unbound draft closes", function()
    setup(fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "ready" } }),
    } }))
    assert(applet:toggle())
    submit("create Neo")
    assert(vim.wait(1000, function()
      local agent = applet:active_agent()
      return agent and not agent:is_running()
    end, 5))
    local agent = applet:active_agent()
    assert(agent)
    local agent_applet = agent:applet()

    assert(applet:new("chat"))
    local chat_draft = applet:foreground_applet()
    assert(chat_draft)
    chat_draft:set_input("retained Chat draft")
    assert.is_true((applet:close()))

    assert.is_true((applet:toggle()))
    assert.are.equal(agent, applet:active_agent())
    assert.are.equal(agent_applet,
      applet:foreground_applet())
    assert.are.equal("retained Chat draft",
      assert(applet:draft("chat")):get_input())
  end)

  it("reconfigures idle ownership and rejects replacement during work", function()
    ---@type Neoagent.AwaitCallbacks<Neoagent.ModelResult>?
    local pending
    local model = fake_model.new({})
    model.id = "test"
    function model:stream(opts)
      return async.run(function()
        return async.await(function(done)
          pending = done
          return function() end
        end)
      end, {
        on_event = opts.on_event,
        on_done = opts.on_done,
        error_kind = "model",
      })
    end
    setup(model)
    assert(applet:toggle())
    submit("running")
    assert(vim.wait(1000, function() return pending ~= nil end, 5))
    local original = applet
    local agent = applet:active_agent()
    assert(agent)

    assert.has_error(function()
      neoagent.setup(configuration(fake_model.new({})))
    end, "Cannot reconfigure neoagent while a run is active")
    assert.are.equal(original, neoagent.applet())
    assert.is_false(original:is_destroyed())
    assert.is_false(agent:is_destroyed())

    assert(pending).resolve(fake_model.assistant({ { type = "text", text = "done" } }))
    assert(vim.wait(1000, function() return not agent:is_running() end, 5))
    local replacement = neoagent.setup(configuration(fake_model.new({})))
    applet = replacement
    assert.is_true(original:is_destroyed())
    assert.is_true(agent:is_destroyed())
    assert.are.same({}, replacement:agents())
  end)

  it("keeps the complete prior composition when replacement construction fails", function()
    setup(fake_model.new({}))
    local original = applet
    local configured = require("neoagent.config").get()
    local broken = configuration(fake_model.new({}), {
      providers = {
        broken = {
          api = "fake-api",
          models = {},
          service = function() error("replacement service failed") end,
        },
      },
    })

    local ok, err = pcall(neoagent.setup, broken)

    assert.is_false(ok)
    assert.matches("Failed to construct provider service for broken",
      require("neoagent.util").normalize_error(err, "provider").message)
    assert.are.equal(original, neoagent.applet())
    assert.is_false(original:is_destroyed())
    assert.are.same(configured, require("neoagent.config").get())
  end)

  it("retains background attention for explicit programmatic resolution", function()
    local model = fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "ready" } }),
    } })
    setup(model)
    assert(applet:toggle())
    submit("create Neo")
    assert(vim.wait(1000, function()
      local agent = applet:active_agent()
      return agent and not agent:is_running()
    end, 5))
    local neo = applet:active_agent()
    assert(neo)
    assert(applet:new("chat"))
    local foreground = assert(applet:foreground_applet())

    local selection = neo:presenter():select({
      prompt = "Background choice",
      items = { { id = "continue", label = "Continue" } },
    })
    assert(vim.wait(1000, function()
      return neo:activity().state == "waiting"
    end, 5))
    assert.are.equal(foreground, applet:foreground_applet())
    assert.is_false(assert(neo:applet()):is_open())
    local request = neo:presenter():snapshot().active
    assert(request)
    assert(neo:presenter():resolve(request.id, "continue"))
    assert(vim.wait(1000, function() return selection:is_done() end, 5))
    assert.is_true(assert(selection:result()).ok)
    assert.are.equal("idle", neo:activity().state)
  end)

  it("selects New and live Agents through one activity-aware switcher", function()
    ---@type Neoagent.AwaitCallbacks<string>?
    local pending
    local model = fake_model.new({})
    model.id = "test"
    function model:stream(opts)
      return async.run(function(run)
        local value = async.await(function(done)
          pending = done
          return function() end
        end)
        run:emit({ type = "text_delta", text = value })
        return fake_model.assistant({ { type = "text", text = value } })
      end, {
        on_event = opts.on_event,
        on_done = opts.on_done,
        error_kind = "model",
      })
    end
    setup(model)
    assert(applet:toggle())
    submit("working")
    assert(vim.wait(1000, function() return pending ~= nil end, 5))
    local neo = applet:active_agent()
    assert(neo)

    assert(applet:show_agents())
    local function lines()
      return switcher_ui.lines()
    end
    assert(vim.wait(1000, function()
      local text = table.concat(lines(), "\n")
      return text:find("New session - Pi", 1, true)
        and text:find("New session - Chat", 1, true)
        and text:find("Working", 1, true)
    end, 5))
    local working = table.concat(lines(), "\n")
    assert(vim.wait(1000, function()
      return table.concat(lines(), "\n") ~= working
    end, 5))

    local choice = neo:presenter():select({
      prompt = "Pause for attention",
      items = { { id = "continue", label = "Continue" } },
    })
    assert(vim.wait(1000, function()
      return table.concat(lines(), "\n"):find("Waiting", 1, true)
    end, 5))
    local waiting = table.concat(lines(), "\n")
    assert.is_false((vim.wait(250, function()
      return table.concat(lines(), "\n") ~= waiting
    end, 10)))
    local request = neo:presenter():snapshot().active
    assert(request)
    assert(neo:presenter():resolve(request.id, "continue"))
    assert(vim.wait(1000, function()
      return choice:is_done()
        and table.concat(lines(), "\n"):find("Working", 1, true)
    end, 5))

    assert.are.equal("New session - Chat",
      switcher_ui.set_filter("New session - Chat"))
    switcher_ui.press("<CR>")
    assert(vim.wait(1000, function()
      local foreground = applet:foreground_applet()
      return not switcher_ui.is_open() and foreground
        and foreground.profile == "chat" and foreground:agent() == nil
    end, 5))
    local chat_draft = applet:foreground_applet()
    assert(chat_draft)

    assert(applet:show_agents())
    switcher_ui.press("<C-c>")
    assert(vim.wait(1000, function() return not switcher_ui.is_open() end, 5))
    assert.are.equal(chat_draft, applet:foreground_applet())

    assert(applet:show_agents())
    switcher_ui.set_filter("Pi Working")
    switcher_ui.press("<CR>")
    assert(vim.wait(1000, function()
      return applet:active_agent() == neo and not switcher_ui.is_open()
    end, 5))

    assert(pending).resolve("finished")
    assert(vim.wait(1000, function() return not neo:is_running() end, 5))
    assert(applet:show_agents())
    assert(vim.wait(1000, function()
      return table.concat(lines(), "\n"):find("Idle", 1, true)
    end, 5))
    local idle = table.concat(lines(), "\n")
    assert.is_false((vim.wait(250, function()
      return table.concat(lines(), "\n") ~= idle
    end, 10)))
    applet:close()
    assert.is_false(switcher_ui.is_open())
  end)

  it("opens the Agent switcher through the default UI mapping", function()
    setup(fake_model.new({}))
    assert(applet:toggle())
    local view = applet:view()
    assert(view)
    view:focus_input()

    feed("<A-n>")

    assert(vim.wait(1000, switcher_ui.is_open, 5))
    local rendered = table.concat(switcher_ui.lines(), "\n")
    assert.is_not_nil((rendered:find("New session - Pi", 1, true)))
    assert.is_not_nil((rendered:find("New session - Chat", 1, true)))
  end)

  it("contains a switcher choice invalidated before scheduled dispatch", function()
    setup(fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "done" } }),
    } }))
    assert(applet:toggle())
    submit("create selectable Agent")
    assert(vim.wait(1000, function()
      local agent = applet:active_agent()
      return agent and not agent:is_running()
    end, 5))
    local agent = applet:active_agent()
    assert(agent)
    assert(applet:show_agents())
    switcher_ui.set_filter("Pi Idle")

    ---@type [string, integer?][]
    local notifications = {}
    local original_notify = vim.notify
    vim.notify = function(message, level)
      notifications[#notifications + 1] = { message, level }
    end
    local ok, err = pcall(function()
      switcher_ui.press("<CR>")
      agent:destroy()
      assert(vim.wait(1000, function()
        return not switcher_ui.is_open() and #notifications > 0
      end, 5))
      assert.matches("Agent is not owned", notifications[#notifications][1])
      assert.are.equal(vim.log.levels.ERROR, notifications[#notifications][2])
    end)
    vim.notify = original_notify
    assert(ok, err)
    assert.are.same({}, applet:agents())
  end)

  it("removes destroyed drafts and Agents from top-level ownership", function()
    setup(fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "done" } }),
    } }))
    assert(applet:toggle())
    local first_draft = applet:foreground_applet()
    assert(first_draft)
    first_draft:destroy()
    assert.is_nil(applet:foreground_applet())
    assert(applet:new("pi"))
    assert.are_not.equal(first_draft, applet:foreground_applet())

    submit("owned lifecycle")
    assert(vim.wait(1000, function()
      local agent = applet:active_agent()
      return agent and not agent:is_running()
    end, 5))
    local agent = applet:active_agent()
    assert(agent)
    local owned = agent:applet()
    agent:destroy()

    assert.are.same({}, applet:agents())
    assert.is_nil(applet:active_agent())
    assert.is_nil(applet:default_agent())
    assert.is_true(assert(owned):is_destroyed())
    assert.is_true((applet:toggle()))
    assert.is_nil(assert(applet:foreground_applet()):agent())
  end)
end)
