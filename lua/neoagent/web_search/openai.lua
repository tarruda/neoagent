local access = require("neoagent.web_search.access")
local decoder = require("neoagent.api.openai_responses.decoder")
local search = require("neoagent.web_search")
local util = require("neoagent.util")

local invalid = "OpenAI returned invalid or incomplete web search output"

---@param value Neoagent.JsonObject|Neoagent.JsonArray
---@return Neoagent.JsonArray?, boolean
local function answer(value)
  local output = value.output
  if value.status ~= "completed" or type(output) ~= "table" or not util.is_list(output) then
    return nil, false
  end
  local searched, message = false, nil
  for _, item in ipairs(output) do
    if type(item) == "table" and item.type == "web_search_call" then
      searched = item.status == "completed"
      -- A message before the last search cannot report its findings.
      message = nil
    elseif
      type(item) == "table"
      and item.type == "message"
      and item.role == "assistant"
      and (item.phase == "final_answer" or item.phase == nil or item.phase == vim.NIL)
    then
      message = item
    end
  end
  if
    not message
    or message.status ~= nil and message.status ~= "completed"
    or type(message.content) ~= "table"
    or not util.is_list(message.content)
  then
    return nil, false
  end
  return message.content, searched
end

---@param value Neoagent.JsonObject|Neoagent.JsonArray
---@param request Neoagent.WebSearchRequest
---@return Neoagent.WebSearchResult
local function results(value, request)
  -- Responses can report billable tokens even when it cannot produce an answer.
  local usage = type(value.usage) == "table" and decoder.usage_from(value.usage) or nil
  ---@param message string
  ---@return Neoagent.WebSearchFailure
  local function failure(message)
    return { ok = false, error = util.error("provider", message), usage = usage }
  end
  local content, searched = answer(value)
  if not content then
    return failure(invalid)
  end
  local sources = search.sources(request.count)
  local text = {}
  for _, part in ipairs(content) do
    if type(part) == "table" and part.type == "refusal" then
      return failure("OpenAI declined the web search")
    elseif type(part) == "table" and part.type == "output_text" then
      if not search.valid_text(part.text) then
        return failure(invalid)
      end
      -- Citation spans can include words essential to a claim. Annotations
      -- supply sources, never edits to the answer.
      text[#text + 1] = part.text
      for _, citation in ipairs(type(part.annotations) == "table" and part.annotations or {}) do
        if type(citation) == "table" and citation.type == "url_citation" then
          sources.add(citation.url, citation.title)
        end
      end
    end
  end
  local summary = table.concat(text, "\n\n")
  if not searched or not search.has_text(summary) then
    return failure(invalid)
  end
  return {
    ok = true,
    results = sources.entries,
    text = summary,
    append_sources = true,
    usage = usage,
  }
end

---@type Neoagent.WebSearchBackendDefinition
local backend = {
  name = "OpenAI",
  provider = "openai",
  base_url = function()
    return access.openai_url
  end,
  path = "/responses",
  environment = "OPENAI_API_KEY",
  missing_message = "Log in to the OpenAI provider or set OPENAI_API_KEY to use web search",
  body = function(request, model)
    return {
      model = model,
      input = request.query,
      instructions = "Search the web for the input query. Summarize with URL citations. Maximum distinct sources: "
        .. request.count
        .. ".",
      tools = { { type = "web_search" } },
      tool_choice = { type = "web_search" },
      max_tool_calls = 3,
      max_output_tokens = 4096,
      store = false,
    }
  end,
  results = results,
}
return backend
