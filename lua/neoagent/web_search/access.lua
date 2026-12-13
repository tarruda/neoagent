local util = require("neoagent.util")
local M = { openai_url = "https://api.openai.com/v1" }

local openai_paths = {
  ["openai-completions"] = "/chat/completions",
  ["openai-responses"] = "/responses",
}

---@type table<string, table<string, string>>
local fields = {
  openai = {
    authorization = "Authorization",
    ["openai-organization"] = "OpenAI-Organization",
    ["openai-project"] = "OpenAI-Project",
  },
  ["openai-codex"] = {
    authorization = "Authorization",
    ["chatgpt-account-id"] = "chatgpt-account-id",
    originator = "originator",
    ["user-agent"] = "User-Agent",
    ["openai-beta"] = "OpenAI-Beta",
  },
}

---@class Neoagent.SearchGrant
---@field ok true
---@field model string
---@field authorization_hash string
---@field headers table<string, string>

---@alias Neoagent.SearchAccess Neoagent.SearchGrant|Neoagent.AsyncFailure

---@param base? string
---@return string
function M.codex_url(base)
  return require("neoagent.api.openai_codex_responses").base_url(base or "https://chatgpt.com/backend-api")
end

---@param id string
---@param field string
---@return Neoagent.AsyncFailure
local function mismatch(id, field)
  local name = id == "openai" and "OpenAI" or "Codex"
  local guidance = id == "openai"
      and field == "endpoint or HTTP authority"
      and "Use " .. M.openai_url .. " on the openai provider without an HTTP authority override."
    or "Configure the model and credentials on the " .. id .. " provider."
  return {
    ok = false,
    error = util.error("provider", name .. " web search cannot match the inference " .. field .. ". " .. guidance),
  }
end

---@param id string
---@param headers? table<string, unknown>
---@param inference boolean
---@return table<string, string>?, string?
local function select_headers(id, headers, inference)
  local selected = {}
  local names = assert(fields[id])
  for name, value in pairs(headers or {}) do
    local key = type(name) == "string" and name:lower()
    if inference and (not key or not name:match("^[%w!#$%%&'*+.^_`|~%-]+$") or key == "host") then
      return nil, "endpoint or HTTP authority"
    end
    local field = key and names[key]
    if field then
      if selected[field] or type(value) ~= "string" or value == "" or value:find("[%c]") then
        return nil, "credential or billing scope"
      end
      selected[field] = value
    elseif inference then
      -- Curl serializes numeric and boolean header values as ordinary text.
      local kind = type(value)
      if kind ~= "number" and kind ~= "boolean" and (kind ~= "string" or value:find("[\r\n%z]")) then
        return nil, "endpoint or HTTP authority"
      end
    end
  end
  return selected
end

-- Only the credential fingerprint and the fields needed by this search API
-- survive inference. Never capture the plan, the credential, or its messages.
---@param model_id string
---@param route? Neoagent.InferenceRoute
---@param runtime Neoagent.ProviderRuntime
---@return Neoagent.SearchAccess
function M.bind(model_id, route, runtime)
  local id = runtime.id
  if not route or route.provider ~= id then
    return mismatch(id, "endpoint or HTTP authority")
  end
  local base = runtime.definition.base_url
  local expected
  if id == "openai" then
    local path = openai_paths[route.api]
    if path and (base or M.openai_url):gsub("/+$", "") == M.openai_url then
      expected = M.openai_url .. path
    end
  elseif route.api == "openai-codex-responses" then
    expected = M.codex_url(base) .. "/responses"
  end
  if not expected or route.url ~= expected then
    return mismatch(id, "endpoint or HTTP authority")
  end
  if route.model ~= model_id then
    return mismatch(id, "model")
  end
  local headers, field = select_headers(id, route.headers, true)
  local authorization = headers and headers.Authorization
  if not headers or not authorization then
    return mismatch(id, field or "credential or billing scope")
  end
  if id == "openai-codex" and not headers["chatgpt-account-id"] then
    return mismatch(id, "ChatGPT account")
  end
  headers.Authorization = nil
  return { ok = true, model = model_id, authorization_hash = vim.fn.sha256(authorization), headers = headers }
end

---@param id string
---@param access? Neoagent.SearchAccess
---@return Neoagent.SearchGrant
function M.require_grant(id, access)
  if not access then
    error(util.error("provider", "Web search requires a Model from the " .. id .. " provider"), 0)
  end
  if access.ok == false then
    error(access.error, 0)
  end
  return access
end

---@param id string
---@param grant Neoagent.SearchGrant
---@param fresh table<string, unknown>
---@return table<string, unknown>
function M.authorize(id, grant, fresh)
  local headers = select_headers(id, fresh, false)
  local authorization = headers and headers.Authorization
  if not headers or not authorization or vim.fn.sha256(authorization) ~= grant.authorization_hash then
    error(mismatch(id, "credential or billing scope").error, 0)
  end
  if id == "openai-codex" and headers["chatgpt-account-id"] ~= grant.headers["chatgpt-account-id"] then
    error(mismatch(id, "ChatGPT account").error, 0)
  end
  local verified = util.shallow_copy(grant.headers)
  verified.Authorization = authorization
  return verified
end

return M
