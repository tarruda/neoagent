local assert = require("luassert")
local curl = require("neoagent.transport.curl")
local http = require("neoagent.transport.http")
---@generic T, E
---@param run Neoagent.Run<T, E>
---@return Neoagent.RunResult<T>
local function wait(run)
  assert(vim.wait(2000, function() return run:is_done() end))
  return (assert(run:result()))
end

describe("real curl HTTP backend", function()
  ---@type { url: string, close: fun() }
  local server
  local original = vim.system
  ---@type string[]
  local paths = {}
  ---@type vim.SystemObj[]
  local processes = {}
  before_each(function()
    server = require("tests.helpers.http_live").start()
    original, paths, processes = vim.system, {}, {}
    vim.system = function(command, opts, done)
      if command[1] == "curl" then
        for index, arg in ipairs(command) do
          if arg == "--dump-header" then paths[#paths + 1] = assert(command[index + 1]) end
        end
      end
      local process = original(command, opts, done)
      processes[#processes + 1] = process
      return process
    end
  end)
  after_each(function()
    vim.system = original
    server.close()
    for _, process in ipairs(processes) do process:kill(15); process:wait(2000) end
    for _, path in ipairs(paths) do assert.is_nil(vim.uv.fs_stat(path)) end
  end)

  it("parses final headers and status without consuming a body status suffix", function()
    local result = wait(curl.fetch({ request = { url = server.url .. "/headers", method = "GET" } }))
    assert(result.ok)
    assert.are.equal(200, result.status)
    assert.are.equal("first\n200", result.body)
    assert.are.equal("final", result.headers["x-request-id"])
    assert.are.equal("last", result.headers["x-duplicate"])
    assert.is_nil(result.headers["x-transient"])
  end)

  it("sends private request inputs intact through curl", function()
    local path = "/echo?token=synthetic%2Bvalue"
    local bearer = "Bearer synthetic-access"
    local body = '@literal "text"\\path\r\nsecond line\tend'
    local result = wait(curl.fetch({
      request = {
        url = server.url .. path,
        private_input = true,
        body = body,
        headers = { Authorization = bearer, ["Content-Type"] = "text/plain" },
      },
    }))
    if not result.ok then
      error(assert(result.error).message, 0)
    end
    assert.are.same({ path = path, authorization = bearer, body = body }, vim.json.decode(result.body))
  end)

  it("retains non-2xx bodies and distinguishes a connection failure", function()
    local result = wait(http.new().stream({
      request = { url = server.url .. "/error", method = "GET" },
      on_event = function() error("HTTP error delivered as an SSE event") end,
    }))
    assert(result.ok)
    assert.are.equal(429, result.status)
    assert.are.equal("limited", assert(assert(result.body).error).message)
    assert.are.equal("final", result.headers["x-request-id"])
    for _, method in ipairs({ "fetch", "request" }) do
      local disconnected = wait(require("neoagent.async").run(function()
        local opts = { request = { url = server.url .. "/disconnect", method = "GET" } }
        if method == "fetch" then return curl.fetch(opts):await() end
        return curl.request(opts):await()
      end))
      assert.is_false(disconnected.ok)
      assert.are.equal("transport", assert(disconnected.error).kind)
      assert.are.equal("empty_response", assert(disconnected.error).code)
      assert.is_number(rawget(assert(disconnected.error), "exit_code"))
      assert.is_string(rawget(assert(disconnected.error), "stderr"))
    end
  end)

  it("retries Codex with the exact routing token after the server drops the body", function()
    local model = require("neoagent.api.openai_codex_responses").new({
      provider = "codex",
      model = "synthetic",
      base_url = server.url,
      request_max_retries = 1,
      sleep = function() end,
    })
    local result = wait(model:stream({ messages = {}, request_context = { session_id = "local-session" } }))
    assert.is_true(result.ok)
    assert.are.equal(string.rep("synthetic-routing-state-", 100), result.text)
    assert.are.equal(2, #paths)
  end)

  it("delivers SSE before EOF and cancels the process and temporary files", function()
    ---@type Neoagent.JsonValue[]
    local received = {}
    local run = http.new().stream({
      request = { url = server.url .. "/stream", method = "GET" },
      on_event = function(event) received[#received + 1] = event end,
    })
    assert(vim.wait(1000, function() return #received == 1 end))
    assert.is_false(run:is_done())
    run:cancel()
    assert.are.equal("cancelled", assert(wait(run).error).kind)
    assert.are.same({ { value = 1 } }, received)
    assert(vim.wait(1000, function() return vim.uv.fs_stat((assert(paths[1]))) == nil end))
  end)

  it("bounds a fetched body while the process is running", function()
    local result = wait(curl.fetch({ request = {
      url = server.url .. "/large", method = "GET", max_response_bytes = 64,
    } }))
    assert.is_false(result.ok)
    assert.matches("exceeds 64 bytes", assert(result.error).message)
  end)
end)

describe("curl configuration", function()
  ---@type {url: string, close: fun()}?
  local server
  ---@type string?
  local directory
  local previous_curl_home, previous_http_proxy, previous_no_proxy

  before_each(function()
    previous_curl_home, previous_http_proxy, previous_no_proxy = vim.env.CURL_HOME, vim.env.http_proxy, vim.env.no_proxy
    local root = vim.fn.tempname()
    directory = root
    assert.are.equal(1, vim.fn.mkdir(root, "p"))
    assert.are.equal(0, vim.fn.writefile({
      'header = "Authorization: Bearer from-curlrc"',
      'header = "OpenAI-Project: proj-from-curlrc"',
      'header = "OpenAI-Organization: org-from-curlrc"',
    }, root .. "/.curlrc"))
    vim.env.CURL_HOME, vim.env.no_proxy = root, "127.0.0.1"
    server = require("tests.helpers.http_live").start()
  end)

  after_each(function()
    if server then
      server.close()
      server = nil
    end
    vim.env.CURL_HOME, vim.env.http_proxy, vim.env.no_proxy = previous_curl_home, previous_http_proxy, previous_no_proxy
    if directory then
      vim.fn.delete(directory, "rf")
      directory = nil
    end
  end)

  for _, method in ipairs({ "fetch", "stream" }) do
    it("ignores curlrc for ordinary HTTP " .. method .. " requests", function()
      local client = http.new()
      local request = { url = assert(server).url .. "/echo?config", method = "POST" }
      local result = method == "fetch" and wait(client.fetch({ request = request }))
        or wait(client.stream({ request = request, on_event = function() end }))
      assert(result.ok, vim.inspect(result))
      local body = result.body
      assert(type(body) == "table")
      assert.are.equal(vim.NIL, rawget(body, "authorization"))
    end)
  end

  it("sends only the configured billing headers with private request input", function()
    for _, configured in ipairs({ false, true }) do
      local project = configured and "proj-configured" or nil
      local organization = configured and "org-configured" or nil
      local result = wait(curl.fetch({
        request = {
          url = assert(server).url .. "/billing",
          private_input = true,
          headers = { ["OpenAI-Project"] = project, ["OpenAI-Organization"] = organization },
          body = "{}",
        },
      }))
      assert(result.ok, vim.inspect(result))
      assert.are.same({
        ["OpenAI-Project"] = { project },
        ["OpenAI-Organization"] = { organization },
      }, vim.json.decode(result.body))
    end
  end)

  it("honors proxy and bypass rules from the environment", function()
    local proxy = assert(server).url
    local url = proxy .. "/headers"
    vim.env.http_proxy, vim.env.no_proxy = proxy, "example.test"
    local proxied = wait(curl.fetch({ request = { url = url, method = "GET" } }))
    assert(proxied.ok, vim.inspect(proxied))
    assert.are.equal(url, proxied.body)

    vim.env.no_proxy = "127.0.0.1"
    local direct = wait(curl.fetch({ request = { url = url, method = "GET" } }))
    assert(direct.ok, vim.inspect(direct))
    assert.are.equal("first\n200", direct.body)
  end)
end)
