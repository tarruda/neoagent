local access = require("neoagent.web_search.access")
local search = require("neoagent.web_search")
local util = require("neoagent.util")

---@param value Neoagent.JsonObject|Neoagent.JsonArray
---@param request Neoagent.WebSearchRequest
---@return Neoagent.WebSearchSuccess
local function results(value, request)
  local items = value.results
  local output = value.output
  if not search.valid_text(output) or items ~= nil and items ~= vim.NIL and not util.is_list(items) then
    error(util.error("provider", "Codex returned invalid web search results"), 0)
  end
  local sources = search.sources(request.count)
  if type(items) == "table" then
    for _, item in ipairs(items) do
      if type(item) == "table" and item.type == "text_result" then
        sources.add(item.url, item.title, item.snippet)
      end
    end
  end
  -- Codex provides the complete tool output. Structured hits are for previews
  -- and supply the fallback when there is no answer.
  return { ok = true, results = sources.entries, text = search.has_text(output) and output or nil }
end

---@type Neoagent.WebSearchBackendDefinition
local backend = {
  name = "Codex",
  provider = "openai-codex",
  base_url = access.codex_url,
  path = "/alpha/search",
  missing_message = "Log in to the openai-codex provider to use web search",
  body = function(request, model, session_id)
    return {
      id = session_id,
      model = model,
      commands = { search_query = { { q = request.query } } },
      settings = { allowed_callers = { "direct" }, external_web_access = true },
      max_output_tokens = 4096,
    }
  end,
  results = results,
}
return backend
