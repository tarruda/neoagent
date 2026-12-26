local install_agent = require("tests.helpers.install_agent")
local fs = require("neoagent.fs")
local assert = require("luassert")
local fake_model = require("tests.helpers.fake_model")
local view_handles = require("tests.helpers.view_handles")
local neoagent = require("neoagent")

describe("neoagent default agent submission", function()
  local fixture = require("tests.helpers.agent_ui")()
  local current_view = fixture.current_view
  local current_session = fixture.current_session
  local snapshot = fixture.snapshot
  local is_idle = fixture.is_idle
  local model_options = fixture.model_options
  local configured_provider = fixture.configured_provider
  local provider_runtime = fixture.provider_runtime
  local accept_entry = fixture.accept_entry
  local setup_model = fixture.setup_model
  local setup_session = fixture.setup_session
  local controlled_run = fixture.controlled_run
  local completed_run = fixture.completed_run
  local model_failure = fixture.model_failure
  local paths = fixture.paths

  it("publishes an accepted prompt before uploads and stays editable during preparation", function()
    local async = require("neoagent.async")
    local session = assert(require("neoagent.session").new())
    assert(session:append({ role = "user", content = {
      require("tests.helpers.attachments").new(session:files()).image("abc"),
    } }))
    ---@type Neoagent.AwaitCallbacks<Neoagent.ByteFetchResult>?
    local pending
    local visible_at_upload = false
    local requests = 0
    local prompt = "Inspect the retained synthetic image"
    local function transcript()
      local buffer = assert(view_handles.buffer(current_view(), "transcript"))
      return table.concat(vim.api.nvim_buf_get_lines(buffer, 0, -1, false), "\n")
    end
    local agent = neoagent.new({
      workspace_trust = false, default_registry = false, persistence = { enabled = false },
      profile = "pi",
      default_model = { provider = "deepseek", model = "deepseek-v4.1-flash-expires-on-0910" },
      providers = { deepseek = { api = "openai-completions", base_url = "https://api.deepseek.com",
        auth = "deepseek", api_key = "synthetic-key", models = {
          ["deepseek-v4.1-flash-expires-on-0910"] = { input = { "text", "image" } },
        } } },
      tools = {}, agent_instructions = false, skills = false, ui = { images = false },
    }, { session = session, transport = {
      fetch = function()
        visible_at_upload = transcript():find(prompt, 1, true) ~= nil
        return async.run(function() return async.await(function(done) pending = done end) end)
      end,
      request = function()
        requests = requests + 1
        return async.run(function() return { ok = true, response = { status = 200, headers = {} } } end)
      end,
    } })
    install_agent(agent)
    assert(neoagent.open())
    vim.cmd("stopinsert")
    current_view():set_input(prompt)
    local run = assert(neoagent.send(prompt))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return pending ~= nil end, 1))
    current_view():set_input("Draft while upload is pending")
    assert.are.equal("Draft while upload is pending", current_view():get_input())
    assert.is_false(run:is_done())
    assert.are.equal(0, requests)
    assert(pending).reject({ kind = "transport", message = "Synthetic upload failure" })
    assert(vim.wait(1000, function() return run:is_done() end, 1))
    assert.is_false(assert(run:result()).ok)
    assert.is_not_nil((transcript():find(prompt, 1, true)))
    assert.are.equal("Draft while upload is pending", current_view():get_input())
    assert.is_true(visible_at_upload, "upload began before the accepted prompt reached the native transcript")
  end)

  it("composes a model, session, interaction, and passive UI", function()
    local model = fake_model.new({ { result = fake_model.assistant({ { type = "text", text = "hello" } }) } })
    setup_model(model)
    assert(neoagent.open())
    local run = assert(neoagent.send("hi"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return run:is_done() and is_idle() end))
    assert.are.equal(2, #current_session():messages())
    local lines = table.concat(vim.api.nvim_buf_get_lines((assert(view_handles.buffer(current_view(), "transcript"))), 0, -1, false), "\n")
    assert.matches(" hi ", lines)
    assert.matches(" hello ", lines)
  end)

  it("publishes a closed completion while direct callers retain Session", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local agent = setup_model(fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "done" } }),
    } }), {
      persistence = { enabled = true, directory = directory },
    })
    local finish
    local unsubscribe = agent:subscribe(function(update)
      if update.type == "finish" then finish = update.result end
    end)

    local run = assert(agent:send("retain bounded completion metadata"))
    assert(type(run) == "table")
    assert(vim.wait(3000, function()
      return run:is_done() and is_idle() and finish ~= nil
    end))

    assert.are.equal(agent:get_session(), assert(run:result()).session)
    local expected = {
      ok = true,
      status = "succeeded",
      message_count = 1,
      stop_reason = "stop",
      usage = {
        input = 0,
        output = 0,
        cacheRead = 0,
        cacheWrite = 0,
        totalTokens = 0,
      },
    }
    assert.are.same(expected, finish)
    assert.are.same(expected, agent:snapshot().result)
    unsubscribe()
  end)

  it("bounds retained completion errors and excludes provider owners", function()
    local failure = model_failure(fake_model.assistant({ {
      type = "text", text = "partial",
    } }, "error"), {
      kind = "provider",
      message = string.rep("m", 2000),
      detail = { message = string.rep("d", 2000), private = "hidden" },
      response = { body = "private provider response" },
      code = "overloaded",
      status = 503,
      retryable = false,
    })
    local agent = setup_model(fake_model.new({ { result = failure } }), {
      retry = { enabled = false },
    })

    local run = assert(agent:send("fail with bounded metadata"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return run:is_done() and is_idle() end))

    local response = rawget(assert(assert(run:result()).error), "response")
    ---@cast response {body: string}
    assert.are.equal("private provider response", response.body)
    local completion = agent:snapshot().result
    assert.are.equal("failed", assert(completion).status)
    assert.are.equal(1, assert(completion).message_count)
    assert.are.equal("error", assert(completion).stop_reason)
    assert.are.equal(513, vim.fn.strchars(assert(assert(completion).error).message))
    local detail = assert(assert(completion).error).detail
    assert(type(detail) == "string")
    assert.are.equal(1024, vim.fn.strchars(detail))
    assert.are.equal("overloaded", rawget(assert(assert(completion).error), "code"))
    assert.are.equal(503, rawget(assert(assert(completion).error), "status"))
    assert.is_false(rawget(assert(assert(completion).error), "retryable"))
    assert.is_nil(rawget(assert(assert(completion).error), "response"))
    assert.is_nil(rawget(assert(completion), "session"))
  end)

  it("normalizes scalar completion details without retaining owners", function()
    local failed = model_failure(fake_model.assistant({}, "error"), {
      kind = "provider",
      message = "failed",
      detail = 42,
    })
    local agent = setup_model(fake_model.new({ { result = failed } }), {
      retry = { enabled = false },
    })

    local run = assert(agent:send("retain a scalar detail"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function()
      return run:is_done() and not agent:is_running()
    end))
    assert.are.equal("42", assert(assert(agent:snapshot().result).error).detail)
  end)

  it("uses returned Run results instead of synchronous completion callbacks", function()
    ---@type Neoagent.ChatRun?
    local returned
    ---@type Neoagent.TestControlledInteraction?
    local captured
    local agent = setup_model(fake_model.new({}), {
      _interaction = function(options)
        captured = options
        assert(options.on_done)({
          ok = false,
          error = { kind = "interaction", message = "stale callback" },
        })
        returned = completed_run(options, { ok = true, new_messages = {}, session = options.session, message = fake_model.assistant({}).message })
        return returned
      end,
    })
    local accepted = 0
    local unsubscribe = agent:subscribe(function(update)
      if update.type == "submission_accepted" then
        accepted = accepted + 1
      end
    end)

    local outer = assert(agent:send("complete synchronously"))
    assert(type(outer) == "table")
    assert(vim.wait(1000, function() return returned ~= nil end))
    assert.are_not.equal(returned, outer)
    assert(vim.wait(1000, function()
      return outer:is_done() and not agent:is_running()
    end))

    assert.is_true(assert(returned):is_done())
    assert.are.equal("succeeded", assert(agent:snapshot().result).status)
    assert(assert(captured).on_event)({ type = "provider_status", text = "late" })
    assert(assert(captured).on_done)({
      ok = false, error = { kind = "interaction", message = "late" },
    })
    accept_entry(assert(captured), "late-entry")
    vim.wait(20)
    assert.is_false(agent:snapshot().context.provider_status)
    assert.are.equal("succeeded", assert(agent:snapshot().result).status)
    assert.are.equal(0, accepted)
    assert.are.equal(0, #agent:get_session():entries())
    unsubscribe()
  end)

  it("stops acceptance when a publication destroys the Agent", function()
    local agent = setup_model(fake_model.new({}), {
      _interaction = function(options)
        accept_entry(options, "accepted-before-destroy")
        return completed_run(options, {
          ok = true,
          new_messages = {},
          session = options.session,
          message = fake_model.assistant({}).message,
        })
      end,
    })
    local submissions = 0
    local destroyed_from_messages = false
    local unsubscribe = agent:subscribe(function(update)
      if update.type == "messages" and not destroyed_from_messages then
        destroyed_from_messages = true
        agent:destroy()
      elseif update.type == "submission_accepted" then
        submissions = submissions + 1
      end
    end)

    local run = assert(agent:send("destroy during acceptance"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function()
      return run:is_done() and not agent:is_running()
    end))

    assert.is_true(destroyed_from_messages)
    assert.is_true(agent:is_destroyed())
    assert.are.equal("cancelled", assert(assert(run:result()).error).kind)
    assert.are.equal(0, submissions)
    unsubscribe()
  end)

  it("contains completion metadata projection failures", function()
    local result = setmetatable({ ok = true, new_messages = {} }, {
      __index = function(_, key)
        if key == "usage" then error("completion usage failed") end
        return nil
      end,
    })
    ---@cast result Neoagent.ChatResult
    local agent = setup_model(fake_model.new({}), {
      _interaction = function(options)
        return require("neoagent.async").run(function()
          return result
        end, {
          on_event = options.on_event,
          on_done = options.on_done,
          error_kind = "interaction",
        })
      end,
    })

    local run = assert(agent:send("project hostile metadata"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function()
      return run:is_done() and not agent:is_running()
    end))
    assert.is_true(assert(run:result()).ok)
    assert.are.equal("failed", assert(agent:snapshot().result).status)
    assert.matches("completion usage failed",
      assert(assert(agent:snapshot().result).error).message)
  end)

  it("reports completion publication failures without losing cleanup", function()
    ---@type Neoagent.TestControlledInteraction?
    local options
    local agent = setup_model(fake_model.new({}), {
      _interaction = function(value)
        options = value
        return controlled_run(value)
      end,
    })
    local run = assert(agent:send("finish with a broken projection"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return options ~= nil end))
    local unsubscribe = agent:subscribe(function()
      error("completion listener failed")
    end)
    local presenter = agent:presenter()
    local notify = presenter.notify
    presenter.notify = function()
      error("completion notification failed")
    end
    assert(assert(options).complete)({ ok = true, new_messages = {}, session = assert(options).session, message = fake_model.assistant({}).message })
    assert(vim.wait(1000, function() return run:is_done() end))
    presenter.notify = notify
    unsubscribe()
    assert(vim.wait(1000, function() return not agent:is_running() end))
    assert.is_true(assert(run:result()).ok)
  end)

  it("rejects blank prompts without acquiring provider ownership", function()
    local service = {
      id = "fake", name = "Fake", state = function() return false end,
      operations = {},
    }
    local users = {}
    local unsubscribe = require("neoagent.provider_service").subscribe(
      service, function(value) users[#users + 1] = value.users end)
    local model = fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "recovered" } }),
    } })
    local agent = setup_model(model, {
      providers = { fake = {
        api = "fake-api", models = { test = {} },
        service = function() return service end,
      } },
    })
    assert.is_nil(agent:send(" \n "))
    assert.are.equal(0, #model.requests)
    assert.is_false(agent:is_running())
    assert.are.same({}, users)
    unsubscribe()
  end)

  it("cancels a child when interaction installation or its parent is lost", function()
    local child_cancelled = false
    ---@type Neoagent.Agent?
    local agent
    agent = setup_model(fake_model.new({}), {
      _interaction = function(options)
        local child = controlled_run(options, function()
          child_cancelled = true
        end)
        assert.is_true(assert(agent):stop())
        return child
      end,
    })
    local run = assert(agent:send("cancel during launch"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function()
      return run:is_done() and not agent:is_running()
    end))
    assert.is_true(child_cancelled)
    assert.are.equal("cancelled", assert(assert(run:result()).error).kind)

    local original_transcript
    agent = setup_model(fake_model.new({}), {
      _interaction = function(options)
        local child = controlled_run(options, function()
          child_cancelled = true
        end)
        local session = agent:get_session()
        original_transcript = session.transcript_entries
        session.transcript_entries = function() error("transcript installation failed") end
        return child
      end,
    })
    child_cancelled = false
    run = assert(agent:send("fail child installation"))
    assert(type(run) == "table")
    local installed = vim.wait(1000, function()
      return run:is_done() and not agent:is_running()
    end)
    agent:get_session().transcript_entries = original_transcript
    assert(installed)
    assert.is_true(child_cancelled)
    assert.matches("transcript installation failed", assert(assert(run:result()).error).message)
  end)

  it("reports failed provider release after an accepted submission", function()
    local service = {
      id = "fake", name = "Fake", state = function() return false end,
      operations = {},
    }
    local provider_service = require("neoagent.provider_service")
    local acquire_use = provider_service.acquire_use
    provider_service.acquire_use = function(selected)
      local lease, err = acquire_use(selected)
      if not lease then return nil, err end
      return {
        release = function()
          lease:release()
          return nil, require("neoagent.util").error(
            "provider", "release confirmation failed")
        end,
      }
    end
    ---@type Neoagent.AgentPublication?
    local accepted
    local notifications = {}
    local original_notify = vim.notify
    vim.notify = function(message, level)
      notifications[#notifications + 1] = { message = message, level = level }
    end
    local agent = setup_model(fake_model.new({}), {
      providers = { fake = {
        api = "fake-api", models = { test = {} },
        service = function() return service end,
      } },
      _interaction = function(options)
        accept_entry(options, "entry-1")
        return completed_run(options, { ok = true, new_messages = {}, session = options.session, message = fake_model.assistant({}).message })
      end,
    })
    agent:subscribe(function(update)
      if update.type == "submission_accepted" then accepted = update end
    end)
    local run = assert(agent:send("accept safely"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function()
      return run:is_done() and not agent:is_running()
    end))
    provider_service.acquire_use = acquire_use
    vim.notify = original_notify

    assert.is_not_nil(accepted)
    assert.are.equal("entry-1", assert(accepted).entry_id)
    assert.is_true(vim.tbl_contains(vim.tbl_map(function(item)
      return item.message:find("release confirmation failed", 1, true) ~= nil
    end, notifications), true))
  end)

  it("reports busy manual lifecycle operations", function()
    ---@type Neoagent.TestControlledInteraction?
    local options
    local agent = setup_model(fake_model.new({}), {
      _interaction = function(value)
        options = value
        return controlled_run(value)
      end,
    })
    local run = assert(agent:send("remain active"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return options ~= nil end))
    local compacted = agent:compact("not yet")
    assert.is_nil(compacted)
    local steered, steer_err = agent:steer(" \n ")
    assert.is_nil(steered)
    assert.matches("must contain content", assert(steer_err).message)
    local resumed, err = agent:resubmit_steering(1)
    assert.is_nil(resumed)
    assert.are.equal("steering", assert(err).kind)
    assert.matches("busy", assert(err).message)
    assert(assert(options).complete)({ ok = true, new_messages = {}, session = assert(options).session, message = fake_model.assistant({}).message })
    assert(vim.wait(1000, function() return run:is_done() end))
    resumed, err = agent:resubmit_steering(1)
    assert.is_nil(resumed)
    assert.matches("unavailable", assert(err).message)
  end)

  it("cancels request preparation after accepting the prompt", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local store = require("neoagent.storage").new({
      directory = directory,
      cwd = vim.fn.getcwd(),
    })
    assert(store:append({
      role = "user", content = string.rep("old ", 30), timestamp = 1,
    }, { model = { provider = "fake", model = "test" } }))
    assert(store:append({
      role = "assistant",
      content = { { type = "text", text = string.rep("work ", 30) } },
      provider = "fake", model = "test", stopReason = "stop", timestamp = 2,
      usage = { totalTokens = 120 },
    }))
    local service = {
      id = "fake", name = "Fake", state = function() return false end,
      operations = {},
    }
    local users = {}
    local unsubscribe = require("neoagent.provider_service").subscribe(
      service, function(value) users[#users + 1] = value.users end)
    local model = fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "unused" } }),
    } })
    model.context_window = 140
    local compaction_started = false
    local agent = setup_session(model, store, {
      system_prompt = function() return "Instructions" end,
      providers = { fake = {
        api = "fake-api", models = { test = {} },
        service = function() return service end,
      } },
      compaction = {
        auto = true, reserve_tokens = 20, keep_recent_tokens = 10,
      },
      _compaction_run = function(options)
        compaction_started = true
        return controlled_run(options)
      end,
    })
    local before = #agent:get_session():messages()

    local run = assert(agent:send("must remain committed"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return compaction_started end))
    assert.is_true(agent:stop())
    assert(vim.wait(1000, function()
      return run:is_done() and not agent:is_running()
    end))

    assert.are.equal("cancelled", assert(assert(run:result()).error).kind)
    assert.are.equal(0, #model.requests)
    assert.are.equal(before + 1, #agent:get_session():messages())
    assert.are.same({ 1, 0 }, users)
    unsubscribe()
  end)

  it("honors cancellation published by completed request compaction", function()
    local model = fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "unused" } }),
    } })
    model.context_window = 140
    local agent = setup_model(model, {
      system_prompt = function() return "Instructions" end,
      compaction = {
        auto = true, reserve_tokens = 20, keep_recent_tokens = 5,
      },
      _compaction_run = function(options)
        return completed_run(options, {
          ok = true,
          summary = "checkpoint before cancellation",
          first_kept_entry_id = options.preparation.first_kept_entry_id,
          tokens_before = options.preparation.tokens_before,
        })
      end,
    })
    local session = agent:get_session()
    assert(session:append({
      role = "user", content = string.rep("old ", 30),
    }))
    assert(session:append({
      role = "assistant",
      content = { { type = "text", text = string.rep("work ", 30) } },
      stopReason = "stop",
      usage = { totalTokens = 120 },
    }))
    local cancelled = false
    local unsubscribe = agent:subscribe(function(update)
      local event = update.type == "event" and update.event or nil
      if event
        and event.type == "compaction_end"
        and event.result.ok
      then
        cancelled = agent:stop()
      end
    end)

    local run = assert(agent:send("do not accept after cancellation"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function()
      return run:is_done() and not agent:is_running()
    end))

    assert.is_true(cancelled)
    assert.are.equal(0, #model.requests)
    assert.are.equal("cancelled", assert(assert(run:result()).error).kind)
    assert.are.equal("do not accept after cancellation", assert(session:messages()[3]).content)
    unsubscribe()
  end)

  it("releases its provider lease when post-compaction launch fails", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local store = require("neoagent.storage").new({
      directory = directory,
      cwd = vim.fn.getcwd(),
    })
    assert(store:append({
      role = "user", content = string.rep("old ", 30), timestamp = 1,
    }, { model = { provider = "fake", model = "test" } }))
    assert(store:append({
      role = "assistant",
      content = { { type = "text", text = string.rep("work ", 30) } },
      provider = "fake", model = "test", stopReason = "stop", timestamp = 2,
      usage = { totalTokens = 90 },
    }))
    local service = {
      id = "fake", name = "Fake", state = function() return false end,
      operations = {},
    }
    local users = {}
    local unsubscribe = require("neoagent.provider_service").subscribe(
      service, function(value) users[#users + 1] = value.users end)
    local model = fake_model.new({})
    model.context_window = 100
    local agent = setup_session(model, store, {
      providers = { fake = {
        api = "fake-api", models = { test = {} },
        service = function() return service end,
      } },
      compaction = {
        auto = true, reserve_tokens = 20, keep_recent_tokens = 10,
      },
      _compaction_run = function(options)
        return completed_run(options, {
          ok = true,
          summary = "checkpoint",
          first_kept_entry_id = options.preparation.first_kept_entry_id,
          tokens_before = options.preparation.tokens_before,
        })
      end,
      _interaction = function() error("continuation launch failed") end,
    })

    local run = assert(agent:send("continue after compaction"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function()
      return run:is_done() and not agent:is_running()
    end))

    assert.is_false(assert(run:result()).ok)
    assert.matches("continuation launch failed", assert(assert(run:result()).error).message)
    assert.are.equal("failed", assert(agent:snapshot().result).status)
    assert.are.same({ 1, 0 }, users)
    unsubscribe()
  end)

  it("releases manual compaction ownership after Agent destruction", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local store = require("neoagent.storage").new({
      directory = directory,
      cwd = vim.fn.getcwd(),
    })
    local appended, _, first = store:append({
      role = "user", content = string.rep("old ", 30), timestamp = 1,
    }, { model = { provider = "fake", model = "test" } })
    assert(appended and first)
    assert(store:append({
      role = "assistant",
      content = { { type = "text", text = string.rep("work ", 30) } },
      provider = "fake", model = "test", stopReason = "stop", timestamp = 2,
      usage = { totalTokens = 90 },
    }))
    local service = {
      id = "fake", name = "Fake", state = function() return false end,
      operations = {},
    }
    local users = {}
    local unsubscribe = require("neoagent.provider_service").subscribe(
      service, function(value) users[#users + 1] = value.users end)
    local started = false
    local model = fake_model.new({})
    model.context_window = 140
    local agent = setup_session(model, store, {
      system_prompt = function() return "Instructions" end,
      providers = { fake = {
        api = "fake-api", models = { test = {} },
        service = function() return service end,
      } },
      compaction = {
        auto = false, reserve_tokens = 20, keep_recent_tokens = 10,
      },
      _compaction_run = function(options)
        started = true
        return controlled_run(options)
      end,
    })
    local run = agent:compact("destroy this compaction")
    assert(run)
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return started end))

    agent:destroy()

    assert(vim.wait(1000, function()
      return run:is_done() and not agent:is_running()
    end))
    assert.are.equal("cancelled", assert(assert(run:result()).error).kind)
    assert.are.same({ 1, 0 }, users)
    unsubscribe()
  end)

  it("continues after stopping a tool and manually compacting its turn", function()
    local async = require("neoagent.async")
    local entered, executions = false, 0
    local model = fake_model.new({
      { result = fake_model.assistant({ { type = "text", text = "Earlier response" } }) },
      { result = fake_model.assistant({ {
        type = "toolCall", id = "interrupted", name = "pending", arguments = {},
      } }, "toolUse") },
      { result = fake_model.assistant({ { type = "text", text = "Continued" } }) },
    })
    model.context_window = 1000
    ---@async
    local function execute_pending()
      entered, executions = true, executions + 1
      return async.await(function() return function() end end)
    end
    local agent = setup_model(model, {
      compaction = { auto = false, reserve_tokens = 200, keep_recent_tokens = 1 },
      tools = { {
        name = "pending", description = "Wait", input_schema = { type = "object" },
        execute = execute_pending,
      } },
      _compaction_run = function(options)
        return completed_run(options, {
          ok = true, summary = "Earlier work",
          first_kept_entry_id = options.preparation.first_kept_entry_id,
          tokens_before = options.preparation.tokens_before,
        })
      end,
    })
    local earlier = assert(agent:send("Earlier task"))
    assert(type(earlier) == "table")
    assert(vim.wait(1000, function() return earlier:is_done() end))
    local interrupted = assert(agent:send("Start a tool"))
    assert(type(interrupted) == "table")
    assert(vim.wait(1000, function() return entered end))
    assert.is_true(agent:stop())
    assert(vim.wait(1000, function() return interrupted:is_done() and not agent:is_running() end))
    assert.are.equal("cancelled", assert(assert(interrupted:result()).error).kind)
    local session = agent:get_session()
    local append = session.append
    ---@param message unknown
    ---@param state? Neoagent.RequestStateInput
    function session:append(message, state)
      if type(message) == "table" and message.role == "toolResult" then
        return nil, require("neoagent.util").error(
          "storage", "interrupted result unavailable")
      end
      return append(self, message, state)
    end
    local refused, refusal = agent:send("Continue")
    assert.is_nil(refused)
    assert.matches("interrupted result unavailable", assert(refusal).message)
    assert.is_false(agent:is_running())
    assert.are.equal(2, #model.requests)
    local compacted = agent:compact()
    assert(compacted)
    assert(vim.wait(1000, function() return compacted:is_done() end))
    assert.matches("interrupted result unavailable", assert(assert(compacted:result()).error).message)
    session.append = append

    local path = session.path
    session.path = function()
      return nil, require("neoagent.util").error(
        "storage", "compaction path unavailable")
    end
    compacted = assert(agent:compact())
    assert(vim.wait(1000, function() return compacted:is_done() end))
    assert.matches("compaction path unavailable", assert(assert(compacted:result()).error).message)
    session.path = path

    compacted = assert(agent:compact())
    assert(type(compacted) == "table")
    assert(vim.wait(1000, function() return compacted:is_done() and not agent:is_running() end))
    assert.is_true(assert(compacted:result()).ok)
    local resumed, err = agent:send("Continue")
    assert.is_nil(err)
    assert(type(resumed) == "table")
    assert(vim.wait(1000, function() return assert(resumed):is_done() end))
    assert.is_true(assert(assert(resumed):result()).ok)
    assert.are.equal(3, #model.requests)
    assert.are.equal(1, executions)
    local results = vim.tbl_filter(function(message)
      return message.role == "toolResult" and message.toolCallId == "interrupted"
    end, session:messages())
    assert.are.equal(1, #results)
    assert.is_true(assert(results[1]).isError)
  end)

  it("rejects new work after destruction with shared provider runtimes", function()
    local executions = 0
    local model = fake_model.new({
      { result = fake_model.assistant({ {
        type = "toolCall", id = "destroyed-call", name = "effect", arguments = {},
      } }, "toolUse") },
      { result = fake_model.assistant({ { type = "text", text = "Done" } }) },
    })
    local options = model_options(model, { tools = { {
      name = "effect", description = "Execute", input_schema = { type = "object" },
      execute = function()
        executions = executions + 1
        return { content = { { type = "text", text = "Executed" } } }
      end,
    } } })
    local runtimes = { fake = provider_runtime("fake", configured_provider(options, "fake")) }
    local session = assert(require("neoagent.session").new())
    local agent = neoagent.new(options, { session = session, runtimes = runtimes })
    install_agent(agent)
    local users = {}
    local unsubscribe = require("neoagent.provider_service").subscribe(
      runtimes.fake.service, function(value) users[#users + 1] = value.users end)
    local sibling
    local ok, failure = pcall(function()
      assert(agent:prepare())
      agent:destroy()
      for _, call in ipairs({
        function() return agent:send("Execute after destruction") end,
        function() return agent:compact() end,
        function() return agent:steer("Steer after destruction") end,
        function() return agent:resubmit_steering(1) end,
      }) do
        local run, err = call()
        if type(run) == "table" and run.is_done then
          assert(vim.wait(1000, function() return run:is_done() end))
        end
        assert.is_nil(run)
        assert.are.equal("Agent is destroyed", assert(err).message)
      end
      assert.are.equal(0, #model.requests)
      assert.are.equal(0, executions)
      assert.are.same({}, session:messages())
      assert.are.same({}, users)
      sibling = neoagent.new(options, { runtimes = runtimes })
      local run = assert(sibling:send("Execute on the live Agent"))
      assert(type(run) == "table")
      assert(vim.wait(1000, function() return run:is_done() end))
      assert.is_true(assert(run:result()).ok)
      assert.are.equal(1, executions)
      assert.are.same({ 1, 2, 1, 2, 1, 0 }, users)
      assert.are.same({}, session:messages())
    end)
    if sibling then sibling:destroy() end
    agent:destroy()
    unsubscribe()
    require("neoagent.provider_runtimes").destroy(runtimes)
    assert(ok, failure)
  end)

  it("queues a send from the prompt callback behind the submission being prepared", function()
    local model = fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "Done" } }),
    } })
    local nested, kind
    local agent = setup_model(model, {
      system_prompt = function(context)
        if context.prompt == "first" then
          local sent, _, _, mode = assert(neoagent.default()):send("second")
          nested, kind = sent, mode
        end
        return "Instructions"
      end,
    })
    local run = assert(agent:send("first"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return run:is_done() and not agent:is_running() end))
    assert.is_true(nested)
    assert.are.equal("steering", kind)
    assert.is_true(assert(run:result()).ok)
    local messages = agent:get_session():messages()
    assert.are.equal("first", assert(messages[1]).content)
    assert.are.equal("second", assert(messages[2]).content)
    assert.are.equal(1, #model.requests)
  end)

  it("stops synchronous preparation without accepting the prompt or losing the next turn", function()
    local stopped
    local model = fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "Done" } }),
    } })
    local agent = setup_model(model, {
      system_prompt = function(context)
        if context.prompt == "stop" then
          stopped = assert(neoagent.default()):stop()
        end
        return "Instructions"
      end,
    })
    local first, err = agent:send("stop")
    assert.is_true(stopped)
    assert.is_nil(first)
    assert.are.equal("cancelled", assert(err).kind)
    assert.is_false(agent:is_running())
    assert.are.same({}, agent:get_session():messages())
    local next_run = assert(agent:send("next"))
    assert(type(next_run) == "table")
    assert(vim.wait(1000, function() return next_run:is_done() and not agent:is_running() end))
    assert.is_true(assert(next_run:result()).ok)
    assert.are.equal(1, #model.requests)
  end)

  it("returns the admission error and reports idle even if context publication fails", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local store = require("neoagent.storage").new({ directory = directory, cwd = vim.fn.getcwd() })
    local leaf_id = store.leaf_id
    local session = assert(require("neoagent.session").new({ store = store }))
    local agent = neoagent.new(model_options(fake_model.new(), {
      system_prompt = function()
        function store:leaf_id() error("context unavailable") end
        error("prompt unavailable")
      end,
    }), { session = session })
    install_agent(agent)
    local states = {}
    local unsubscribe = agent:subscribe_activity(function(activity)
      states[#states + 1] = activity.state
    end)
    local run, err = agent:send("Read leaf")
    unsubscribe()
    store.leaf_id = leaf_id
    assert.is_nil(run)
    assert.are.equal("session", assert(err).kind)
    assert.matches("prompt unavailable", assert(err).message)
    assert.is_false(agent:is_running())
    assert.are.same({ "idle", "working", "idle" }, states)
  end)

  it("does not deliver a stale activity when a subscriber stops preparation", function()
    local model = fake_model.new()
    local agent = setup_model(model)
    local details = {}
    local function observe(activity)
      details[#details + 1] = activity.detail or activity.state
      if activity.detail == "running" then agent:stop() end
    end
    local first = agent:subscribe_activity(observe)
    local second = agent:subscribe_activity(observe)
    local run, err = agent:send("Stop before preparation")
    first()
    second()
    assert.is_nil(run)
    assert.are.equal("cancelled", assert(err).kind)
    assert.are.same({ "idle", "idle", "running", "stopping", "stopping", "idle", "idle" }, details)
    assert.are.equal(0, #model.requests)
  end)

  for _, action in ipairs({ "stop", "destroy" }) do
    it("honors " .. action .. " from the final storage read before starting a turn", function()
      local model = fake_model.new({ {
        result = fake_model.assistant({ { type = "text", text = "Must not run" } }),
      } })
      local armed, interrupted = false, false
      local session = assert(require("neoagent.session").new({ store = {
        load = function() return {} end,
        append = function(_, message) return true, nil, nil, { type = "append", messages = { message } } end,
        leaf_id = function()
          if armed then
            armed = false
            local agent = assert(neoagent.default())
            if action == "stop" then
              interrupted = agent:stop()
            else
              agent:destroy()
              interrupted = agent:is_destroyed()
            end
          end
          return nil
        end,
      } }))
      local agent = neoagent.new(model_options(model, {
        compaction = false,
        system_prompt = function()
          armed = true
          return "Instructions"
        end,
      }), { session = session })
      install_agent(agent)
      local run, err = agent:send("Do not accept")
      if type(run) == "table" then
        assert(vim.wait(1000, function() return run:is_done() end))
      end
      assert.is_true(interrupted)
      assert.are.equal(0, #model.requests)
      assert.are.same({}, session:messages())
      assert.is_false(agent:is_running())
      assert.is_nil(run)
      assert.are.equal(action == "stop" and "cancelled" or "agent", assert(err).kind)
    end)
  end

  it("rejects a submission destroyed by its prompt preparation callback", function()
    ---@type Neoagent.Agent?
    local agent
    local model = fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "Must not run" } }),
    } })
    local options = model_options(model, {
      system_prompt = function()
        assert(agent):destroy()
        return "Destroyed during preparation"
      end,
    })
    local runtimes = { fake = provider_runtime("fake", configured_provider(options, "fake")) }
    agent = neoagent.new(options, { runtimes = runtimes })
    install_agent(agent)
    local users = {}
    local unsubscribe = require("neoagent.provider_service").subscribe(
      runtimes.fake.service, function(value) users[#users + 1] = value.users end)
    local ok, failure = pcall(function()
      local run, err = agent:send("Prepare a request")
      if type(run) == "table" then assert(vim.wait(1000, function() return run:is_done() end)) end
      assert.is_nil(run)
      assert.are.equal("Agent is destroyed", assert(err).message)
      assert.are.same({}, agent:get_session():messages())
      assert.are.equal(0, #model.requests)
      assert.are.same({ 1, 0 }, users)
    end)
    agent:destroy()
    unsubscribe()
    require("neoagent.provider_runtimes").destroy(runtimes)
    assert(ok, failure)
  end)

  it("identifies the Agent and active Session in executor context", function()
    local model = fake_model.new({
      { result = fake_model.assistant({
        { type = "toolCall", id = "c1", name = "inspect", arguments = {} },
      }, "toolUse") },
      { result = fake_model.assistant({ { type = "text", text = "done" } }) },
      { result = fake_model.assistant({
        { type = "toolCall", id = "c2", name = "inspect", arguments = {} },
      }, "toolUse") },
      { result = fake_model.assistant({ { type = "text", text = "done" } }) },
    })
    local captured = {}
    local synced = {}
    local tool = {
      name = "inspect",
      description = "",
      input_schema = {
        type = "object",
        properties = {},
        additionalProperties = false,
      },
      execute = function()
        return { content = { { type = "text", text = "inspected" } } }
      end,
      on_messages = function(messages, ctx)
        synced[ctx.session_id] = #messages
      end,
    }
    setup_model(model, {
      tools = { tool },
      ---@async
      decorate_tool = function(execute)
        ---@async
        return function(selected, arguments, ctx)
          captured[#captured + 1] = ctx.context
          return execute(selected, arguments, ctx)
        end
      end,
    })
    local run = assert(neoagent.send("inspect"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return run:is_done() end))
    assert.are.equal("Pi", captured[1].agent)
    assert.are.equal(vim.fn.getcwd(), captured[1].workspace.cwd)
    assert.is_table(captured[1].session_id)
    assert.are.equal(4, synced[captured[1].session_id])

    local first_session_id = captured[1].session_id
    setup_model(model, {
      tools = { tool },
      ---@async
      decorate_tool = function(execute)
        ---@async
        return function(selected, arguments, ctx)
          captured[#captured + 1] = ctx.context
          return execute(selected, arguments, ctx)
        end
      end,
    })
    run = assert(neoagent.send("inspect again"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return run:is_done() end))
    assert.is_table(captured[2].session_id)
    assert.are_not.equal(first_session_id, captured[2].session_id)
    assert.are.equal(4, synced[captured[2].session_id])
  end)

  it("isolates tool session hook failures", function()
    local notifications = {}
    local original_notify = vim.notify
    vim.notify = function(message, level)
      notifications[#notifications + 1] = { message = message, level = level }
    end
    setup_model(fake_model.new({}), { tools = { {
      name = "broken_sync",
      description = "",
      input_schema = {
        type = "object",
        properties = {},
        additionalProperties = false,
      },
      execute = function()
        return { content = { { type = "text", text = "unused" } } }
      end,
      on_messages = function() error("cannot sync") end,
    } } })
    local ok = pcall(function() assert(neoagent.default()):snapshot() end)
    vim.notify = original_notify

    assert.is_true(ok)
    assert.is_true(#notifications > 0)
    assert.matches("tool broken_sync failed to read the session: .*cannot sync",
      notifications[1].message)
    assert.are.equal(vim.log.levels.ERROR, notifications[1].level)
  end)

  it("commits queued steering before the prepared request", function()
    local model = fake_model.new({
      { result = fake_model.assistant({ { type = "text", text = "first" } }) },
      { result = fake_model.assistant({ { type = "text", text = "second" } }) },
      { result = fake_model.assistant({ { type = "text", text = "third" } }) },
    })
    local agent = setup_model(model)
    local accepted = {}
    agent:subscribe(function(update)
      if update.type == "submission_accepted" then
        accepted[#accepted + 1] = vim.deepcopy(update)
      end
    end)
    local run = assert(neoagent.send("begin"))
    assert(type(run) == "table")
    assert.is_true((neoagent.send("steer one")))
    assert.is_true(neoagent.steer("steer two"))
    assert.are.same({ "steer one", "steer two" },
      assert(neoagent.default()):snapshot().context.steering)
    assert(vim.wait(1000, function() return run:is_done() end))
    local messages = current_session():messages()
    assert.are.same({ "user", "user", "user", "assistant" },
      vim.tbl_map(function(message) return message.role end, messages))
    assert.are.equal("steer one", assert(assert(model.requests[1]).messages[2]).content)
    assert.are.equal("steer two", assert(assert(model.requests[1]).messages[3]).content)
    assert.are.same({ "begin", "steer one", "steer two" },
      vim.tbl_map(function(update) return update.prompt end, accepted))
    for index, update in ipairs(accepted) do
      assert.are.equal(index, update.submission_id)
      assert.is_string(update.entry_id)
      assert.is_true(update.entry_id ~= "")
      if index > 1 then
        assert.is_true(accepted[index - 1].revision < update.revision)
      end
    end
  end)

  it("journals failed visible steering once when it is resubmitted", function()
    local async = require("neoagent.async")
    ---@type Neoagent.AwaitCallbacks<Neoagent.ModelResult>?
    local pending
    local model = {
      input = { "text" },
      api = "fake",
      provider = "fake",
      id = "test",
      requests = {},
    }
    ---@param opts Neoagent.StreamOptions
    ---@return Neoagent.Run<Neoagent.ModelResult, Neoagent.ModelEvent>
    function model:stream(opts)
      self.requests[#self.requests + 1] = require("neoagent.api.request_preparation").copy(opts)
      if #self.requests == 1 then
        return async.run(function()
          return async.await(function(done) pending = done end)
        end, {
          on_event = opts.on_event,
          on_done = opts.on_done,
          error_kind = "model",
        })
      end
      local text = #self.requests == 2 and "second" or "duplicate"
      return async.run(function()
        return fake_model.assistant({ { type = "text", text = text } })
      end, {
        on_event = opts.on_event,
        on_done = opts.on_done,
        error_kind = "model",
      })
    end

    setup_model(model)
    assert(neoagent.open())
    local first = assert(neoagent.send("begin"))
    assert(type(first) == "table")
    assert(vim.wait(1000, function() return pending ~= nil end, 5))
    local view = current_view()
    view:set_input("B")
    assert.is_true((neoagent.send("B")))
    assert.are.equal("", view:get_input())
    assert(assert(pending)).resolve({
      ok = false,
      error = { kind = "model", message = "first failed" },
    })
    assert(vim.wait(1000, function()
      return first:is_done() and is_idle()
        and view:get_input() == "B"
        and vim.deep_equal(snapshot().context.steering, { "B" })
    end, 5))

    assert(neoagent.send(view:get_input()))
    assert(vim.wait(1000, function()
      return is_idle() and #model.requests >= 2
        and vim.deep_equal(snapshot().context.steering, {})
    end, 5))

    assert.are.equal(2, #model.requests)
    assert.are.same({ "user", "user", "assistant" },
      vim.tbl_map(function(message) return message.role end,
        current_session():messages()))
  end)

  it("tracks model context usage, provider status, and inference speed", function()
    local assistant = fake_model.assistant({ { type = "text", text = "done" } })
    assert(assistant.message.usage).totalTokens = nil
    assert(assistant.message.usage).input = 200
    assert(assistant.message.usage).output = 50
    local model = fake_model.new({ {
      events = {
        { type = "usage", usage = { totalTokens = 250 } },
        { type = "provider_status", text = "quota 70% left" },
        {
          type = "inference_stats",
          prompt_tokens_per_second = 75,
        },
        {
          type = "inference_stats",
          generation_tokens_per_second = 40,
        },
      },
      result = assistant,
    } })
    model.context_window = 1000
    local agent = setup_model(model)
    assert(neoagent.open())
    local activity = {}
    local unsubscribe = agent:subscribe_activity(function(value)
      activity[#activity + 1] = value.detail or value.state
    end)
    local run = assert(neoagent.send("measure"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return run:is_done() and is_idle() end))
    unsubscribe()
    assert.are.same({ "idle", "running", "quota 70% left", "idle" }, activity)
    assert.are.same({ used = 250, total = 1000, percent = 25 },
      current_view().context.context_usage)
    assert.is_false(current_view().context.provider_status)
    assert.are.same({
      generation_tokens_per_second = 40,
    }, current_view().context.inference_stats)
  end)

  it("delays prompt speed and publishes every streamed generation rate", function()
    local model = fake_model.new({ {
      events = {
        {
          type = "inference_stats",
          elapsed_ms = 20,
          prompt_tokens_per_second = 1000000,
        },
        {
          type = "inference_stats",
          elapsed_ms = 1999,
          prompt_tokens_per_second = 80,
        },
        {
          type = "inference_stats",
          elapsed_ms = 2000,
          prompt_tokens_per_second = 75,
        },
        { type = "inference_stats", generation_tokens_per_second = 40 },
        { type = "inference_stats", generation_tokens_per_second = 45 },
        { type = "inference_stats", generation_tokens_per_second = 50 },
      },
      result = fake_model.assistant({ { type = "text", text = "done" } }),
    } })
    local agent = setup_model(model)
    local observed = {}
    agent:subscribe(function(update)
      local stats = update.type == "context"
        and assert(update.context).state == "running"
        and assert(update.context).inference_stats or nil
      if type(stats) == "table"
          and not vim.deep_equal(observed[#observed], stats) then
        observed[#observed + 1] = vim.deepcopy(stats)
      end
    end)

    local run = assert(neoagent.send("measure"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return run:is_done() and is_idle() end))
    assert.are.same({
      { prompt_tokens_per_second = 75 },
      { generation_tokens_per_second = 40 },
      { generation_tokens_per_second = 45 },
      { generation_tokens_per_second = 50 },
    }, observed)
  end)
end)
