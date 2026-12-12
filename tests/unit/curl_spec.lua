local assert = require("luassert")
local curl = require("neoagent.transport.curl")
local util = require("neoagent.util")
local bit = require("bit")

---@param options vim.SystemOpts?
---@param stream 'stdout'|'stderr'
---@return fun(err?: string, data?: string)
local function reader(options, stream)
  local callback = assert(options)[stream]
  assert(type(callback) == "function")
  return callback
end

describe("neoagent.transport.curl", function()
  for _, method in ipairs({ "fetch", "request" }) do
    it("preserves exact " .. method .. " failure metadata and bounded diagnostics", function()
      local original_system = vim.system
      local token = string.rep("t", 8192)
      vim.system = function(command, _, on_exit)
        for index, argument in ipairs(command) do
          if argument == "--dump-header" then
            vim.fn.writefile({
              "HTTP/1.1 401 Unauthorized", "X-Codex-Turn-State: " .. token, "",
            }, (assert(command[index + 1])))
          end
        end
        assert(on_exit)({ code = 56, signal = 0, stderr = string.rep("synthetic partial transfer ", 100) })
        return { kill = function() end } --[[@as vim.SystemObj]]
      end
      local run = require("neoagent.async").run(function()
        local opts = { request = { url = "https://example.test", method = "GET" } }
        if method == "fetch" then
          return curl.fetch(opts):await()
        end
        return curl.request(opts):await()
      end)
      local settled = vim.wait(2000, function() return run:is_done() end)
      run:cancel()
      vim.system = original_system
      assert.is_true(settled)
      local result = assert(run:result())
      assert.is_false(result.ok)
      local err = assert(result.error)
      assert.are.equal("receive", err.code)
      assert.are.equal(56, rawget(err, "exit_code"))
      local response = assert(rawget(err, "response"))
      assert.are.equal(401, response.status)
      assert.are.equal(token, response.headers["x-codex-turn-state"])
      assert.is_true(#tostring(err.detail) <= util.MAX_ERROR_STRING_CHARACTERS + 3)
    end)
  end

  it("bounds stderr and reports stream read failures", function()
    local original_system = vim.system
    ---@return Neoagent.ByteStreamResult
    local function result()
      local run = curl.request({ request = { url = "http://localhost", body = "{}" } })
      assert(vim.wait(1000, function() return run:is_done() end))
      return (assert(run:result()))
    end

    vim.system = function(_, options, on_exit)
      reader(options, "stderr")(nil, string.rep("x", 70 * 1024))
      assert(on_exit)({ code = 1, signal = 0 })
      return { kill = function() end } --[[@as vim.SystemObj]]
    end
    local requested = result()
    assert.is_false(assert(requested).ok)
    assert.is_true(#tostring(assert(assert(requested).error).detail) <= util.MAX_ERROR_STRING_CHARACTERS + 3)

    vim.system = function(_, options, on_exit)
      reader(options, "stderr")("stderr read failed")
      assert(on_exit)({ code = 1, signal = 0 })
      return { kill = function() end } --[[@as vim.SystemObj]]
    end
    requested = result()
    assert.matches("stderr read failed", tostring(assert(assert(requested).error).detail))

    vim.system = function(_, options, on_exit)
      reader(options, "stdout")("stdout read failed")
      assert(on_exit)({ code = 1, signal = 0 })
      return { kill = function() end } --[[@as vim.SystemObj]]
    end
    requested = result()
    vim.system = original_system
    assert.matches("Failed reading curl stdout", assert(assert(requested).error).message)
  end)

  it("builds an argument vector without a shell", function()
    assert.are.same({
      "curl", "--disable", "--no-buffer", "--silent", "--show-error",
      "-X", "POST", "-H", "Authorization: Bearer x", "-H",
      "Content-Type: application/json", "http://localhost",
    }, curl.command({
      url = "http://localhost",
      headers = { ["Content-Type"] = "application/json", Authorization = "Bearer x" },
    }))
    local fetch_command = (function()
      local original_system = vim.system
      ---@type string[][]
      local commands = {}
      vim.system = function(command) commands[1] = command return { kill = function() end } --[[@as vim.SystemObj]] end
      local run = curl.fetch({
        request = { url = "http://localhost", method = "GET", timeout_ms = 1500 },
      })
      assert.are.equal(384, bit.band(
        assert(vim.uv.fs_stat((assert(assert(commands[1])[8])))).mode, 511))
      run:cancel()
      assert(vim.wait(1000, function() return run:is_done() end))
      vim.system = original_system
      return (assert(commands[1]))
    end)()
    assert.are.same({
      "curl", "--disable", "--silent", "--show-error", "-X", "GET", "--dump-header",
    }, vim.list_slice(fetch_command, 1, 7))
    assert.is_string(assert(fetch_command)[8])
    assert.are.same({
      "--max-time", "1.500", "--write-out", "\n%{http_code}",
      "http://localhost",
    }, vim.list_slice(fetch_command, 9))
    assert.are.same({
      "curl", "--disable", "--no-buffer", "--silent", "--show-error",
      "-X", "GET", "--max-time", "1.500", "http://localhost",
    }, curl.command({ url = "http://localhost", method = "GET", timeout_ms = 1500 }))
    assert.are.same({
      "curl", "--disable", "--no-buffer", "--silent", "--show-error", "-X", "POST",
      "-H", "Header: first", "-H", "header: second", "http://localhost",
    }, curl.command({
      url = "http://localhost",
      headers = { Header = "first", header = "second" },
    }))
  end)

  it("bounds fetched response bodies while curl is running", function()
    local original_system = vim.system
    ---@param maximum integer
    ---@param send fun(options: vim.SystemOpts, on_exit: fun(result: vim.SystemCompleted), command: string[])
    ---@return Neoagent.ByteFetchResult
    local function result(maximum, send)
      vim.system = function(command, options, on_exit)
        send((assert(options)), (assert(on_exit)), command)
        return { kill = function() end } --[[@as vim.SystemObj]]
      end
      local run = curl.fetch({ request = {
        url = "http://localhost",
        method = "GET",
        max_response_bytes = maximum,
      } })
      assert(vim.wait(1000, function() return run:is_done() end))
      return (assert(run:result()))
    end

    local fetched = result(2, function(options, on_exit, command)
      assert.are.equal(384, bit.band(
        assert(vim.uv.fs_stat((assert(command[8])))).mode, 511))
      vim.fn.writefile({
        "HTTP/1.1 200 OK",
        "Content-Type: application/json",
        "X-Request-Id: req-1",
        "",
      }, (assert(command[8])), "b")
      reader(options, "stdout")(nil, "{}\n200")
      on_exit({ code = 0, signal = 0 })
    end)
    assert.is_true(assert(fetched).ok)
    assert.are.equal("{}", assert(fetched).body)
    assert.are.equal(200, assert(fetched).status)
    assert.are.same({
      ["content-type"] = "application/json",
      ["x-request-id"] = "req-1",
    }, assert(fetched).headers)

    fetched = result(2, function(options, on_exit)
      reader(options, "stdout")(nil, "too-large\n200")
      on_exit({ code = 15, signal = 0 })
    end)
    assert.is_false(assert(fetched).ok)
    assert.matches("exceeds 2 bytes", assert(assert(fetched).error).message)

    fetched = result(2, function(options, on_exit)
      reader(options, "stdout")("read failed")
      on_exit({ code = 15, signal = 0 })
    end)
    assert.is_false(assert(fetched).ok)
    assert.matches("Failed reading curl stdout", assert(assert(fetched).error).message)

    fetched = result(-1, function() end)
    vim.system = original_system
    assert.is_false(assert(fetched).ok)
    assert.matches("max_response_bytes", assert(assert(fetched).error).message)
  end)
end)

describe("curl process boundary", function()
  local original = vim.system
  local create_temp = require("neoagent.fs").create_temp
  ---@type string[]
  local files = {}
  before_each(function()
    original, create_temp, files = vim.system, require("neoagent.fs").create_temp, {}
  end)
  after_each(function()
    vim.system, require("neoagent.fs").create_temp = original, create_temp
    for _, path in ipairs(files) do
      local retained = vim.uv.fs_stat(path)
      vim.fn.delete(path)
      assert.is_nil(retained)
    end
  end)
  ---@generic T, E
  ---@param run Neoagent.Run<T, E>
  ---@return Neoagent.RunResult<T>
  local function wait(run)
    assert(vim.wait(1000, function() return run:is_done() end))
    return (assert(run:result()))
  end
  ---@param header_lines string[]
  ---@return fun(): vim.SystemOpts?, (fun(result: vim.SystemCompleted))?, boolean?
  local function process(header_lines)
    ---@type vim.SystemOpts?, (fun(result: vim.SystemCompleted))?, boolean?
    local callbacks, completion, killed
    vim.system = function(command, opts, done)
      local flag = vim.fn.index(command, "--dump-header")
      assert(flag >= 0, "curl must collect response headers")
      local index = flag + 2
      assert(files)[#files + 1] = command[index]
      vim.fn.writefile(header_lines, (assert(command[index])), "b")
      callbacks, completion = opts, done
      return { kill = function() killed = true end } --[[@as vim.SystemObj]]
    end
    return function() return callbacks, completion, killed end
  end

  it("preserves final header blocks and streamed bytes across process completion", function()
    local state = process({ "HTTP/1.1 100 Continue", "X-Interim: gone", "",
      "HTTP/2 201 Created", "X-Request-Id: final", "" })
    local chunks = {}
    local run = curl.request({ request = { url = "https://api.test", body = "{}" },
      on_chunk = function(chunk) chunks[#chunks + 1] = chunk end })
    local callbacks, finish = state()
    assert.are.equal("{}", assert(callbacks).stdin)
    reader(callbacks, "stdout")(nil, "first\000")
    reader(callbacks, "stdout")(nil, "second")
    assert(finish)({ code = 0, signal = 0 })
    local result = wait(run)
    assert.is_true(result.ok)
    assert.are.same({ "first\000", "second" }, chunks)
    assert.are.equal("first\000second", rawget(assert(result.response), "stdout"))
    assert.are.equal(201, assert(result.response).status)
    assert.are.same({ ["x-request-id"] = "final" }, assert(result.response).headers)
  end)

  it("stops the process on consumer failure and retains parsed response metadata", function()
    local state = process({ "HTTP/2 200 OK", "X-Request-Id: failed-stream", "" })
    local run = curl.request({ request = { url = "https://api.test" },
      on_chunk = function() error(util.error("protocol", "broken event"), 0) end })
    local callbacks = state()
    reader(callbacks, "stdout")(nil, "data: broken\n\n")
    local result = wait(run)
    assert.is_false(result.ok)
    assert.are.equal("protocol", assert(result.error).kind)
    assert.are.equal("broken event", assert(result.error).message)
    local response = assert(rawget(assert(result.error), "response")) --[[@as Neoagent.HttpMetadata]]
    assert.are.equal("failed-stream", response.headers["x-request-id"])
    local _, _, killed = state()
    assert.is_true(killed)
  end)

  it("sends fetched bodies on stdin and rejects missing status output", function()
    local state = process({})
    local run = curl.fetch({ request = { url = "https://api.test", body = "private body" } })
    local callbacks, finish = state()
    assert.are.equal("private body", assert(callbacks).stdin)
    assert(finish)({ code = 0, signal = 0, stdout = "body without a status suffix" })
    local result = wait(run)
    assert.is_false(result.ok)
    assert.are.equal("protocol", assert(result.error).kind)
    assert.matches("missing an HTTP status", assert(result.error).message)
  end)

  it("keeps private fetch inputs out of process arguments and diagnostics", function()
    local url = "https://example.test/poll?token=synthetic-device&code_verifier=synthetic-verifier"
    local authorization = "Bearer synthetic-access"
    local body = [[{"name":"quote\" and backslash\\"}]]
    ---@type {args: string[], input: string?}?
    local invocation
    vim.system = function(command, opts, done)
      local input = assert(opts).stdin
      invocation = { args = command, input = type(input) == "string" and input or nil }
      local flag = vim.fn.index(command, "--dump-header")
      assert(flag >= 0)
      files[#files + 1] = assert(command[flag + 2])
      assert(done)({ code = 3, signal = 0, stderr = "curl could not parse " .. url })
      return { kill = function() end } --[[@as vim.SystemObj]]
    end
    local result = wait(curl.fetch({ request = {
      url = url, headers = { Authorization = authorization }, body = body, private_input = true,
    } }))
    assert.is_false(result.ok)
    local called = assert(invocation)
    local argv = table.concat(called.args, "\n")
    assert.is_nil((argv:find("synthetic", 1, true)))
    assert.matches("--config\n-", argv, 1, true)
    local input = assert(called.input)
    assert.matches(url, input, 1, true)
    assert.matches(authorization, input, 1, true)
    assert.matches([[data-raw = "{\"name\":\"quote\\\" and backslash\\\\\"}"]], input, 1, true)
    assert.are.equal(3, rawget(assert(result.error), "exit_code"))
    assert.is_nil((vim.inspect(result.error):find("synthetic", 1, true)))
  end)

  it("keeps private streaming curl diagnostics from including request inputs", function()
    local state = process({})
    local run = curl.request({
      request = { url = "https://example.test/poll?token=synthetic-device", private_input = true },
    })
    local callbacks, finish = state()
    reader(callbacks, "stderr")(nil, "internal curl error: synthetic-device")
    assert(finish)({ code = 3, signal = 0 })
    local result = wait(run)
    assert.is_false(result.ok)
    assert.are.equal(3, rawget(assert(result.error), "exit_code"))
    assert.is_nil((vim.inspect(result.error):find("synthetic-device", 1, true)))
  end)

  it("rejects private payloads that curl cannot encode as text", function()
    local launched = false
    vim.system = function()
      launched = true
      error("unexpected process")
    end
    local result = wait(curl.fetch({
      request = { url = "https://example.test", body = "binary\000example", private_input = true },
    }))
    assert.is_false(result.ok)
    assert.matches("require text without NUL bytes", assert(result.error).message, 1, true)
    assert.is_false(launched)
  end)

  it("reports private header file allocation failures before starting a process", function()
    require("neoagent.fs").create_temp = function() return nil, "disk full" end
    vim.system = function() error("process started without private header storage") end
    local result = wait(curl.request({ request = { url = "https://api.test" } }))
    assert.is_false(result.ok)
    assert.matches("Failed to create curl header file", assert(result.error).message)
    assert.are.equal("disk full", assert(result.error).detail)
  end)

  it("kills active fetches after bounded reader failures", function()
    for _, failure in ipairs({ "read", "oversized" }) do
      local state = process({ "HTTP/2 200 OK", "" })
      local run = curl.fetch({ request = {
        url = "https://api.test",
        max_response_bytes = 2,
      } })
      local callbacks = state()
      if failure == "read" then
        reader(callbacks, "stdout")("read failed")
      else
        reader(callbacks, "stdout")(nil, "too large")
      end
      local result = wait(run)
      assert.is_false(result.ok)
      local _, _, killed = state()
      assert.is_true(killed)
    end
  end)

  it("contains process startup failures and cancellation", function()
    vim.system = function() error("process startup failed") end
    local fetch_result = wait(curl.fetch({ request = { url = "https://api.test" } }))
    assert.is_false(fetch_result.ok)
    assert.matches("Failed to start curl", assert(fetch_result.error).message)
    local request_result = wait(curl.request({ request = { url = "https://api.test" } }))
    assert.is_false(request_result.ok)
    assert.matches("Failed to start curl", assert(request_result.error).message)

    local killed = false
    vim.system = function()
      return { kill = function() killed = true end } --[[@as vim.SystemObj]]
    end
    local run = curl.request({ request = { url = "https://api.test" } })
    run:cancel()
    assert.are.equal("cancelled", assert(wait(run).error).kind)
    assert.is_true(killed)
  end)

  it("rejects successful processes when their response header file disappears", function()
    local request_state = process({ "HTTP/2 200 OK", "X-Test: value", "" })
    local request_run = curl.request({ request = { url = "https://api.test" } })
    local _, request_finish = request_state()
    assert(vim.uv.fs_unlink(assert(files[#files])))
    assert(request_finish)({ code = 0, signal = 0 })
    local request_result = wait(request_run)
    assert.is_false(request_result.ok)
    assert.matches("Failed reading curl response headers", assert(request_result.error).message)
    files[#files] = nil

    local fetch_state = process({ "HTTP/2 200 OK", "X-Test: value", "" })
    local fetch_run = curl.fetch({ request = { url = "https://api.test" } })
    local _, fetch_finish = fetch_state()
    assert(vim.uv.fs_unlink(assert(files[#files])))
    assert(fetch_finish)({ code = 0, signal = 0, stdout = "{}\n200" })
    local fetch_result = wait(fetch_run)
    assert.is_false(fetch_result.ok)
    assert.matches("Failed reading curl response headers", assert(fetch_result.error).message)
    files[#files] = nil
  end)
end)
