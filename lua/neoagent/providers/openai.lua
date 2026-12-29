local async = require("neoagent.async")
local client_module = require("neoagent.providers.openai.client")
local provider_http = require("neoagent.providers.http")
local organization = require("neoagent.providers.organization")

local M = {}
local DEFAULT_BASE_URL = "https://api.openai.com/v1"

---@param provider Neoagent.ProviderServiceConfig
---@param resources Neoagent.ProviderServiceResources
---@return Neoagent.OpenAIClient
local function client(provider, resources)
  local service_opts = provider_http.service_options(provider.service_opts, "openai")
  return client_module.new({
    base_url = (provider.base_url or DEFAULT_BASE_URL):gsub("/+$", ""),
    transport = resources.transport,
    timeout_ms = service_opts.timeout_ms,
    max_response_bytes = service_opts.max_response_bytes,
    ambient_api_key = resources.ambient_api_key,
    now = resources.now,
  })
end

---@param ctx Neoagent.CatalogDiscoveryContext<Neoagent.ProviderServiceConfig>
---@return Neoagent.Run<Neoagent.CatalogDiscoveryResult<Neoagent.DiscoveredModel>, nil>
function M.discover_models(ctx)
  local selected = client(ctx.provider, {
    transport = ctx.transport,
    ambient_api_key = ctx.resolve_api_key,
  })
  return async.run(function()
    local result = selected:models({ resolve_auth = ctx.resolve_auth }):await()
    if result.ok == false then
      error(result.error, 0)
    end
    local models = {}
    for _, id in ipairs(result.models) do
      models[#models + 1] = { id = id }
    end
    return { ok = true, models = models }
  end, { error_kind = "provider" })
end

local grouped = organization.grouped

---@param opts? Neoagent.ProviderServiceConfig
---@param resources? Neoagent.ProviderServiceResources
---@return Neoagent.ProviderService
function M.new(opts, resources)
  opts = opts or {}
  resources = resources or {}
  local base_url = (opts.base_url or DEFAULT_BASE_URL):gsub("/+$", "")
  local selected = client(opts, resources)
  return organization.new({
    id = resources.provider_id or "openai",
    name = "OpenAI",
    endpoint = base_url,
    report = resources.report,
    load = function(ctx)
      local result = selected:organization(ctx):await()
      if result.ok == false then
        return nil, result.error
      end
      return {
        costs = result.costs,
        usage = {
          type = "list",
          title = "30-day completion usage",
          items = {
            { label = "Requests", detail = grouped(result.usage.requests) },
            { label = "Input tokens", detail = grouped(result.usage.input_tokens) },
            { label = "Cached input", detail = grouped(result.usage.cached_input_tokens) },
            { label = "Output tokens", detail = grouped(result.usage.output_tokens) },
          },
        },
      }
    end,
  })
end

return M
