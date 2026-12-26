local install_agent = require("tests.helpers.install_agent")
local assert = require("luassert")
local fake_model = require("tests.helpers.fake_model")
local neoagent = require("neoagent")

describe("neoagent default agent retry", function()
  local fixture = require("tests.helpers.agent_ui")()
  local current_session = fixture.current_session
  local snapshot = fixture.snapshot
  local is_idle = fixture.is_idle
  local model_options = fixture.model_options
  local setup_model = fixture.setup_model
  local completed_run = fixture.completed_run
  local model_failure = fixture.model_failure

  it("replays retryable partial turns without retaining the failed branch", function()
    local failed = model_failure(fake_model.assistant({ { type = "thinking", thinking = "partial" } }, "error"), {
      kind = "model",
      message = "upstream disconnected",
      retryable = true,
      stream_max_retries = 5,
      retry_after_ms = 1,
    })
    local model = fake_model.new({
      { events = { { type = "thinking_delta", text = "partial" } }, result = failed },
      { result = fake_model.assistant({ { type = "text", text = "recovered" } }) },
    })
    setup_model(model)
    assert(neoagent.open())
    local run = assert(neoagent.send("retry this"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function()
      return run:is_done() and is_idle() and #model.requests == 2
    end))

    local messages = current_session():messages()
    assert.are.equal(2, #messages)
    assert.are.equal("retry this", assert(messages[1]).content)
    assert.are.equal("recovered", assert(assert(assert(messages[2]).content)[1]).text)
    assert.is_true(assert(snapshot().result).ok)
    assert.is_false(snapshot().context.provider_status)
  end)

  it("retries a transport failure with a projection-only Session store", function()
    ---@type Neoagent.Message[]
    local committed = {}
    ---@type Neoagent.SessionStorage
    local store = {
      load = function() return vim.deepcopy(committed) end,
      append = function(_, message)
        committed[#committed + 1] = vim.deepcopy(message)
        return true, nil, nil, { type = "append", messages = { vim.deepcopy(message) } }
      end,
    }
    local session = assert(require("neoagent.session").new({ store = store }))
    local model = fake_model.new({
      { result = { ok = false, error = {
        kind = "transport", message = "connection reset", retryable = true,
      } } },
      { result = fake_model.assistant({ { type = "text", text = "recovered" } }) },
    })
    local options = model_options(model, {
      compaction = false,
      retry = { enabled = true, max_retries = 1, base_delay_ms = 1 },
    })
    local agent = neoagent.new(options, { session = session })
    install_agent(agent)
    local accepted = 0
    agent:subscribe(function(update)
      if update.type == "submission_accepted" then accepted = accepted + 1 end
    end)

    local run = assert(agent:send("retry this"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return run:is_done() and not agent:is_running() end))
    local result = run:result()
    assert(result)
    assert.is_true(result.ok, vim.inspect(result))
    assert.are.equal(2, #model.requests)
    assert.are.same(assert(model.requests[1]).messages, assert(model.requests[2]).messages)
    assert.are.equal(1, #assert(model.requests[2]).messages)
    assert.are.equal(1, accepted)
    local messages = session:messages()
    assert.are.same(committed, messages)
    assert.are.equal(2, #messages)
    assert.are.equal("retry this", assert(messages[1]).content)
    assert.are.equal("recovered", assert(assert(assert(messages[2]).content)[1]).text)
  end)

  it("retries a failed response at the root of a Session", function()
    local failed = model_failure(fake_model.assistant({ { type = "thinking", thinking = "partial" } }, "error"), {
      kind = "model", message = "upstream disconnected",
      retryable = true, retry_after_ms = 1,
    })
    local model = fake_model.new({
      { result = fake_model.assistant({ { type = "text", text = "recovered" } }) },
    })
    local agent = setup_model(model, {
      _interaction = function(options)
        assert(options.session:append(failed.message))
        return completed_run(options, { ok = false, error = failed.error, message = failed.message, session = options.session })
      end,
    })
    local run = assert(agent:send("continue"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return run:is_done() and not agent:is_running() end))
    assert.is_true(assert(run:result()).ok, vim.inspect(run:result()))
    assert.are.equal(1, #model.requests)
    assert.are.same({}, assert(model.requests[1]).messages)
    local session = current_session()
    assert.are.equal("recovered", assert(assert(assert(assert(session):messages()[1]).content)[1]).text)
    assert.are.equal(1, #assert(session):messages())
    assert.are.equal("error", assert(assert(assert(session):entries()[1]).message).stopReason)
  end)

  it("cleans up when retry replay cannot reset the failed branch", function()
    local failed = model_failure(fake_model.assistant({ {
      type = "thinking", thinking = "partial retry",
    } }, "error"), {
      kind = "transport",
      message = "upstream disconnected",
      retryable = true,
      retry_after_ms = 1,
    })
    local model = fake_model.new({
      { result = fake_model.assistant({ { type = "text", text = "next answer" } }) },
    })
    local stream = model.stream
    local first_request = true
    ---@type Neoagent.AwaitCallbacks<Neoagent.ModelResult>?
    local pending
    ---@param options Neoagent.StreamOptions
    function model:stream(options)
      if not first_request then
        return stream(self, options)
      end
      first_request = false
      self.requests[#self.requests + 1] = require("neoagent.util").copy(options)
      return require("neoagent.async").run(function()
        return require("neoagent.async").await(function(done)
          pending = done
        end)
      end, {
        on_event = options.on_event,
        on_done = options.on_done,
        error_kind = "model",
      })
    end
    local agent = setup_model(model)
    local session = agent:get_session()
    local path = session.path

    local run = assert(neoagent.send("retry this"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return pending ~= nil end))
    session.path = function()
      return nil, require("neoagent.util").error("storage", "journal unavailable")
    end
    assert(pending).resolve(failed)
    assert(vim.wait(1000, function()
      return run:is_done() and not agent:is_running()
    end))
    session.path = path
    local result = snapshot().result
    assert.is_false(assert(result).ok)
    assert.are.equal("agent", assert(assert(result).error).kind)
    assert.are.equal("journal unavailable", assert(assert(result).error).detail)
    local next_run = assert(neoagent.send("try a new turn"))
    assert(type(next_run) == "table")
    assert(vim.wait(1000, function() return next_run:is_done() and is_idle() end))
    assert.are.equal("next answer",
      assert(assert(assert(current_session():messages()[#current_session():messages()]).content)[1]).text)
  end)

  it("retries interrupted transports without provider-specific error metadata", function()
    local failed = model_failure(fake_model.assistant({ { type = "text", text = "partial" } }, "error"), {
      kind = "transport",
      message = "curl exited with status 18: curl: (18) transfer closed with outstanding read data remaining",
      exit_code = 18,
    })
    local model = fake_model.new({
      { events = { { type = "text_delta", text = "partial" } }, result = failed },
      { result = fake_model.assistant({ { type = "text", text = "recovered" } }) },
    })
    setup_model(model, {
      retry = { enabled = true, max_retries = 3, base_delay_ms = 1 },
    })
    assert(neoagent.open())
    local run = assert(neoagent.send("retry this"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function()
      return run:is_done() and is_idle() and #model.requests == 2
    end))

    local messages = current_session():messages()
    assert.are.equal(2, #messages)
    assert.are.equal("retry this", assert(messages[1]).content)
    assert.are.equal("recovered", assert(assert(assert(messages[2]).content)[1]).text)
    assert.is_true(assert(snapshot().result).ok)
  end)

  it("retries premature protocol stream endings", function()
    local failed = model_failure(fake_model.assistant({}, "error"), {
      kind = "protocol",
      message = "Request failed",
      detail = { reason = "stream ended before the terminal event" },
    })
    local model = fake_model.new({
      { result = failed },
      { result = fake_model.assistant({ { type = "text", text = "recovered" } }) },
    })
    setup_model(model, {
      retry = { enabled = true, max_retries = 1, base_delay_ms = 1 },
    })
    local run = assert(neoagent.send("retry truncated stream"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function()
      return run:is_done() and is_idle() and #model.requests == 2
    end))

    assert.is_true(assert(snapshot().result).ok)
  end)

  it("retries provider timeouts reported with terminal HTTP statuses", function()
    local failed = model_failure(fake_model.assistant({}, "error"), {
      kind = "transport",
      message = "HTTP 400: Download multimodal file timed out",
      response = { status = 400 },
    })
    local model = fake_model.new({
      { result = failed },
      { result = fake_model.assistant({
        { type = "text", text = "recovered" },
      }) },
    })
    setup_model(model, {
      retry = { enabled = true, max_retries = 1, base_delay_ms = 1 },
    })
    local run = assert(neoagent.send("retry provider timeout"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function()
      return run:is_done() and is_idle() and #model.requests == 2
    end))

    assert.are.equal(2, #model.requests)
    assert.is_true(assert(snapshot().result).ok)
  end)

  it("bounds automatic retries with the configured retry budget", function()
    local function interrupted()
      local failed = model_failure(fake_model.assistant({}, "error"), { kind = "transport", message = "connection refused" })
      return failed
    end
    local model = fake_model.new({
      { result = interrupted() },
      { result = interrupted() },
      { result = fake_model.assistant({ { type = "text", text = "too late" } }) },
    })
    setup_model(model, {
      retry = { enabled = true, max_retries = 1, base_delay_ms = 1 },
    })
    local run = assert(neoagent.send("bounded retry"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function()
      return run:is_done() and is_idle() and #model.requests == 2
    end))

    assert.are.equal(2, #model.requests)
    assert.is_false(assert(snapshot().result).ok)
  end)

  it("honors a Model's exhausted retry budget", function()
    local failed = model_failure(fake_model.assistant({}, "error"), {
      kind = "transport", message = "HTTP 503: overloaded", retryable = true,
      retry_exhausted = "request", retry_after_ms = 1,
    })
    local model = fake_model.new({
      { result = failed },
      { result = fake_model.assistant({ { type = "text", text = "Unexpected replay" } }) },
    })
    setup_model(model, { retry = { enabled = true, max_retries = 3, base_delay_ms = 1 } })
    local run = assert(neoagent.send("Use the Model retry budget"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return run:is_done() and is_idle() end))
    assert.is_false(assert(run:result()).ok)
    assert.are.equal(1, #model.requests)
    assert.are.equal("request", assert(assert(run:result()).error).retry_exhausted)
  end)

  local function retry_timer_failure(start)
    local failed = model_failure(fake_model.assistant({}, "error"), {
      kind = "transport",
      message = "HTTP 503: overloaded",
      retryable = true,
      retry_after_ms = 1,
    })
    local agent = setup_model(fake_model.new({ { result = failed } }), {
      retry = { enabled = true, max_retries = 1, base_delay_ms = 1 },
    })
    local new_timer = vim.uv.new_timer
    local closed = false
    vim.uv.new_timer = function()
      if agent:snapshot().context.provider_status ~= "Reconnecting… 1/1" then
        return new_timer()
      end
      if start then
        return {
          start = function() return nil, "timer start failed" end,
          stop = function() end,
          is_closing = function() return closed end,
          close = function() closed = true end,
        }
      end
    end
    ---@type Neoagent.AgentRun?
    local run
    local sent, send_err = pcall(function()
      local sent_run = agent:send("retry without a timer")
      assert(sent_run and sent_run ~= true)
      run = sent_run
    end)
    local completed = sent and vim.wait(1000, function()
      return assert(run):is_done() and not agent:is_running()
    end)
    vim.uv.new_timer = new_timer
    if not completed and run then run:cancel() end
    assert(sent, send_err)
    assert(completed)

    assert.is_false(assert(assert(run):result()).ok)
    local err = assert(assert(assert(run):result()).error)
    assert.are.equal("agent", err.kind)
    assert.matches("Failed to create retry timer", err.message)
    if start then
      assert.matches("timer start failed", err.message)
      assert.is_true(closed)
    end
  end

  it("contains retry timer allocation failure", function()
    retry_timer_failure(false)
  end)

  it("closes the retry timer and finishes the run when timer startup fails", function()
    retry_timer_failure(true)
  end)

  it("does not retry terminal HTTP transport failures", function()
    local failed = model_failure(fake_model.assistant({}, "error"), {
      kind = "transport",
      message = "HTTP 401: invalid API key",
      response = { status = 401 },
    })
    local model = fake_model.new({
      { result = failed },
      { result = fake_model.assistant({ { type = "text", text = "unexpected" } }) },
    })
    setup_model(model, {
      retry = { enabled = true, max_retries = 3, base_delay_ms = 1 },
    })
    local run = assert(neoagent.send("do not retry"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function()
      return run:is_done() and is_idle()
    end))

    assert.are.equal(1, #model.requests)
    assert.is_false(assert(snapshot().result).ok)
  end)

  it("classifies cancellation, billing, transport, and rate-limit failures", function()
    ---@param kind string
    ---@param message string
    ---@param extra? table<string, unknown>
    ---@return Neoagent.ModelFailure
    local function failure(kind, message, extra)
      local err = vim.tbl_extend("force", { kind = kind, message = message }, extra or {})
      ---@cast err Neoagent.Error
      return model_failure(
        fake_model.assistant({}, "error"),
        err
      )
    end
    local model = fake_model.new({
      { result = failure("cancelled", "provider request cancelled") },
      { result = failure("provider", "billing account unavailable") },
      { result = failure("transport", "remote channel vanished") },
      { result = fake_model.assistant({ { type = "text", text = "reconnected" } }) },
      { result = failure("provider", "rate limit: too many tokens", {
        retryable = false,
      }) },
    })
    local compactions = 0
    local agent = setup_model(model, {
      retry = { enabled = true, max_retries = 1, base_delay_ms = 1 },
      compaction = {
        auto = false,
        reserve_tokens = 20,
        keep_recent_tokens = 5,
      },
      _compaction_run = function()
        compactions = compactions + 1
        error("rate limits must not trigger compaction")
      end,
    })

    ---@param prompt string
    ---@param expected_requests integer
    ---@return Neoagent.ChatResult|Neoagent.CompactionResult
    local function send(prompt, expected_requests)
      local run = assert(agent:send(prompt))
      assert(type(run) == "table")
      assert(vim.wait(1000, function()
        return run:is_done() and not agent:is_running()
      end))
      assert.are.equal(expected_requests, #model.requests)
      local result = run:result()
      assert(result)
      return result
    end

    assert.are.equal("cancelled", assert(send("cancel", 1).error).kind)
    assert.matches("billing", assert(send("quota", 2).error).message)
    assert.is_true(send("reconnect", 4).ok)
    assert.matches("rate limit", assert(send("limited", 5).error).message)
    assert.are.equal(0, compactions)
  end)

  it("cancels a pending retry without launching another turn", function()
    local failed = model_failure(fake_model.assistant({}, "error"), {
      kind = "transport",
      message = "HTTP 503: overloaded",
      retryable = true,
      stream_max_retries = 5,
      retry_after_ms = 10000,
    })
    local model = fake_model.new({ { result = failed } })
    setup_model(model)
    assert(neoagent.send("stop retrying"))
    assert(vim.wait(1000, function()
      return snapshot().context.provider_status == "Reconnecting… 1/3"
    end))
    assert.is_true(neoagent.stop())
    assert(vim.wait(1000, function() return is_idle() end))

    assert.are.equal(1, #model.requests)
    assert.are.equal("cancelled", assert(assert(snapshot().result).error).kind)
    assert.is_false(snapshot().context.provider_status)
  end)

  it("releases retry ownership when the Agent is destroyed", function()
    local failed = model_failure(fake_model.assistant({}, "error"), {
      kind = "transport",
      message = "HTTP 503: overloaded",
      retryable = true,
      retry_after_ms = 10000,
    })
    local service = {
      id = "fake", name = "Fake", state = function() return false end,
      operations = {},
    }
    local users = {}
    local unsubscribe = require("neoagent.provider_service").subscribe(
      service, function(value) users[#users + 1] = value.users end)
    local agent = setup_model(fake_model.new({ { result = failed } }), {
      providers = { fake = {
        api = "fake-api", models = { test = {} },
        service = function() return service end,
      } },
    })
    local run = assert(agent:send("destroy during retry"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function()
      return agent:snapshot().context.provider_status == "Reconnecting… 1/3"
    end))

    agent:destroy()

    assert(vim.wait(1000, function()
      return run:is_done() and not agent:is_running()
    end))
    assert.are.equal("cancelled", assert(assert(run:result()).error).kind)
    assert.are.same({ 1, 2, 1, 0 }, users)
    unsubscribe()
  end)
end)
