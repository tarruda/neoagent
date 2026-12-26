local assert = require("luassert")
local Session = require("neoagent.session")

---@param id string
---@return Neoagent.MessageEntry
local function stored_entry(id)
  return {
    type = "message", id = id, parent_id = vim.NIL,
    created_at = 1767225600000,
    message = { role = "user", content = "stored", timestamp = 1 },
  }
end

describe("neoagent.session", function()
  it("counts durable messages separately from local and native checkpoint cards", function()
    for _, native in ipairs({ false, true }) do
      local stored = assert(Session.new())
      assert(stored:append({ role = "user", content = "original request" }))
      assert(stored:append_compaction({
        summary = not native and "summary" or nil,
        native = native and {
          role = "nativeCompaction",
          api = "openai-codex-responses",
          provider = "fake",
          model = "test",
          encrypted_content = "synthetic-checkpoint",
        } or nil,
        retained_users = native and {} or nil,
        tokens_before = 20,
      }))
      assert.are.equal(1, stored:_message_count())
      local session = assert(Session.new({
        store = {
          load = function()
            return stored:messages()
          end,
          append = function(_, message, state)
            local accepted, err = stored:append(message, state)
            return accepted, err, nil, { type = "append", messages = { message } }
          end,
        },
      }))
      assert.are.equal(1, session:_message_count())
      assert(session:append({ role = "user", content = "latest request" }))
      assert.are.equal(2, session:_message_count())
    end
  end)

  it("projects copied transcript segments without changing context or the active leaf", function()
    local session = assert(Session.new())
    assert.are.same({}, assert(session:transcript_entries()))
    local _, _, first = session:append({ role = "user", content = "original request" })
    assert(first)
    local _, _, checkpoint = session:append_compaction({
      summary = "summary", tokens_before = 20, first_kept_entry_id = first.id,
    })
    assert(checkpoint)
    assert(session:append({ role = "user", content = "latest request" }))
    local context = assert(session:context_messages())
    local leaf = session:leaf_id()
    local latest, _, history = session:transcript_entries()
    assert.are.equal(checkpoint.id, assert(assert(latest)[1]).id)
    assert.are.equal(2, #assert(latest))
    assert.is_true(assert(history).latest)
    local older, _, previous = session:transcript_entries(nil, "first")
    assert.are.equal(1, #assert(older))
    assert.are.equal(checkpoint.id, assert(previous).next)
    assert(assert(assert(older)[1]).message).content = "edited copy"
    local original = assert(assert(session:transcript_entries(first.id))[1])
    assert.are.equal("original request", assert(original.message).content)
    assert.are.equal(leaf, session:leaf_id())
    assert.are.same(context, assert(session:context_messages()))
    assert(session:move_to(first.id))
    local before, _, before_history = session:transcript_entries()
    assert.are.equal(1, #assert(before))
    assert.are.equal(1, assert(before_history).total)
    local invalid, err = session:transcript_entries(checkpoint.id)
    assert.is_nil(invalid)
    assert.matches("not found on active branch", tostring(assert(err).detail))
    session._journal.leaf_id = "missing"
    invalid, err = session:transcript_entries()
    assert.is_nil(invalid)
    assert.matches("entry not found", tostring(assert(err).detail))
  end)

  it("preserves injected Store paths and their errors across transcript and checkpoint reads", function()
    local source = stored_entry("first")
    local path_error = { kind = "storage", message = "path failed" }
    local failed = false
    local session = assert(Session.new({ store = {
      load = function() return {} end,
      append = function() return true end,
      path = function()
        if failed then return nil, path_error end
        return { source }
      end,
    } }))
    local entries = assert(session:transcript_entries())
    assert(assert(entries[1]).message).content = "changed"
    assert.are.equal("stored", source.message.content)
    local identity, identity_err = session:checkpoint_identity()
    assert.is_nil(identity)
    assert.is_nil(identity_err)
    failed = true
    local unavailable, err = session:transcript_entries()
    assert.is_nil(unavailable)
    assert.are.equal(path_error, err)
    identity, identity_err = session:checkpoint_identity()
    assert.is_nil(identity)
    assert.are.equal(path_error, identity_err)
  end)

  it("propagates unavailable journal paths without inventing context or checkpoints", function()
    local session = assert(Session.new())
    assert(session:append({ role = "user", content = "History" }))
    session._journal.leaf_id = "unavailable"
    local messages, err = session:context_messages()
    assert.is_nil(messages)
    assert.matches("entry not found: unavailable", tostring(assert(err).detail), 1, true)
    messages, err = session:preview_compaction({ summary = "Summary", tokens_before = 1 })
    assert.is_nil(messages)
    assert.matches("entry not found: unavailable", tostring(assert(err).detail), 1, true)
    local identity
    identity, err = session:checkpoint_identity()
    assert.is_nil(identity)
    assert.matches("entry not found: unavailable", tostring(assert(err).detail), 1, true)
    assert.are.equal(1, #session:entries())
  end)

  it("rejects branches and compactions targeting unknown entries", function()
    local session = assert(Session.new())
    local ok, err = session:move_to("missing")
    assert.is_nil(ok)
    assert.matches("Entry not found", assert(err).message)
    ok, err = session:append_compaction({
      first_kept_entry_id = "missing",
      summary = "compacted",
      tokens_before = 1,
    })
    assert.is_nil(ok)
    assert.matches("Invalid compaction", assert(err).message)
  end)

  it("rejects colliding in-memory entry ids", function()
    local random = vim.uv.random
    vim.uv.random = function() return string.rep("x", 8) end
    local call_ok, append_ok, append_err = pcall(function()
      local session = assert(Session.new())
      assert(session:append({ role = "user", content = "first" }))
      return session:append({ role = "user", content = "second" })
    end)
    vim.uv.random = random

    assert(call_ok, append_ok)
    assert.is_nil(append_ok)
    assert.matches("duplicate entry id", tostring(assert(append_err).detail))
  end)

  it("is a no-argument tool-free in-memory message sequence", function()
    local session = assert(Session.new())
    assert.is_nil(session:metadata())
    assert(session:append({ role = "user", content = "hello" }))
    local messages = session:messages()
    assert(messages[1]).content = "changed"
    assert.are.equal("hello", assert(session:messages()[1]).content)
  end)

  it("validates Tool-result linkage before append", function()
    local session = assert(Session.new())
    local ok, err = session:append({
      role = "toolResult",
      toolCallId = "missing",
      content = {},
    })
    assert.is_nil(ok)
    assert.matches("unknown toolCall", tostring(assert(err).detail))
    assert.are.same({}, session:messages())

    assert(session:append({ role = "assistant", content = { {
      type = "toolCall", id = "call-1", name = "read", arguments = {},
    } } }))
    assert(session:append({
      role = "toolResult", toolCallId = "call-1", toolName = "read",
      content = {},
    }))
    ok, err = session:append({ role = "assistant", content = { {
      type = "toolCall", id = "call-1", name = "read", arguments = {},
    } } })
    assert.is_nil(ok)
    assert.matches("duplicate conversation toolCall", tostring(assert(err).detail))
    assert.are.equal(2, #session:messages())
  end)

  it("rejects unavailable attachment content at construction and append", function()
    local image = {
      type = "image", file_id = string.rep("a", 64), bytes = 5,
      mime_type = "image/png",
    }
    local session, err = Session.new({ messages = {
      { role = "user", content = { image } },
    } })
    assert.is_nil(session)
    assert.matches("attachment", assert(err).message:lower())

    session = assert(Session.new())
    local appended
    appended, err = session:append({ role = "user", content = { image } })
    assert.is_nil(appended)
    assert.matches("attachment", assert(err).message:lower())
    assert.are.same({}, session:messages())
  end)

  it("associates model state with an accepted in-memory message", function()
    local session = assert(Session.new())
    assert(session:append({ role = "user", content = "first" }, {
      model = { provider = "local", model = "coder" },
      thinking_level = "high",
    }))
    assert.are.same({ provider = "local", model = "coder" },
      assert(session:state()).model)
    assert.are.equal("high", assert(session:state()).thinking_level)
    assert.are.same({
      model = { provider = "local", model = "coder" },
      thinking_level = "high",
    }, assert(session:entries()[1]).request)
    assert.are.same({ "message" },
      vim.tbl_map(function(entry) return entry.type end, session:entries()))

    assert(session:append({ role = "user", content = "second" }, {
      model = { provider = "local", model = "coder" },
      thinking_level = "high",
    }))
    assert.are.equal(2, #session:entries())
    assert.are.same(assert(session:entries()[1]).request,
      assert(session:entries()[2]).request)

    local ok, err = session:append({ role = "user", content = "invalid" }, {
      unknown = true,
    })
    assert.is_nil(ok)
    assert.matches("unsupported message state field", tostring(assert(err).detail))
    assert.are.equal(2, #session:entries())
  end)

  it("restores a manually compacted Model from its native checkpoint", function()
    local session = assert(Session.new())
    local _, _, previous = session:append({ role = "user", content = "Earlier request" }, {
      model = { provider = "codex", model = "model-a" }, thinking_level = "high",
    })
    assert(session:append({ role = "assistant", content = { { type = "text", text = "Earlier answer" } },
      provider = "codex", model = "model-a" }))
    local _, _, checkpoint = session:append_compaction({
      native = { role = "nativeCompaction", api = "openai-codex-responses", provider = "codex",
        model = "model-b", encrypted_content = "synthetic-checkpoint" },
      retained_users = {}, tokens_before = 100,
    })
    assert(checkpoint)
    assert.are.same({ provider = "codex", model = "model-b" }, assert(session:state()).model)
    assert.are.equal("high", assert(session:state()).thinking_level)
    assert(session:move_to(assert(previous).id))
    assert.are.same({ provider = "codex", model = "model-a" }, assert(session:state()).model)
    assert(session:move_to(checkpoint.id))
    assert.are.same({ provider = "codex", model = "model-b" }, assert(session:state()).model)
    assert.are.same(assert(session:state()), require("neoagent.session_tree").state(assert(session:path())))
  end)

  it("clears thinking state only through an explicit tombstone", function()
    local session = assert(Session.new())
    local _, _, thinking = session:append({
      role = "user", content = "thinking",
    }, {
      model = { provider = "local", model = "reasoning" },
      thinking_level = "high",
    })
    assert(thinking)
    assert(session:append({ role = "assistant", content = { {
      type = "text", text = "done",
    } } }))
    assert(session:append({ role = "user", content = "preserve" }, {
      model = { provider = "local", model = "reasoning" },
    }))
    assert.are.equal("high", assert(session:state()).thinking_level)
    local _, _, cleared = session:append({
      role = "user", content = "clear",
    }, {
      model = { provider = "local", model = "plain" },
      thinking_level = vim.NIL,
    })
    assert(cleared)

    assert.is_nil(assert(session:state()).thinking_level)
    assert.are.equal(vim.NIL,
      assert(assert(session:entries()[4]).request).thinking_level)
    assert(session:move_to(thinking.id))
    assert.are.equal("high", assert(session:state()).thinking_level)
    assert(session:move_to(cleared.id))
    assert.is_nil(assert(session:state()).thinking_level)
  end)

  it("keeps long in-memory append projection bounded", function()
    local session = assert(Session.new())
    local started = vim.uv.hrtime()
    for index = 1, 2000 do
      assert(session:append({ role = "user", content = "message " .. index, timestamp = index }))
    end
    local elapsed_ms = (vim.uv.hrtime() - started) / 1000000
    local maximum_ms = vim.env.NEOAGENT_COVERAGE == "1" and 4000 or 2000

    assert.is_true(elapsed_ms < maximum_ms,
      string.format("linear appends took %.0f ms", elapsed_ms))
    assert.are.equal(2000, #session:messages())
  end)

  it("loads and appends through an injected store", function()
    ---@type Neoagent.Message?
    local appended
    ---@type Neoagent.SessionStorage
    local store = {
      load = function() return { { role = "user", content = "old" } } end,
      append = function(_, message)
        appended = message
        return true, nil, nil, {
          type = "append", messages = { vim.deepcopy(message) },
        }
      end,
      metadata = function() return { id = "store" } end,
    }
    local session = assert(Session.new({ store = store }))
    assert.are.equal("old", assert(session:messages()[1]).content)
    assert(session:append({ role = "assistant", content = {} }))
    assert.are.equal("assistant", assert(appended).role)
    assert.are.same({ id = "store" }, session:metadata())
  end)

  it("applies copied projection updates from an injected store", function()
    local loads = 0
    local projection = {
      type = "append",
      messages = { { role = "assistant", content = {
        { type = "text", text = "accepted" },
      } } },
    }
    ---@type Neoagent.SessionStorage
    local store = {
      load = function()
        loads = loads + 1
        return {}
      end,
      append = function()
        return true, nil, stored_entry("entry"), projection
      end,
    }
    local session = assert(Session.new({ store = store }))
    local ok, _, entry = session:append({ role = "assistant", content = {
      { type = "text", text = "requested" },
    } })

    assert(ok)
    assert.are.equal("entry", assert(entry).id)
    assert.are.equal(1, loads)
    projection.messages[1].content[1].text = "changed"
    assert.are.equal("accepted", assert(assert(assert(session:messages()[1]).content)[1]).text)
  end)

  it("rejects stores that return an unknown incremental projection", function()
    local loads = 0
    ---@type Neoagent.SessionStorage
    local store = {
      load = function()
        loads = loads + 1
        return {}
      end,
      append = function()
        return true, nil, stored_entry("entry"), {
          type = "future",
          messages = { { role = "assistant", content = {
            { type = "text", text = "projection" },
          } } },
        }
      end,
    }
    local session = assert(Session.new({ store = store }))

    local ok, err = session:append({ role = "assistant", content = {
      { type = "text", text = "requested" },
    } })
    assert.is_nil(ok)
    assert.matches("unknown projection", assert(err).message)
    assert.are.equal(1, loads)
    assert.are.same({}, session:messages())
  end)

  it("rejects malformed Store message projections at every boundary", function()
    local session, err = Session.new({ store = {
      load = function() return { { role = "user" } } end,
      append = function() return true end,
    } })
    assert.is_nil(session)
    assert.matches("Store returned invalid messages", assert(err).message)

    ---@param projection unknown
    ---@return Neoagent.SessionStorage
    local function loaded_store(projection)
      return {
        load = function() return {} end,
        append = function() return true, nil, nil, projection end,
      }
    end
    session = assert(Session.new({ store = loaded_store({
      type = "append", messages = { { role = "user" } },
    }) }))
    local ok
    ok, err = session:append({ role = "user", content = "request" })
    assert.is_nil(ok)
    assert.matches("Store returned invalid messages", assert(err).message)

    session = assert(Session.new({ store = loaded_store({
      type = "append", messages = { {
        role = "toolResult", toolCallId = "missing", toolName = "read",
        content = {}, timestamp = 1,
      } },
    }) }))
    ok, err = session:append({ role = "user", content = "request" })
    assert.is_nil(ok)
    assert.matches("unknown toolCall", tostring(assert(err).detail))

    session = assert(Session.new({ store = loaded_store({
      type = "replace", messages = { { role = "assistant" } },
    }) }))
    ok, err = session:append({ role = "user", content = "request" })
    assert.is_nil(ok)
    assert.matches("Store returned invalid messages", assert(err).message)

    session = assert(Session.new({ store = {
      load = function() return {} end,
      append = function() return true end,
      context_messages = function() return { { role = "user" } } end,
    } }))
    local context
    context, err = session:context_messages()
    assert.is_nil(context)
    assert.matches("Store returned invalid context", assert(err).message)
  end)

  it("contains invalid indexed and projected entry dependencies", function()
    local tree = require("neoagent.session_tree")
    local entry = {
      type = "message", id = "entry", parent_id = vim.NIL,
      created_at = 1767225600000,
      message = { role = "user", content = "valid" },
    }
    local journal_path = tree.journal_path
    tree.journal_path = function() return nil, "path dependency failed" end
    local session, err = Session.new({ entries = { entry } })
    tree.journal_path = journal_path
    assert.is_nil(session)
    assert.matches("path dependency failed", tostring(assert(err).detail))

    local normalize_projection = tree.normalize_projection
    tree.normalize_projection = function()
      return nil, "projection dependency failed"
    end
    session, err = Session.new({ store = {
      load = function()
        return { entry.message }
      end,
      append = function()
        return true
      end,
    } })
    tree.normalize_projection = normalize_projection
    assert.is_nil(session)
    assert.matches("projection dependency failed", tostring(assert(err).detail))
  end)

  it("propagates in-memory path failures through context and state", function()
    local tree = require("neoagent.session_tree")
    local session = assert(Session.new())
    assert(session:append({ role = "user", content = "one" }))
    local journal_path = tree.journal_path
    local indexed_context = tree.indexed_context_messages
    tree.journal_path = function() return nil, "path dependency failed" end
    tree.indexed_context_messages = function() return nil, "path dependency failed" end
    local path, path_err = session:path()
    local context, context_err = session:context_messages()
    local state, state_err = session:state()
    tree.journal_path = journal_path
    tree.indexed_context_messages = indexed_context
    assert.is_nil(path)
    assert.matches("path dependency failed", tostring(assert(path_err).detail))
    assert.is_nil(context)
    assert.matches("path dependency failed", tostring(assert(context_err).detail))
    assert.is_nil(state)
    assert.matches("path dependency failed", tostring(assert(state_err).detail))
  end)

  it("propagates store and in-memory branch publication failures", function()
    local stored = assert(Session.new({ store = {
      load = function() return {} end,
      append = function() return true end,
      entry = function(_, id) return stored_entry(id) end,
      set_leaf = function() return nil, { kind = "storage", message = "branch denied" } end,
    } }))
    local moved, move_err = stored:move_to("entry")
    assert.is_nil(moved)
    assert.are.equal("branch denied", assert(move_err).message)

    local random = vim.uv.random
    vim.uv.random = function() return string.rep("x", 8) end
    local ok, memory_err = pcall(function()
      local memory = assert(Session.new())
      local _, _, first = memory:append({ role = "user", content = "one" })
      assert(first)
      local accepted, err = memory:move_to(first.id)
      assert.is_nil(accepted)
      return err
    end)
    vim.uv.random = random
    assert.is_true(ok)
    assert.matches("duplicate entry id", tostring(assert(memory_err).detail))
  end)

  it("does not add a message when storage rejects it", function()
    local session = assert(Session.new({ store = {
      load = function() return {} end,
      append = function() return nil, { kind = "storage", message = "full" } end,
      metadata = function() return { id = "test" } end,
    } }))
    local ok, err = session:append({ role = "user", content = "lost" })
    assert.is_nil(ok)
    assert.are.equal("storage", assert(err).kind)
    assert.are.equal(0, #session:messages())
  end)

  it("rejects initial messages combined with a store", function()
    local invalid_store = {}
    local session, err = Session.new({ messages = {}, store = invalid_store --[[@as Neoagent.SessionStorage]] })
    assert.is_nil(session)
    assert.are.equal("session", assert(err).kind)
  end)

  it("validates injected stores and initial message collections", function()
    local invalid_store = {}
    local session, err = Session.new({ store = invalid_store --[[@as Neoagent.SessionStorage]] })
    assert.is_nil(session)
    assert.matches("storage contract", assert(err).message)

    session, err = Session.new({ store = {
      load = function() return nil, "unreadable" end,
      append = function() return true end,
    } })
    assert.is_nil(session)
    assert.are.equal("storage", assert(err).kind)
    assert.matches("unreadable", assert(err).message)

    session, err = Session.new({ messages = "not an array" --[[@as Neoagent.Message[] ]] })
    assert.is_nil(session)
    assert.matches("array", assert(err).message)

    for _, invalid in ipairs({
      {
        messages = { { role = "system", content = "unsupported" } },
        detail = "message 1: unsupported message role: system",
      },
      {
        messages = { { role = "user" } },
        detail = "message 1: message content is required",
      },
      {
        messages = { { role = "assistant", content = "invalid" } },
        detail = "message 1: assistant content must be a block list",
      },
      {
        messages = { { role = "user", content = {
          { type = "video", data = "invalid" },
        } } },
        detail = "message 1: content block 1: unsupported content block: video",
      },
      {
        messages = { { role = "user", content = {
          { type = "image", file_id = string.rep("a", 64), bytes = 5 },
        } } },
        detail = "message 1: content block 1: image mime_type is required",
      },
      {
        messages = { { role = "assistant", content = {
          { type = "toolCall", name = "missing_id", arguments = {} },
        } } },
        detail = "message 1: content block 1: toolCall id is required",
      },
      {
        messages = { { role = "toolResult", content = {} } },
        detail = "message 1: toolResult toolCallId is required",
      },
      { messages = {
        { role = "user", content = "valid prefix" },
        { role = "assistant" },
      }, detail = "message 2: message content is required" },
    }) do
      session, err = Session.new({ messages = invalid.messages --[[@as Neoagent.Message[] ]] })
      assert.is_nil(session)
      assert.matches("Invalid Session messages", assert(err).message)
      assert.are.equal(invalid.detail, tostring(assert(err).detail))
    end

    local initial = { { role = "user", content = "hello" } }
    session = assert(Session.new({ messages = initial }))
    initial[1].content = "changed"
    assert.are.equal("hello", assert(session:messages()[1]).content)
  end)

  it("branches in memory and projects the selected path", function()
    local session = assert(Session.new())
    local ok, _, first = session:append({ role = "user", content = "one" })
    assert(ok)
    local _, _, left = session:append({ role = "assistant", content = { { type = "text", text = "left" } } })
    assert(session:move_to(assert(first).id))
    local _, _, right = session:append({ role = "assistant", content = { { type = "text", text = "right" } } })
    assert.are.equal(assert(first).id, assert(right).parent_id)
    assert.are.same({ "one", "right" }, vim.tbl_map(function(message)
      return require("neoagent.util").text_content(message.content)
    end, session:messages()))
    assert(session:move_to(assert(left).id))
    assert.are.equal("left", assert(assert(assert(session:messages()[2]).content)[1]).text)
    local context = assert(session:context_messages())
    assert.are.equal("one", assert(context[1]).content)
    local second = assert(context[2])
    assert(second.role == "assistant")
    assert.are.equal("left", assert(assert(second.content)[1]).text)
    assert.are.equal(5, #session:entries())
  end)

  it("clears the active leaf when returning to the empty branch", function()
    local session = assert(Session.new())
    assert(session:append({ role = "user", content = "one" }))
    assert(session:move_to(nil))
    assert.is_nil(session:leaf_id())
    assert.are.same({}, assert(session:context_messages()))
    local snapshot = assert(session:snapshot())
    assert.is_nil(snapshot.leaf_id)
    local reopened = assert(Session.new({ entries = snapshot.entries }))
    assert.is_nil(reopened:leaf_id())
    assert(reopened:append({ role = "user", content = "new branch" }))
    assert.are.equal(1, #reopened:messages())
    assert.are.equal("new branch", assert(reopened:messages()[1]).content)
  end)

  it("owns state and compaction entries in memory", function()
    local session = assert(Session.new())
    local _, _, first = session:append({ role = "user", content = "one" }, {
      model = { provider = "openai", model = "gpt" },
      thinking_level = "high",
    })
    assert.are.equal(assert(first).id, session:leaf_id())
    assert.are.same({
      model = { provider = "openai", model = "gpt" },
      thinking_level = "high",
    }, session:state())
    assert(session:append_compaction({
      summary = "earlier", first_kept_entry_id = assert(first).id, tokens_before = 20,
    }))
    local summary = assert(assert(session:context_messages())[1])
    assert.matches("earlier", require("neoagent.util").text_content(summary.content))

    local ok, err = session:move_to("missing")
    assert.is_nil(ok)
    assert.matches("Entry not found", assert(err).message)
  end)

  it("retains native checkpoints as opaque context across Session storage and resume", function()
    local directory = vim.fn.tempname()
    local store = require("neoagent.storage").new({ directory = directory, cwd = directory })
    local session = assert(Session.new({ store = store }))
    assert(session:append({ role = "user", content = "earlier" }))
    assert(session:append({ role = "assistant", content = { { type = "text", text = "work" } } }))
    local _, _, recent = session:append({ role = "user", content = "continue" })
    local native = {
      role = "nativeCompaction", api = "openai-codex-responses",
      provider = "openai-codex", model = "gpt-test",
      encrypted_content = "synthetic-encrypted-payload", id = "compaction-1",
    }
    assert(session:append_compaction({
      native = native,
      retained_users = { { entry_id = assert(recent).id } }, tokens_before = 100,
    }))
    local context = assert(session:context_messages())
    assert.are.equal("continue", assert(context[1]).content)
    assert.are.same(native, context[2])
    local transcript = session:messages()
    assert.are.equal("compactionCheckpoint", assert(transcript[#transcript]).role)
    assert.is_nil(rawget(assert(transcript[#transcript]), "summary"))
    assert.is_nil(rawget(assert(transcript[#transcript]), "native"))
    assert.is_nil(rawget(assert(transcript[#transcript]), "encrypted_content"))
    local rejected, reject_err = session:append_compaction({
      summary = "fabricated summary", native = native,
      retained_users = { { entry_id = assert(recent).id } }, tokens_before = 100,
    })
    assert.is_nil(rejected)
    assert.matches("cannot contain a summary", tostring(assert(reject_err).detail))

    local reopened_store = assert(require("neoagent.storage").open(
      store:metadata().path,
      store:workspace_storage()
    ))
    local reopened = assert(Session.new({ store = reopened_store }))
    assert.are.same(context, assert(reopened:context_messages()))
    assert.are.equal(4, #reopened:entries())
    vim.fn.delete(directory, "rf")
  end)

  it("projects selected user requests before a native checkpoint without replaying tool history", function()
    local session = assert(Session.new())
    local _, _, first = session:append({ role = "user", content = "Original requirement" })
    local _, _, assistant = session:append({ role = "assistant", content = { {
      type = "toolCall", id = "inspect-1", name = "inspect", arguments = {},
    } }, stopReason = "toolUse" })
    assert(session:append({
      role = "toolResult", toolCallId = "inspect-1", toolName = "inspect",
      content = { { type = "text", text = string.rep("large output ", 100) } },
    }))
    local _, _, recent = session:append({ role = "user", content = "Latest requirement" })
    local native = {
      role = "nativeCompaction", api = "openai-codex-responses",
      provider = "openai-codex", model = "gpt-test", encrypted_content = "synthetic-ciphertext",
    }
    for _, ids in ipairs({
      { assert(assistant).id },
      { assert(recent).id, assert(first).id },
      { assert(first).id, assert(first).id },
      { "missing" },
    }) do
      local saved, err = session:append_compaction({
        native = native,
        retained_users = vim.tbl_map(function(id) return { entry_id = id } end, ids), tokens_before = 500,
      })
      assert.is_nil(saved)
      assert.matches("native compaction retained", tostring(assert(err).detail))
    end
    for _, retained in ipairs({
      { entry_id = assert(first).id, text_chars = -1 },
      { entry_id = assert(first).id, text_chars = 1.5 },
      { entry_id = assert(first).id, unsupported = true },
      { entry_id = "unsafe\nentry" },
    }) do
      local saved, err = session:append_compaction({ native = native,
        retained_users = { retained }, tokens_before = 500 })
      assert.is_nil(saved)
      assert.matches("native compaction retained", tostring(assert(err).detail))
    end
    assert(session:append_compaction({
      native = native,
      retained_users = { { entry_id = assert(first).id }, { entry_id = assert(recent).id } }, tokens_before = 500,
    }))
    assert.are.same({ "user", "user", "nativeCompaction" }, vim.tbl_map(function(message)
      return message.role
    end, assert(session:context_messages())))
    assert.are.equal("Latest requirement", assert(assert(session:context_messages())[2]).content)
    assert.are.equal(5, #session:entries())
    local replaced, replace_err = session:append_compaction({
      summary = "Unsafe local summary", first_kept_entry_id = assert(recent).id, tokens_before = 10,
    })
    assert.is_nil(replaced)
    assert.matches("encrypted checkpoint", tostring(assert(replace_err).detail))
    assert.are.equal("nativeCompaction", assert(assert(session:context_messages())[3]).role)
  end)

  it("persists a native checkpoint with no retained user requests", function()
    local directory = vim.fn.tempname()
    local store = require("neoagent.storage").new({ directory = directory, cwd = directory })
    local session = assert(Session.new({ store = store }))
    assert(session:append({ role = "user", content = string.rep("large prompt ", 200) }))
    local native = {
      role = "nativeCompaction", api = "openai-codex-responses",
      provider = "openai-codex", model = "gpt-test", encrypted_content = "synthetic-ciphertext",
    }
    assert(session:append_compaction({
      native = native,
      retained_users = {}, tokens_before = 500,
    }))
    assert.are.same({ native }, assert(session:context_messages()))
    local reopened_store = assert(require("neoagent.storage").open(
      store:metadata().path, store:workspace_storage()
    ))
    local reopened = assert(Session.new({ store = reopened_store }))
    assert.are.same({ native }, assert(reopened:context_messages()))
    vim.fn.delete(directory, "rf")
  end)

  it("rejects protected compaction fields identically with a Store", function()
    for _, field in ipairs({ "type", "id", "parent_id", "created_at" }) do
      local directory = vim.fn.tempname()
      local memory = assert(Session.new())
      local stored = assert(Session.new({
        store = require("neoagent.storage").new({
          directory = directory,
          cwd = directory,
        }),
      }))
      local _, _, memory_first = memory:append({
        role = "user", content = "first",
      })
      local _, _, stored_first = stored:append({
        role = "user", content = "first",
      })
      local memory_values = {
        summary = "summary",
        first_kept_entry_id = assert(memory_first).id,
        tokens_before = 1,
        [field] = "forged",
      }
      local stored_values = {
        summary = "summary",
        first_kept_entry_id = assert(stored_first).id,
        tokens_before = 1,
        [field] = "forged",
      }
      local memory_ok, memory_err = memory:append_compaction(memory_values)
      local stored_ok, stored_err = stored:append_compaction(stored_values)
      assert.is_nil(memory_ok)
      assert.is_nil(stored_ok)
      assert.are.equal(tostring(assert(memory_err).detail), tostring(assert(stored_err).detail))
      assert.matches("protected field " .. field, tostring(assert(memory_err).detail))
      vim.fn.delete(directory, "rf")
    end
  end)

  it("persists a local checkpoint with no retained suffix", function()
    local directory = vim.fn.tempname()
    local store = require("neoagent.storage").new({ directory = directory, cwd = directory })
    local session = assert(Session.new({ store = store }))
    assert(session:append({ role = "user", content = "Question" }))
    assert(session:append({ role = "assistant", content = { { type = "text", text = "Answer" } } }))
    assert(session:append_compaction({ summary = "Question and answer", tokens_before = 100 }))
    local context = assert(session:context_messages())
    assert.are.equal(1, #context)
    assert.matches("Question and answer", assert(assert(assert(assert(context[1]).content)[1]).text))
    assert.are.equal(3, #session:messages())

    local reopened_store = assert(require("neoagent.storage").open(
      store:metadata().path, store:workspace_storage()
    ))
    local reopened = assert(Session.new({ store = reopened_store }))
    assert.are.same(context, assert(reopened:context_messages()))
    assert.are.equal(3, #reopened:messages())
    vim.fn.delete(directory, "rf")
  end)

  it("delegates the optional tree API to a capable store", function()
    local calls = {}
    ---@type Neoagent.SessionStorage
    local store = {
      load = function() return { { role = "user", content = "stored" } } end,
      append = function() return true end,
      context_messages = function() return { { role = "user", content = "context" } } end,
      entries = function() return { stored_entry("one") } end,
      entry = function(_, id) return id == "one" and stored_entry(id) or nil end,
      leaf_id = function() return "one" end,
      path = function(_, id) return { stored_entry(id or "one") } end,
      state = function() return { thinking_level = "low" } end,
      append_compaction = function(_, values)
        calls.compaction = values
        return true, nil, stored_entry("two"), {
          type = "append", messages = {},
        }
      end,
      set_leaf = function(_, id)
        calls.leaf = id
        return true, nil, nil, { type = "replace", messages = {} }
      end,
      metadata = function() return { id = "stored" } end,
    }
    local session = assert(Session.new({ store = store }))
    assert.are.equal("context", assert(assert(session:context_messages())[1]).content)
    assert.are.equal("one", assert(session:entries()[1]).id)
    assert.are.equal("one", assert(session:entry("one")).id)
    assert.are.equal("one", session:leaf_id())
    assert.are.equal("one", assert(assert(session:path())[1]).id)
    assert.are.equal("low", assert(session:state()).thinking_level)
    assert(session:append_compaction({ summary = "done", first_kept_entry_id = "one", tokens_before = 1 }))
    assert.are.same({ summary = "done", first_kept_entry_id = "one", tokens_before = 1 }, calls.compaction)
    assert(session:move_to("one"))
    assert.are.equal("one", calls.leaf)
  end)

  it("keeps metadata optional for stores accepted by the Session constructor", function()
    local session = assert(Session.new({ id = "minimal-store", store = {
      load = function() return {} end,
      append = function() return true end,
    } }))
    assert.is_nil(session:metadata())
    local snapshot, err = session:snapshot()
    assert.is_nil(err)
    assert.are.equal("minimal-store", assert(snapshot).id)
    assert.is_nil(assert(snapshot).metadata)
    assert.are.same({}, assert(snapshot).entries)
  end)

  it("reports optional store failures without mutating cached messages", function()
    ---@type Neoagent.SessionStorage
    local store = {
      load = function() return {} end,
      append = function() return true end,
      context_messages = function() return nil, { kind = "storage", message = "context failed" } end,
    }
    local session = assert(Session.new({ store = store }))
    local messages, err = session:context_messages()
    assert.is_nil(messages)
    assert.are.equal("context failed", assert(err).message)
    local ok
    ok, err = session:append({ role = "user", content = "lost" })
    assert.is_nil(ok)
    assert.matches("invalid projection", assert(err).message)

    session = assert(Session.new({ store = { load = function() return {} end, append = function() return true end } }))
    ok, err = session:append_compaction({ summary = "x", first_kept_entry_id = "one", tokens_before = 1 })
    assert.is_nil(ok)
    assert.matches("does not support compaction", assert(err).message)
    ok, err = session:move_to(nil)
    assert.is_nil(ok)
    assert.matches("does not support branching", assert(err).message)
  end)

  it("rejects missing projections after optional tree store mutations", function()
    local session = assert(Session.new({ store = {
      load = function() return {} end,
      append = function() return true end,
      append_compaction = function()
        return true, nil, stored_entry("entry")
      end,
    } }))
    local ok, err = session:append_compaction({ summary = "x", first_kept_entry_id = "one", tokens_before = 1 })
    assert.is_nil(ok)
    assert.are.equal("storage", assert(err).kind)
    assert.matches("invalid projection", assert(err).message)
    assert.are.same({}, session:messages())

    session = assert(Session.new({ store = {
      load = function() return {} end,
      append = function() return true end,
      set_leaf = function()
        return true
      end,
    } }))
    ok, err = session:move_to(nil)
    assert.is_nil(ok)
    assert.are.equal("storage", assert(err).kind)
    assert.matches("invalid projection", assert(err).message)
    assert.are.same({}, session:messages())
  end)

  it("validates explicit journals, snapshots, stores, and identities", function()
    local session, err = Session.new({ entries = false --[[@as Neoagent.JournalEntry[] ]] })
    assert.is_nil(session)
    assert.matches("entries must be an array", assert(err).message)
    session, err = Session.new({ entries = { { type = "invalid" } } --[[@as Neoagent.JournalEntry[] ]] })
    assert.is_nil(session)
    assert.matches("Invalid Session entries", assert(err).message)
    session, err = Session.new({ entries = {}, leaf_id = "missing" })
    assert.is_nil(session)
    assert.matches("active leaf", tostring(assert(err).detail))
    session, err = Session.new({ id = false --[[@as string]] })
    assert.is_nil(session)
    assert.matches("id must be", assert(err).message)

    local invalid_store = {
      load = function() return {} end,
      append = function() return true end,
      entries = function() return false end,
      leaf_id = function() return nil end,
    }
    session = assert(Session.new({ store = invalid_store }))
    assert.are.equal(invalid_store, session:store())
    local snapshot
    snapshot, err = session:snapshot()
    assert.is_nil(snapshot)
    assert.matches("Invalid Session snapshot", assert(err).message)

    local mismatched_store = {
      load = function() return {} end,
      append = function() return true end,
      entries = function() return {} end,
      leaf_id = function() return "missing" end,
    }
    session = assert(Session.new({ store = mismatched_store }))
    snapshot, err = session:snapshot()
    assert.is_nil(snapshot)
    assert.matches("active leaf", tostring(assert(err).detail))
  end)
end)
