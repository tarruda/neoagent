local fs = require("neoagent.fs")
local assert = require("luassert")
local fake_model = require("tests.helpers.fake_model")
local neoagent = require("neoagent")

describe("neoagent default agent context recovery", function()
  local fixture = require("tests.helpers.agent_ui")()
  local current_session = fixture.current_session
  local snapshot = fixture.snapshot
  local is_idle = fixture.is_idle
  local setup_model = fixture.setup_model
  local setup_session = fixture.setup_session
  local completed_run = fixture.completed_run
  local model_failure = fixture.model_failure
  local paths = fixture.paths

  it("requires native compaction capability for the Codex Profile", function()
    local model = fake_model.new({})
    model.api = "openai-codex-responses"
    model.context_window = 1000
    setup_model(model, {
      _compaction_component = require("neoagent.compaction.codex").component,
      compaction = { auto = true, reserve_tokens = 200, keep_recent_tokens = 10 },
    })
    assert(neoagent.open())
    local run = assert(neoagent.send("inspect"))
    assert(type(run) == "table")
    assert(vim.wait(2000, function() return run:is_done() and is_idle() end))
    assert.is_false(assert(run:result()).ok)
    assert.matches("requires a compatible Model with native compaction", assert(assert(run:result()).error).message)
    assert.are.equal(0, #model.requests)
    assert.are.equal("user", assert(current_session():messages()[1]).role)
  end)

  it("blocks inference if an encrypted checkpoint cannot be persisted", function()
    local first = fake_model.assistant({ {
      type = "toolCall", id = "native-inspect", name = "inspect", arguments = {},
    } }, "toolUse")
    assert(first.message.usage).totalTokens = 600
    local model = fake_model.new({ { result = first } })
    model.api = "openai-codex-responses"
    model.context_window = 1000
    model.compact = function(self, options)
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
        name = "inspect", description = "Inspect", input_schema = { type = "object" },
        execute = function()
          return { content = { { type = "text", text = string.rep("result ", 220) } } }
        end,
      } },
    })
    assert(neoagent.open())
    local session = current_session()
    session.append_compaction = function()
      return nil, { kind = "storage", message = "checkpoint unavailable" }
    end
    local run = assert(neoagent.send("inspect"))
    assert(type(run) == "table")
    assert(vim.wait(2000, function() return run:is_done() and is_idle() end))
    assert.is_false(assert(run:result()).ok)
    assert.matches("checkpoint unavailable", assert(assert(run:result()).error).message)
    assert.are.equal(1, #model.requests)
    assert.are.equal(0, vim.tbl_count(vim.tbl_filter(function(entry)
      return entry.type == "compaction"
    end, session:entries())))
    assert.are.equal("toolResult", assert(session:messages()[#session:messages()]).role)
  end)

  it("continues a length-limited turn after automatic compaction", function()
    local truncated = fake_model.assistant({ {
      type = "thinking", thinking = "Updating review status for SSE progress",
    } }, "length")
    assert(truncated.message.usage).totalTokens = 900
    local model = fake_model.new({
      { result = fake_model.assistant({ {
        type = "toolCall", id = "inspect-1", name = "inspect", arguments = {},
      } }, "toolUse") },
      { result = truncated },
      { result = fake_model.assistant({ {
        type = "text", text = "## Goal\nContinue the interrupted work",
      } }) },
      { result = fake_model.assistant({ {
        type = "text", text = "Finished after compaction",
      } }) },
    })
    model.context_window = 1000
    setup_model(model, {
      tools = { {
        name = "inspect",
        description = "Inspect state",
        input_schema = {
          type = "object", properties = {}, additionalProperties = false,
        },
        execute = function()
          return { content = { { type = "text", text = "inspected" } } }
        end,
      } },
      compaction = {
        auto = true, reserve_tokens = 200, keep_recent_tokens = 10,
      },
    })

    local run = assert(neoagent.send("perform the large task"))
    assert(type(run) == "table")
    assert(vim.wait(2000, function()
      return run:is_done() and is_idle() and #model.requests == 4
    end))
    local messages = current_session():messages()
    local length_messages = vim.tbl_filter(function(message)
      return message.role == "assistant" and message.stopReason == "length"
    end, messages)
    assert.are.equal(1, #length_messages)
    assert.are.equal("Finished after compaction",
      assert(assert(messages[#messages].content)[1]).text)
    local entries = current_session():entries()
    assert.are.equal("compaction", assert(entries[#entries - 1]).type)
    assert.matches("context summarization assistant",
      (assert(assert(model.requests[3]).system_prompt)))
    assert.are.equal(1, vim.tbl_count(vim.tbl_filter(function(message)
      return message.role == "user"
    end, messages)))
  end)

  it("compacts a length stop returned by the thinking-only retry", function()
    local first = fake_model.assistant({ { type = "thinking", thinking = "Initial reasoning" } })
    local length = fake_model.assistant({ { type = "thinking", thinking = "Window exhausted" } }, "length")
    assert(length.message.usage).totalTokens = 900
    local model = fake_model.new({
      { result = first },
      { result = length },
      { result = fake_model.assistant({ { type = "text", text = "## Goal\nFinish the task" } }) },
      { result = fake_model.assistant({ { type = "text", text = "Finished after recovery" } }) },
    })
    model.context_window = 1000
    setup_model(model, {
      compaction = { auto = true, reserve_tokens = 200, keep_recent_tokens = 1 },
    })

    local run = assert(neoagent.send("Finish the task"))
    assert(type(run) == "table")
    assert(vim.wait(2000, function() return run:is_done() and is_idle() end))
    assert.is_true(assert(run:result()).ok)
    assert.are.equal(4, #model.requests)
    assert.are.equal("Finished after recovery", assert(assert(run:result()).text))
    assert.are.equal(1, vim.tbl_count(vim.tbl_filter(function(entry)
      return entry.type == "compaction"
    end, current_session():entries())))
  end)

  it("compacts when a length continuation crosses the threshold", function()
    local first = fake_model.assistant({ { type = "text", text = "First partial answer" } }, "length")
    assert(first.message.usage).totalTokens = 100
    local second = fake_model.assistant({ { type = "text", text = "Second partial answer" } }, "length")
    assert(second.message.usage).totalTokens = 900
    local model = fake_model.new({
      { result = first },
      { result = second },
      { result = fake_model.assistant({ { type = "text", text = "Summary of partial work" } }) },
      { result = fake_model.assistant({ { type = "text", text = "Complete answer" } }) },
    })
    model.context_window = 1000
    setup_model(model, {
      compaction = { auto = true, reserve_tokens = 200, keep_recent_tokens = 10 },
    })

    local run = assert(neoagent.send("Write the full answer"))
    assert(type(run) == "table")
    assert(vim.wait(2000, function() return run:is_done() and is_idle() end))
    assert.is_true(assert(run:result()).ok)
    assert.are.equal(4, #model.requests)
    local messages = current_session():messages()
    local final = assert(messages[#messages])
    assert(final.role == "assistant")
    assert.are.equal("Complete answer", assert(final.content[1]).text)
    assert.are.equal(2, vim.tbl_count(vim.tbl_filter(function(message)
      return message.role == "assistant" and message.stopReason == "length"
    end, messages)))
    assert.are.equal(1, vim.tbl_count(vim.tbl_filter(function(entry)
      return entry.type == "compaction"
    end, current_session():entries())))
  end)

  it("evaluates fixed overhead before stopping repeated length continuations without usage", function()
    local first = fake_model.assistant({ { type = "text", text = string.rep("a", 240) } }, "length")
    local second = fake_model.assistant({ { type = "text", text = string.rep("b", 240) } }, "length")
    first.message.usage, second.message.usage = nil, nil
    local model = fake_model.new({
      { result = first }, { result = second },
      { result = fake_model.assistant({ { type = "text", text = "Summary" } }) },
      { result = fake_model.assistant({ { type = "text", text = "Complete answer" } }) },
    })
    model.context_window = 2000
    local instructions = string.rep("Instructions ", 400)
    setup_model(model, {
      system_prompt = function() return instructions end,
      compaction = { auto = true, reserve_tokens = 500, keep_recent_tokens = 1 },
    })
    local run = assert(neoagent.send(string.rep("request ", 44)))
    assert(type(run) == "table")
    assert(vim.wait(2000, function() return run:is_done() and is_idle() end))
    assert.is_true(assert(run:result()).ok)
    assert.are.equal("Complete answer", assert(run:result()).text)
    assert.are.equal(4, #model.requests)
    assert.are.equal(1, #vim.tbl_filter(function(entry) return entry.type == "compaction" end, current_session():entries()))
  end)

  it("continues after repeated length-triggered compactions in one turn", function()
    local first_truncated = fake_model.assistant({ {
      type = "thinking", thinking = "Inspecting the first context window",
    } }, "length")
    assert(first_truncated.message.usage).totalTokens = 900
    local second_truncated = fake_model.assistant({ {
      type = "thinking", thinking = "Inspecting the second context window",
    } }, "length")
    assert(second_truncated.message.usage).totalTokens = 900
    local finished = fake_model.assistant({ {
      type = "text", text = "Finished after second compaction",
    } })
    assert(finished.message.usage).totalTokens = 100
    local model = fake_model.new({
      { result = fake_model.assistant({ {
        type = "toolCall", id = "inspect-1", name = "inspect", arguments = {},
      } }, "toolUse") },
      { result = first_truncated },
      { result = fake_model.assistant({ {
        type = "text", text = "## Goal\nContinue after the first compaction",
      } }) },
      { result = fake_model.assistant({ {
        type = "toolCall", id = "inspect-2", name = "inspect", arguments = {},
      } }, "toolUse") },
      { result = second_truncated },
      { result = fake_model.assistant({ {
        type = "text", text = "## Goal\nContinue after the second compaction",
      } }) },
      { result = finished },
    })
    model.context_window = 1000
    setup_model(model, {
      tools = { {
        name = "inspect",
        description = "Inspect state",
        input_schema = {
          type = "object", properties = {}, additionalProperties = false,
        },
        execute = function()
          return { content = { { type = "text", text = "inspected" } } }
        end,
      } },
      compaction = {
        auto = true, reserve_tokens = 200, keep_recent_tokens = 10,
      },
    })

    local run = assert(neoagent.send("perform the large task"))
    assert(type(run) == "table")
    assert(vim.wait(2000, function()
      return run:is_done() and is_idle()
    end))
    assert.are.equal(7, #model.requests)
    local messages = current_session():messages()
    assert.are.equal("Finished after second compaction",
      assert(assert(messages[#messages].content)[1]).text)
    assert.are.equal(2, vim.tbl_count(vim.tbl_filter(function(message)
      return message.role == "assistant" and message.stopReason == "length"
    end, messages)))
    assert.are.equal(1, vim.tbl_count(vim.tbl_filter(function(message)
      return message.role == "user"
    end, messages)))
    assert.are.equal(2, vim.tbl_count(vim.tbl_filter(function(entry)
      return entry.type == "compaction"
    end, current_session():entries())))
    assert.is_true(assert(snapshot().result).ok)
    assert.are.equal("stop", assert(snapshot().result).stop_reason)
  end)

  it("bounds length continuation to one attempt", function()
    local model = fake_model.new({
      { result = fake_model.assistant({ {
        type = "text", text = "partial one",
      } }, "length") },
      { result = fake_model.assistant({ {
        type = "text", text = "partial two",
      } }, "length") },
    })
    setup_model(model, { compaction = false })

    local run = assert(neoagent.send("write a long answer"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function()
      return run:is_done() and is_idle() and #model.requests == 2
    end))
    assert.is_true(assert(snapshot().result).ok)
    assert.are.equal("length", assert(snapshot().result).stop_reason)
    assert.are.equal(3, #current_session():messages())
  end)

  it("counts the final checkpoint when steering prepares a length continuation twice", function()
    local first = fake_model.assistant({ { type = "text", text = "Partial answer" } }, "length")
    assert(first.message.usage).totalTokens = 900
    local second = fake_model.assistant({ { type = "text", text = "Still partial" } }, "length")
    assert(second.message.usage).totalTokens = 100
    local model = fake_model.new({
      { result = first }, { result = second },
      { result = fake_model.assistant({ { type = "text", text = "Unexpected extra continuation" } }) },
    })
    model.context_window = 1000
    model.estimate_request = function(_, options)
      vim.json.encode(options.tools)
      return require("neoagent.api.request_estimate").messages(options.messages)
    end
    local checkpoints = 0
    setup_model(model, {
      compaction = { auto = true, reserve_tokens = 200, keep_recent_tokens = 1 },
      tools = { {
        name = "inspect", description = "Inspect", input_schema = { type = "object" },
        execute = function() error("Unexpected Tool call") end,
      } },
      _compaction_run = function(options)
        return require("neoagent.async").run(function()
          checkpoints = checkpoints + 1
          if checkpoints == 1 then
            assert(neoagent.steer(string.rep("Steering context ", 240)))
          end
          return { ok = true, summary = "Checkpoint " .. checkpoints,
            first_kept_entry_id = options.preparation.first_kept_entry_id,
            tokens_before = options.preparation.tokens_before }
        end, { on_event = options.on_event, on_done = options.on_done })
      end,
    })
    local run = assert(neoagent.send("Write the full answer"))
    assert(type(run) == "table")
    assert(vim.wait(2000, function() return run:is_done() and is_idle() end))
    assert.is_true(assert(run:result()).ok)
    assert.are.equal(2, checkpoints)
    assert.are.equal(2, #model.requests)
    assert.are.equal("length", assert(snapshot().result).stop_reason)
  end)

  it("allows a new continuation after a Tool follow-up advances the checkpoint", function()
    local first = fake_model.assistant({ { type = "text", text = "Partial answer" } }, "length")
    assert(first.message.usage).totalTokens = 900
    local tool = fake_model.assistant({ { type = "toolCall", id = "inspect-1", name = "inspect", arguments = {} } }, "toolUse")
    assert(tool.message.usage).totalTokens = 900
    local second = fake_model.assistant({ { type = "text", text = "More progress" } }, "length")
    assert(second.message.usage).totalTokens = 100
    local model = fake_model.new({
      { result = first }, { result = tool }, { result = second },
      { result = fake_model.assistant({ { type = "text", text = "Finished" } }) },
    })
    model.context_window = 1000
    local checkpoints = 0
    setup_model(model, {
      compaction = { auto = true, reserve_tokens = 200, keep_recent_tokens = 1 },
      tools = { {
        name = "inspect", description = "Inspect", input_schema = { type = "object" },
        execute = function() return { content = { { type = "text", text = "Observed" } } } end,
      } },
      _compaction_run = function(options)
        return require("neoagent.async").run(function()
          checkpoints = checkpoints + 1
          return { ok = true, summary = "Checkpoint " .. checkpoints,
            first_kept_entry_id = options.preparation.first_kept_entry_id,
            tokens_before = options.preparation.tokens_before }
        end, { on_event = options.on_event, on_done = options.on_done })
      end,
    })
    local run = assert(neoagent.send("Complete the task"))
    assert(type(run) == "table")
    assert(vim.wait(2000, function() return run:is_done() and is_idle() end))
    assert.is_true(assert(run:result()).ok)
    assert.are.equal("Finished", assert(run:result()).text)
    assert.are.equal(2, checkpoints)
    assert.are.equal(4, #model.requests)
  end)

  it("recovers once from overflow immediately after publishing a local checkpoint", function()
    local model = fake_model.new({
      { result = fake_model.assistant({ { type = "text", text = "First checkpoint" } }) },
      { result = model_failure(fake_model.assistant({}, "error"), {
        kind = "model", message = "maximum context length exceeded",
      }) },
      { result = fake_model.assistant({ { type = "text", text = "Smaller checkpoint" } }) },
      { result = fake_model.assistant({ { type = "text", text = "Recovered" } }) },
    })
    model.context_window = 4000
    local estimated = 0
    model.estimate_request = function(_, options)
      -- This also covers overflow recovery's request shaping boundary.
      vim.json.encode(options.tools)
      estimated = estimated + 1
      return require("neoagent.api.request_estimate").messages(options.messages)
    end
    setup_model(model, {
      compaction = { auto = true, reserve_tokens = 1000, keep_recent_tokens = 1 },
      tools = { {
        name = "inspect", description = "Inspect", input_schema = { type = "object" },
        execute = function() error("Unexpected Tool call") end,
      } },
    })
    assert(neoagent.open())
    local session = current_session()
    assert(session:append({ role = "user", content = "Old request" }))
    local previous = fake_model.assistant({ { type = "text", text = "Old answer" } })
    assert(previous.message.usage).totalTokens = 3500
    assert(session:append(previous.message))
    local run = assert(neoagent.send("Continue the work"))
    assert(type(run) == "table")
    assert(vim.wait(2000, function() return run:is_done() and is_idle() end))
    assert.is_true(assert(run:result()).ok)
    assert.are.equal("Recovered", assert(run:result()).text)
    assert.are.equal(4, #model.requests)
    assert.is_true(estimated > 0)
    local checkpoints = vim.tbl_filter(function(entry) return entry.type == "compaction" end, session:entries())
    assert.are.equal(2, #checkpoints)
    assert.is_nil(assert(checkpoints[2]).first_kept_entry_id)
    local recovery = require("neoagent.util").text_content(assert(assert(model.requests[3]).messages[1]).content)
    assert.matches("First checkpoint", recovery, 1, true)
    assert.matches("Continue the work", recovery, 1, true)
    assert.is_nil((recovery:find("Old answer", 1, true)))
  end)

  it("compacts a resumed context after the accepted prompt crosses the threshold", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local store = require("neoagent.storage").new({ directory = directory, cwd = vim.fn.getcwd() })
    assert(store:append({
      role = "user", content = string.rep("old ", 30), timestamp = 1,
    }, { model = { provider = "fake", model = "test" } }))
    assert(store:append({
      role = "assistant", content = { { type = "text", text = string.rep("work ", 30) } },
      provider = "fake", model = "test", stopReason = "stop", timestamp = 2,
      usage = { input = 1440, output = 10, cacheRead = 0, cacheWrite = 0, totalTokens = 1450 },
    }))
    local model = fake_model.new({
      { result = fake_model.assistant({ { type = "text", text = "checkpoint" } }) },
      { result = fake_model.assistant({ { type = "text", text = "answer" } }) },
    })
    model.context_window = 1500
    setup_session(model, store, {
      persistence = { enabled = true, directory = directory },
      compaction = { auto = true, reserve_tokens = 50, keep_recent_tokens = 10 },
    })
    local prompt = string.rep("new question ", 8)
    local run = assert(neoagent.send(prompt))
    assert(type(run) == "table")
    assert(vim.wait(1000, function()
      return run:is_done() and is_idle() and #model.requests == 2
    end))
    assert.matches("context summarization assistant", (assert(assert(model.requests[1]).system_prompt)))
    assert.are.equal(prompt, assert(assert(model.requests[2]).messages[#assert(model.requests[2]).messages]).content)
    assert.are.equal("compaction", assert(current_session():entries()[#current_session():entries() - 1]).type)
  end)

  it("surfaces context projection failures before starting a request", function()
    local model = fake_model.new({ {
      result = fake_model.assistant({ { type = "text", text = "unused" } }),
    } })
    model.context_window = 100
    local agent = setup_model(model, {
      compaction = {
        auto = true, reserve_tokens = 20, keep_recent_tokens = 5,
      },
    })
    local session = agent:get_session()
    local context_messages = session.context_messages
    session.context_messages = function()
      return nil, require("neoagent.util").error(
        "storage", "context projection unavailable")
    end

    local run = assert(agent:send("do not start the request"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function()
      return run:is_done() and not agent:is_running()
    end))
    session.context_messages = context_messages

    assert.are.equal(0, #model.requests)
    assert.is_false(assert(run:result()).ok)
    assert.matches("context projection unavailable",
      assert(assert(run:result()).error).message)
  end)

  it("reports a manual checkpoint projection failure without changing committed history", function()
    local model = fake_model.new({})
    local agent = setup_model(model, {
      compaction = { auto = false, reserve_tokens = 20, keep_recent_tokens = 5 },
    })
    local session = agent:get_session()
    assert(session:append({ role = "user", content = "Retain this request" }))
    local before = session:entries()
    local context_messages = session.context_messages
    session.context_messages = function()
      return nil, require("neoagent.util").error("storage", "checkpoint projection unavailable")
    end
    local completed, err = pcall(function()
      local run = agent:compact()
      assert(run)
      assert(vim.wait(1000, function()
        return run:is_done() and not agent:is_running()
      end))
      local result = assert(run:result())
      assert.is_false(result.ok)
      assert.matches("checkpoint projection unavailable", assert(result.error).message)
      assert.are.equal(0, #model.requests)
      assert.are.same(before, session:entries())
    end)
    session.context_messages = context_messages
    assert.is_true(completed, vim.inspect(err))
  end)

  for _, strategy in ipairs({ "summary", "prefix" }) do
    it("compacts and retries a context overflow once on the active branch with " .. strategy, function()
      local directory = fs.canonical(vim.fn.tempname())
      paths[#paths + 1] = directory
      local store = require("neoagent.storage").new({ directory = directory, cwd = vim.fn.getcwd() })
      assert(store:append({
        role = "user", content = string.rep("old ", 30), timestamp = 1,
      }, { model = { provider = "fake", model = "test" } }))
      assert(store:append({
        role = "assistant", content = { { type = "text", text = string.rep("work ", 30) } },
        provider = "fake", model = "test", stopReason = "stop", timestamp = 2,
      }))
      local overflow = model_failure(fake_model.assistant({}, "error"), {
        kind = "model",
        message = "request failed",
        detail = { message = "the request exceeds the available context size" },
      })
      local model = fake_model.new({
        { result = overflow },
        { result = fake_model.assistant({ { type = "text", text = "checkpoint" } }) },
        { result = fake_model.assistant({ { type = "text", text = "recovered" } }) },
      })
      model.context_window = 1500
      setup_session(model, store, {
        persistence = { enabled = true, directory = directory },
        compaction = { strategy = strategy, auto = false, reserve_tokens = 20, keep_recent_tokens = 10 },
      })
      local run = assert(neoagent.send("continue"))
      assert(type(run) == "table")
      assert(vim.wait(1000, function()
        return run:is_done() and is_idle() and #model.requests == 3
      end))
      local messages = current_session():messages()
      assert.are.equal("recovered", assert(assert(messages[#messages].content)[1]).text)
      assert.are.equal(2, vim.tbl_count(vim.tbl_filter(function(message)
        return message.role == "user"
      end, messages)))
      assert.are.equal("compaction", assert(current_session():entries()[#current_session():entries() - 1]).type)
    end)
  end

  it("keeps a context-overflow result when compaction is disabled", function()
    local overflow = model_failure(fake_model.assistant({}, "error"), {
      kind = "model",
      message = "maximum context length exceeded",
    })
    local model = fake_model.new({ { result = overflow } })
    setup_model(model, { compaction = false })

    local run = assert(neoagent.send("retain the provider failure"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function()
      return run:is_done() and is_idle()
    end))

    assert.are.equal(1, #model.requests)
    assert.is_false(assert(run:result()).ok)
    assert.are.equal(overflow.error.message,
      assert(assert(run:result()).error).message)
  end)

  for _, strategy in ipairs({ "summary", "prefix" }) do
    it("propagates cancellation from context-overflow recovery with " .. strategy, function()
      local overflow = model_failure(fake_model.assistant({}, "error"), {
        kind = "model",
        message = "the request exceeds the available context size",
      })
      local model = fake_model.new({ { result = overflow } })
      model.context_window = 2000
      local agent = setup_model(model, {
        system_prompt = function() return "Instructions" end,
        compaction = { strategy = strategy,
          auto = false, reserve_tokens = 20, keep_recent_tokens = 5,
        },
        _compaction_run = function(options)
          return completed_run(options, {
            ok = false,
            error = { kind = "cancelled", message = "compaction cancelled" },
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
      }))

      local run = assert(agent:send("overflow"))
      assert(type(run) == "table")
      assert(vim.wait(1000, function()
        return run:is_done() and not agent:is_running()
      end))
      assert.are.equal("cancelled", assert(assert(run:result()).error).kind)
      assert.are.equal(1, #model.requests)
    end)
  end

  for _, strategy in ipairs({ "summary", "prefix" }) do
    it("keeps the provider failure when overflow compaction fails with " .. strategy, function()
      local overflow = model_failure(fake_model.assistant({}, "error"), {
        kind = "model",
        message = "the request exceeds the available context size",
      })
      local model = fake_model.new({ { result = overflow } })
      model.context_window = 2000
      local agent = setup_model(model, {
        system_prompt = function() return "Instructions" end,
        compaction = { strategy = strategy,
          auto = false, reserve_tokens = 20, keep_recent_tokens = 5,
        },
        _compaction_run = function(options)
          return completed_run(options, {
            ok = false,
            error = { kind = "compaction", message = "summary failed" },
          })
        end,
      })
      local session = agent:get_session()
      assert(session:append({ role = "user", content = string.rep("old ", 30) }))
      assert(session:append({
        role = "assistant",
        content = { { type = "text", text = string.rep("work ", 30) } },
        stopReason = "stop",
      }))

      local run = assert(agent:send("overflow"))
      assert(type(run) == "table")
      assert(vim.wait(1000, function()
        return run:is_done() and not agent:is_running()
      end))
      assert.are.equal(overflow.error.message, assert(assert(run:result()).error).message)
      assert.are.equal(1, #model.requests)
    end)
  end

  it("retries transient estimation failures before compaction is needed", function()
    local model = fake_model.new({ { result = fake_model.assistant({ { type = "text", text = "Done" } }) } })
    model.context_window = 4096
    local estimates = 0
    function model:estimate_request()
      estimates = estimates + 1
      if estimates == 1 then
        error({ kind = "auth", message = "Temporary credential refresh failure", retryable = true }, 0)
      end
      return 10
    end
    local agent = setup_model(model, { retry = { enabled = true, max_retries = 1, base_delay_ms = 1 } })
    local run = assert(agent:send("Continue"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function() return run:is_done() and not agent:is_running() end))
    assert.is_true(assert(run:result()).ok)
    assert.are.equal(2, estimates)
    assert.are.equal(1, #model.requests)
  end)

  it("contains automatic checkpoint planning failures before inference recovery", function()
    for _, failure in ipairs({
      { kind = "auth", message = "Temporary candidate estimation failure", retryable = true },
      { kind = "model", message = "Candidate exceeds context window", context_overflow = true },
    }) do
      local model = fake_model.new()
      model.context_window = 4096
      local estimates = 0
      function model:estimate_request()
        estimates = estimates + 1
        if estimates > 1 then error(failure, 0) end
        return 4000
      end
      local agent = setup_model(model, {
        retry = { enabled = true, max_retries = 2, base_delay_ms = 1 },
        compaction = { auto = true, reserve_tokens = 512, keep_recent_tokens = 5 },
      })
      local session = agent:get_session()
      assert(session:append({ role = "user", content = "Earlier request" }))
      assert(session:append({ role = "assistant", content = { { type = "text", text = "Earlier answer" } } }))
      local run = assert(agent:send("Continue"))
      assert(type(run) == "table")
      assert(vim.wait(1000, function() return run:is_done() and not agent:is_running() end))
      local result = run:result()
      assert(result)
      assert.is_false(result.ok)
      assert.are.equal("compaction", assert(result.error).operation)
      assert.are.equal(failure.message, assert(result.error).message)
      assert.are.equal(2, estimates)
      assert.are.equal(0, #model.requests)
      assert.are.equal("Continue", assert(session:messages()[3]).content)
      for _, entry in ipairs(session:entries()) do assert.are_not.equal("compaction", entry.type) end
      agent:destroy()
    end
  end)

  it("contains estimation exceptions throughout overflow compaction", function()
    for _, phase in ipairs({ "preparation", "acceptance" }) do
      for _, kind in ipairs({ "authentication", "cancelled" }) do
        local overflow = model_failure(fake_model.assistant({}, "error"), {
          kind = "model", message = "the request exceeds the available context size",
        })
        local model = fake_model.new({ { result = overflow } })
        model.context_window = 4096
        local accepting = false
        function model:estimate_request()
          if #self.requests > 0 and (phase == "preparation" or accepting) then
            error({ kind = kind, message = "estimation interrupted" }, 0)
          end
          return 10
        end
        local service = { id = "fake", name = "Fake", operations = {}, state = function() return false end }
        local agent = setup_model(model, {
          providers = { fake = { api = "fake-api", models = { test = {} },
            service = function() return service end } },
          compaction = { auto = false, reserve_tokens = 512, keep_recent_tokens = 5 },
          _compaction_run = function(options)
            accepting = true
            return completed_run(options, { ok = true, summary = "Candidate", tokens_before = 100 })
          end,
        })
        local session = agent:get_session()
        assert(session:append({ role = "user", content = string.rep("old ", 30) }))
        assert(session:append({ role = "assistant", content = { { type = "text", text = "Previous answer" } } }))
        local events = {}
        local unsubscribe = agent:subscribe(function(update)
          local event = update.type == "event" and update.event or nil
          if event and (event.type == "compaction_start" or event.type == "compaction_end") then
            events[#events + 1] = event
          end
        end)
        local run = assert(agent:send("Continue"))
        assert(type(run) == "table")
        assert(vim.wait(1000, function() return run:is_done() and not agent:is_running() end))
        local result = run:result()
        assert(result)
        assert.is_false(result.ok)
        assert.are.equal(kind == "cancelled" and "cancelled" or "model", assert(result.error).kind)
        assert.are.equal(kind == "cancelled" and "estimation interrupted" or overflow.error.message, assert(result.error).message)
        assert.are.equal(1, #model.requests)
        assert.are.equal(phase == "acceptance" and 2 or 0, #events)
        if phase == "acceptance" then
          assert.are.equal("compaction_end", events[2].type)
          assert.are.equal("compaction", events[2].result.error.operation)
          assert.are.equal(kind, events[2].result.error.kind)
        end
        for _, entry in ipairs(session:entries()) do assert.are_not.equal("compaction", entry.type) end
        local exclusive = assert(require("neoagent.provider_service").begin_operation(service, { mutating = true }))
        exclusive:finish()
        unsubscribe()
        agent:destroy()
      end
    end
  end)

  it("blocks length continuation when required compaction fails", function()
    local limited = fake_model.assistant({ {
      type = "text", text = string.rep("partial ", 20),
    } }, "length")
    assert(limited.message.usage).input = 100
    assert(limited.message.usage).output = 40
    assert(limited.message.usage).totalTokens = 140
    local model = fake_model.new({ { result = limited } })
    model.context_window = 140
    local compactions = 0
    local agent = setup_model(model, {
      system_prompt = function() return "Instructions" end,
      compaction = {
        auto = true, reserve_tokens = 20, keep_recent_tokens = 5,
      },
      _compaction_run = function(options)
        compactions = compactions + 1
        return completed_run(options, {
          ok = false,
          error = { kind = "compaction", message = "summary unavailable" },
        })
      end,
    })

    local run = assert(agent:send("fill the context"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function()
      return run:is_done() and not agent:is_running()
    end))
    assert.is_false(assert(run:result()).ok)
    assert.are.equal("summary unavailable", assert(assert(run:result()).error).message)
    assert.are.equal(1, compactions)
  end)

  for _, strategy in ipairs({ "summary", "prefix" }) do
    it("returns cancelled length-recovery compaction with " .. strategy, function()
      local limited = fake_model.assistant({ {
        type = "text", text = string.rep("partial ", 20),
      } }, "length")
      assert(limited.message.usage).input = 2000
      assert(limited.message.usage).output = 40
      assert(limited.message.usage).totalTokens = 2040
      local model = fake_model.new({ { result = limited } })
      model.context_window = 2000
      local agent = setup_model(model, {
        system_prompt = function() return "Instructions" end,
        compaction = { strategy = strategy,
          auto = true, reserve_tokens = 20, keep_recent_tokens = 5,
        },
        _compaction_run = function(options)
          return completed_run(options, {
            ok = false,
            error = { kind = "cancelled", message = "stop compacting" },
          })
        end,
      })

      local run = assert(agent:send("fill then cancel"))
      assert(type(run) == "table")
      assert(vim.wait(1000, function()
        return run:is_done() and not agent:is_running()
      end))
      assert.are.equal("cancelled", assert(assert(run:result()).error).kind)
    end)
  end

  it("does not start post-turn compaction after a successful answer", function()
    local complete = fake_model.assistant({ {
      type = "text", text = string.rep("answer ", 20),
    } })
    assert(complete.message.usage).totalTokens = 90
    local model = fake_model.new({ { result = complete } })
    model.context_window = 100
    local agent = setup_model(model, {
      system_prompt = function() return "Instructions" end,
      compaction = {
        auto = true, reserve_tokens = 20, keep_recent_tokens = 5,
      },
      _compaction_run = function(options)
        return completed_run(options, {
          ok = false,
          error = { kind = "cancelled", message = "stop compacting" },
        })
      end,
    })

    local run = assert(agent:send("finish then compact"))
    assert(type(run) == "table")
    assert(vim.wait(1000, function()
      return run:is_done() and not agent:is_running()
    end))
    assert.is_true(assert(run:result()).ok)
  end)

  for _, strategy in ipairs({ "summary", "prefix" }) do
    it("cleans up when overflow recovery cannot reset the failed branch with " .. strategy, function()
      local overflow = model_failure(fake_model.assistant({ {
        type = "thinking", thinking = "partial overflow",
      } }, "error"), {
        kind = "model",
        message = "request failed",
        detail = { message = "the request exceeds the available context size" },
      })
      local model = fake_model.new({
        { result = overflow },
        { result = fake_model.assistant({ { type = "text", text = "next answer" } }) },
      })
      model.context_window = 100
      setup_model(model, {
        compaction = { strategy = strategy, auto = false, reserve_tokens = 20, keep_recent_tokens = 10 },
      })
      local session = current_session()
      assert(session:append({ role = "user", content = string.rep("old ", 30) }))
      assert(session:append({
        role = "assistant",
        content = { { type = "text", text = string.rep("work ", 30) } },
        stopReason = "stop",
      }))
      session.move_to = function()
        return nil, require("neoagent.util").error("storage", "leaf unavailable")
      end

      local run = assert(neoagent.send("overflow"))
      assert(type(run) == "table")
      assert(vim.wait(1000, function() return run:is_done() and is_idle() end))
      local result = snapshot().result
      assert.is_false(assert(result).ok)
      assert.are.equal("agent", assert(assert(result).error).kind)
      assert.matches("completion", assert(assert(result).error).message)
      assert.are.equal("leaf unavailable", assert(assert(result).error).detail)

      local next_run = assert(neoagent.send("try a new turn"))
      assert(type(next_run) == "table")
      assert(vim.wait(1000, function() return next_run:is_done() and is_idle() end))
      assert.are.equal("next answer",
        assert(assert(assert(current_session():messages()[#current_session():messages()]).content)[1]).text)
    end)
  end
end)
