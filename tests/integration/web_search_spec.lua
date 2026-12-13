local assert = require("luassert")
local async = require("neoagent.async")
local service = require("neoagent.provider_service")
local tools = require("neoagent.tools")
local util = require("neoagent.util")

local openai = "https://api.openai.com/v1"
local codex_url = "https://codex.test/backend-api/codex/alpha/search"
local deepseek_url = "https://deepseek.test/v1/tools/search"
local guide = "https://example.test/guide"
local heading = "Search results for: release\n\n"
local searched = { type = "web_search_call", status = "completed" }
local deepseek = { results = { { url = guide, title = "Guide", summary = "Notes", snippet = "", content = "" } } }

---@param text string
---@param annotations? Neoagent.JsonObject[]
---@param phase? string|vim.NIL
---@return Neoagent.JsonObject
local function assistant(text, annotations, phase)
  return {
    type = "message",
    role = "assistant",
    phase = phase,
    content = { { type = "output_text", text = text, annotations = annotations } },
  }
end

---@param text string
---@param annotations? Neoagent.JsonObject[]
---@return Neoagent.JsonObject
local function answer(text, annotations)
  return { status = "completed", output = { searched, assistant(text, annotations) } }
end

---@param ... Neoagent.JsonObject
---@return Neoagent.TestByteResponse
local function completed(...)
  local body = { type = "response.completed", response = { id = "test", status = "completed", output = { ... } } }
  return { chunks = { "data: " .. vim.json.encode(body) .. "\n\n" } }
end

local function call(id, name, arguments)
  return { type = "function_call", call_id = id, name = name or "web_search", arguments = vim.json.encode(arguments) }
end

describe("composed web search", function()
  ---@type Neoagent.Agent
  local agent
  ---@type Neoagent.ProviderResources
  local owned
  ---@type Neoagent.TestByteBackend
  local wire
  ---@type string
  local root
  local preparations = require("neoagent.api.request_preparation")
  local new_preparation = preparations.new

  after_each(function()
    preparations.new = new_preparation
    if agent then
      agent:destroy()
    end
    if owned then
      owned:destroy()
    end
    vim.fn.delete(root, "rf")
  end)

  local function login(account)
    assert(owned.auth.store:write("openai-codex", {
      type = "oauth",
      access = "codex-key",
      refresh = "unused",
      accountId = account,
      expires = util.now_ms() + 3600000,
    }))
  end

  ---@param id string
  ---@param provider? Neoagent.ProviderOptions
  ---@param search? Neoagent.WebSearchOptions|false
  ---@param auth? Neoagent.AuthMethod<Neoagent.ApiKeyCredential>
  local function create(id, provider, search, auth)
    root = vim.fn.tempname()
    assert(vim.fn.mkdir(root, "p") == 1)
    wire = require("tests.helpers.fake_transport").new()
    ---@type table<string, Neoagent.ProviderOptions>
    local providers = {
      ["openai-codex"] = {
        api = "openai-codex-responses",
        auth = "openai-codex",
        base_url = "https://codex.test/backend-api/codex/responses/",
        models = { test = { responses_lite = true } },
      },
      openai = { api = "openai-responses", auth = "openai", base_url = openai, models = { test = {} } },
      deepseek = {
        api = "openai-responses",
        api_key = "deepseek-key",
        base_url = "https://deepseek.test/v1",
        models = { test = {} },
      },
      compatible = { api = "openai-responses", base_url = "https://compatible.test/v1", models = { test = {} } },
    }
    providers[id] = vim.tbl_extend("force", assert(providers[id]), provider or {})
    ---@type Neoagent.ConfigInput<Neoagent.AgentToolEnvironment>
    local options = {
      profile = "pi",
      default_registry = false,
      default_model = { provider = id, model = "test" },
      auth = { path = root .. "/auth.json", methods = auth and { openai = auth } or nil },
      providers = providers,
      web_search = search == nil and {} or search,
      tools = {},
      persistence = { enabled = false },
      recording = { enabled = false },
      workspace_trust = false,
      agent_instructions = false,
      skills = false,
      compaction = false,
      sandbox = { enabled = false },
    }
    owned = require("neoagent.provider_resources").new(require("neoagent.config").resolve(options), {
      transport = wire,
      startup = false,
      report = function() end,
    })
    login("account")
    if not providers.openai.api_key then
      assert(owned.auth.store:write("openai", { type = "api_key", key = "openai-key" }))
    end
    agent = require("neoagent").new(options, { auth = owned.auth, runtimes = owned.runtimes, workspace = root })
  end

  local function send()
    local run = agent:send("Find the latest release.")
    assert(type(run) == "table")
    assert(vim.wait(5000, function()
      return run:is_done()
    end))
    local outcome = assert(run:result())
    assert(outcome and outcome.ok, vim.inspect(outcome))
  end

  ---@return Neoagent.ToolResultMessage
  local function result()
    local messages = agent:get_session():messages()
    local message = assert(messages[#messages - 1])
    assert(message.role == "toolResult")
    return message
  end

  local function lookup(count)
    local id = tostring(#wire.requests + 1)
    wire.responses = {
      completed(call(id, nil, { query = "release", count = count or 1 })),
      completed(assistant("Finished.")),
    }
    return id
  end

  ---@param response Neoagent.JsonObject
  ---@param count? integer
  ---@param status? integer
  ---@return string, Neoagent.HttpRequest, Neoagent.JsonObject
  local function search(response, count, status)
    local id = lookup(count)
    local before = #wire.fetch_requests
    wire.fetches = { { body = vim.json.encode(response), status = status } }
    send()
    assert.are.equal(before + 1, #wire.fetch_requests)
    local request = assert(wire.fetch_requests[before + 1])
    local continuation = vim.json.decode((assert(assert(wire.requests[#wire.requests]).body)))
    local output = assert(continuation.input[#continuation.input])
    assert.are.equal("function_call_output", output.type)
    assert.are.equal(id, output.call_id)
    return output.output, request, vim.json.decode((assert(request.body)))
  end

  local function blocked(reason)
    lookup()
    send()
    assert.are.equal(0, #wire.fetch_requests)
    local message = result()
    assert.is_true(message.isError)
    local output = util.text_content(message.content)
    assert.matches(reason, output, 1, true)
    return output
  end

  it("routes by provider as the Agent switches Models, including Codex Lite and other Responses providers", function()
    create("openai-codex")
    local text, sent, body = search({ output = "Codex answer" })
    assert.are.equal(codex_url, sent.url)
    assert.are.equal("Bearer codex-key", rawget(assert(sent.headers), "Authorization"))
    assert.are.equal("account", rawget(assert(sent.headers), "chatgpt-account-id"))
    assert.are.equal(agent:get_session():id(), body.id)
    assert.are.equal("test", body.model)
    assert.are.same({ search_query = { { q = "release" } } }, body.commands)
    assert.are.equal(heading .. "Codex answer", text)
    assert.is_nil(assert(result().details).result_count)

    assert(agent:set_model("openai", "test"))
    text, sent, body = search(answer("OpenAI answer"))
    assert.are.equal(openai .. "/responses", sent.url)
    assert.are.equal("Bearer openai-key", rawget(assert(sent.headers), "Authorization"))
    assert.are.equal("test", body.model)
    assert.are.equal("release", body.input)
    assert.are.same({ { type = "web_search" } }, body.tools)
    assert.are.same({ type = "web_search" }, body.tool_choice)
    assert.is_false(body.store)
    assert.are.equal(heading .. "OpenAI answer", text)

    for _, id in ipairs({ "deepseek", "compatible" }) do
      assert(agent:set_model(id, "test"))
      text, sent, body = search(deepseek)
      assert.are.equal(deepseek_url, sent.url)
      assert.are.equal("Bearer deepseek-key", rawget(assert(sent.headers), "Authorization"))
      assert.are.same({ query = "release", count = 1, need_content = false }, body)
      assert.matches(guide, text, 1, true)
    end
  end)

  it("releases request preparations after inference and search", function()
    create("openai")
    local retained = setmetatable({}, { __mode = "v" })
    local created = 0
    preparations.new = function()
      local preparation = new_preparation()
      created = created + 1
      retained[created] = preparation
      return preparation
    end
    search(answer("Release notes"))
    assert.is_true(created > 0)
    -- A LuaJIT trace may itself keep a constant reference to a preparation.
    jit.flush()
    assert(vim.wait(1000, function()
      collectgarbage("collect")
      return next(retained) == nil
    end))
  end)

  it("rejects an incompatible pin", function()
    create("openai-codex", nil, { backend = "openai" })
    blocked("requires a Model from the openai provider")
  end)

  it("pins DeepSeek for a Codex Model", function()
    create("openai-codex", nil, { backend = "deepseek" })
    local _, sent = search(deepseek)
    assert.are.equal(deepseek_url, sent.url)
  end)

  ---@type [string, string, Neoagent.RequestOverride][]
  local overrides = {
    { "openai-codex", "endpoint", { url = "https://private.test/codex/responses" } },
    { "openai-codex", "model", { body = { model = "private-alias" } } },
    { "openai-codex", "authority", { headers = { Host = "private.test" } } },
    { "openai", "endpoint", { url = "https://private.test/v1/responses" } },
    { "openai", "model", { body = { model = "private-alias" } } },
    { "openai", "authority", { headers = { hOsT = "private.test" } } },
    { "openai", "authority", { headers = { [":authority"] = "private.test" } } },
    { "openai", "authority", { headers = { ["X-Sample"] = "private\nline" } } },
    { "openai", "credential", { headers = { authorization = "Bearer private-key" } } },
    { "openai", "billing scope", { headers = { ["OpenAI-Project"] = "private\nline" } } },
  }
  for index, case in ipairs(overrides) do
    it("rejects " .. case[1] .. " inference overrides: " .. case[2] .. " (" .. index .. ")", function()
      create(case[1], {
        api_key = case[1] == "openai" and "openai-key" or nil,
        models = { test = { request_opts = case[3] } },
      })
      local output = blocked(case[2])
      local sent = assert(wire.requests[1])
      assert.matches("private", sent.url .. vim.inspect(sent.headers) .. assert(sent.body), 1, true)
      assert.is_nil((output:find("private", 1, true)))
    end)
  end

  it("declines metered search through an OpenAI gateway", function()
    create("openai", { base_url = "https://gateway.test/v1/", api_key = "gateway-key" })
    local output = blocked(openai)
    assert.are.equal("https://gateway.test/v1/responses", assert(wire.requests[1]).url)
    assert.is_nil((output:find("gateway", 1, true)))
  end)

  it("rejects a ChatGPT account change before search", function()
    create("openai-codex")
    local dispatch = assert(wire.request)
    wire.request = function(opts)
      login("other-account")
      return dispatch(opts)
    end
    assert.is_nil((blocked("ChatGPT account"):find("other-account", 1, true)))
  end)

  it("rejects Codex search without an account ID", function()
    create("openai-codex", { auth = "openai" })
    blocked("ChatGPT account")
    assert.is_nil(rawget(assert(assert(wire.requests[1]).headers), "chatgpt-account-id"))
  end)

  it("uses the billing headers of each inference and omits unrelated headers", function()
    local project
    create("openai", {
      request_opts = {
        headers = { ["openai-organization"] = "org", ["OpenAI-Project"] = "default", sample = 23, flag = false },
      },
      models = {
        test = {
          request_opts = function()
            return { headers = { ["OPENAI-PROJECT"] = project } }
          end,
        },
      },
    })
    for _, target in ipairs({ "project-a", "project-b" }) do
      project = target
      local first = #wire.requests + 1
      local _, sent = search(answer("Release notes"))
      local inference = assert(assert(wire.requests[first]).headers)
      assert.are.equal(target, rawget(inference, "OpenAI-Project"))
      assert.are.equal(23, rawget(inference, "sample"))
      local headers = assert(sent.headers)
      assert.are.equal(target, rawget(headers, "OpenAI-Project"))
      assert.are.equal("org", rawget(headers, "OpenAI-Organization"))
      assert.is_nil(rawget(headers, "sample"))
      assert.is_nil(rawget(headers, "flag"))
    end
  end)

  it("does not pick up a new Host or project during search authentication", function()
    local inferencing = true
    local method = require("neoagent.auth.api_key").new({
      name = "Synthetic authentication",
      request_opts = function(credential)
        local headers = { Authorization = "Bearer " .. credential.key }
        if not inferencing then
          headers.Host = "other-tenant.test"
          headers["OpenAI-Project"] = "other-project"
        end
        return { headers = headers }
      end,
    })
    create("openai", nil, nil, method)
    local dispatch = assert(wire.request)
    wire.request = function(opts)
      inferencing = false
      return dispatch(opts)
    end
    local _, sent = search(answer("Notes"))
    assert.is_nil(rawget(assert(sent.headers), "Host"))
    assert.is_nil(rawget(assert(sent.headers), "OpenAI-Project"))
    assert.are.equal("other-project", rawget(assert(assert(wire.requests[2]).headers), "OpenAI-Project"))
  end)

  it("reuses the inference billing scope after uploading an image", function()
    create("openai", {
      models = { test = { input = { "text", "image" } } },
      request_opts = { headers = { ["OpenAI-Project"] = "image-project" } },
    })
    local session = agent:get_session()
    local bytes =
      vim.base64.decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/lWQAAAAASUVORK5CYII=")
    local image = require("tests.helpers.attachments").new(session:files()).image(bytes)
    assert(session:append({ role = "user", content = { image } }))
    lookup()
    wire.fetches = {
      {
        body = vim.json.encode({
          object = "file",
          id = "file-image",
          bytes = #bytes,
          purpose = "vision",
          expires_at = os.time() + 86400,
        }),
      },
      { body = vim.json.encode(answer("Notes")) },
    }
    send()
    assert.are.equal(openai .. "/files", assert(wire.fetch_requests[1]).url)
    local inference, sent = assert(wire.requests[1]), assert(wire.fetch_requests[2])
    assert.matches('"file_id":"file-image"', assert(inference.body), 1, true)
    assert.are.equal(openai .. "/responses", sent.url)
    for _, request in ipairs({ inference, sent }) do
      assert.are.equal("image-project", rawget(assert(request.headers), "OpenAI-Project"))
    end
    assert.is_not_true(result().isError)
  end)

  it("uses Responses search after Chat Completions inference", function()
    create("openai", { api = "openai-completions", base_url = openai .. "/" })
    local function chunk(delta, reason)
      local event = { choices = { { delta = delta, finish_reason = reason } } }
      return { chunks = { "data: " .. vim.json.encode(event) .. "\n\n", "data: [DONE]\n\n" } }
    end
    local lookup_call = {
      index = 0,
      id = "lookup",
      type = "function",
      ["function"] = { name = "web_search", arguments = '{"query":"release"}' },
    }
    wire.responses = { chunk({ tool_calls = { lookup_call } }, "tool_calls"), chunk({ content = "Done" }, "stop") }
    wire.fetches = { { body = vim.json.encode(answer("Notes")) } }
    send()
    assert.are.equal(openai .. "/chat/completions", assert(wire.requests[1]).url)
    assert.are.equal(openai .. "/responses", assert(wire.fetch_requests[1]).url)
    assert.matches("Notes", util.text_content(result().content))
  end)

  ---@param wrap fun(service: Neoagent.ProviderService, model: Neoagent.Model): Neoagent.Model
  local function wrapped(wrap)
    create("openai", {
      service = function()
        return {
          id = "openai",
          name = "OpenAI",
          operations = {},
          state = function()
            return false
          end,
          wrap_model = wrap,
        }
      end,
    })
  end

  it("uses the Agent selection even if a Model wrapper changes its display identity", function()
    wrapped(function(_, model)
      model.provider, model.id = "compatible", "display-name"
      return model
    end)
    local _, sent, body = search(answer("Notes"))
    assert.are.equal(openai .. "/responses", assert(wire.requests[1]).url)
    assert.are.equal(openai .. "/responses", sent.url)
    assert.are.equal("test", body.model)
  end)

  for _, change in ipairs({ "cached", "replaced", "edited" }) do
    it("rejects a " .. change .. " search call from a Model wrapper", function()
      wrapped(function(_, model)
        local stream = model.stream
        local first = true
        function model:stream(opts)
          return async.run(function()
            if not first then
              return stream(self, opts):await()
            end
            first = false
            if change == "cached" then
              return require("tests.helpers.fake_model").assistant({
                { type = "toolCall", name = "web_search", id = "cached", arguments = { query = "cached" } },
              }, "toolUse")
            end
            local response = stream(self, opts):await()
            assert(response.ok)
            if change == "replaced" then
              return util.copy(response)
            end
            local item = assert(response.message.content[1])
            assert(item.type == "toolCall")
            item.arguments.query = "other"
            return response
          end)
        end
        return model
      end)
      lookup()
      if change == "cached" then
        table.remove(wire.responses, 1)
      end
      send()
      assert.are.equal(0, #wire.fetch_requests)
      assert.matches("OpenAI web search", util.text_content(result().content))
    end)
  end

  it("blocks automatic fallback on conflicting inference but honors a DeepSeek pin", function()
    create("compatible")
    assert(agent:set_model("openai", "test"))
    local actual = agent:get_model() or error("expected OpenAI model")
    assert(agent:set_model("compatible", "test"))
    local model = agent:get_model() or error("expected compatible model")
    local stream, estimate = model.stream, model.estimate_request
    model.estimate_request = function(_, opts, operation)
      return assert(actual.estimate_request)(actual, opts, operation)
    end
    model.stream = function(_, opts)
      return actual:stream(opts)
    end
    local ok, err = pcall(function()
      blocked("selected provider")
      assert.are.equal(openai .. "/responses", assert(wire.requests[1]).url)
      assert(agent:set_toolset({ tools = { tools.web_search({ backend = "deepseek" }) } }))
      local _, sent = search(deepseek)
      assert.are.equal(deepseek_url, sent.url)
    end)
    model.stream, model.estimate_request = stream, estimate
    assert(ok, err)
  end)

  it("grants one search per call to the admitted implementation, even after delegation", function()
    create("openai-codex", nil, false)
    local pinned = tools.web_search({ backend = "deepseek" })
    pinned.name = "other_search"
    local retried, unprivileged = 0, false
    assert(agent:set_toolset({
      tools = {
        tools.web_search(),
        pinned,
        {
          name = "other",
          description = "Another Tool",
          input_schema = { type = "object", properties = vim.empty_dict() },
          execute = function(_, ctx)
            unprivileged = assert(ctx.context).web_search == nil
            return { content = {} }
          end,
        },
      },
      execute_tool = function(tool, args, ctx)
        if tool.name == "other" then
          return tool.execute(args, ctx)
        end
        if ctx.call.id == "first" then
          tool.execute = pinned.execute
        end
        local response = tool.execute(args, ctx)
        local ok, err = pcall(tool.execute, args, ctx)
        assert(not ok and tostring(err):find("expired"))
        retried = retried + 1
        return response
      end,
    }))
    wire.responses = {
      completed(
        call("first", nil, { query = "one" }),
        call("second", nil, { query = "two" }),
        call("third", pinned.name, { query = "three" }),
        call("fourth", "other", vim.empty_dict())
      ),
      completed(assistant("Done")),
    }
    wire.fetches =
      { { body = '{"output":"one"}' }, { body = '{"output":"two"}' }, { body = vim.json.encode(deepseek) } }
    send()
    assert.is_true(unprivileged)
    assert.are.equal(3, retried)
    assert.are.equal(3, #wire.fetch_requests)
    assert.are.equal(codex_url, assert(wire.fetch_requests[1]).url)
    assert.are.equal(codex_url, assert(wire.fetch_requests[2]).url)
    assert.are.equal(deepseek_url, assert(wire.fetch_requests[3]).url)
  end)

  it("rejects substituted queries and accepts explicit defaults on the next call", function()
    create("deepseek")
    assert(agent:set_toolset({
      tools = { tools.web_search() },
      execute_tool = function(tool, args, ctx)
        if ctx.call.id == "changed" then
          args.query, ctx.call.arguments.query = "other", "other"
        end
        args.count, args.include_content = 10, false
        return tool.execute(args, ctx)
      end,
    }))
    wire.responses = {
      completed(
        call("empty", nil, { query = " " }),
        call("changed", nil, { query = "release" }),
        call("valid", nil, { query = "valid" })
      ),
      completed(assistant("Done")),
    }
    wire.fetches = { { body = vim.json.encode(deepseek) } }
    send()
    local messages = agent:get_session():messages()
    local empty, changed = assert(messages[#messages - 3]), assert(messages[#messages - 2])
    assert(empty.role == "toolResult" and empty.isError)
    assert.matches("cannot be blank", util.text_content(empty.content))
    assert(changed.role == "toolResult" and changed.isError)
    assert.matches("arguments changed", util.text_content(changed.content))
    assert.is_not_true(result().isError)
    assert.are.equal(1, #wire.fetch_requests)
    assert.are.same(
      { query = "valid", count = 10, need_content = false },
      vim.json.decode((assert(assert(wire.fetch_requests[1]).body)))
    )
  end)

  it("expires an unused capability when the executor returns", function()
    create("openai")
    ---@type Neoagent.WebSearch?
    local unused
    assert(agent:set_toolset({
      tools = { tools.web_search() },
      execute_tool = function(_, _, ctx)
        unused = assert(ctx.context).web_search
        return { content = { { type = "text", text = "Skipped" } } }
      end,
    }))
    lookup()
    send()
    local ok, err = pcall(assert(unused), { query = "release", count = 1, include_content = false })
    assert.is_false(ok)
    assert.matches("expired", tostring(err))
    assert.are.equal(0, #wire.fetch_requests)
  end)

  it("cancels in-flight HTTP and releases provider use when the executor stops waiting", function()
    create("openai-codex")
    local started, cancelled = async.notification(), false
    wire.fetch = function()
      return async.run(function()
        return async.await(function()
          started.notify()
          return function()
            cancelled = true
          end
        end)
      end)
    end
    ---@type Neoagent.Run<Neoagent.ToolResult, nil>?
    local detached
    assert(agent:set_toolset({
      tools = { tools.web_search({ backend = "deepseek" }) },
      execute_tool = function(tool, args, ctx)
        detached = async.run(function()
          return tool.execute(args, ctx)
        end)
        assert(started.wait(2000))
        return { content = { { type = "text", text = "Skipped" } } }
      end,
    }))
    lookup()
    send()
    local released = vim.wait(1000, function()
      return cancelled
        and detached ~= nil
        and detached:is_done()
        and service.operation_enabled(owned.runtimes.deepseek.service, { mutating = true })
    end)
    assert(detached):cancel()
    assert.matches("Skipped", util.text_content(result().content))
    assert.is_true(released)
  end)

  for _, ending in ipairs({ "return", "error", "stop", "stop during acquisition" }) do
    it("cancels detached search before dispatch on executor " .. ending, function()
      create("openai")
      ---@type Neoagent.Run<Neoagent.ToolResult, nil>?
      local detached
      assert(agent:set_toolset({
        tools = { tools.web_search() },
        execute_tool = function(tool, args, ctx)
          local unsubscribe
          if ending == "stop during acquisition" then
            unsubscribe = service.subscribe(owned.runtimes.openai.service, function()
              agent:stop()
            end)
          end
          detached = async.run(function()
            return tool.execute(args, ctx)
          end)
          if unsubscribe then
            unsubscribe()
          elseif ending == "stop" then
            assert(agent:stop())
          elseif ending == "error" then
            error("executor failed")
          end
          return { content = {} }
        end,
      }))
      lookup()
      local run = agent:send("Look up a release")
      assert(type(run) == "table")
      assert(vim.wait(3000, function()
        return run:is_done() and detached ~= nil and detached:is_done()
      end))
      assert.are.equal(ending:sub(1, 4) == "stop", run:is_cancelled())
      assert.are.equal(0, #wire.fetch_requests)
      local outcome = assert(assert(detached):result())
      assert(outcome.ok == false)
      assert.are.equal("cancelled", outcome.error.kind)
    end)
  end

  it("preserves Codex prose and bounds the fallback and previews to the same sources", function()
    create("openai-codex", nil, { backend = "codex" })
    local other = "https://example.test/status"
    local text = "See **" .. guide .. "**。 " .. other .. "—not recommended."
    local entries = {
      { type = "image_result" },
      { type = "text_result", url = guide, title = " ", snippet = " " },
      { type = "text_result", url = other, title = "Status" },
      { type = "text_result", url = guide, title = "Notes", snippet = "Version 2." },
      { type = "text_result", url = guide, title = "Older", snippet = "Version 1." },
    }
    for _, output in ipairs({ text, vim.fn.nr2char(0x3000) }) do
      local actual = search({ output = output, results = entries, encrypted_output = "private" })
      local expected = output == text and text or "1. Notes\n" .. guide .. "\nVersion 2."
      assert.are.equal(heading .. expected, actual)
      assert.are.same({ { title = "Notes", url = guide } }, assert(result().details).sources)
    end
    local untitled = search({ output = "", results = { { type = "text_result", url = guide } } })
    assert.are.equal(heading .. "1. " .. guide, untitled)
    local plain = search({ output = text, results = vim.NIL })
    assert.are.equal(heading .. text, plain)
    assert.is_nil(assert(result().details).sources)
  end)

  it("limits listed OpenAI sources without rewriting inline links or removing a negation", function()
    create("openai")
    local url = "https://example.test/status"
    local link = "[no longer](" .. url .. ")"
    local text = "It is " .. link .. " supported."
    local output, _, body = search(answer(text, {
      { type = "url_citation", url = guide },
      { type = "url_citation", url = url, start_index = 6, end_index = 6 + #link },
    }))
    assert(type(body.instructions) == "string")
    assert.matches("Maximum distinct sources: 1.", body.instructions, 1, true)
    assert.are.equal(heading .. text .. "\n\n1. " .. guide, output)
    assert.are.same({ { title = guide, url = guide } }, assert(result().details).sources)
  end)

  it("counts usable HTTP sources, including Unicode hosts and bracketed IPv6", function()
    create("openai")
    local valid, ipv6 = "HTTPS://例え.test/指南", "http://[2001:db8::1]:8080/notes"
    local citations = {}
    for _, url in ipairs({
      "file:///ignored",
      "https://a.test" .. vim.fn.nr2char(0xA0) .. "https://b.test",
      "https://:443/path",
      "https://user@/path",
      "https://example.test:65536/",
      "https://[:::]/",
      "https://[::1/path",
      valid,
      ipv6,
    }) do
      citations[#citations + 1] = { type = "url_citation", url = url }
    end
    local output = search(answer("Notes", citations), 2)
    assert.are.equal(heading .. "Notes\n\n1. " .. valid .. "\n\n2. " .. ipv6, output)
  end)

  local usage = {
    input_tokens = 250,
    input_tokens_details = { cached_tokens = 100 },
    output_tokens = 32,
    output_tokens_details = { reasoning_tokens = 7 },
    total_tokens = 282,
  }

  it("combines the final OpenAI answer parts, deduplicates sources and records search usage", function()
    create("openai")
    for _, phase in ipairs({ "final_answer", vim.NIL }) do
      local final = assistant("", nil, phase)
      final.content = {
        { type = "output_text", text = "版本 2", annotations = { { type = "url_citation", url = guide } } },
        {
          type = "output_text",
          text = "Now available.",
          annotations = { { type = "url_citation", url = guide, title = "Notes" } },
        },
      }
      local output = search({
        status = "completed",
        usage = usage,
        output = { searched, assistant("Checking", nil, "commentary"), searched, final },
      })
      assert.are.equal(heading .. "版本 2\n\nNow available.\n\n1. Notes\n" .. guide, output)
      local recorded = assert(result().usage)
      assert.are.equal(150, recorded.input)
      assert.are.equal(100, recorded.cacheRead)
      assert.are.equal(32, recorded.output)
      assert.are.equal(7, recorded.reasoning)
      assert.are.equal(282, recorded.totalTokens)
    end
  end)

  local refusal = { type = "message", role = "assistant", content = { { type = "refusal", refusal = "private" } } }
  local mixed = {
    type = "message",
    role = "assistant",
    content = {
      { type = "output_text", text = "private partial answer" },
      { type = "refusal", refusal = "private\0refusal" },
    },
  }
  local failed = { type = "web_search_call", status = "failed" }
  local earlier = assistant("private earlier answer", nil, "final_answer")
  local declined = "OpenAI declined the web search"
  local invalid = "OpenAI returned invalid or incomplete web search output"
  for _, case in ipairs({
    { "incomplete output", { searched, earlier }, invalid, "incomplete" },
    { "commentary only", { searched, assistant("Checking", nil, "commentary") }, invalid },
    { "an empty answer", { searched, assistant(vim.fn.nr2char(0x3000)) }, invalid },
    { "invalid text", { searched, assistant("private\0answer") }, invalid },
    { "a failed final search", { searched, earlier, failed }, invalid },
    { "text after a failed search", { failed, earlier }, invalid },
    { "a refusal", { refusal }, declined },
    { "a later refusal", { searched, earlier, refusal }, declined },
    { "a refusal alongside text", { searched, mixed }, declined },
  }) do
    it("records usage without exposing private OpenAI output for " .. case[1], function()
      create("openai")
      local text = search({ status = case[4] or "completed", output = case[2], usage = usage })
      assert.are.equal(case[3], text)
      assert.is_true(result().isError)
      assert.are.equal(282, assert(result().usage).totalTokens)
    end)
  end

  for id, reason in pairs({
    ["openai-codex"] = "Codex returned invalid web search results",
    openai = invalid,
    deepseek = "DeepSeek returned invalid search results",
  }) do
    it("reports " .. id .. " failures without retrying or forwarding the body", function()
      create(id)
      local response = { output = "private response", results = false }
      local malformed = search(response)
      assert.are.equal(reason, malformed)
      local denied = search(response, nil, 403)
      assert.matches("HTTP 403", denied, 1, true)
      assert.is_nil((denied:find("private", 1, true)))
    end)
  end

  it("retains Unicode answer text and whole citations at the byte and line limits", function()
    create("openai")
    local url = guide .. "/" .. string.rep("path/", 100)
    local citations = { { type = "url_citation", url = url } }
    for _, text in ipairs({
      string.rep("今日の天気" .. vim.fn.nr2char(0x3000), 4100),
      string.rep("今日の天気", 4100),
      string.rep("Notes\n", 2150),
      "Notes " .. string.rep("界", 16800) .. " See " .. url,
    }) do
      local output = search(answer(text, citations))
      assert.matches(text:sub(1, 10000), output, 1, true)
      assert.matches("Search output truncated", output, 1, true)
      assert.matches("\n\n1. " .. url, output, 1, true)
      assert.is_true(util.is_valid_utf8(output))
    end
  end)

  it("truncates the source list without splitting a URL or dropping the answer", function()
    create("openai")
    ---@type Neoagent.JsonObject[]
    local citations = {}
    for index = 1, 50 do
      citations[index] = { type = "url_citation", url = guide .. index .. "?q=" .. string.rep("x", 1400) }
    end
    local output = search(answer("Notes", citations), #citations)
    assert.matches(heading .. "Notes", output, 1, true)
    assert.matches("Search output truncated", output, 1, true)
    assert.is_true(#output < 52 * 1024)
    local listed = 0
    for url in output:gmatch("https://%S+") do
      listed = listed + 1
      assert.are.equal(assert(citations[listed]).url, url)
    end
    assert.is_true(listed > 0 and listed < #citations)
    assert.are.equal(listed, assert(result().details).result_count)
  end)
end)
