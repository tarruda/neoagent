local install_agent = require("tests.helpers.install_agent")
local assert = require("luassert")
local fake_model = require("tests.helpers.fake_model")
local view_handles = require("tests.helpers.view_handles")
local neoagent = require("neoagent")

describe("neoagent default agent compaction", function()
  local fixture = require("tests.helpers.agent_ui")()
  local current_view = fixture.current_view
  local current_session = fixture.current_session
  local snapshot = fixture.snapshot
  local is_idle = fixture.is_idle
  local model_options = fixture.model_options
  local setup_model = fixture.setup_model
  local completed_run = fixture.completed_run
  local model_failure = fixture.model_failure

  it("reuses context usage across streamed inference rates", function()
    local model = fake_model.new({ {
      events = {
        { type = "inference_stats", generation_tokens_per_second = 40 },
        { type = "inference_stats", generation_tokens_per_second = 45 },
        { type = "inference_stats", generation_tokens_per_second = 50 },
      },
      result = fake_model.assistant({ { type = "text", text = "done" } }),
    } })
    model.context_window = 1000
    local agent = setup_model(model)
    local session = current_session()
    local context_messages = assert(session).context_messages
    local context_reads = 0
    function session:context_messages()
      context_reads = context_reads + 1
      return context_messages(self)
    end
    local reads = {}
    agent:subscribe(function(update)
      local stats = update.type == "context"
        and assert(update.context).inference_stats or nil
      local rate = type(stats) == "table"
        and stats.generation_tokens_per_second or nil
      if rate and (not reads[#reads] or reads[#reads].rate ~= rate) then
        reads[#reads + 1] = { rate = rate, count = context_reads }
      end
    end)

    local run = assert(neoagent.send("measure"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return run:is_done() and is_idle() end))
    assert.are.same({ 40, 45, 50 }, vim.tbl_map(function(value)
      return value.rate
    end, reads))
    assert.are.equal(reads[1].count, reads[2].count)
    assert.are.equal(reads[1].count, reads[3].count)
  end)

  it("clears prompt processing speed when inference ends without generation timing", function()
    local model = fake_model.new({ {
      events = { {
        type = "inference_stats",
        prompt_tokens_per_second = 75,
        elapsed_ms = 2000,
      } },
      result = fake_model.assistant({ { type = "text", text = "done" } }),
    } })
    setup_model(model)
    assert(neoagent.open())
    local run = assert(neoagent.send("measure"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return run:is_done() and is_idle() end))
    assert.is_false(current_view().context.inference_stats)
  end)

  it("estimates context when a provider omits streamed usage", function()
    local model = fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "done" } }),
    } })
    model.context_window = 1000
    setup_model(model)
    assert(neoagent.open())
    local run = assert(neoagent.send("measure"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return run:is_done() and is_idle() end))

    local messages = assert(current_session():context_messages())
    local estimated = 0
    for _, message in ipairs(messages) do
      estimated = estimated + require("neoagent.compaction").estimate_tokens(message)
    end
    assert.are.equal(estimated, assert(current_view().context.context_usage).used)
    assert.is_true(estimated > 0)
  end)

  it("persists a manual checkpoint after a large completed answer", function()
    local assistant = fake_model.assistant({ { type = "text", text = string.rep("work ", 30) } })
    assert(assistant.message.usage).totalTokens = 900
    local model = fake_model.new({
      { result = assistant },
      {
        events = { { type = "provider_status", text = "summary quota" }, { type = "text_delta", text = "## Goal" } },
        result = fake_model.assistant({ { type = "text", text = "## Goal\nContinue the work" } }),
      },
    })
    model.context_window = 1000
    setup_model(model, {
      compaction = { auto = true, reserve_tokens = 200, keep_recent_tokens = 10 },
    })
    assert(neoagent.open())
    local run = assert(neoagent.send("perform the large task"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return run:is_done() and is_idle() end))
    assert.are.equal(1, #model.requests)
    local compacted = neoagent.compact()
    assert(compacted)
    assert(vim.wait(1000, function()
      return compacted:is_done() and is_idle() and #model.requests == 2
    end))
    assert.is_true(assert(compacted:result()).ok)
    local entries = current_session():entries()
    assert.are.equal("compaction", entries[#entries].type)
    local checkpoint = entries[#entries]
    assert(checkpoint.type == "compaction")
    assert(type(checkpoint.summary) == "string")
    assert.matches("Turn Context %(split turn%):.-## Goal\nContinue the work", checkpoint.summary)
    assert.are.equal(900, entries[#entries].tokens_before)
    assert.matches("context summarization assistant", (assert(assert(model.requests[2]).system_prompt)))
    local context = assert(current_session():context_messages())
    local first_context = assert(context[1])
    assert(first_context.role == "user")
    assert.matches("Continue the work", (assert(assert(assert(first_context.content)[1]).text)))
    local estimated = 0
    for _, message in ipairs(context) do
      estimated = estimated + require("neoagent.compaction").estimate_tokens(message)
    end
    assert.are.equal(estimated, assert(current_view().context.context_usage).used)
    assert.is_true(estimated < entries[#entries].tokens_before)
    local transcript = table.concat(vim.api.nvim_buf_get_lines(
      (assert(view_handles.buffer(current_view(), "transcript"))), 0, -1, false), "\n")
    assert.matches("Compacted from 900 tokens", transcript)
    assert.matches("Continue the work", transcript)
    assert.is_nil((transcript:find("work work work", 1, true)))
    assert.are.equal("perform the large task", assert(current_session():messages()[1]).content)
    assert.is_not.matches("perform the large task", transcript)
    assert.is_false(current_view().context.provider_status)
    assert(assert(neoagent.default()):navigate_transcript("previous"))
    assert(current_view().transcript.pane:flush())
    local earlier = table.concat(vim.api.nvim_buf_get_lines(
      assert(view_handles.buffer(current_view(), "transcript")), 0, -1, false), "\n")
    assert.matches("perform the large task", earlier)
    assert.matches("work work work", earlier)
  end)

  ---@param agent Neoagent.Agent
  local function seed_compaction(agent)
    local session = agent:get_session()
    assert(session:append({ role = "user", content = "Earlier request" }))
    assert(session:append({ role = "assistant", content = { { type = "text", text = string.rep("Work ", 60) } } }))
    return session
  end

  it("clears and records steering even if its initial context refresh fails", function()
    local model = fake_model.new({
      { result = fake_model.assistant({ { type = "text", text = "Checkpoint" } }) },
      { result = fake_model.assistant({ { type = "text", text = "Reply" } }) },
    })
    local agent = setup_model(model, { compaction = { auto = false, keep_recent_tokens = 10 } })
    local session = seed_compaction(agent)
    local applet = agent:applet()
    assert(applet)
    applet:set_input("Follow up")
    local run = assert(agent:compact())
    local leaf_id = session.leaf_id
    local unsubscribe = agent:subscribe(function(update)
      if update.type == "context" then
        function session:leaf_id() error("queue display unavailable") end
      end
    end)
    local ok, queued = pcall(applet.send, applet, "Follow up")
    unsubscribe()
    session.leaf_id = leaf_id
    assert(vim.wait(1000, function() return run:is_done() and #model.requests == 2 and is_idle() end))
    assert(ok, tostring(queued))
    assert.is_true(queued)
    assert.are.equal("", applet:get_input())
    assert.are.same({ "Follow up" }, applet:input_history())
  end)

  it("keeps a scheduled prompt eligible when provider use rejects manual compaction", function()
    local service = {
      id = "fake", name = "Fake", state = function() return false end, operations = {},
    }
    local model = fake_model.new({
      { result = fake_model.assistant({ { type = "text", text = "First reply" } }) },
      { result = fake_model.assistant({ { type = "text", text = "Second reply" } }) },
    })
    local agent = setup_model(model, {
      providers = { fake = {
        api = "fake-api", models = { test = {} }, service = function() return service end,
      } },
    })
    local queued, drained
    ---@type Neoagent.Error?
    local rejection
    local unsubscribe = agent:subscribe(function(update)
      if update.type ~= "finish" or queued then return end
      queued = agent:send("Follow up")
      vim.schedule(function()
        local token = assert(require("neoagent.provider_service").begin_operation(service, { mutating = true }))
        local _, err = agent:compact()
        token:finish()
        rejection = err
        vim.schedule(function() drained = true end)
      end)
    end)
    assert(agent:send("First"))
    local finished = vim.wait(1000, function() return drained and not agent:is_running() end)
    unsubscribe()
    assert(finished)
    assert.is_true(queued)
    assert(rejection)
    assert.matches("mutating provider operation", rejection.message)
    assert.are.equal(2, #model.requests)
    assert.are.equal("Follow up", assert(agent:get_session():messages()[3]).content)
    assert.are.same({}, agent:snapshot().context.steering)
  end)

  it("runs a prompt queued during provider acquisition after manual compaction", function()
    local service = {
      id = "fake", name = "Fake", state = function() return false end, operations = {},
    }
    local model = fake_model.new({
      { result = fake_model.assistant({ { type = "text", text = "Checkpoint" } }) },
      { result = fake_model.assistant({ { type = "text", text = "Done" } }) },
    })
    local agent = setup_model(model, {
      providers = { fake = {
        api = "fake-api", models = { test = {} }, service = function() return service end,
      } },
      compaction = { auto = false, keep_recent_tokens = 10 },
    })
    local session = seed_compaction(agent)
    local queued
    local unsubscribe = require("neoagent.provider_service").subscribe(service, function(state)
      if state.users == 1 then
        queued = agent:send("Continue")
      end
    end)
    local run = agent:compact()
    unsubscribe()
    assert.is_true(queued)
    assert(run)
    assert(vim.wait(1000, function() return run:is_done() end))
    assert.is_true(assert(run:result()).ok)
    assert(vim.wait(1000, function() return #model.requests == 2 and not agent:is_running() end))
    local entries = session:entries()
    assert.are.equal("compaction", assert(entries[3]).type)
    assert.are.equal("Continue", assert(assert(entries[4]).message).content)
    assert.are.same({}, agent:snapshot().context.steering)
  end)

  for _, case in ipairs({
    { name = "does not submit interrupted input after manual compaction" },
    { name = "runs only new steering after manual compaction", follow_up = "New prompt" },
    { name = "resubmits restored input during manual compaction", retry = "Old prompt" },
    { name = "replaces restored input edited during manual compaction", retry = "Edited prompt" },
  }) do
    it(case.name, function()
      local model = fake_model.new({
        { result = fake_model.assistant({ { type = "text", text = "Checkpoint" } }) },
        { result = fake_model.assistant({ { type = "text", text = "Reply" } }) },
        { result = fake_model.assistant({ { type = "text", text = "Edit accepted" } }) },
      })
      local agent = setup_model(model, { compaction = { auto = false, keep_recent_tokens = 10 } })
      local session = seed_compaction(agent)
      local applet = agent:applet()
      assert(applet)
      assert(neoagent.open())
      local first = assert(agent:send("Interrupt me"))
      assert(type(first) == "table")
      applet:set_input("Old prompt")
      assert.is_true((applet:send("Old prompt")))
      assert(agent:stop())
      assert(vim.wait(1000, function() return first:is_done() end))
      assert.are.equal("Old prompt", applet:get_input())
      local view = current_view()
      view:set_input(case.retry or "Edited prompt")

      local run = assert(agent:compact())
      if case.retry then
        view:focus_input()
        fixture.feed("<CR>")
      elseif case.follow_up then
        assert.is_true((applet:send(case.follow_up)))
      end
      assert(vim.wait(1000, function() return run:is_done() end))
      assert.is_true(assert(run:result()).ok)
      local drained = false
      vim.schedule(function() drained = true end)
      assert(vim.wait(1000, function() return drained and not agent:is_running() end))
      local submitted = case.retry or case.follow_up
      assert.are.equal(submitted and 2 or 1, #model.requests)
      assert.are.same(case.retry and {} or { "Old prompt" }, agent:snapshot().context.steering)
      assert.are.equal(case.retry and "" or "Edited prompt", applet:get_input())
      local entries = session:entries()
      assert.are.equal(submitted and 5 or 3, #entries)
      if submitted then
        assert.are.equal(submitted, assert(assert(entries[4]).message).content)
        assert.are.same({ submitted }, applet:input_history())
      end
      if not case.retry then
        view:focus_input()
        fixture.feed("<CR>")
        assert(vim.wait(1000, function() return #session:entries() > #entries and is_idle() end))
        assert.are.equal("Edited prompt", assert(assert(session:entries()[#entries + 1]).message).content)
        assert.are.same({}, agent:snapshot().context.steering)
      end
    end)
  end

  local function rejected_edit()
    local model = fake_model.new({
      { result = { ok = false, error = { kind = "model", message = "summary failed" } } },
      { result = fake_model.assistant({ { type = "text", text = "Reply" } }) },
    })
    local agent = setup_model(model, {
      compaction = { auto = false, keep_recent_tokens = 10 },
      system_prompt = function(ctx)
        if ctx.prompt == "First edit" then error("prompt unavailable") end
        return "Instructions"
      end,
    })
    local session = seed_compaction(agent)
    assert(neoagent.open())
    local view = current_view()
    local function submit(text)
      view:set_input(text)
      view:focus_input()
      fixture.feed("<CR>")
    end

    local run = assert(agent:compact())
    submit("Original")
    assert(vim.wait(1000, function() return run:is_done() end))
    assert.is_false(assert(run:result()).ok)
    assert.are.equal("Original", view:get_input())

    submit("First edit")
    assert.are.equal("First edit", view:get_input())
    assert.are.same({ "First edit" }, agent:snapshot().context.steering)
    return agent, view, session, model, submit
  end

  it("submits only the edited prompt restored after failed compaction", function()
    local agent, view, session, model, submit = rejected_edit()
    submit("Edited")
    assert(vim.wait(1000, function() return #model.requests == 2 and is_idle() end))
    local messages = session:messages()
    assert.are.equal("Edited", assert(messages[3]).content)
    assert.are.equal("assistant", assert(messages[4]).role)
    assert.are.equal(4, #messages)
    assert.are.same({}, agent:snapshot().context.steering)
    assert.are.equal("", view:get_input())
  end)

  it("dequeues a rejected edit into the composer only once", function()
    local agent, view = rejected_edit()
    view:focus_input()
    fixture.feed("i<A-Up>")
    assert.are.same({}, agent:snapshot().context.steering)
    assert.are.equal("First edit", view:get_input())
  end)

  it("records the committed edit when another turn picks up restored steering", function()
    local agent, view, session = rejected_edit()
    local run = assert(agent:send("Continue"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return run:is_done() end))
    assert.is_true(assert(run:result()).ok)
    assert.are.equal("First edit", assert(session:messages()[4]).content)
    assert.are.same({ "First edit" }, assert(agent:applet()):input_history())
    assert.are.equal("", view:get_input())
  end)

  local function stop_at_checkpoint(fail_refresh)
    local model = fake_model.new({
      { result = fake_model.assistant({ { type = "text", text = "Checkpoint" } }) },
      { result = fake_model.assistant({ { type = "text", text = "Unexpected" } }) },
    })
    local agent = setup_model(model, { compaction = { auto = false, keep_recent_tokens = 10 } })
    local session = seed_compaction(agent)
    local stopped, drained
    local leaf_id = session.leaf_id
    local unsubscribe = agent:subscribe(function(update)
      if update.type == "event" and update.event and update.event.type == "compaction_end" then
        if fail_refresh then
          function session:leaf_id()
            self.leaf_id = leaf_id
            error("stopping context unavailable")
          end
        end
        stopped = agent:stop()
      end
    end)
    local run = assert(agent:compact())
    assert.is_true(agent:send("Follow up"))
    assert(vim.wait(1000, function() return run:is_done() end))
    session.leaf_id = leaf_id
    unsubscribe()
    vim.schedule(function() drained = true end)
    assert(vim.wait(1000, function() return drained and not agent:is_running() end))
    assert.are.equal("compaction", assert(session:entries()[3]).type)
    assert.are.equal(1, #model.requests)
    assert.is_true(stopped)
    assert.is_true(run:is_cancelled())
    assert.are.same({ "Follow up" }, agent:snapshot().context.steering)
  end

  it("keeps steering queued when stopped at the end of manual compaction", function()
    stop_at_checkpoint(false)
  end)

  it("stops manual compaction even when the stopping context cannot be read", function()
    stop_at_checkpoint(true)
  end)

  for _, phase in ipairs({ "prompt", "compaction_start" }) do
    it("avoids summary inference when stopped during " .. phase, function()
      local model = fake_model.new({ {
        result = fake_model.assistant({ { type = "text", text = "Unexpected checkpoint" } }),
      } })
      local stopped
      local agent = setup_model(model, {
        compaction = { auto = false, keep_recent_tokens = 10 },
        system_prompt = function()
          if phase == "prompt" then stopped = assert(neoagent.default()):stop() end
          return "Instructions"
        end,
      })
      local session = seed_compaction(agent)
      local unsubscribe = agent:subscribe(function(update)
        if phase == "compaction_start" and update.type == "event" and update.event and update.event.type == phase then
          stopped = agent:stop()
        end
      end)
      local run = assert(agent:compact())
      assert(vim.wait(1000, function() return run:is_done() end))
      unsubscribe()
      assert.is_true(stopped)
      assert.are.equal("cancelled", assert(assert(run:result()).error).kind)
      assert.are.equal(0, #model.requests)
      assert.are.equal(2, #session:entries())
    end)
  end

  it("leaves pending tool calls untouched when destroyed while building a manual compaction request", function()
    local model = fake_model.new()
    local agent = setup_model(model)
    local session = agent:get_session()
    assert(session:append({ role = "user", content = "Inspect" }))
    assert(session:append(fake_model.assistant({ {
      type = "toolCall", id = "pending", name = "inspect", arguments = {},
    } }, "toolUse").message))
    local before = session:entries()
    local run = assert(agent:compact())
    local id = session.id
    function session:id()
      self.id = id
      agent:destroy()
      return id(self)
    end
    local finished = vim.wait(1000, function() return run:is_done() and not agent:is_running() end)
    session.id = id
    assert(finished)
    assert.is_true(agent:is_destroyed())
    assert.are.equal("Agent is destroyed", assert(assert(run:result()).error).message)
    assert.are.same(before, session:entries())
    assert.are.equal(0, #model.requests)
  end)

  it("uses the configured prefix strategy for a directly constructed Agent", function()
    local model = fake_model.new({ { result = fake_model.assistant({ { type = "text", text = "Checkpoint" } }) } })
    model.context_window = 32768
    local agent = setup_model(model, {
      system_prompt = function() return "Original instructions" end,
      compaction = { strategy = "prefix", auto = false, reserve_tokens = 4096, keep_recent_tokens = 10 },
    })
    local session = agent:get_session()
    assert(session:append({ role = "user", content = "Earlier request" }))
    assert(session:append({ role = "assistant", content = { { type = "text", text = string.rep("Recent work ", 60) } } }))
    local original = assert(session:context_messages())
    local run = agent:compact("Preserve the requirements")
    assert(run)
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return run:is_done() and not agent:is_running() end))
    assert.is_true(assert(run:result()).ok)
    assert.are.equal(1, #model.requests)
    local request = assert(model.requests[1])
    assert.matches("^Original instructions", (assert(request.system_prompt)))
    assert.are.same(original[1], request.messages[1])
    assert.are.equal(2, #request.messages)
    assert.are.equal(3, #session:entries())
    local projected = assert(session:context_messages())
    assert.are.equal(2, #projected)
    assert.are.same(original[2], projected[2])
  end)

  it("compacts a committed Tool result before the next provider request", function()
    local first = fake_model.assistant({ {
      type = "toolCall", id = "inspect-large", name = "inspect", arguments = {},
    } }, "toolUse")
    assert(first.message.usage).totalTokens = 600
    local model = fake_model.new({
      { result = first },
      { result = fake_model.assistant({ { type = "text", text = "## Goal\nContinue inspection" } }) },
      { result = fake_model.assistant({ { type = "text", text = "Inspection complete" } }) },
    })
    model.context_window = 1000
    local stream = model.stream --[[@as fun(self: Neoagent.TestModel, opts: Neoagent.StreamOptions): Neoagent.Run<Neoagent.ModelResult, Neoagent.ModelEvent>]]
    local request_order = {}
    function model:stream(opts)
      local summary = type(opts.system_prompt) == "string"
        and opts.system_prompt:find("context summarization assistant", 1, true) ~= nil
      request_order[#request_order + 1] = summary and "summary" or "conversation"
      local projected = 0
      for _, message in ipairs(opts.messages) do
        projected = projected + require("neoagent.compaction").estimate_tokens(message)
      end
      local has_checkpoint = false
      for _, message in ipairs(opts.messages) do
        if message.role == "user" and type(message.content) == "table"
          and type(message.content[1]) == "table"
          and type(message.content[1].text) == "string"
          and message.content[1].text:find("<summary>", 1, true)
        then
          has_checkpoint = true
        end
      end
      local estimate = has_checkpoint and projected
        or require("neoagent.compaction").estimate_context(opts.messages).tokens
      if not summary and estimate > 800 then
        return require("neoagent.async").run(function()
          return { ok = false, error = { kind = "provider", message = "context length exceeded" } }
        end, { on_event = opts.on_event, on_done = opts.on_done })
      end
      return stream(self, opts)
    end
    setup_model(model, {
      tools = { {
        name = "inspect", description = "Inspect a large result",
        input_schema = { type = "object", properties = {}, additionalProperties = false },
        execute = function()
          return { content = { { type = "text", text = string.rep("result ", 220) } } }
        end,
      } },
      compaction = { auto = true, reserve_tokens = 200, keep_recent_tokens = 10 },
    })

    local run = assert(neoagent.send("inspect the result"))
    assert(type(run) == "table")
    assert(vim.wait(2000, function() return run:is_done() and is_idle() end))
    assert.are.same({ "conversation", "summary", "conversation" }, request_order)
    assert.is_true(assert(snapshot().result).ok)
    local messages = current_session():messages()
    assert.are.equal("Inspection complete", assert(assert(messages[#messages].content)[1]).text)
    assert.are.equal(1, vim.tbl_count(vim.tbl_filter(function(entry)
      return entry.type == "compaction"
    end, current_session():entries())))
  end)

  it("stores Codex native compaction as opaque request context", function()
    local first = fake_model.assistant({ {
      type = "toolCall", id = "native-inspect", name = "inspect", arguments = {},
    } }, "toolUse")
    assert(first.message.usage).totalTokens = 600
    local model = fake_model.new({
      { result = first },
      { result = fake_model.assistant({ { type = "text", text = "Done with the result" } }) },
    })
    model.api = "openai-codex-responses"
    model.context_window = 1000
    local compacted = 0
    model.compact = function(self, options)
      compacted = compacted + 1
      assert.are.equal(self, model)
      assert.are.equal("toolResult", assert(options.messages[#options.messages]).role)
      return require("neoagent.async").run(function()
        return { ok = true, item = {
          role = "nativeCompaction", api = self.api, provider = self.provider, model = self.id,
          encrypted_content = "synthetic-secret-ciphertext",
        } }
      end, { on_event = options.on_event, on_done = options.on_done })
    end
    setup_model(model, {
      _compaction_component = require("neoagent.compaction.codex").component,
      compaction = { auto = true, reserve_tokens = 200, keep_recent_tokens = 10 },
      tools = { {
        name = "inspect", description = "Inspect",
        input_schema = { type = "object", properties = {}, additionalProperties = false },
        execute = function()
          return { content = { { type = "text", text = string.rep("result ", 220) } } }
        end,
      } },
    })
    assert(neoagent.open())
    local run = assert(neoagent.send("inspect"))
    assert(type(run) == "table")
    assert(vim.wait(2000, function() return run:is_done() and is_idle() end))
    assert.is_true(assert(run:result()).ok)
    assert.are.equal(1, compacted)
    assert.are.equal(2, #model.requests)
    assert.are.same({ "user", "nativeCompaction" }, vim.tbl_map(function(message)
      return message.role
    end, assert(model.requests[2]).messages))
    local checkpoint = vim.tbl_filter(function(entry) return entry.type == "compaction" end, current_session():entries())
    assert.are.equal(1, #checkpoint)
    assert.are.equal("synthetic-secret-ciphertext", assert(assert(checkpoint[1]).native).encrypted_content)
    local transcript = table.concat(vim.api.nvim_buf_get_lines(
      assert(view_handles.buffer(current_view(), "transcript")), 0, -1, false), "\n")
    assert.is_nil((transcript:find("synthetic-secret-ciphertext", 1, true)))
    assert.are.equal(1, vim.tbl_count(vim.tbl_filter(function(message)
      return message.role == "user"
    end, current_session():messages())))
  end)

  it("fits native retention to the returned checkpoint before publication", function()
    local model = fake_model.new({ { result = fake_model.assistant({ { type = "text", text = "Done" } }) } })
    model.api, model.context_window = "openai-codex-responses", 10000
    model.estimate_request = function(_, options)
      local tokens = 5000
      for _, message in ipairs(options.messages) do
        tokens = tokens + (message.role == "nativeCompaction" and 2500
          or require("neoagent.context_estimate").estimate_tokens(message))
      end
      return tokens
    end
    model.compact = function(self, options)
      return require("neoagent.async").run(function()
        return { ok = true, item = { role = "nativeCompaction", api = self.api, provider = self.provider,
          model = self.id, encrypted_content = "synthetic-checkpoint" } }
      end, { on_event = options.on_event, on_done = options.on_done })
    end
    local agent = setup_model(model, { _compaction_component = require("neoagent.compaction.codex").component,
      compaction = { reserve_tokens = 2000, keep_recent_tokens = 1000 } })
    local session = agent:get_session()
    assert(session:append({ role = "user", content = "Earlier request" }))
    assert(session:append({ role = "assistant", content = { { type = "text", text = string.rep("a", 12000) } } }))
    local run = assert(agent:send(string.rep("u", 4000)))
    assert(type(run) == "table")
    assert(vim.wait(2000, function() return run:is_done() and not agent:is_running() end))
    assert.is_true(assert(run:result()).ok)
    local request = assert(model.requests[1])
    assert.is_true(model:estimate_request(request) <= 8000)
    local checkpoint = assert(vim.tbl_filter(function(entry) return entry.type == "compaction" end, session:entries())[1])
    assert.is_true(assert(checkpoint.retained_users)[1].text_chars < 4000)
    assert.are.equal("synthetic-checkpoint", assert(checkpoint.native).encrypted_content)
  end)

  it("rejects an oversized generated checkpoint without changing the journal", function()
    local model = fake_model.new({ { result = fake_model.assistant({ { type = "text", text = string.rep("x", 8000) } }) } })
    model.context_window = 2000
    local agent = setup_model(model, { compaction = { auto = false, reserve_tokens = 400, keep_recent_tokens = 1 } })
    local session = agent:get_session()
    assert(session:append({ role = "user", content = "Summarize this" }))
    assert(session:append({ role = "assistant", content = { { type = "text", text = "Recent work" } } }))
    local before, leaf = session:entries(), session:leaf_id()
    local run = agent:compact()
    assert(run)
    assert(vim.wait(2000, function() return run:is_done() and not agent:is_running() end))
    assert.is_false(assert(run:result()).ok)
    assert.are.same(before, session:entries())
    assert.are.equal(leaf, session:leaf_id())
  end)

  it("keeps a compaction overflow inside its own recovery scope", function()
    local calls = 0
    local model = fake_model.new()
    model.context_window = 2000
    model.stream = function()
      calls = calls + 1
      return require("neoagent.async").run(function()
        return { ok = false, error = { kind = "model", context_overflow = true,
          message = "Summary input exceeds the context window" } }
      end)
    end
    local agent = setup_model(model, { compaction = { reserve_tokens = 400, keep_recent_tokens = 1 } })
    local session = agent:get_session()
    assert(session:append({ role = "user", content = "Earlier request" }))
    local previous = fake_model.assistant({ { type = "text", text = "Earlier work" } })
    assert(previous.message.usage).totalTokens = 1800
    assert(session:append(previous.message))
    local run = assert(agent:send("Continue"))
    assert(type(run) == "table")
    assert(vim.wait(2000, function() return run:is_done() and not agent:is_running() end))
    assert.is_false(assert(run:result()).ok)
    assert.are.equal(1, calls)
  end)

  it("rejects context projection failures at the Agent request boundary", function()
    for _, phase in ipairs({ "projection", "path", "identity" }) do
      local model = fake_model.new()
      model.context_window = 2000
      local failure = { kind = "session", message = "Projection unavailable" }
      local agent = setup_model(model, {
        compaction = { reserve_tokens = 400, keep_recent_tokens = 1 },
        _interaction = function(options)
          local prepare = options.prepare_request_messages
          assert(prepare)
          ---@async
          options.prepare_request_messages = function(messages, request)
            local session = options.session
            local context, path = session.context_messages, session.path
            if phase == "projection" then
              session.context_messages = function() return nil, failure end
            elseif phase == "path" then
              local projected = assert(session:context_messages())
              session.context_messages = function() return projected end
              session.path = function() return nil, failure end
            else
              session.context_messages = function()
                return { { role = "nativeCompaction", api = "openai-codex-responses", provider = "other",
                  model = "other", encrypted_content = "synthetic-checkpoint" } }
              end
            end
            local prepared, err = prepare(messages, request)
            session.context_messages, session.path = context, path
            return prepared, err
          end
          return require("neoagent.chat").run(options.session, options.prompt, options)
        end,
      })
      local run = assert(agent:send("Keep my prompt"))
      assert(type(run) == "table")
      assert(vim.wait(1000, function() return run:is_done() and not agent:is_running() end))
      local result = run:result()
      assert(result)
      assert.is_false(result.ok)
      assert.matches(phase == "identity" and "Encrypted context" or failure.message, assert(result.error).message)
      assert.are.equal(0, #model.requests)
      assert.are.equal("Keep my prompt", assert(agent:get_session():messages()[1]).content)
      agent:destroy()
    end
  end)

  it("does not publish a checkpoint after cancellation or a changed source leaf", function()
    for _, phase in ipairs({ "cancelled", "changed" }) do
      local model = fake_model.new()
      model.context_window = 2000
      ---@type Neoagent.CompactionComponent
      local component = vim.tbl_extend("force", {}, require("neoagent.compaction").local_component)
      local agent = setup_model(model, { _compaction_component = component,
        compaction = { auto = false, reserve_tokens = 400, keep_recent_tokens = 1 },
        _compaction_run = function(options)
          return completed_run(options, { ok = true, summary = "Candidate", tokens_before = 100 })
        end,
      })
      local session = agent:get_session()
      assert(session:append({ role = "user", content = "Earlier request" }))
      assert(session:append({ role = "assistant", content = { { type = "text", text = "Earlier work" } } }))
      component.fit = function(candidate)
        if phase == "cancelled" then
          assert(agent:stop())
        else
          assert(session:append({ role = "user", content = "New source leaf" }))
        end
        return candidate
      end
      local run = agent:compact()
      assert(run)
      assert(vim.wait(1000, function() return run:is_done() and not agent:is_running() end))
      local result = run:result()
      assert(result)
      assert.is_false(result.ok)
      assert.matches(phase == "cancelled" and "cancelled" or "Session changed", assert(result.error).message)
      for _, entry in ipairs(session:entries()) do assert.are_not.equal("compaction", entry.type) end
      assert.are.equal(phase == "cancelled" and 2 or 3, #session:messages())
      agent:destroy()
    end
  end)

  it("rechecks the projected request after publishing a checkpoint", function()
    for _, phase in ipairs({ "projection", "estimate", "oversized", "cancelled" }) do
      local model = fake_model.new()
      model.context_window = 2000
      local published = false
      model.estimate_request = function(_, options)
        if published then
          if phase == "estimate" then error({ kind = "model", message = "Budget unavailable" }, 0) end
          if phase == "oversized" then return 1900 end
        end
        return #options.messages > 1 and 1900 or 100
      end
      local agent = setup_model(model, { compaction = { reserve_tokens = 400, keep_recent_tokens = 1 },
        _compaction_run = function(options)
          return completed_run(options, { ok = true, summary = "Candidate", tokens_before = 1900 })
        end,
      })
      local session = agent:get_session()
      assert(session:append({ role = "user", content = "Earlier request" }))
      assert(session:append({ role = "assistant", content = { { type = "text", text = "Earlier work" } } }))
      local context = session.context_messages
      local unsubscribe = agent:subscribe(function(update)
        local event = update.type == "event" and update.event or nil
        if event and event.type == "compaction_end" and event.result.ok then
          published = true
          if phase == "projection" then
            session.context_messages = function() return nil, { kind = "session", message = "Projection unavailable" } end
          elseif phase == "cancelled" then
            assert(agent:stop())
          end
        end
      end)
      local run = assert(agent:send("Continue"))
      assert(type(run) == "table")
      assert(vim.wait(1000, function() return run:is_done() and not agent:is_running() end))
      session.context_messages = context
      local result = run:result()
      assert(result)
      assert.is_true(published)
      assert.is_false(result.ok)
      local expected = { projection = "Projection unavailable", estimate = "Budget unavailable",
        oversized = "Context still exceeds", cancelled = "cancelled" }
      assert.matches(expected[phase], assert(result.error).message)
      assert.are.equal(0, #model.requests)
      assert.are.equal(1, #vim.tbl_filter(function(entry) return entry.type == "compaction" end, session:entries()))
      unsubscribe()
      agent:destroy()
    end
  end)

  it("stops a repeated length continuation when its budget can no longer be evaluated", function()
    local model = fake_model.new({
      { result = fake_model.assistant({ { type = "text", text = "First part" } }, "length") },
      { result = fake_model.assistant({ { type = "text", text = "Second part" } }, "length") },
    })
    model.context_window = 2000
    model.estimate_request = function()
      if #model.requests >= 2 then error({ kind = "model", message = "Budget unavailable" }, 0) end
      return 100
    end
    local agent = setup_model(model, { compaction = { reserve_tokens = 400, keep_recent_tokens = 1 } })
    local run = assert(agent:send("Continue until complete"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return run:is_done() and not agent:is_running() end))
    local result = run:result()
    assert(result)
    assert.is_false(result.ok)
    assert.are.equal("Budget unavailable", assert(result.error).message)
    assert.are.equal(2, #model.requests)
    assert.are.equal(3, #agent:get_session():messages())
  end)

  it("finishes its activity when an interaction returns a malformed Run", function()
    local model = fake_model.new()
    local agent = setup_model(model, { _interaction = function(options)
      local child = completed_run(options, { ok = false, session = options.session, new_messages = {},
        error = { kind = "model", message = "Request failed" } })
      rawset(child, "await", false)
      return child
    end })
    local run = assert(agent:send("Inspect"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return run:is_done() and not agent:is_running() end))
    local result = run:result()
    assert(result)
    assert.is_false(result.ok)
    assert.are.equal("agent", assert(result.error).kind)
    assert.matches("interaction Run must return a Run", assert(result.error).message)
    assert.are.equal(0, #model.requests)
  end)

  it("does not start automatic compaction when estimation destroys the Agent", function()
    local model = fake_model.new()
    model.context_window = 2000
    local agent = setup_model(model, { compaction = { reserve_tokens = 400, keep_recent_tokens = 1 } })
    local session = seed_compaction(agent)
    model.estimate_request = function()
      agent:destroy()
      return 2000
    end
    local run = assert(agent:send("Continue"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return run:is_done() and not agent:is_running() end))
    assert.is_true(agent:is_destroyed())
    assert.are.equal("cancelled", assert(assert(run:result()).error).kind)
    assert.are.equal(0, #model.requests)
    assert.are.equal(3, #session:messages())
    assert.are.equal("Continue", assert(session:messages()[3]).content)
  end)

  it("rejects compaction planned against a Session that changed during estimation", function()
    local model = fake_model.new({ { result = fake_model.assistant({ { type = "text", text = "Old summary" } }) } })
    model.context_window = 2000
    local agent = setup_model(model, { compaction = { auto = false, reserve_tokens = 400, keep_recent_tokens = 1 } })
    local session = agent:get_session()
    assert(session:append({ role = "user", content = "Earlier request" }))
    assert(session:append({ role = "assistant", content = { { type = "text", text = "Earlier work" } } }))
    local changed = false
    ---@async
    model.estimate_request = function(_, options)
      if not changed then
        changed = true
        vim.schedule(function()
          assert(session:append({ role = "user", content = "Arrived during preparation" }))
        end)
        require("neoagent.async").yield()
      end
      return require("neoagent.api.request_estimate").messages(options.messages)
    end
    local run = agent:compact()
    assert(run)
    assert(vim.wait(2000, function() return run:is_done() and not agent:is_running() end))
    assert.is_false(assert(run:result()).ok)
    assert.are.equal(0, #model.requests)
    local entries = session:entries()
    assert.are.equal(3, #entries)
    local latest = assert(entries[3])
    assert(latest.type == "message")
    assert.are.equal("Arrived during preparation", latest.message.content)
  end)

  it("keeps Codex routing through length recovery and resets it for manual compaction", function()
    local function reply(token, incomplete)
      return {
        headers = { ["x-codex-turn-state"] = token },
        chunks = { "data: " .. vim.json.encode({ type = incomplete and "response.incomplete" or "response.completed",
          response = { id = "synthetic-response", status = incomplete and "incomplete" or "completed",
            incomplete_details = incomplete and { reason = "max_output_tokens" } or nil,
            usage = { input_tokens = incomplete and 9900 or 20, output_tokens = 4,
              total_tokens = incomplete and 9904 or 24 },
            output = { { type = "message", id = "msg_reply", role = "assistant", status = "completed",
              content = { { type = "output_text", text = "Synthetic answer", annotations = {} } } } },
          } }) .. "\n\n" },
      }
    end
    local function compacted(token)
      local value = reply(token)
      table.insert(value.chunks, 1, "data: " .. vim.json.encode({ type = "response.output_item.done",
        item = { type = "compaction", encrypted_content = "synthetic-checkpoint" } }) .. "\n\n")
      return value
    end
    local transport = require("tests.helpers.fake_transport").new({
      reply("turn-one", true), compacted("ignored-compaction"), reply("ignored-continuation"),
      compacted("manual-compaction"), reply("turn-two"),
    })
    local model = require("neoagent.api.openai_codex_responses").new({
      provider = "fake", model = "test", base_url = "https://example.test", context_window = 10000,
      transport = transport,
    })
    setup_model(model, {
      _compaction_component = require("neoagent.compaction.codex").component,
      compaction = { auto = true, reserve_tokens = 200, keep_recent_tokens = 10 },
    })
    local first = assert(neoagent.send("Continue the long answer"))
    assert(type(first) == "table")
    assert(vim.wait(3000, function() return first:is_done() and is_idle() end))
    assert.is_true(assert(first:result()).ok)
    assert.are.equal(3, #transport.requests)
    for _, index in ipairs({ 2, 3 }) do
      assert.are.equal("turn-one", rawget(assert(assert(transport.requests[index]).headers), "x-codex-turn-state"))
    end
    local manual = assert(neoagent.compact())
    assert(vim.wait(3000, function() return manual:is_done() and is_idle() end))
    assert.is_true(assert(manual:result()).ok)
    local next_turn = assert(neoagent.send("Start the next turn"))
    assert(type(next_turn) == "table")
    assert(vim.wait(3000, function() return next_turn:is_done() and is_idle() end))
    assert.is_true(assert(next_turn:result()).ok)
    for _, index in ipairs({ 1, 4, 5 }) do
      assert.is_nil(rawget(assert(assert(transport.requests[index]).headers), "x-codex-turn-state"))
    end
    assert.are.equal(5, #transport.requests)
    assert.is_nil(vim.inspect(current_session():entries()):find("x%-codex%-turn%-state"))
  end)

  it("recovers an overflow immediately after a native checkpoint", function()
    local first = fake_model.assistant({ {
      type = "toolCall", id = "inspect-1", name = "inspect", arguments = {},
    } }, "toolUse")
    assert(first.message.usage).totalTokens = 600
    local overflow = model_failure(fake_model.assistant({}, "error"), {
      kind = "model", message = "the request exceeds the available context size",
    })
    local model = fake_model.new({
      { result = first }, { result = overflow },
      { result = fake_model.assistant({ { type = "text", text = "Recovered" } }) },
    })
    model.api = "openai-codex-responses"
    model.context_window = 1000
    local compactions = 0
    model.compact = function(self, options)
      compactions = compactions + 1
      return require("neoagent.async").run(function()
        return { ok = true, item = { role = "nativeCompaction", api = self.api,
          provider = self.provider, model = self.id,
          encrypted_content = "synthetic-checkpoint-" .. compactions } }
      end, { on_event = options.on_event, on_done = options.on_done })
    end
    setup_model(model, {
      _compaction_component = require("neoagent.compaction.codex").component,
      compaction = { auto = true, reserve_tokens = 200, keep_recent_tokens = 10 },
      tools = { {
        name = "inspect", description = "Inspect", input_schema = { type = "object" },
        execute = function()
          return { content = { { type = "text", text = string.rep("result ", 220) } } }
        end,
      } },
    })
    local run = assert(neoagent.send("inspect"))
    assert(type(run) == "table")
    assert(vim.wait(2000, function() return run:is_done() and is_idle() end))
    assert.is_true(assert(run:result()).ok)
    assert.are.equal(2, compactions)
    assert.are.equal("Recovered", assert(run:result()).text)
    local checkpoints = vim.tbl_filter(function(entry)
      return entry.type == "compaction"
    end, current_session():entries())
    assert.are.equal(2, #checkpoints)
    assert.are.same({}, assert(checkpoints[2]).retained_users)
    assert.are.same({ "nativeCompaction" }, vim.tbl_map(function(message)
      return message.role
    end, assert(model.requests[3]).messages))
  end)

  it("makes completed answers navigable after native compaction and reopening", function()
    local model = fake_model.new({ { result = fake_model.assistant({ {
      type = "text", text = "The completed answer stays visible",
    } }) } })
    model.api = "openai-codex-responses"
    model.context_window = 1000
    model.compact = function(self, options)
      return require("neoagent.async").run(function()
        return { ok = true, item = { role = "nativeCompaction", api = self.api,
          provider = self.provider, model = self.id, encrypted_content = "synthetic-ciphertext" } }
      end, { on_event = options.on_event, on_done = options.on_done })
    end
    setup_model(model, {
      _compaction_component = require("neoagent.compaction.codex").component,
      compaction = { auto = true, reserve_tokens = 200, keep_recent_tokens = 10 },
    })
    assert(neoagent.open())
    local run = assert(neoagent.send("Answer this"))
    assert(type(run) == "table")
    assert(vim.wait(2000, function() return run:is_done() and is_idle() end))
    assert.is_true(assert(run:result()).ok)
    assert.are.equal(1, #model.requests)

    local compact = assert(neoagent.compact())
    assert(vim.wait(2000, function() return compact:is_done() and is_idle() end))
    assert.is_true(assert(compact:result()).ok)
    local function transcript()
      return table.concat(vim.api.nvim_buf_get_lines(
        assert(view_handles.buffer(current_view(), "transcript")), 0, -1, false), "\n")
    end
    assert.is_not.matches("The completed answer stays visible", transcript())
    assert.matches("Encrypted context checkpoint", transcript())
    assert(assert(neoagent.default()):navigate_transcript("previous"))
    assert(current_view().transcript.pane:flush())
    assert.matches("The completed answer stays visible", transcript())
    assert(neoagent.close())
    assert(neoagent.open())
    assert.matches("The completed answer stays visible", transcript())
    assert(assert(neoagent.default()):navigate_transcript("latest"))
    assert(current_view().transcript.pane:flush())
    assert.matches("Encrypted context checkpoint", transcript())
    assert.is_not.matches("The completed answer stays visible", transcript())
  end)

  it("finishes an accepted answer without terminal compaction maintenance", function()
    local model = fake_model.new({ { result = fake_model.assistant({ { type = "text", text = "Answer" } }) } })
    local evaluations = 0
    setup_model(model, {
      _compaction_component = {
        evaluate = function()
          evaluations = evaluations + 1
          if evaluations == 1 then
            return { needed = false, tokens = 1, input_limit = 1000,
              settings = require("neoagent.compaction").settings(nil, 1000) }
          end
          return { needed = true, tokens = 1000, input_limit = 0,
            settings = require("neoagent.compaction").settings(nil, 1000) }
        end,
        prepare = function() error("completed answers must not prepare checkpoints") end,
        run = function() error("missing preparation must not start compaction") end,
      },
    })
    local run = assert(neoagent.send("Complete the request"))
    assert(type(run) == "table")
    assert(vim.wait(2000, function() return run:is_done() and is_idle() end))
    assert.is_true(assert(run:result()).ok)
    assert.are.equal(1, evaluations)
    local answer = assert(current_session():messages()[2]) --[[@as Neoagent.AssistantMessage]]
    assert.are.equal("Answer", assert(answer.content[1]).text)
    assert.are.equal(1, #model.requests)
  end)

  it("replaces two Tool-result checkpoints within one Codex turn", function()
    local first = fake_model.assistant({ {
      type = "toolCall", id = "inspect-1", name = "inspect", arguments = {},
    } }, "toolUse")
    local second = fake_model.assistant({ {
      type = "toolCall", id = "inspect-2", name = "inspect", arguments = {},
    } }, "toolUse")
    assert(first.message.usage).totalTokens = 600
    assert(second.message.usage).totalTokens = 600
    local model = fake_model.new({
      { result = first }, { result = second },
      { result = fake_model.assistant({ { type = "text", text = "Finished both inspections" } }) },
    })
    model.api = "openai-codex-responses"
    model.context_window = 1000
    local compacted = 0
    model.compact = function(self, options)
      compacted = compacted + 1
      if compacted == 2 then
        assert.are.equal("nativeCompaction", assert(options.messages[2]).role)
      end
      return require("neoagent.async").run(function()
        return { ok = true, item = {
          role = "nativeCompaction", api = self.api, provider = self.provider, model = self.id,
          encrypted_content = "synthetic-checkpoint-" .. compacted,
        } }
      end, { on_event = options.on_event, on_done = options.on_done })
    end
    setup_model(model, {
      _compaction_component = require("neoagent.compaction.codex").component,
      compaction = { auto = true, reserve_tokens = 200, keep_recent_tokens = 10 },
      tools = { {
        name = "inspect", description = "Inspect", input_schema = { type = "object" },
        execute = function()
          return { content = { { type = "text", text = string.rep("result ", 220) } } }
        end,
      } },
    })
    assert(neoagent.open())
    local run = assert(neoagent.send("inspect both"))
    assert(type(run) == "table")
    assert(vim.wait(2000, function() return run:is_done() and is_idle() end))
    assert.is_true(assert(run:result()).ok)
    assert.are.equal(2, compacted)
    assert.are.equal(3, #model.requests)
    local checkpoints = vim.tbl_filter(function(entry)
      return entry.type == "compaction"
    end, current_session():entries())
    assert.are.equal(2, #checkpoints)
    assert.are.equal("synthetic-checkpoint-2", assert(assert(current_session():context_messages())[2]).encrypted_content)
    assert.are.equal(2, vim.tbl_count(vim.tbl_filter(function(message)
      return message.role == "toolResult"
    end, current_session():messages())))
  end)

  it("keeps a copied Codex checkpoint when local compaction is requested", function()
    local model = fake_model.new({})
    model.api = "openai-codex-responses"
    model.context_window = 1000
    setup_model(model, {
      compaction = { auto = true, reserve_tokens = 200, keep_recent_tokens = 1 },
    })
    assert(neoagent.open())
    local session = current_session()
    local _, _, first = session:append({ role = "user", content = "Original requirements" })
    assert(session:append({ role = "assistant", content = { { type = "text", text = "Earlier work" } } }))
    assert(session:append_compaction({
      native = {
        role = "nativeCompaction", api = model.api, provider = model.provider, model = model.id,
        encrypted_content = "synthetic-ciphertext",
      },
      retained_users = { { entry_id = assert(first).id } }, tokens_before = 500,
    }))
    local run = assert(neoagent.send(string.rep("More work ", 400)))
    assert(type(run) == "table")
    assert(vim.wait(2000, function() return run:is_done() and is_idle() end))
    assert.is_false(assert(run:result()).ok)
    assert.matches("encrypted checkpoint", assert(assert(run:result()).error).message)
    assert.are.equal(0, #model.requests)
    assert.are.equal(1, vim.tbl_count(vim.tbl_filter(function(entry)
      return entry.type == "compaction"
    end, session:entries())))
    assert.are.equal("nativeCompaction", assert(assert(session:context_messages())[2]).role)
  end)

  it("reports manual compaction model resolution failures", function()
    local options = model_options(fake_model.new({}))
    options.default_model = nil
    options.providers = {}
    local value = neoagent.new(options)
    install_agent(value)

    assert(value:prepare())
    local levels, levels_err = value:available_thinking_levels()
    assert.is_nil(levels)
    assert.matches("No models are configured", assert(levels_err).message)
    local cycled, cycle_err = value:cycle_thinking_level()
    assert.is_nil(cycled)
    assert.matches("No models are configured", assert(cycle_err).message)
    assert.is_nil((value:select_model()))
    local position, position_err = value:set_ui_position("diagonal" --[[@as Neoagent.UiPosition]])
    assert.is_nil(position)
    assert.matches("invalid window position", assert(position_err).message)
    local run, err = value:compact("summarize")

    assert.is_nil(run)
    assert.matches("No models are configured", assert(err).message)
  end)

  it("passes manual instructions through the internal compaction runtime", function()
    ---@type Neoagent.CompactionRunOptions?
    local captured
    local model = fake_model.new({
      { result = fake_model.assistant({ { type = "text", text = string.rep("answer ", 20) } }) },
    })
    model.context_window = 140
    setup_model(model, {
      system_prompt = function() return "Instructions" end,
      compaction = {
        auto = false,
        reserve_tokens = 20,
        keep_recent_tokens = 5,
      },
      _compaction_run = function(options)
        captured = options
        return require("neoagent.async").run(function()
          return {
            ok = true,
            summary = "custom checkpoint",
            first_kept_entry_id = options.preparation.first_kept_entry_id,
            tokens_before = options.preparation.tokens_before,
          }
        end, { on_event = options.on_event, on_done = options.on_done })
      end,
    })
    assert(neoagent.open())
    local empty = assert(neoagent.compact())
    assert(vim.wait(1000, function() return empty:is_done() and is_idle() end))
    assert.matches("Nothing to compact", assert(assert(empty:result()).error).message)
    local interaction = assert(neoagent.send("manual compact"))
    assert(type(interaction) == "table")
    assert(vim.wait(1000, function() return interaction:is_done() and is_idle() end))
    local run = assert(neoagent.compact("focus on tests"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return run:is_done() and is_idle() end))
    assert.are.equal("focus on tests", assert(captured).instructions)
    local entries = current_session():entries()
    local checkpoint = entries[#entries]
    assert.are.equal("compaction", checkpoint.type)
  end)

  it("contains post-compaction persistence, projection, and callback failures", function()
    local model = fake_model.new({ {
      result = fake_model.assistant({ {
        type = "text", text = string.rep("answer ", 20),
      } }),
    } })
    model.context_window = 140
    ---@type Neoagent.Agent?
    local agent
    local original_context_messages
    local attempts = 0
    local notifications = {}
    local original_notify = vim.notify
    vim.notify = function(message, level)
      notifications[#notifications + 1] = { message = message, level = level }
    end
    agent = setup_model(model, {
      system_prompt = function() return "Instructions" end,
      compaction = {
        auto = false, reserve_tokens = 20, keep_recent_tokens = 5,
      },
      _compaction_run = function(options)
        attempts = attempts + 1
        assert(options.report)({ kind = "callback", phase = "done", message = "failed" })
        if attempts == 2 then
          local session = assert(agent):get_session()
          original_context_messages = session.context_messages
          session.context_messages = function()
            return nil, require("neoagent.util").error(
              "storage", "projection unavailable")
          end
        end
        return completed_run(options, {
          ok = true,
          summary = "checkpoint",
          first_kept_entry_id = options.preparation.first_kept_entry_id,
          tokens_before = options.preparation.tokens_before,
        })
      end,
    })
    local interaction = assert(agent:send("prepare a compactable turn"))
    assert(type(interaction) == "table")
    assert(vim.wait(1000, function() return interaction:is_done() end))
    local session = agent:get_session()
    local append_compaction = session.append_compaction
    session.append_compaction = function()
      return nil, require("neoagent.util").error(
        "storage", "checkpoint unavailable")
    end
    local run = agent:compact()
    assert(run)
    assert(type(run) == "table")
    assert(vim.wait(1000, function()
      return run:is_done() and not agent:is_running()
    end))
    assert.is_false(assert(run:result()).ok)
    assert.matches("checkpoint unavailable", assert(assert(run:result()).error).message)
    session.append_compaction = append_compaction

    run = assert(agent:compact())
    assert(type(run) == "table")
    assert(vim.wait(1000, function()
      return run:is_done() and not agent:is_running()
    end))
    session.context_messages = original_context_messages
    vim.notify = original_notify

    assert.is_false(assert(run:result()).ok)
    assert.matches("projection unavailable", assert(assert(run:result()).error).message)
    assert.are.equal(2, attempts)
    assert.is_true(vim.tbl_contains(vim.tbl_map(function(item)
      return item.message:find(
        "callback failed during done", 1, true) ~= nil
    end, notifications), true))
  end)

  it("recovers when a custom compaction runner cannot start", function()
    local assistant = fake_model.assistant({ {
      type = "text", text = string.rep("answer ", 20),
    } })
    assert(assistant.message.usage).totalTokens = 90
    local attempts = 0
    ---@type Neoagent.CompactionRunOptions?
    local failed_options
    local model = fake_model.new({ { result = assistant } })
    model.context_window = 140
    setup_model(model, {
      system_prompt = function() return "Instructions" end,
      compaction = {
        auto = true,
        reserve_tokens = 20,
        keep_recent_tokens = 5,
      },
      _compaction_run = function(options)
        attempts = attempts + 1
        if attempts == 1 then
          failed_options = options
          assert(options.on_event)({ type = "provider_status", text = "discarded" })
          assert(options.on_done)({
            ok = true,
            summary = "discarded summary",
            first_kept_entry_id = options.preparation.first_kept_entry_id,
            tokens_before = options.preparation.tokens_before,
          })
          error("compactor exploded")
        end
        assert(options.on_event)({ type = "provider_status", text = "synchronous" })
        assert(options.on_done)({
          ok = false,
          error = { kind = "compaction", message = "stale callback" },
        })
        return completed_run(options, {
          ok = true,
          summary = "synchronous summary",
          first_kept_entry_id = options.preparation.first_kept_entry_id,
          tokens_before = options.preparation.tokens_before,
        })
      end,
    })

    local interaction = assert(neoagent.send("trigger compaction"))
    assert(type(interaction) == "table")
    assert(vim.wait(1000, function()
      return interaction:is_done() and is_idle()
    end))
    assert.is_true(assert(interaction:result()).ok)
    assert.are.equal(0, attempts)
    local failed = assert(neoagent.compact())
    assert(vim.wait(1000, function() return failed:is_done() and is_idle() end))
    assert.is_false(assert(failed:result()).ok)
    assert.are.equal(1, attempts)
    assert.are.equal(0, #vim.tbl_filter(function(entry)
      return entry.type == "compaction"
    end, current_session():entries()))
    assert(assert(failed_options).on_event)({ type = "provider_status", text = "late" })
    assert(assert(failed_options).on_done)({ ok = false, error = {
      kind = "compaction", message = "late failure",
    } })

    local run = assert(neoagent.compact())
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return run:is_done() and is_idle() end))
    assert.is_true(assert(run:result()).ok)
    assert.are.equal(2, attempts)
    local entries = current_session():entries()
    assert.are.equal("compaction", entries[#entries].type)
    assert.are.equal("synchronous summary", entries[#entries].summary)
  end)

  it("reports manual compaction preconditions and failed summaries", function()
    setup_model(fake_model.new({}), { compaction = false })
    assert.is_nil((neoagent.compact()))
    assert.is_nil((neoagent.compact()))

    local model = fake_model.new({
      { result = fake_model.assistant({ { type = "text", text = string.rep("answer ", 20) } }) },
    })
    setup_model(model, {
      compaction = {
        auto = false, reserve_tokens = 20, keep_recent_tokens = 5,
      },
      _compaction_run = function(options)
        return require("neoagent.async").run(function()
          return { ok = false, error = {
            kind = "compaction", message = "summary failed",
          } }
        end, { on_event = options.on_event, on_done = options.on_done })
      end,
    })
    assert(neoagent.open())
    local interaction = assert(neoagent.send("manual compact"))
    assert(type(interaction) == "table")
    assert(vim.wait(1000, function() return interaction:is_done() and is_idle() end))
    local run = assert(neoagent.compact())
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return run:is_done() and is_idle() end))
    local transcript = table.concat(vim.api.nvim_buf_get_lines((assert(view_handles.buffer(current_view(), "transcript"))), 0, -1, false), "\n")
    assert.matches("summary failed", transcript)

    setup_model(fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "brief" } }),
    } }), {
      compaction = { auto = false, reserve_tokens = 20, keep_recent_tokens = 100 },
    })
    local short = assert(neoagent.send("short"))
    assert(type(short) == "table")
    assert(vim.wait(1000, function() return short:is_done() end))
    local compacted = neoagent.compact()
    assert(compacted)
    assert(vim.wait(1000, function() return compacted:is_done() and is_idle() end))
    assert.matches("Nothing can be compacted", assert(assert(compacted:result()).error).message)

  end)

  it("returns provider lease conflicts from manual compaction", function()
    local async = require("neoagent.async")
    local pending
    local service = {
      id = "fake",
      name = "Fake",
      state = function() return false end,
      operations = {
        mutate = {
          label = "Mutate",
          mutating = true,
          run = function()
            return async.run(function()
              return async.await(function(done)
                pending = done
                return function() end
              end)
            end)
          end,
        },
      },
    }
    local compactions = 0
    setup_model(fake_model.new({ {
      result = fake_model.assistant({
        { type = "text", text = string.rep("answer ", 20) },
      }),
    } }), {
      providers = {
        fake = {
          api = "fake-api",
          models = { test = {} },
          service = function() return service end,
        },
      },
      compaction = {
        auto = false,
        reserve_tokens = 20,
        keep_recent_tokens = 5,
      },
      _compaction_run = function()
        compactions = compactions + 1
        error("unexpected compaction while provider is busy")
      end,
    })
    local interaction = assert(neoagent.send("create a session"))
    assert(type(interaction) == "table")
    assert(vim.wait(1000, function() return interaction:is_done() end))
    local operation = assert(require("neoagent.provider_service").run(
      service, "mutate"))
    assert(vim.wait(1000, function() return pending ~= nil end))

    local called, run, err = pcall(neoagent.compact)
    assert.is_true(called)
    assert.is_nil(run)
    assert.are.equal("provider", assert(err).kind)
    assert.matches("mutating provider operation", assert(err).message)
    assert.are.equal(0, compactions)
    assert.is_false(assert(neoagent.default()):is_running())

    operation:cancel()
    assert(vim.wait(1000, function() return operation:is_done() end))
    local release = assert(require("neoagent.provider_service").acquire(service))
    assert.is_true(release())
  end)

  it("uses the loop's Tool schemas for both estimation and execution", function()
    local shaped = 0
    local transport = require("tests.helpers.fake_transport").new({ { chunks = {
      'data: {"choices":[{"delta":{"content":"Done"},"finish_reason":"stop"}]}\n\n',
      'data: [DONE]\n\n',
    } } })
    local model = require("neoagent.api.openai_completions").new({
      provider = "fake", model = "test", base_url = "https://example.test", transport = transport,
      context_window = 32768,
      request_opts = function(context)
        shaped = shaped + 1
        assert.is_nil(context.tools[1].execute)
        return {}
      end,
    })
    setup_model(model, { tools = { {
      name = "inspect", description = "Inspect", input_schema = { type = "object" },
      execute = function() error("Unexpected Tool call") end,
    } } })
    local run = assert(neoagent.send("Continue"))
    assert(type(run) == "table")
    assert(vim.wait(2000, function() return run:is_done() and is_idle() end))
    assert.is_true(assert(run:result()).ok)
    assert.are.equal(1, shaped)
  end)

  it("projects Tool schemas for manual compaction and checkpoint acceptance", function()
    for _, strategy in ipairs({ "summary", "prefix" }) do
      local shaped = 0
      local transport = require("tests.helpers.fake_transport").new({ { chunks = {
        'data: {"choices":[{"delta":{"content":"Checkpoint"},"finish_reason":"stop"}]}\n\n',
        'data: [DONE]\n\n',
      } } })
      local model = require("neoagent.api.openai_completions").new({
        provider = "fake", model = "test", base_url = "https://example.test", transport = transport,
        context_window = 32768,
        request_opts = function(context)
          if #context.tools > 0 then
            shaped = shaped + 1
            assert.are.same({ name = "inspect", description = "Inspect", input_schema = { type = "object" } },
              vim.json.decode(vim.json.encode(context.tools[1])))
          end
          return {}
        end,
      })
      setup_model(model, {
        compaction = { strategy = strategy, auto = false, reserve_tokens = 256, keep_recent_tokens = 100 },
        tools = { {
          name = "inspect", description = "Inspect", input_schema = { type = "object" },
          execute = function() error("Unexpected Tool call") end,
          on_messages = function() end,
        } },
      })
      assert(neoagent.open())
      local session = current_session()
      assert(session:append({ role = "user", content = "Earlier request" }))
      assert(session:append(fake_model.assistant({ { type = "text", text = "Earlier answer" } }).message))
      assert(session:append({ role = "user", content = string.rep("Recent context ", 100) }))
      local run = assert(neoagent.compact())
      assert(vim.wait(2000, function() return run:is_done() and is_idle() end))
      assert.is_true(assert(run:result()).ok)
      assert.is_true(shaped >= 3)
      assert.are.equal(1, #transport.requests)
      assert.are.equal("compaction", assert(session:entries()[#session:entries()]).type)
    end
  end)
end)
