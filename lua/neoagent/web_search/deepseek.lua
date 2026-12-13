local search = require("neoagent.web_search")
local util = require("neoagent.util")

---@param value Neoagent.JsonValue
---@param request Neoagent.WebSearchRequest
---@return Neoagent.WebSearchSuccess
local function results(value, request)
  if
    type(value) ~= "table"
    or type(value.results) ~= "table"
    or not util.is_list(value.results)
    or #value.results > request.count
  then
    error(util.error("provider", "DeepSeek returned invalid search results"), 0)
  end
  ---@type Neoagent.WebSearchEntry[]
  local entries = {}
  for _, entry in ipairs(value.results) do
    if
      type(entry) ~= "table"
      or not search.valid_text(entry.title)
      or not search.source_url(entry.url)
      or not search.valid_text(entry.summary)
      or not search.valid_text(entry.snippet)
      or not search.valid_text(entry.content)
      or entry.date ~= nil and entry.date ~= vim.NIL and not search.valid_text(entry.date)
    then
      error(util.error("provider", "DeepSeek returned an invalid search result"), 0)
    end
    entries[#entries + 1] = {
      title = entry.title,
      url = entry.url,
      summary = entry.summary ~= "" and entry.summary or entry.snippet,
      content = request.include_content and entry.content ~= "" and entry.content or nil,
      published_at = type(entry.date) == "string" and entry.date or nil,
    }
  end
  return { ok = true, results = entries }
end

---@type Neoagent.WebSearchBackendDefinition
local backend = {
  name = "DeepSeek",
  provider = "deepseek",
  base_url = function(base)
    -- Search uses the API root even for Anthropic-compatible inference.
    local root = (base or "https://api.deepseek.com"):gsub("/+$", "")
    return (root:gsub("/v1$", ""):gsub("/anthropic$", ""))
  end,
  path = "/v1/tools/search",
  environment = "DEEPSEEK_API_KEY",
  missing_message = "Log in to the DeepSeek provider or set DEEPSEEK_API_KEY to use web search",
  status_message = function(status)
    if status == 401 then
      return "DeepSeek web search requires a valid API key"
    elseif status == 402 then
      return "DeepSeek account balance is exhausted"
    elseif status == 429 then
      return "DeepSeek web search was rate limited; retry later"
    end
  end,
  body = function(request)
    return { query = request.query, count = request.count, need_content = request.include_content }
  end,
  results = results,
}
return backend
