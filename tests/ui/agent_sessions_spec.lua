local fs = require("neoagent.fs")
local assert = require("luassert")
local fake_model = require("tests.helpers.fake_model")
local presentation = require("tests.helpers.presentation")
local neoagent = require("neoagent")

describe("neoagent default agent sessions", function()
  local fixture = require("tests.helpers.agent_ui")()
  local current_view = fixture.current_view
  local current_session = fixture.current_session
  local snapshot = fixture.snapshot
  local is_idle = fixture.is_idle
  local feed = fixture.feed
  local setup_model = fixture.setup_model
  local setup_session = fixture.setup_session
  local profile_store = fixture.profile_store
  local setup_bundled_model = fixture.setup_bundled_model
  local controlled_run = fixture.controlled_run
  local paths = fixture.paths

  it("resumes sessions, closes interrupted tool calls, and controls an active interaction", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    vim.fn.mkdir(directory, "p")
    local store = require("neoagent.storage").new({ directory = directory, cwd = vim.fn.getcwd() })
    assert(store:append({ role = "user", content = "before", timestamp = 1 }))
    assert(store:append({
      role = "assistant",
      content = { { type = "toolCall", id = "complete", name = "shell", arguments = { command = "true" } } },
      timestamp = 2,
    }))
    assert(store:append({
      role = "toolResult", toolCallId = "complete", toolName = "shell",
      content = { { type = "text", text = "done" } }, timestamp = 3,
    }))
    assert(store:append({
      role = "assistant",
      content = { { type = "toolCall", id = "pending", name = "shell", arguments = { command = "true" } } },
      timestamp = 4,
    }))
    local cancelled = false
    ---@type Neoagent.TestControlledInteraction?
    local interaction_options
    setup_session(fake_model.new({}), store, {
      persistence = { enabled = true, directory = directory },
      system_prompt = function(context)
        assert.are.same({}, context.tools)
        return table.concat({
          "Available tools:\n(none)",
          "prompt: " .. context.prompt,
        }, "\n\n")
      end,
      _interaction = function(options)
        interaction_options = options
        return controlled_run(options, function() cancelled = true end)
      end,
    })
    assert(neoagent.open())
    assert.are.equal("before", assert(current_session():messages()[1]).content)
    assert(neoagent.send("continue"))
    assert(vim.wait(1000, function() return interaction_options ~= nil end))
    local messages = current_session():messages()
    assert.are.equal(5, #messages)
    assert.are.equal("toolResult", assert(messages[5]).role)
    assert.are.equal("pending", assert(messages[5]).toolCallId)
    assert.is_true(assert(messages[5]).isError)
    assert.matches("Available tools:\n%(none%)", (assert(assert(interaction_options).system_prompt)))
    assert.matches("prompt: continue", (assert(assert(interaction_options).system_prompt)))
    assert.is_nil((neoagent.fork()))
    assert.is_nil(neoagent.select_model())
    assert.is_nil((neoagent.set_model("fake", "test")))
    assert.is_nil((neoagent.cycle_thinking_level()))
    assert.is_nil((neoagent.set_thinking_level("high")))
    assert.has_error(function() neoagent.setup({}) end)
    local view = current_view()
    view:set_input("steer from the window")
    view:focus_input()
    feed("<CR>")
    assert(vim.wait(1000, function()
      return view:get_input() == ""
        and vim.deep_equal(snapshot().context.steering, { "steer from the window" })
    end))
    assert.is_true(neoagent.steer("second steer"))
    assert.are.same({ "steer from the window", "second steer" },
      snapshot().context.steering)
    view:set_input("current draft")
    view:focus_input()
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<C-c>", true, false, true), "x", false)
    assert(vim.wait(1000, function()
      return view:get_input() == "" and not cancelled and not is_idle()
    end))
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<C-c>", true, false, true), "x", false)
    assert(vim.wait(1000, function() return cancelled and is_idle() end))
    assert.are.equal("steer from the window\n\nsecond steer", view:get_input())
    assert.is_true(cancelled)
    assert.are.equal("idle", snapshot().context.state)
    assert.is_false(neoagent.stop())
  end)

  it("closes only the pending occurrence of a reused Tool id", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    vim.fn.mkdir(directory, "p")
    local store = require("neoagent.storage").new({ directory = directory, cwd = vim.fn.getcwd() })
    assert(store:append({ role = "user", content = "Earlier work" }))
    assert(store:append({ role = "assistant", content = { {
      type = "toolCall", id = "reused", name = "shell", arguments = { command = "true" },
    } } }))
    assert(store:append({ role = "toolResult", toolCallId = "reused", toolName = "shell",
      content = { { type = "text", text = "done" } } }))
    assert(store:append_compaction({ summary = "Earlier work is done", tokens_before = 100 }))
    assert(store:append({ role = "assistant", content = { {
      type = "toolCall", id = "reused", name = "shell", arguments = { command = "true" },
    } } }))
    ---@type Neoagent.TestControlledInteraction?
    local interaction_options
    setup_session(fake_model.new({}), store, {
      persistence = { enabled = true, directory = directory },
      _interaction = function(options)
        interaction_options = options
        return controlled_run(options)
      end,
    })
    assert(neoagent.send("continue"))
    assert(vim.wait(1000, function() return interaction_options ~= nil end))
    local results = vim.tbl_filter(function(message)
      return message.role == "toolResult" and message.toolCallId == "reused"
    end, current_session():messages())
    assert.are.equal(2, #results)
    assert.is_false(assert(results[1]).isError == true)
    assert.is_true(assert(results[2]).isError)
  end)

  require("tests.helpers.async_test")("selects forked sessions by recent tree activity", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local storage = require("neoagent.storage")
    local now = require("neoagent.util").now_ms()
    local parent = profile_store(directory)
    assert(parent:append({
      role = "user", content = "parent preview", timestamp = now - 3 * 86400000,
    }))
    local child = assert(storage.fork(parent, { directory = directory }))
    assert(child:append({
      role = "user", content = "child work", timestamp = now - 65 * 60000,
    }))
    local grandchild = assert(storage.fork(child, { directory = directory }))
    assert(grandchild:append({
      role = "user", content = "deep work", timestamp = now - 10 * 60000,
    }))
    local sibling = assert(storage.fork(parent, { directory = directory }))
    assert(sibling:append({
      role = "user", content = "sibling work", timestamp = now - 30 * 60000,
    }))
    local other = profile_store(directory)
    assert(other:append({
      role = "user", content = "Recent\nroot", timestamp = now - 130 * 60000,
    }))
    local weekly = profile_store(directory)
    assert(weekly:append({
      role = "user", content = "Weekly root", timestamp = now - 8 * 86400000,
    }))
    local monthly = profile_store(directory)
    assert(monthly:append({
      role = "user", content = "Monthly root", timestamp = now - 60 * 86400000,
    }))
    local yearly = profile_store(directory)
    assert(yearly:append({
      role = "user", content = "Yearly root", timestamp = now - 800 * 86400000,
    }))
    local function set_activity(store, age)
      local seconds = (now - age) / 1000
      assert(vim.uv.fs_utime(store:metadata().path, seconds, seconds))
    end
    set_activity(parent, 3 * 86400000)
    set_activity(child, 65 * 60000)
    set_activity(grandchild, 10 * 60000)
    set_activity(sibling, 30 * 60000)
    set_activity(other, 130 * 60000)
    set_activity(weekly, 8 * 86400000)
    set_activity(monthly, 60 * 86400000)
    set_activity(yearly, 800 * 86400000)
    setup_bundled_model(fake_model.new({}), {
      persistence = { enabled = true, directory = directory },
    })
    assert(neoagent.resume(parent:metadata().path))
    assert(neoagent.open())

    assert.is_false((neoagent.toggle()))
    assert(neoagent.resume())
    assert.is_true(current_view():is_open())
    local _, request = presentation.active(neoagent.applet())
    assert.are.equal(8, #request.items)
    assert.matches("^● parent preview%s+3d.*Pi$", assert(assert(request.items)[1]).label)
    assert.matches("^  ├─ parent preview%s+1h.*Pi$", assert(assert(request.items)[2]).label)
    assert.matches("^  │  └─ parent preview%s+10m.*Pi$", assert(assert(request.items)[3]).label)
    assert.matches("^  └─ parent preview%s+30m.*Pi$", assert(assert(request.items)[4]).label)
    assert.matches("^  Recent root%s+2h.*Pi$", assert(assert(request.items)[5]).label)
    assert.matches("^  Weekly root%s+1w.*Pi$", assert(assert(request.items)[6]).label)
    assert.matches("^  Monthly root%s+2mo.*Pi$", assert(assert(request.items)[7]).label)
    assert.matches("^  Yearly root%s+2y.*Pi$", assert(assert(request.items)[8]).label)
    presentation.choose(neoagent.applet(), "session-2")
    assert(vim.wait(1000, function()
      return assert(current_session():metadata()).path == child:metadata().path
    end, 5))
    assert.are.equal(child:metadata().path, assert(current_session():metadata()).path)
    assert.are.equal("child work", assert(current_session():messages()[2]).content)
    assert.is_true(current_view():is_open())

    local empty = vim.fn.tempname()
    paths[#paths + 1] = empty
    setup_bundled_model(fake_model.new({}), {
      persistence = { enabled = true, directory = empty },
    })
    assert.is_nil((neoagent.resume()))
    assert.is_true(assert(neoagent.applet():view()):is_open())
  end)

  it("presents complete session text in the resume selector", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local text = "resume:" .. string.rep(" complete-session-text", 12)
    local store = profile_store(directory)
    assert(store:append({ role = "user", content = text, timestamp = 1 }))
    setup_bundled_model(fake_model.new({}), {
      persistence = { enabled = true, directory = directory },
    })

    assert(neoagent.open())
    assert(neoagent.resume())
    local _, request = presentation.active(neoagent.applet())
    assert.are.equal(1, #request.items)
    assert.is_truthy((assert(assert(request.items)[1]).label:find(text, 1, true)))
    assert.is_nil((assert(assert(request.items)[1]).label:find("…", 1, true)))
    presentation.cancel(neoagent.applet())
  end)

  it("navigates session branches and creates linked forks", function()
    local directory = fs.canonical(vim.fn.tempname())
    paths[#paths + 1] = directory
    local store = profile_store(directory)
    local _, _, first = store:append({
      role = "user", content = "question", timestamp = 1,
    }, {
      model = { provider = "fake", model = "test" },
      thinking_level = "high",
    })
    local _, _, left = store:append({
      role = "assistant", content = { { type = "text", text = "left" } },
      provider = "fake", model = "test", timestamp = 2,
    })
    assert(store:set_leaf(assert(first).id))
    local _, _, right = store:append({
      role = "assistant", content = { { type = "text", text = "right" } },
      provider = "fake", model = "test", timestamp = 3,
    })
    setup_bundled_model(fake_model.new({}), {
      persistence = { enabled = true, directory = directory },
      providers = { fake = { api = "fake-api", models = { test = { thinking = {
        off = {}, high = {},
      } } } } },
    })
    assert(neoagent.resume(store:metadata().path))
    assert(neoagent.open())
    assert.are.equal("right", assert(assert(assert(current_session():messages()[2]).content)[1]).text)
    assert.is_false((neoagent.toggle()))
    assert(neoagent.select_branch())
    assert.is_true(current_view():is_open())
    local _, request = presentation.active(neoagent.applet())
    assert.is_true(#request.items >= 3)
    ---@type Neoagent.NormalizedSelectItem?
    local choice
    for _, item in ipairs(assert(request.items)) do
      if item.id == assert(left).id then choice = item break end
    end
    assert.matches("assistant · left", assert(assert(choice)).label)
    presentation.choose(neoagent.applet(), assert(left).id)
    assert(vim.wait(1000, function()
      return assert(assert(assert(current_session():messages()[2]).content)[1]).text == "left"
    end, 5))
    assert.are.equal("left", assert(assert(assert(current_session():messages()[2]).content)[1]).text)
    assert.are.equal("high", neoagent.get_thinking_level())

    local source_id = current_session():id()
    assert.is_false((neoagent.toggle()))
    assert(neoagent.select_fork())
    assert.is_true(current_view():is_open())
    _, request = presentation.active(neoagent.applet())
    assert.matches("user · question", assert(assert(request.items)[1]).label)
    presentation.choose(neoagent.applet(), assert(first).id)
    assert(vim.wait(1000, function()
      local session = current_session()
      return session and assert(session:metadata()).parent_session == source_id
    end, 5))
    local forked = current_session()
    assert.are.equal(source_id, assert(assert(forked):metadata()).parent_session)
    assert.are.same({}, assert(forked):messages())
    assert.are.equal("question", current_view():get_input())
    assert.are.equal(2, #require("neoagent.storage").list(directory, vim.fn.getcwd()))
    assert.are.equal(2, #neoagent.applet():agents())
  end)

  it("reports branch and fork selection preconditions", function()
    setup_model(fake_model.new({}))
    assert.is_nil(neoagent.steer("idle steering"))
    assert.is_nil((neoagent.branch("missing")))
    assert.is_nil(neoagent.select_branch())
    assert.is_nil((neoagent.fork()))
    assert.is_nil((neoagent.select_fork()))
    assert.is_nil(neoagent.select_branch())
    assert.is_nil((neoagent.select_fork()))
    assert.is_nil((neoagent.fork()))
    local _, _, entry = current_session():append({ role = "user", content = "memory" })
    local ok, err = neoagent.branch("missing")
    assert.is_nil(ok)
    assert.matches("Entry not found", assert(err).message)
    assert(neoagent.branch(assert(entry).id))
    assert.are.equal(1, #current_session():messages())
  end)

  it("toggles the view and changes configured models", function()
    setup_model(fake_model.new({}))
    assert(neoagent.open())
    assert.is_true(current_view():is_open())
    neoagent.toggle()
    assert.is_false(current_view():is_open())
    neoagent.toggle()
    assert.is_true(current_view():is_open())
    local selected = assert(neoagent.set_model("fake", "test"))
    local model = assert(neoagent.get_model())
    assert.are.equal(model, selected)
    assert.are.equal("fake", model.id)
    assert.is_nil(neoagent.get_thinking_level())
    assert.is_nil((neoagent.set_model("missing", "missing")))

    setup_model(model, {
      providers = { fake = { api = "fake-api", models = { test = {}, alpha = {} } } },
    })
    local ok, err = pcall(neoagent.select_model)
    assert(ok, err)
    local window = neoagent.applet()
    local _, model_request = presentation.active(window)
    assert.are.same({ "fake/alpha", "fake/test" },
      vim.tbl_map(function(item) return item.label end, assert(model_request.items)))
    presentation.choose(window, "fake/alpha")
    assert(vim.wait(1000, function()
      local resolved = neoagent.get_model()
      return resolved and rawget(resolved, "_model") == model and current_view():is_open()
    end, 5))
    assert.are.equal(model, rawget(assert(neoagent.get_model()), "_model"))
    assert.is_true(current_view():is_open())

    neoagent.close()
    assert(neoagent.select_model())
    presentation.cancel(window)
    assert(vim.wait(1000, function() return current_view():is_open() end, 5))
    assert.are.equal(model, rawget(assert(neoagent.get_model()), "_model"))
    assert.is_true(current_view():is_open())

    neoagent.setup({ default_registry = false, workspace_trust = false,
      persistence = { enabled = false }, providers = {}, tools = {} })
    assert.is_nil(neoagent.select_model())
  end)
end)
