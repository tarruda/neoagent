local async = require("neoagent.async")
local client_module = require("neoagent.providers.anthropic.client")
local provider_http = require("neoagent.providers.http")
local organization = require("neoagent.providers.organization")
local util = require("neoagent.util")

local M = {}
local DEFAULT_BASE_URL = "https://api.anthropic.com/v1"

---@param provider Neoagent.ProviderServiceConfig
---@param resources Neoagent.ProviderServiceResources
---@return Neoagent.AnthropicClient
local function client(provider, resources)
  local service_opts = provider_http.service_options(provider.service_opts, "anthropic")
  return client_module.new({
    name = "Anthropic API",
    environment = "ANTHROPIC_API_KEY",
    base_url = (provider.base_url or DEFAULT_BASE_URL):gsub("/+$", ""),
    transport = resources.transport,
    timeout_ms = service_opts.timeout_ms,
    max_response_bytes = service_opts.max_response_bytes,
    ambient_api_key = resources.ambient_api_key,
    ambient_headers = function(key)
      return { ["x-api-key"] = key }
    end,
    now = resources.now,
  })
end

---@param ctx Neoagent.CatalogDiscoveryContext<Neoagent.ProviderServiceConfig>
---@return Neoagent.Run<Neoagent.CatalogDiscoveryResult<Neoagent.AnthropicCatalogModel>, nil>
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
    return { ok = true, models = util.copy(result.models) }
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
    id = resources.provider_id or "anthropic",
    name = "Anthropic",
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
          title = "30-day token usage",
          items = {
            { label = "Uncached input", detail = grouped(result.usage.uncached_input_tokens) },
            { label = "Cache reads", detail = grouped(result.usage.cache_read_input_tokens) },
            { label = "Cache writes", detail = grouped(result.usage.cache_creation_input_tokens) },
            { label = "Output", detail = grouped(result.usage.output_tokens) },
          },
        },
      }
    end,
  })
end

return M
