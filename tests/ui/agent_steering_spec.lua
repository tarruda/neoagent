local assert = require("luassert")
local fake_model = require("tests.helpers.fake_model")
local neoagent = require("neoagent")

describe("neoagent default agent steering", function()
  local fixture = require("tests.helpers.agent_ui")()
  local current_view = fixture.current_view
  local current_session = fixture.current_session
  local is_idle = fixture.is_idle
  local accept_entry = fixture.accept_entry
  local setup_model = fixture.setup_model
  local controlled_run = fixture.controlled_run

  it("keeps the draft when an interaction rejects setup", function()
    setup_model(fake_model.new({}), { _interaction = function() error("cannot start") end })
    assert(neoagent.open())
    local view = current_view()
    view:set_input("draft")
    local run = assert(neoagent.send("draft"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function()
      return run:is_done() and is_idle()
    end))
    assert.are.equal("draft", view:get_input())
    assert.are.equal(0, #current_session():messages())
  end)

  it("continues inference when the steering acknowledgement cannot refresh context", function()
    local model = fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "Done" } }),
    } })
    local agent = setup_model(model)
    local session = agent:get_session()
    local leaf_id = session.leaf_id
    local unsubscribe = agent:subscribe(function(update)
      if update.type == "submission_accepted" and update.prompt == "queued" then
        function session:leaf_id()
          self.leaf_id = leaf_id
          error("context unavailable after commit")
        end
      end
    end)
    local run = assert(neoagent.send("begin"))
    assert(type(run) == "table")
    assert.is_true((neoagent.send("queued")))
    local finished = vim.wait(1000, function() return run:is_done() end)
    unsubscribe()
    session.leaf_id = leaf_id
    assert(finished)
    assert.is_true(assert(run:result()).ok)
    assert.are.equal(1, #model.requests)
    assert.are.equal("queued", assert(assert(model.requests[1]).messages[2]).content)
    assert.are.same({}, agent:snapshot().context.steering)
  end)

  it("queues consecutive sends separately and preserves edits made while queuing", function()
    local agent = setup_model(fake_model.new({}))
    assert(neoagent.open())
    local view = current_view()
    local run = assert(agent:send("begin"))
    assert(type(run) == "table")
    assert.is_true((neoagent.send("first")))
    assert.are.equal("", view:get_input())
    local unsubscribe = agent:subscribe(function(update)
      if update.type == "context" and vim.deep_equal(assert(update.context).steering, { "first", "second" }) then
        view:set_input("new draft")
      end
    end)
    local queued = neoagent.send("second")
    unsubscribe()
    assert.is_true(queued)
    assert.are.same({ "first", "second" }, agent:snapshot().context.steering)
    assert.are.equal("new draft", view:get_input())
    assert(agent:stop())
    assert(vim.wait(1000, function() return run:is_done() end))
    assert.are.equal("new draft", view:get_input())
  end)

  it("continues queued steering after an injected interaction settles", function()
    local calls = {}
    setup_model(fake_model.new({}), {
      _interaction = function(options)
        calls[#calls + 1] = options
        if #calls == 1 then accept_entry(options, "accepted") end
        return controlled_run(options)
      end,
    })
    assert(neoagent.send("begin"))
    assert.is_true((neoagent.send("queued")))
    assert(vim.wait(1000, function() return calls[1] ~= nil end))
    calls[1].complete({ ok = true })
    assert(vim.wait(1000, function() return #calls == 2 end))
    assert.are.equal("queued", calls[2].prompt)
    calls[2].complete({
      ok = false, error = { kind = "cancelled", message = "done" },
    })
  end)

  it("does not submit scheduled steering after the Agent is destroyed", function()
    local calls = {}
    local scheduled_callbacks_drained = false
    local agent = setup_model(fake_model.new({}), {
      _interaction = function(options)
        calls[#calls + 1] = options
        accept_entry(options, "accepted")
        return controlled_run(options)
      end,
    })
    local unsubscribe = agent:subscribe(function(update)
      if update.type == "finish" then
        vim.schedule(function()
          agent:destroy()
          vim.schedule(function()
            scheduled_callbacks_drained = true
          end)
        end)
      end
    end)
    assert(agent:send("begin"))
    assert.is_true(agent:send("queued"))
    assert(vim.wait(1000, function() return calls[1] ~= nil end))
    calls[1].complete({
      ok = true,
      new_messages = {},
      session = calls[1].session,
      message = fake_model.assistant({}).message,
    })
    assert(vim.wait(1000, function()
      return agent:is_destroyed()
        and not agent:is_running()
        and scheduled_callbacks_drained
    end))

    assert.are.equal(1, #calls)
    assert.are.same({ "queued" }, agent:snapshot().context.steering)
    unsubscribe()
  end)

  it("restores queued steering when a scheduled submission cannot start", function()
    local calls = {}
    setup_model(fake_model.new({}), {
      _interaction = function(options)
        calls[#calls + 1] = options
        if #calls == 1 then accept_entry(options, "accepted") end
        if #calls > 1 then error("queued interaction failed") end
        return controlled_run(options)
      end,
    })
    assert(neoagent.send("begin"))
    assert.is_true((neoagent.send("queued")))
    assert(vim.wait(1000, function() return calls[1] ~= nil end))
    calls[1].complete({ ok = true })
    assert(vim.wait(1000, function()
      return #calls == 2 and is_idle()
        and vim.deep_equal(assert(neoagent.default()):snapshot().context.steering, { "queued" })
    end))
    assert.are.equal(2, #calls)
  end)

  it("restores claimed steering when submission preparation fails", function()
    local calls = {}
    local steering = {}
    local agent = setup_model(fake_model.new({}), {
      _interaction = function(options)
        calls[#calls + 1] = options
        if #calls == 1 then accept_entry(options, "accepted") end
        return controlled_run(options)
      end,
    })
    agent:subscribe(function(update)
      if update.type == "context" then steering = assert(update.context).steering or {} end
    end)
    assert(agent:send("begin"))
    assert.is_true(agent:send("queued"))
    assert(vim.wait(1000, function() return calls[1] ~= nil end))
    local session = agent:get_session()
    local messages = session.messages
    session.messages = function() error("conversation unavailable") end
    calls[1].complete({ ok = true, new_messages = {} })
    assert(vim.wait(1000, function()
      return not agent:is_running()
        and vim.deep_equal(steering, { "queued" })
    end))
    session.messages = messages
    assert.are.equal(1, #calls)
  end)
end)
