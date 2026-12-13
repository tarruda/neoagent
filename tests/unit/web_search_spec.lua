local assert = require("luassert")
local async = require("neoagent.async")
local config = require("neoagent.config")
local fs = require("neoagent.fs")
local fake = require("tests.helpers.fake_model")
local fake_transport = require("tests.helpers.fake_transport")
local provider_resources = require("neoagent.provider_resources")
local provider_service = require("neoagent.provider_service")
local search = require("neoagent.web_search")
local provider = require("neoagent.web_search.provider")
local tools = require("neoagent.tools")
local util = require("neoagent.util")

---@generic T, E
---@param run Neoagent.Run<T, E>
---@return Neoagent.RunResult<T>
local function finish(run)
  assert(vim.wait(3000, function()
    return run:is_done()
  end, 5))
  return (assert(run:result()))
end

---@param query? string
---@return Neoagent.WebSearchRequest
local function request(query)
  return { query = query or "Neoagent", count = 10, include_content = false }
end

local function entry()
  return {
    title = "A search result",
    url = "https://example.test/article",
    summary = "A useful summary",
    snippet = "Short preview",
    content = "Full page text",
    date = "2026-01-02T03:04:05Z",
    site_name = "Example",
    rerank_score = 3,
    authority = 4,
  }
end

---@alias Neoagent.TestSearch fun(query: Neoagent.WebSearchRequest): Neoagent.Run<Neoagent.WebSearchResult, nil>

---@param owned Neoagent.ProviderResources
---@return Neoagent.TestSearch
local function capability_for(owned)
  local execute = provider.new(owned.auth, owned.runtimes, "test")
  return function(query)
    return execute("deepseek", query)
  end
end

---@param capability? Neoagent.TestSearch
---@param arguments Neoagent.JsonObject
---@param executor? Neoagent.ToolExecutor<Neoagent.WebSearchToolEnvironment>
---@return Neoagent.ToolResultMessage
local function invoke(capability, arguments, executor)
  local model = fake.new({
    {
      result = fake.assistant(
        { { type = "toolCall", id = "search", name = "web_search", arguments = arguments } },
        "toolUse"
      ),
    },
    { result = fake.assistant({ { type = "text", text = "Done" } }) },
  })
  local result = finish(require("neoagent.agent_loop").run({
    model = model,
    messages = {},
    tools = { tools.web_search({ backend = "deepseek" }) },
    context = {
      web_search = capability and function(query)
        return capability(query), "deepseek"
      end,
    },
    execute_tool = executor,
    commit_message = function()
      return true
    end,
  }))
  assert(result.ok)
  local message = assert(assert(result.new_messages)[2])
  assert(message.role == "toolResult")
  return message
end

describe("opt-in web search", function()
  ---@type Neoagent.ProviderResources[]
  local resources
  ---@type Neoagent.Agent[]
  local agents
  ---@type string[]
  local roots
  local previous_key
  local platform = require("neoagent.sandbox.platform")
  local select_platform = platform.select
  local system = vim.system

  before_each(function()
    resources, agents, roots = {}, {}, {}
    previous_key = vim.env.DEEPSEEK_API_KEY
    vim.env.DEEPSEEK_API_KEY = nil
  end)

  after_each(function()
    platform.select = select_platform
    vim.system = system
    for _, agent in ipairs(agents) do
      agent:destroy()
    end
    for _, resource in ipairs(resources) do
      resource:destroy()
    end
    for _, root in ipairs(roots) do
      vim.fn.delete(root, "rf")
    end
    vim.env.DEEPSEEK_API_KEY = previous_key
  end)

  ---@param extra? {base_url?: string, service_opts?: Neoagent.ProviderHttpServiceOptions}
  ---@param ambient_only? boolean
  ---@return Neoagent.ProviderResources, Neoagent.TestByteBackend, Neoagent.ConfigInput<Neoagent.AgentToolEnvironment>, string
  local function compose(extra, ambient_only)
    local root = vim.fn.tempname()
    roots[#roots + 1] = root
    assert(fs.mkdirp(root))
    local provider = util.copy(require("neoagent.registry.deepseek"))
    provider.catalog = nil
    if ambient_only then
      provider.auth = nil
    end
    provider.models = { search_model = {} }
    provider.base_url = extra and extra.base_url or provider.base_url
    provider.service_opts = extra and extra.service_opts or provider.service_opts
    ---@type Neoagent.ConfigInput<Neoagent.AgentToolEnvironment>
    local options = {
      default_registry = false,
      providers = { deepseek = provider },
      auth = { path = root .. "/auth.json" },
      recording = { enabled = false },
      persistence = { enabled = false },
      workspace_trust = false,
      agent_instructions = false,
      skills = false,
      compaction = false,
      sandbox = { enabled = false },
    }
    local transport = fake_transport.new()
    local owned = provider_resources.new(config.resolve(options), {
      transport = transport,
      startup = false,
      report = function() end,
    })
    resources[#resources + 1] = owned
    return owned, transport, options, root
  end

  it("requires opt-in and rejects unsupported backends", function()
    for _, preset in ipairs({ tools.coding(), tools.codex(), tools.read_only(), tools.all() }) do
      for _, tool in ipairs(preset) do
        assert.are_not.equal("web_search", tool.name)
      end
    end
    assert.are.equal("web_search", tools.web_search({ backend = "deepseek" }).name)
    assert.has_error(function()
      tools.web_search({ backend = "unavailable" })
    end, "Unknown web search backend: unavailable")
    local result = invoke(nil, { query = "test" })
    assert.is_true(result.isError)
    assert.matches("composed search capability", util.text_content(result.content))
  end)

  it("validates the same options in setup and explicit Tool construction", function()
    assert.is_false(config.resolve({ default_registry = false }).web_search)
    for _, invalid in ipairs({
      true,
      "deepseek",
      { "deepseek" },
      { enabled = true },
      { backend = false },
      { backend = "" },
      { backend = "unavailable" },
    }) do
      local options = { default_registry = false, web_search = invalid } --[[@as unknown]]
      assert.has_error(function()
        config.resolve(options --[[@as Neoagent.ConfigInput<Neoagent.AgentToolEnvironment>]])
      end)
      assert.has_error(function()
        tools.web_search(invalid --[[@as Neoagent.WebSearchOptions]])
      end)
    end
  end)

  it("sends a bounded authenticated POST and normalizes backend fields", function()
    local owned, transport = compose({ base_url = "https://example.test/v1/" })
    local identity
    transport.with_context = function(context)
      identity = context
      return transport
    end
    vim.env.DEEPSEEK_API_KEY = "environment-key"
    transport.fetches = { { body = vim.json.encode({ results = { entry() } }) } }
    local query = 'site:example.test "quoted phrase" after:2025-01-01'
    local result = finish(capability_for(owned)(request(query)))
    assert(result.ok)
    assert.are.same({
      {
        title = "A search result",
        url = "https://example.test/article",
        summary = "A useful summary",
        published_at = "2026-01-02T03:04:05Z",
      },
    }, result.results)
    local sent = assert(transport.fetch_requests[1])
    assert.are.equal("POST", sent.method)
    assert.are.equal("https://example.test/v1/tools/search", sent.url)
    assert.are.same({ query = query, count = 10, need_content = false }, vim.json.decode((assert(sent.body))))
    assert.are.equal("Bearer environment-key", rawget(assert(sent.headers), "Authorization"))
    assert.are.equal("application/json", rawget(assert(sent.headers), "Content-Type"))
    assert.are.equal(30000, sent.timeout_ms)
    assert.are.equal(2 * 1024 * 1024, sent.max_response_bytes)
    assert.are.same({ provider = "deepseek", origin = "web-search" }, identity)
  end)

  it("keeps search credentials in curl stdin without a request header file", function()
    local owned, transport = compose()
    vim.env.DEEPSEEK_API_KEY = "synthetic-search-key"
    transport.fetch = require("neoagent.transport.curl").fetch
    ---@type string[]?
    local argv
    ---@type string?
    local input
    vim.system = function(command, opts, done)
      argv = command
      local options = assert(opts)
      local stdin = options.stdin
      input = type(stdin) == "string" and stdin or nil
      local stdout = options.stdout
      assert(type(stdout) == "function")
      stdout(nil, '{"results":[]}\n200')
      assert(done)({ code = 0, signal = 0 })
      return { kill = function() end } --[[@as vim.SystemObj]]
    end
    assert.is_true(finish(capability_for(owned)(request())).ok)
    local command = assert(argv)
    local config_index = vim.fn.index(command, "--config")
    assert.are.equal("-", command[config_index + 2], "curl must read the search config from stdin")
    assert.is_nil((table.concat(command, "\n"):find("synthetic-search-key", 1, true)))
    assert.matches('header = "Authorization: Bearer synthetic-search-key"', assert(input), 1, true)
    assert.matches("data-raw = ", assert(input), 1, true)
  end)

  it("reads auth.json on each call and gives stored credentials precedence", function()
    local owned, transport = compose()
    local capability = capability_for(owned)
    local missing = invoke(capability, { query = "test" })
    assert.is_true(missing.isError)
    assert.matches("Log in to the DeepSeek provider", util.text_content(missing.content))
    assert.are.equal(0, #transport.fetch_requests)
    vim.env.DEEPSEEK_API_KEY = "ambient-key"
    for _, key in ipairs({ "stored-key", "rotated-key" }) do
      assert(owned.auth.store:write("deepseek", { type = "api_key", key = key }))
      transport.fetches = { { body = '{"results":[]}' } }
      assert.is_true(finish(capability(request())).ok)
      assert.are.equal(
        "Bearer " .. key,
        rawget(assert(assert(transport.fetch_requests[#transport.fetch_requests]).headers), "Authorization")
      )
    end
    assert(owned.auth.store:write("deepseek", { type = "api_key", key = "" }))
    local invalid = finish(capability(request()))
    assert.is_false(invalid.ok)
    assert.are.equal("auth", assert(invalid.error).kind)
    assert.are.equal(2, #transport.fetch_requests)
  end)

  it("supports ambient-only provider configuration and reports a missing provider", function()
    local owned, transport = compose({ base_url = "https://example.test/anthropic" }, true)
    vim.env.DEEPSEEK_API_KEY = "ambient-key"
    transport.fetches = { { body = '{"results":[]}' } }
    assert.is_true(finish(capability_for(owned)(request())).ok)
    assert.are.equal("https://example.test/v1/tools/search", assert(transport.fetch_requests[1]).url)
    local missing = finish(provider.new(owned.auth, {}, "test")("deepseek", request()))
    assert.is_false(missing.ok)
    assert.are.equal("The DeepSeek provider must be configured for web search", assert(missing.error).message)
  end)

  it("formats URLs, dates, previews, optional content, and empty results", function()
    local owned, transport = compose()
    vim.env.DEEPSEEK_API_KEY = "key"
    local value = entry()
    value.summary = ""
    transport.fetches = {
      { body = vim.json.encode({ results = { value } }) },
      { body = '{"results":[]}' },
    }
    local capability = capability_for(owned)
    local result = invoke(capability, { query = "test", count = 1, include_content = true })
    assert.is_not_true(result.isError)
    local text = util.text_content(result.content)
    for _, part in ipairs({ value.title, value.url, value.date, value.snippet, value.content }) do
      assert.is_truthy((text:find(part, 1, true)))
    end
    assert.are.same(
      { query = "test", count = 1, need_content = true },
      vim.json.decode((assert(assert(transport.fetch_requests[1]).body)))
    )
    local empty = invoke(capability, { query = "not found" })
    assert.matches("No results found", util.text_content(empty.content))
  end)

  it("formats results with absent or null publication dates and no page content", function()
    local owned, transport = compose()
    vim.env.DEEPSEEK_API_KEY = "key"
    local capability = capability_for(owned)
    for _, metadata in ipairs({ {}, { date = vim.NIL } }) do
      transport.fetches = {
        {
          body = vim.json.encode({
            results = {
              {
                title = "Undated result",
                url = "https://example.test/undated",
                summary = "A useful summary",
                snippet = "Short preview",
                content = "",
                date = metadata.date,
              },
            },
          }),
        },
      }
      local result = invoke(capability, { query = "undated", include_content = true })
      assert.is_not_true(result.isError)
      assert.are.equal(
        "Search results for: undated\n\n1. Undated result\nhttps://example.test/undated\nA useful summary",
        util.text_content(result.content)
      )
    end
  end)

  it("validates query characters and counts before starting a request", function()
    local owned, transport = compose()
    vim.env.DEEPSEEK_API_KEY = "key"
    local capability = capability_for(owned)
    local nul = invoke(capability, { query = "test\0query" })
    assert.is_true(nul.isError)
    assert.matches("query must contain", util.text_content(nul.content), 1, true)
    for _, args in ipairs({
      {},
      { query = " \t\n" },
      { query = string.rep("é", 129) },
      { query = "test", count = 0 },
      { query = "test", count = 51 },
      { query = "test", count = 1.5 },
      { query = "test", include_content = "yes" },
      { query = "test", unknown = true },
    }) do
      assert.is_true(invoke(capability, args).isError)
    end
    assert.are.equal(0, #transport.fetch_requests)
    transport.fetches = { { body = '{"results":[]}' } }
    assert.is_not_true(invoke(capability, { query = string.rep("é", 128), count = 50 }).isError)
    assert.are.equal(1, #transport.fetch_requests)
  end)

  it("rejects Unicode whitespace alone without changing meaningful queries", function()
    local owned, transport = compose()
    vim.env.DEEPSEEK_API_KEY = "key"
    local capability = capability_for(owned)
    local nbsp, wide = vim.fn.nr2char(0xA0), vim.fn.nr2char(0x3000)
    for _, query in ipairs({ nbsp, wide, "\t" .. nbsp .. wide .. "\n" }) do
      local result = invoke(capability, { query = query })
      assert.are.equal(0, #transport.fetch_requests)
      assert.is_true(result.isError)
      assert.matches("cannot be blank", util.text_content(result.content))
    end
    transport.fetches = { { body = '{"results":[]}' } }
    local query = wide .. "版本" .. nbsp .. "2"
    assert.is_not_true(invoke(capability, { query = query }).isError)
    assert.are.equal(query, vim.json.decode((assert(assert(transport.fetch_requests[1]).body))).query)
  end)

  it("collects titles and snippets with long internal whitespace without stalling the editor", function()
    local sources = search.sources(1)
    local gap = string.rep(" ", 24 * 1024)
    local title, snippet = "Release" .. gap .. "notes", "Version" .. gap .. "2"
    local started = os.clock()
    sources.add("https://example.test/releases", title, snippet)
    local elapsed = os.clock() - started
    assert.is_true(elapsed < 1, string.format("collecting a single source took %.2f seconds", elapsed))
    local source = assert(sources.entries[1])
    assert.are.equal(title, source.title)
    assert.are.equal(snippet, source.summary)
  end)

  it("bounds Tool output while retaining result count and truncation metadata", function()
    local owned, transport = compose()
    vim.env.DEEPSEEK_API_KEY = "key"
    local value = entry()
    value.content = string.rep("content line\n", 6000)
    transport.fetches = { { body = vim.json.encode({ results = { value } }) } }
    local result = invoke(capability_for(owned), { query = "test", include_content = true })
    assert.is_not_true(result.isError)
    local text = util.text_content(result.content)
    assert.is_true(#text < 52 * 1024)
    assert.matches("Search output truncated", text)
    assert.are.equal(true, assert(result.details).truncated)
    assert.are.equal(1, assert(result.details).result_count)
  end)

  it("rejects malformed responses without exposing their contents", function()
    local owned, transport = compose()
    vim.env.DEEPSEEK_API_KEY = "private-key"
    local capability = capability_for(owned)
    for _, body in ipairs({
      "private response",
      "{}",
      '{"results":false}',
      '{"results":[{}]}',
      vim.json.encode({ results = { { title = "private response", url = "file:///tmp/test" } } }),
    }) do
      transport.fetches = { { body = body } }
      local result = finish(capability(request()))
      assert.is_false(result.ok)
      assert.is_nil((assert(result.error).message:find(".lua:", 1, true)))
      assert.is_nil((vim.inspect(result.error):find("private response", 1, true)))
      assert.is_nil((vim.inspect(result.error):find("private-key", 1, true)))
    end
    transport.fetches = { { body = vim.json.encode({ results = { entry(), entry() } }) } }
    local one = request()
    one.count = 1
    assert.is_false(finish(capability(one)).ok)
  end)

  it("reports authentication, quota, rate, server, and transport failures", function()
    local owned, transport = compose()
    vim.env.DEEPSEEK_API_KEY = "key"
    local capability = capability_for(owned)
    for status, message in pairs({
      [401] = "valid API key",
      [402] = "balance is exhausted",
      [429] = "rate limited",
      [500] = "HTTP 500",
    }) do
      transport.fetches = { { status = status, body = "private response" } }
      local result = finish(capability(request()))
      assert.is_false(result.ok)
      assert.matches(message, assert(result.error).message)
      assert.are.equal(status, rawget(assert(result.error), "status"))
      assert.is_nil((vim.inspect(result.error):find("private response", 1, true)))
    end
    transport.fetches = { { error = util.error("transport", "Timed out") } }
    local result = finish(capability(request()))
    assert.is_false(result.ok)
    assert.matches("Timed out", assert(result.error).message)
  end)

  it("honors provider response and timeout limits", function()
    local owned, transport = compose({ service_opts = { max_response_bytes = 1024, timeout_ms = 750 } })
    vim.env.DEEPSEEK_API_KEY = "key"
    transport.fetches = { { body = string.rep("x", 1025) } }
    local result = finish(capability_for(owned)(request()))
    assert.is_false(result.ok)
    assert.matches("exceeds 1024 bytes", assert(result.error).message)
    assert.are.equal(750, assert(transport.fetch_requests[1]).timeout_ms)
  end)

  it("cancels HTTP work and releases provider use before retirement", function()
    local owned, transport = compose()
    vim.env.DEEPSEEK_API_KEY = "key"
    local started, cancelled, retired = false, false, false
    transport.fetch = function()
      return async.run(function()
        return async.await(function()
          started = true
          return function()
            cancelled = true
          end
        end)
      end)
    end
    local capability = capability_for(owned)
    local run = capability(request())
    assert(vim.wait(3000, function()
      return started
    end, 5))
    local service = owned.runtimes.deepseek.service
    provider_service.retire(service, function()
      retired = true
      if service.destroy then
        service:destroy()
      end
    end)
    assert.is_false(retired)
    run:cancel()
    assert.are.equal("cancelled", assert(finish(run).error).kind)
    assert(vim.wait(3000, function()
      return cancelled and retired
    end, 5))
    local retry = finish(capability(request()))
    assert.is_false(retry.ok)
    assert.matches("retiring", assert(retry.error).message)
  end)

  it("composes search for a non-DeepSeek Model as an explicit parent capability", function()
    local owned, transport, options, root = compose()
    vim.env.DEEPSEEK_API_KEY = "key"
    platform.select = function()
      return nil, { ok = false, platform = "test", message = "synthetic unavailable sandbox" }
    end
    local model = fake.new({
      {
        result = fake.assistant(
          { { type = "toolCall", id = "web", name = "web_search", arguments = { query = "test" } } },
          "toolUse"
        ),
      },
      { result = fake.assistant({ { type = "text", text = "Found it" } }) },
    })
    options.profile = "pi"
    options.sandbox = { enabled = true }
    options.web_search = { backend = "deepseek" }
    options.default_model = { provider = "fake", model = "fake" }
    assert(options.providers).fake = { api = "fake-api", models = { fake = {} } }
    options._apis = {
      ["fake-api"] = function()
        return model
      end,
    }
    transport.fetches = { { body = vim.json.encode({ results = { entry() } }) } }
    owned = provider_resources.new(config.resolve(options), {
      transport = transport,
      startup = false,
      report = function() end,
    })
    resources[#resources + 1] = owned
    local agent = require("neoagent").new(options, {
      auth = owned.auth,
      runtimes = owned.runtimes,
      workspace = root,
    })
    agents[#agents + 1] = agent
    assert(agent:prepare())
    local run = agent:send("search the web")
    assert(type(run) == "table")
    assert.is_true(finish(run).ok)
    assert.are.equal(1, #transport.fetch_requests)
    local response = assert(model.requests[2])
    local tool_result = assert(response.messages[#response.messages])
    assert(tool_result.role == "toolResult")
    assert.is_not_true(tool_result.isError)
    assert.matches("A useful summary", util.text_content(tool_result.content))
  end)
end)
