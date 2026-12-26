local install_agent = require("tests.helpers.install_agent")
local fs = require("neoagent.fs")
local assert = require("luassert")
local fake_model = require("tests.helpers.fake_model")
local presentation = require("tests.helpers.presentation")
local neoagent = require("neoagent")

describe("neoagent default agent preferences", function()
  local fixture = require("tests.helpers.agent_ui")()
  local current_view = fixture.current_view
  local current_session = fixture.current_session
  local model_options = fixture.model_options
  local has_notification = fixture.has_notification
  local configured_provider = fixture.configured_provider
  local provider_runtime = fixture.provider_runtime
  local setup_model = fixture.setup_model
  local setup_session = fixture.setup_session
  local model_failure = fixture.model_failure
  local paths = fixture.paths

  it("creates no persistent file merely by constructing or opening an Agent", function()
    local directory = fs.canonical(vim.fn.tempname())
    local model = fake_model.new({})
    setup_model(model, { persistence = { enabled = true, directory = directory } })
    assert(neoagent.open())
    assert.are.equal(model, rawget(assert(neoagent.get_model()), "_model"))
    assert.are.equal("fake/test", current_view().context.model)
    assert.is_nil(vim.uv.fs_stat(directory))
    assert.is_nil(vim.uv.fs_stat(directory))
    assert.is_nil((neoagent.fork()))
  end)

  it("resolves the configured model when constructing an Agent", function()
    local model = fake_model.new({})
    setup_model(model)
    assert(neoagent.open())

    assert.are.equal(model, rawget(assert(neoagent.get_model()), "_model"))
    assert.are.equal("fake/test", current_view().context.model)
  end)

  it("falls back from an unavailable workspace model at startup", function()
    local directory = fs.canonical(vim.fn.tempname())
    local workspace = vim.fn.tempname()
    paths[#paths + 1], paths[#paths + 2] = directory, workspace
    vim.fn.mkdir(workspace, "p")
    local settings = require("neoagent.workspace_settings").new({
      directory = directory,
      root = workspace,
    })
    assert(settings:write({
      agents = {
        Neo = {
          default_model = { provider = "dynamic", model = "remote" },
        },
      },
    }))
    local model = fake_model.new({})
    ---@type Neoagent.TestAgentUIConfig
    local options = {
      name = "Pi",
      workspace_trust = false,
      default_registry = false,
      persistence = {
        enabled = true,
        workspace_settings = true,
        directory = directory,
      },
      providers = {
        fake = { api = "fake-api", models = { test = {} } },
        dynamic = {
          api = "fake-api",
          models = {},
        },
      },
      _apis = { ["fake-api"] = function() return model end },
      tools = {},
      agent_instructions = false,
      skills = false,
      ui = { position = "center" },
    }
    vim.cmd("cd " .. vim.fn.fnameescape(workspace))
    local pending_agent = neoagent.new(options)
    install_agent(pending_agent)

    assert(neoagent.open())
    assert.are.equal(model, rawget(assert(neoagent.get_model()), "_model"))
    assert.are.equal("fake/test", current_view().context.model)

    options.default_model = { provider = "fake", model = "test" }
    local resolved_agent = neoagent.new(options)
    local previous = install_agent(resolved_agent)
    assert(previous):destroy()
    assert(neoagent.open())
    assert.are.equal(model, rawget(assert(neoagent.get_model()), "_model"))
    assert.are.equal("fake/test", current_view().context.model)
  end)

  it("reports an unavailable workspace model when no fallback exists", function()
    local directory = fs.canonical(vim.fn.tempname())
    local workspace = vim.fn.tempname()
    paths[#paths + 1], paths[#paths + 2] = directory, workspace
    vim.fn.mkdir(workspace, "p")
    local settings = require("neoagent.workspace_settings").new({
      directory = directory,
      root = workspace,
    })
    assert(settings:write({
      default_model = { provider = "dynamic", model = "missing" },
    }))
    local options = model_options(fake_model.new({}), {
      persistence = {
        enabled = true,
        workspace_settings = true,
        directory = directory,
      },
      providers = {
        dynamic = {
          api = "fake-api",
          models = {},
        },
      },
    })
    options.default_model = nil
    vim.cmd("cd " .. vim.fn.fnameescape(workspace))
    local value = neoagent.new(options)
    install_agent(value)

    assert(value:prepare())
    local sent, err = value:send("work")

    assert.is_nil(sent)
    assert.matches("No models are configured", assert(err).message)
    assert.is_nil(value:get_model())
  end)

  it("resolves dynamic catalogs and contains Provider Service failures", function()
    local notifications = {}
    local original_notify = vim.notify
    vim.notify = function(message, level)
      notifications[#notifications + 1] = { message = message, level = level }
    end
    local provider_events = {}
    local failed = model_failure(fake_model.assistant({}, "error"), {
      kind = "model",
      message = "provider limited",
      provider_status = "limited",
      provider_status_details = { scope = "dynamic" },
    })
    local model = fake_model.new({ {
      events = { { type = "provider_status", text = "ready" } },
      result = failed,
    } })
    local service = {
      id = "dynamic",
      name = "Dynamic",
      state = function() return false end,
      operations = {},
      subscribe = function()
        return function() error("unsubscribe failed") end
      end,
      on_event = function(_, event)
        provider_events[#provider_events + 1] = event
      end,
    }
    local options = model_options(model, {
      default_model = { provider = "dynamic", model = "remote" },
      providers = {
        dynamic = {
          api = "fake-api",
          models = {},
          catalog = {
            source_id = "dynamic-test-models",
            source_revision = 1,
            discover = function() error("not started") end,
          },
        },
      },
      _apis = { ["fake-api"] = function(resolved)
        assert.are.equal("remote", resolved.model_id)
        return model
      end },
    })
    local runtime = provider_runtime("dynamic", configured_provider(options, "dynamic"),
      service)
    local value = neoagent.new(options, {
      runtimes = { dynamic = runtime },
    })
    install_agent(value)
    assert(value:prepare())
    assert(runtime.catalog:publish_discoveries({ { id = "remote" } }))
    assert(vim.wait(1000, function()
      local resolved = value:get_model()
      return resolved and rawget(resolved, "_model") == model
    end, 5))
    local run = assert(value:send("use the discovered model"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return run:is_done() end, 5))
    assert.is_true(#provider_events > 0)
    value:destroy()
    assert(vim.wait(1000, function()
      return has_notification(notifications, "provider unsubscribe failed")
    end, 5))

    local subscription = {
      id = "fake",
      name = "Fake",
      state = function() return false end,
      operations = {},
      subscribe = function() error("subscription failed") end,
    }
    local rejected_options = model_options(model)
    local rejected = neoagent.new(rejected_options, { runtimes = {
      fake = provider_runtime(
        "fake", configured_provider(rejected_options, "fake"), subscription),
    } })
    install_agent(rejected)
    assert(rejected:prepare())

    vim.notify = original_notify
    assert(has_notification(notifications, "provider subscription failed"))
  end)

  it("updates an open model selector from live catalog publications", function()
    local model = fake_model.new({})
    local options = model_options(model, {
      default_model = { provider = "dynamic", model = "seed" },
      providers = {
        dynamic = {
          api = "fake-api",
          models = {},
          catalog = { seed = { { id = "seed" } } },
        },
      },
    })
    local runtime = provider_runtime(
      "dynamic", configured_provider(options, "dynamic"))
    local value = neoagent.new(options, {
      runtimes = { dynamic = runtime },
    })
    install_agent(value)
    assert(value:prepare())
    assert(neoagent.open())
    assert.is_true((value:select_model()))
    local view, request = presentation.active(neoagent.applet())
    local component = view.presentation_component
    assert.are.equal("dynamic/seed", assert(component).selected)
    assert.are.equal("presentation-filter", view.applet:focused_pane())

    assert(runtime.catalog:publish_discoveries({
      { id = "remote" }, { id = "seed" },
    }))
    assert(vim.wait(1000, function()
      local target = "presentation:" .. request.id
        .. ":item:dynamic/remote"
      return view.presentation_component == component
        and #assert(assert(view.presentation).active).items == 2
        and assert(assert(assert(component).results).layout).targets[target] ~= nil
    end, 5))
    assert.are.equal(request.id, assert(assert(view.presentation).active).id)
    assert.are.equal("dynamic/seed", assert(component).selected)
    assert.are.equal("presentation-filter", view.applet:focused_pane())

    presentation.choose(neoagent.applet(), "dynamic/remote")
    assert(vim.wait(1000, function()
      local selected = value:get_model_selection()
      return selected and selected.model == "remote"
    end, 5))
    assert.are.same({ provider = "dynamic", model = "remote" },
      value:get_model_selection())
    runtime.catalog:destroy()
  end)

  it("contains model resolution failures from dynamic catalog updates", function()
    local notifications = {}
    local original_notify = vim.notify
    vim.notify = function(message, level)
      notifications[#notifications + 1] = { message = message, level = level }
    end
    local service = {
      id = "dynamic",
      name = "Dynamic",
      state = function() return false end,
      operations = {},
    }
    local options = model_options(fake_model.new({}), {
      default_model = { provider = "dynamic", model = "remote" },
      providers = {
        dynamic = {
          api = "fake-api",
          models = {},
          catalog = {
            source_id = "dynamic-test-models",
            source_revision = 1,
            discover = function() error("not started") end,
          },
        },
      },
      _apis = {
        ["fake-api"] = function()
          error("model constructor failed")
        end,
      },
    })
    local runtime = provider_runtime("dynamic", configured_provider(options, "dynamic"),
      service)
    local value = neoagent.new(options, {
      runtimes = { dynamic = runtime },
    })
    install_agent(value)
    assert(value:prepare())
    assert(runtime.catalog:publish_discoveries({ { id = "remote" } }))

    assert(vim.wait(1000, function()
      for _, notification in ipairs(notifications) do
        if notification.message:match("could not resolve dynamic/remote")
          and notification.message:match("model constructor failed") then
          return true
        end
      end
      return false
    end, 5))
    vim.notify = original_notify
    assert.is_nil(value:get_model())
  end)

  it("reports models that do not expose thinking levels", function()
    setup_model(fake_model.new({}), {
      providers = {
        fake = { api = "fake-api", models = { test = {} } },
      },
    })
    assert(neoagent.open())

    local level, err = neoagent.cycle_thinking_level()

    assert.is_nil(level)
    assert.matches("does not support thinking", assert(err).message)
  end)

  it("restores a workspace model when constructing an Agent there", function()
    local original_cwd = vim.fn.getcwd()
    local directory = fs.canonical(vim.fn.tempname())
    local workspace = vim.fn.tempname()
    paths[#paths + 1], paths[#paths + 2] = directory, workspace
    vim.fn.mkdir(workspace, "p")
    local models = {
      test = fake_model.new({}),
      selected = fake_model.new({ {
        result = fake_model.assistant({ { type = "text", text = "saved" } }),
      } }),
    }
    assert(assert(models.selected.responses[1]).result.message).model = "selected"
    local extra = {
      persistence = { enabled = true, workspace_settings = true, directory = directory },
      providers = { fake = { api = "fake-api", models = {
        test = {},
        selected = {},
      } } },
      _apis = { ["fake-api"] = function(resolved) return models[resolved.model_id] end },
    }
    vim.cmd("cd " .. vim.fn.fnameescape(workspace))
    setup_model(models.test, extra)
    assert(neoagent.open())

    assert(neoagent.set_model("fake", "selected"))
    local saved = assert(neoagent.send("remember this workspace model"))
    assert(type(saved) == "table")
    assert(vim.wait(1000, function() return saved:is_done() end, 5))
    vim.cmd("cd " .. vim.fn.fnameescape(original_cwd))
    setup_model(models.test, extra)
    assert(neoagent.open())
    assert.are.equal(models.test, rawget(assert(neoagent.get_model()), "_model"))
    vim.cmd("cd " .. vim.fn.fnameescape(workspace))

    local restored_options = model_options(models.test, extra)
    restored_options.default_model = nil
    install_agent(neoagent.new(restored_options))
    assert(neoagent.open())
    assert.are.equal(models.selected, rawget(assert(neoagent.get_model()), "_model"))
    assert.are.equal("fake/selected", current_view().context.model)
  end)

  it("commits model choices only with the messages that use them", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local models = {
      test = fake_model.new({ {
        result = fake_model.assistant({ { type = "text", text = "first" } }),
      } }),
      alpha = fake_model.new({ {
        result = fake_model.assistant({ { type = "text", text = "second" } }),
      } }),
    }
    for id, model in pairs(models) do
      model.provider, model.id = "fake", id
      assert(assert(model.responses[1]).result.message).model = id
    end
    setup_model(models.test, {
      persistence = {
        enabled = true,
        workspace_settings = true,
        directory = directory,
      },
      providers = { fake = { api = "fake-api", models = {
        test = {},
        alpha = {},
      } } },
      _apis = {
        ["fake-api"] = function(resolved) return models[resolved.model_id] end,
      },
    })
    assert(neoagent.open())
    local settings = require("neoagent.workspace_settings").new({
      directory = directory,
      root = vim.fn.getcwd(),
    })

    local first = assert(neoagent.send("use the default"))
    assert(type(first) == "table")
    assert(vim.wait(1000, function() return first:is_done() end, 5))
    local path = assert(current_session():metadata()).path
    local workspace_storage = require("neoagent.workspace_storage").new(settings:metadata().directory)
    assert.are.same({ provider = "fake", model = "test" },
      assert(settings:load()).default_model)
    assert.are.same({ provider = "fake", model = "test" },
      assert(require("neoagent.storage").open(assert(path), workspace_storage)):state().model)

    assert.are.equal(models.alpha, rawget(assert(neoagent.set_model("fake", "alpha")), "_model"))
    assert.are.same({ provider = "fake", model = "test" },
      assert(settings:load()).default_model)
    assert.are.same({ provider = "fake", model = "test" },
      assert(require("neoagent.storage").open(assert(path), workspace_storage)):state().model)

    local second = assert(neoagent.send("use alpha"))
    assert(type(second) == "table")
    assert(vim.wait(1000, function() return second:is_done() end, 5))
    assert.are.same({ provider = "fake", model = "test" },
      assert(settings:load()).default_model)
    assert.are.same({ provider = "fake", model = "alpha" },
      assert(require("neoagent.storage").open(assert(path), workspace_storage)):state().model)

    assert.are.equal(models.alpha, rawget(assert(neoagent.get_model()), "_model"))
  end)

  it("persists workspace preferences and restores session-local model state", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local models = {}
    for _, id in ipairs({ "test", "alpha" }) do
      models[id] = fake_model.new(id == "alpha" and {
        { result = fake_model.assistant({ { type = "text", text = "saved" } }) },
      } or {})
      models[id].provider, models[id].id = "fake", id
      if id == "alpha" then models[id].responses[1].result.message.model = id end
    end
    ---@type Neoagent.TestAgentUIConfig
    local options = {
      name = "Pi",
      workspace_trust = false,
      default_registry = false,
      persistence = { enabled = true, workspace_settings = true, directory = directory },
      default_model = { provider = "fake", model = "test" },
      default_thinking_level = "low",
      providers = { fake = { api = "fake-api", models = {
        test = { thinking = { off = {}, low = {}, high = {} } },
        alpha = { thinking = { off = {}, low = {}, high = {} } },
      } } },
      _apis = { ["fake-api"] = function(resolved) return models[resolved.model_id] end },
      tools = {},
      agent_instructions = false,
      skills = false,
      ui = { position = "center" },
    }
    local neo = neoagent.new(options)
    install_agent(neo)
    assert(neoagent.open())
    assert.are.equal("left", neoagent.set_position("left"))
    local settings = require("neoagent.workspace_settings").new({
      directory = directory,
      root = vim.fn.getcwd(),
    })
    assert(vim.wait(1000, function()
      local saved = settings:load()
      return saved and saved.ui_position == "left"
    end))
    assert(neoagent.set_model("fake", "alpha"))
    assert.are.equal("high", neoagent.set_thinking_level("high"))
    local saved = assert(settings:load())
    assert.is_nil(saved.agents)
    assert.are.equal("left", saved.ui_position)

    local chat_options = vim.deepcopy(options)
    chat_options.name = "Chat"
    local chat = neoagent.new(chat_options)
    assert.are.equal(neo, install_agent(chat))
    assert(neoagent.available_thinking_levels())
    assert.are.equal("test", assert(neoagent.get_model()).id)
    assert.are.equal("low", neoagent.get_thinking_level())
    assert.are.equal("off", neoagent.set_thinking_level("off"))
    saved = assert(settings:load())
    assert.is_nil(saved.agents)
    assert.are.equal(chat, install_agent(neo))
    assert.are.equal("alpha", assert(neoagent.get_model()).id)
    assert.are.equal("high", neoagent.get_thinking_level())
    assert.are.same({}, require("neoagent.storage").list(directory, vim.fn.getcwd()))
    local run = assert(neoagent.send("remember this"))
    assert(type(run) == "table")
    local session_path = assert(current_session():metadata()).path
    local workspace_storage = require("neoagent.workspace_storage").new(settings:metadata().directory)
    assert(vim.wait(1000, function() return run:is_done() end))
    local stored = assert(require("neoagent.storage").open(assert(session_path), workspace_storage)):state()
    assert.are.same({ provider = "fake", model = "alpha" }, stored.model)
    assert.are.equal("high", stored.thinking_level)
    saved = assert(settings:load())
    assert.are.same({ provider = "fake", model = "alpha" },
      saved.default_model)
    assert.are.equal("high", assert(saved.agents.pi).default_thinking_level)

    options.default_model = nil
    local replacement = neoagent.new(options)
    assert.are.equal(neo, install_agent(replacement))
    neo:destroy()
    chat:destroy()
    assert(neoagent.open())
    assert.are.equal("left", current_view().position)
    assert.are.equal("fake/alpha", current_view().context.model)
    assert.are.same({ "off", "low", "high" }, assert(neoagent.available_thinking_levels()))
    assert.are.equal("alpha", assert(neoagent.get_model()).id)
    assert.are.equal("high", neoagent.get_thinking_level())

    setup_session(models.test,
      assert(require("neoagent.storage").open(assert(session_path), workspace_storage)), options)
    assert.are.equal("alpha", assert(neoagent.get_model()).id)
    assert.are.equal("high", neoagent.get_thinking_level())
  end)

  it("clears persisted thinking for an accepted non-thinking model", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local settings = require("neoagent.workspace_settings").new({
      directory = directory,
      root = vim.fn.getcwd(),
    })
    assert(settings:write({ default_model = { provider = "fake", model = "reasoning" },
      agents = { pi = {
      default_thinking_level = "high",
    } } }))
    local models = {
      reasoning = fake_model.new({}),
      plain = fake_model.new({ {
        result = fake_model.assistant({ { type = "text", text = "plain" } }),
      } }),
    }
    for id, model in pairs(models) do
      model.provider, model.id = "fake", id
    end
    assert(assert(models.plain.responses[1]).result.message).model = "plain"
    local options = {
      persistence = {
        enabled = true,
        workspace_settings = true,
        directory = directory,
      },
      default_model = { provider = "fake", model = "reasoning" },
      default_thinking_level = "high",
      providers = { fake = { api = "fake-api", models = {
        reasoning = { thinking = { high = {} } },
        plain = {},
      } } },
      _apis = {
        ["fake-api"] = function(resolved) return models[resolved.model_id] end,
      },
    }
    local original = setup_model(models.reasoning, options)
    assert(neoagent.open())
    assert.are.equal("high", neoagent.get_thinking_level())
    assert.are.equal(models.plain, rawget(assert(neoagent.set_model("fake", "plain")), "_model"))
    assert.is_nil(neoagent.get_thinking_level())

    local run = assert(neoagent.send("use plain"))
    assert(type(run) == "table")
    local session_path = assert(current_session():metadata()).path
    local workspace_storage = require("neoagent.workspace_storage").new(settings:metadata().directory)
    assert(vim.wait(1000, function() return run:is_done() end, 5))

    local saved = assert(settings:load())
    assert.are.same({ provider = "fake", model = "plain" },
      assert(saved).default_model)
    assert.is_nil((saved.agents and saved.agents.pi or {}).default_thinking_level)
    local stored = assert(require("neoagent.storage").open(assert(session_path), workspace_storage))
    assert.is_nil(stored:state().thinking_level)
    assert.are.equal(vim.NIL,
      assert(assert(stored:entries()[1]).request).thinking_level)

    local restored_options = model_options(models.plain, options)
    restored_options.default_model = nil
    install_agent(neoagent.new(restored_options))
    original:destroy()
    assert(neoagent.open())
    assert.are.equal(models.plain, rawget(assert(neoagent.get_model()), "_model"))
    assert.is_nil(neoagent.get_thinking_level())
    assert.are.equal(models.reasoning,
      rawget(assert(neoagent.set_model("fake", "reasoning")), "_model"))
    assert.are.equal("high", neoagent.get_thinking_level())
  end)

  it("keeps live choices and accepted messages consistent across persistence failures", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local function response(text)
      local value = fake_model.assistant({ { type = "text", text = text } })
      value.message.model = "test"
      return value
    end
    local model = fake_model.new({
      { result = response("saved once") },
      { result = response("saved twice") },
    })
    local save_error = { kind = "storage", message = "settings unavailable" }
    local journal_error = { kind = "storage", message = "journal unavailable" }
    local workspace_settings = require("neoagent.workspace_settings")
    local storage = require("neoagent.storage")
    local original_settings_new = workspace_settings.new
    local original_storage_new = storage.new
    ---@type Neoagent.SessionStore?
    local captured_store
    local fail_settings = true
    workspace_settings.new = function(opts)
      local settings = original_settings_new(opts)
      local update = settings.update
      function settings:update(values)
        if fail_settings then return nil, save_error end
        return update(self, values)
      end
      return settings
    end
    storage.new = function(opts)
      captured_store = original_storage_new(opts)
      return captured_store
    end

    local ok, test_err = pcall(function()
      local extra = {
        persistence = { enabled = true, workspace_settings = true, directory = directory },
        default_thinking_level = "low",
        providers = { fake = { api = "fake-api", models = { test = { thinking = {
          off = {}, low = {}, high = {},
        } } } } },
      }
      setup_model(model, extra)
      local agent = neoagent.default()
      assert(assert(agent):prepare())

      local selected, err = assert(agent):set_model("fake", "test")
      assert.are.equal(model, rawget(assert(selected), "_model"))
      assert.is_nil(err)

      local position, position_err = assert(agent):set_ui_position("left")
      assert.is_nil(position)
      assert.are.equal(save_error, position_err)

      local level
      level, err = assert(agent):set_thinking_level("high")
      assert.are.equal("high", level)
      assert.is_nil(err)
      assert.are.equal("high", assert(agent):get_thinking_level())

      local append = assert(captured_store).append
      local run = assert(assert(agent):send("accepted without settings"))
      assert(type(run) == "table")
      assert(vim.wait(1000, function() return run:is_done() end, 5))
      assert.is_true(assert(run:result()).ok)
      assert.are.same({ provider = "fake", model = "test" },
        assert(assert(agent):get_session():state()).model)

      fail_settings = false
      assert(captured_store).append = function() return nil, journal_error end
      selected, err = assert(agent):set_model("fake", "test")
      assert.are.equal(model, rawget(assert(selected), "_model"))
      assert.is_nil(err)
      local rejected_run
      rejected_run, err = assert(agent):send("rejected")
      assert(type(rejected_run) == "table")
      run = rejected_run
      assert.is_nil(err)
      assert(run)
      assert(vim.wait(1000, function() return run:is_done() end, 5))
      assert.is_false(assert(run:result()).ok)
      assert.are.equal(journal_error.message, assert(assert(run:result()).error).message)
      assert.are.same({ provider = "fake", model = "test" },
        assert(assert(agent):get_session():state()).model)

      assert(captured_store).append = append
      run = assert(assert(agent):send("accepted"))
      assert(type(run) == "table")
      assert(vim.wait(1000, function() return run:is_done() end, 5))
      assert.are.same({ provider = "fake", model = "test" },
        assert(assert(agent):get_session():state()).model)
    end)
    workspace_settings.new = original_settings_new
    storage.new = original_storage_new
    assert(ok, test_err)
  end)
end)
