local identities = require("neoagent.tools.identities")
local schema = require("neoagent.api.tool_schema")
local truncate = require("neoagent.tools.truncate")
local util = require("neoagent.util")
local search = require("neoagent.web_search")
local M = {}

local MAX_QUERY_CHARS = 128
local MAX_COUNT = 50

-- A Toolset can copy or rename a Tool. Its backend belongs to the original
-- implementation, independently of its public name or rendering metadata.
---@type table<function, string>
local backends = setmetatable({}, { __mode = "k" })

---@generic C
---@param tool Neoagent.Tool<C>
---@return string?
function M.backend(tool)
  return backends[tool.execute]
end

---@param value unknown
---@return TypeGuard<integer>
local function valid_count(value)
  return type(value) == "number" and value % 1 == 0 and value >= 1 and value <= MAX_COUNT
end

-- Admission and execution must agree on the effective request, including
-- defaults that an executor may have filled in explicitly.
---@param arguments Neoagent.JsonObject
---@return Neoagent.WebSearchRequest
function M.request(arguments)
  local query = arguments.query
  if not search.valid_text(query) or vim.fn.strchars(query) > MAX_QUERY_CHARS or not search.has_text(query) then
    error(
      util.error(
        "tool",
        "query must contain 1–" .. MAX_QUERY_CHARS .. " Unicode characters and cannot be blank or contain NUL"
      ),
      0
    )
  end
  local count = arguments.count or 10
  if not valid_count(count) then
    error(util.error("tool", "count must be between 1 and " .. MAX_COUNT), 0)
  end
  return { query = query, count = count, include_content = arguments.include_content == true }
end

---@class Neoagent.WebSearchToolEnvironment
---@field web_search? Neoagent.WebSearch

---@class Neoagent.WebSearchSource: Neoagent.JsonObject
---@field title string
---@field url string

---@class Neoagent.ToolWebSearchPresentation
---@field kind 'web_search'
---@field backend? string
---@field query string
---@field sources? Neoagent.WebSearchSource[]
---@field truncated? boolean

---@param value string
---@return string
local function preview_text(value)
  return (truncate.line((value:gsub("[%c%s]+", " ")), 512))
end

---@param entry Neoagent.WebSearchEntry
---@return Neoagent.WebSearchSource
local function preview(entry)
  return { title = preview_text(entry.title), url = preview_text(entry.url) }
end

---@param body string
---@param result Neoagent.WebSearchSuccess
---@return string, Neoagent.WebSearchSource[]?, boolean
local function format_answer(body, result)
  local bytes, lines = truncate.MAX_BYTES, truncate.MAX_LINES
  local citations, sources = {}, {}
  for _, entry in ipairs(result.results) do
    local source = preview(entry)
    if not result.append_sources then
      sources[#sources + 1] = source
    else
      local title = entry.title ~= entry.url and source.title ~= "" and source.title .. "\n" or ""
      local citation = "\n\n" .. (#sources + 1) .. ". " .. title .. entry.url
      -- Only the first citation can displace answer text, up to half the budget.
      local reserve = #sources == 0 and math.min(#body, bytes / 2) or #body
      if bytes - #citation >= reserve then
        citations[#citations + 1] = citation
        sources[#sources + 1] = source
        bytes = bytes - #citation
        lines = lines - (title == "" and 2 or 3)
      end
    end
  end
  local clipped = #body > bytes
  local summary = truncate.head(clipped and search.answer_prefix(body, bytes) or body, { max_lines = lines })
  local output = summary.content .. table.concat(citations)
  return output, #sources > 0 and sources or nil, clipped or summary.truncated or #sources < #result.results
end

---@param query string
---@param result Neoagent.WebSearchSuccess
---@return string, Neoagent.WebSearchSource[]?, boolean
local function format_output(query, result)
  local heading = "Search results for: " .. query
  if result.text then
    return format_answer(heading .. "\n\n" .. result.text, result)
  end

  local parts, sources = { heading }, {}
  for index, entry in ipairs(result.results) do
    sources[index] = preview(entry)
    parts[#parts + 1] = index
      .. ". "
      .. (entry.title ~= entry.url and entry.title .. "\n" or "")
      .. entry.url
      .. (entry.published_at and "\nPublished: " .. entry.published_at or "")
      .. (entry.summary ~= "" and "\n" .. entry.summary or "")
      .. (entry.content and "\n\n" .. entry.content or "")
  end
  if #sources == 0 then
    parts[#parts + 1] = "No results found."
  end
  local output = truncate.head(table.concat(parts, "\n\n"))
  return output.content, sources, output.truncated
end

---@param opts? Neoagent.ToolPresentationOptions
---@param backend? string
---@return Neoagent.ToolWebSearchPresentation?
local function presentation(opts, backend)
  if type(opts) ~= "table" then
    return nil
  end
  local args = type(opts.arguments) == "table" and opts.arguments or {}
  local details = opts.result and opts.result.details
  ---@type Neoagent.ToolWebSearchPresentation
  local value = {
    kind = "web_search",
    backend = backend,
    query = type(args.query) == "string" and preview_text(args.query) or "…",
  }
  if type(details) ~= "table" then
    return value
  end
  if type(details.backend_name) == "string" then
    value.backend = preview_text(details.backend_name)
  end
  if type(details.query) == "string" then
    value.query = preview_text(details.query)
  end
  local sources = details.sources
  if type(sources) ~= "table" or not util.is_list(sources) then
    return value
  end
  local previews = {}
  for _, source in ipairs(sources) do
    if type(source) ~= "table" or type(source.title) ~= "string" or type(source.url) ~= "string" then
      return value
    end
    previews[#previews + 1] = { title = preview_text(source.title), url = preview_text(source.url) }
  end
  value.sources = previews
  value.truncated = details.truncated == true
  return value
end

---@param opts? Neoagent.WebSearchOptions
---@return Neoagent.Tool<Neoagent.WebSearchToolEnvironment>
function M.new(opts)
  if opts == nil then
    opts = {}
  end
  search.validate_options(opts)
  local backend = opts.backend or "auto"
  local backend_name = backend ~= "auto" and search.definition(backend).name or nil
  ---@type Neoagent.ToolSchema
  local input = {
    type = "object",
    properties = {
      query = {
        type = "string",
        description = "Search query, 1–"
          .. MAX_QUERY_CHARS
          .. " characters. Use the backend's search syntax to narrow results.",
      },
      count = {
        type = "integer",
        description = "Maximum sources to list or preview, 1–"
          .. MAX_COUNT
          .. ". Defaults to 10. Provider answers may contain additional links.",
      },
      include_content = {
        type = "boolean",
        description = "With DeepSeek, include available page content in addition to summaries. Defaults to false.",
      },
    },
    required = { "query" },
    additionalProperties = false,
  }
  ---@type Neoagent.Tool<Neoagent.WebSearchToolEnvironment>
  local tool = {
    name = "web_search",
    description = "Search the public web"
      .. (backend_name and " using " .. backend_name or "")
      .. ". Returns source URLs and summaries; cite the source URLs when using results.",
    prompt_snippet = "Search the web for current information",
    input_schema = input,
    render = function(options)
      return presentation(options, backend_name)
    end,
    execute = function(arguments, ctx)
      local valid, message = schema.validate(input, arguments)
      assert(valid, message)
      local request = M.request(arguments)
      local execute = ctx.context and ctx.context.web_search
      assert(execute, "web_search requires the composed search capability")
      local run, selected = execute(request)
      local result = run:await()
      if result.ok == false then
        if result.usage then
          return {
            isError = true,
            content = { { type = "text", text = result.error.message } },
            usage = result.usage,
          }
        end
        error(result.error, 0)
      end
      local content, sources, truncated = format_output(request.query, result)
      if truncated then
        content = content .. "\n\n[Search output truncated; narrow the query or request fewer results.]"
      end
      return {
        content = { { type = "text", text = content } },
        usage = result.usage,
        details = {
          backend = selected,
          backend_name = search.definition(selected).name,
          query = request.query,
          result_count = sources and #sources or nil,
          sources = sources,
          truncated = truncated,
        },
      }
    end,
  }
  backends[tool.execute] = backend
  return identities.bind_parent(tool)
end

return M
