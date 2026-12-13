local access = require("neoagent.web_search.access")
local async = require("neoagent.async")
local auth_headers = require("neoagent.providers.auth_headers")
local http = require("neoagent.providers.http")
local provider_service = require("neoagent.provider_service")
local request_context = require("neoagent.api.request_context")
local search = require("neoagent.web_search")
local util = require("neoagent.util")
local M = {}

---@param backend Neoagent.WebSearchBackendDefinition
---@param runtime Neoagent.ProviderRuntime
local function client(backend, runtime)
  local settings = http.service_options(runtime.definition.service_opts, runtime.id)
  local transport = runtime.transport
  if transport then
    transport = request_context.bind_transport(transport, { provider = runtime.id, origin = "web-search" })
  end
  return http.new({
    name = backend.name,
    base_url = backend.base_url(runtime.definition.base_url),
    transport = transport,
    private_input = true,
    timeout_ms = settings.timeout_ms or 30000,
    max_response_bytes = settings.max_response_bytes or 2 * 1024 * 1024,
    status_message = backend.status_message,
  })
end

---@param auth Neoagent.AuthManager
---@param runtimes Neoagent.ProviderRuntimes
---@param session_id string
---@return fun(id: string, request: Neoagent.WebSearchRequest, binding?: Neoagent.SearchAccess): Neoagent.Run<Neoagent.WebSearchResult, nil>
function M.new(auth, runtimes, session_id)
  return function(id, request, binding)
    local backend = search.definition(id)
    ---@type Neoagent.ProviderUseLease?
    local lease
    return async.run(function()
      local runtime = runtimes[backend.provider]
      if not runtime then
        error(util.error("provider", "The " .. backend.name .. " provider must be configured for web search"), 0)
      end
      local grant = id ~= "deepseek" and access.require_grant(runtime.id, binding) or nil
      local acquired, err = provider_service.acquire_use(runtime.service)
      if not acquired then
        error(err, 0)
      end
      lease = acquired
      local resolved = auth_headers
        .resolve({
          resolve_auth = function()
            return provider_service.resolve_auth({ method = runtime.definition.auth, manager = auth, optional = true })
          end,
        }, {
          name = backend.name,
          environment = backend.environment,
          ambient_api_key = function()
            return runtime.credentials:ambient_api_key()
          end,
          missing_message = backend.missing_message,
        })
        :await()
      if resolved.ok == false then
        error(resolved.error, 0)
      end
      local headers = grant and access.authorize(runtime.id, grant, resolved.headers) or resolved.headers
      local body = backend.body(request, grant and grant.model, session_id)
      local fetched = client(backend, runtime):post(backend.path, "web search", body, headers):await()
      if fetched.ok == false then
        error(fetched.error, 0)
      end
      return backend.results(fetched.value, request)
    end, {
      error_kind = "provider",
      on_done = function()
        if lease then
          lease:release()
        end
      end,
    })
  end
end

return M
