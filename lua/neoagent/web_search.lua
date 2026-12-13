local util = require("neoagent.util")
local M = {}

---@class Neoagent.WebSearchOptions
---@field backend? string Defaults to auto.

---@class Neoagent.WebSearchRequest
---@field query string
---@field count integer
---@field include_content boolean

---@class Neoagent.WebSearchEntry
---@field title string
---@field url string
---@field summary string
---@field content? string
---@field published_at? string

---@class Neoagent.WebSearchSuccess
---@field ok true
---@field results Neoagent.WebSearchEntry[]
---@field text? string Provider answer, independent of the structured source list.
---@field append_sources? boolean Include separate citations after the answer.
---@field usage? Neoagent.Usage

---@class Neoagent.WebSearchFailure: Neoagent.AsyncFailure
---@field usage? Neoagent.Usage

---@alias Neoagent.WebSearchResult Neoagent.WebSearchSuccess|Neoagent.WebSearchFailure
---@alias Neoagent.WebSearch fun(request: Neoagent.WebSearchRequest): Neoagent.Run<Neoagent.WebSearchResult, nil>, string

---@class Neoagent.WebSearchBackendDefinition
---@field name string
---@field provider string
---@field base_url fun(base?: string): string
---@field path string
---@field environment? string
---@field missing_message string
---@field status_message? fun(status: number): string?
---@field body fun(request: Neoagent.WebSearchRequest, model: string?, session_id: string): Neoagent.JsonObject
---@field results fun(value: Neoagent.JsonObject|Neoagent.JsonArray, request: Neoagent.WebSearchRequest): Neoagent.WebSearchResult

local backends = {
  codex = "neoagent.web_search.codex",
  deepseek = "neoagent.web_search.deepseek",
  openai = "neoagent.web_search.openai",
}

---@param id string
---@return Neoagent.WebSearchBackendDefinition
function M.definition(id)
  local module = backends[id]
  assert(module, "Unknown web search backend: " .. tostring(id))
  return require(module)
end

---@param options Neoagent.WebSearchOptions
function M.validate_options(options)
  assert(
    type(options) == "table" and (next(options) == nil or not util.is_list(options)),
    "web_search must be false or an options object"
  )
  for key in pairs(options) do
    assert(key == "backend", "unsupported web_search setting: " .. tostring(key))
  end
  assert(
    options.backend == nil or type(options.backend) == "string" and options.backend ~= "",
    "web_search.backend must be a non-empty string"
  )
  if options.backend and options.backend ~= "auto" then
    M.definition(options.backend)
  end
end

---@param value unknown
---@return TypeGuard<string>
function M.valid_text(value)
  -- Vim string functions treat Lua strings containing NUL as Blobs.
  return type(value) == "string" and not value:find("%z") and util.is_valid_utf8(value)
end

-- Match the first character outside Unicode White_Space. Trimming a long
-- run of internal spaces with Lua's unanchored %s+$ takes quadratic time.
local whitespace = [[\u0009-\u000d \u0085\u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]]
local non_space = vim.regex("[^" .. whitespace .. "]")
local space = vim.regex("[" .. whitespace .. "]")
local last_word = vim.regex("[" .. whitespace .. "]\\zs[^" .. whitespace .. "]*$")
local http = "[Hh][Tt][Tt][Pp][Ss]?://"

---@param text string
---@return boolean
function M.has_text(text)
  return non_space:match_str(text) ~= nil
end

---@param text string
---@param limit integer
---@return string
function M.answer_prefix(text, limit)
  local prefix = text:sub(1, limit + vim.str_utf_start(text, limit + 1))
  local boundary = last_word:match_str(prefix)
  -- Keep complete words and links, but allow a character break when a
  -- writing system without spaces would lose most of the answer.
  if boundary and (boundary >= limit / 2 or prefix:find(http, boundary + 1)) then
    return prefix:sub(1, boundary)
  end
  return prefix
end

---@param value unknown
---@return TypeGuard<string>
function M.source_url(value)
  if not M.valid_text(value) or value:find("%c") or space:match_str(value) then
    return false
  end
  local authority = value:match("^" .. http .. "([^/?#]+)")
  if not authority then
    return false
  end
  local host, port = authority:match("^(.*):(%d+)$")
  if port and tonumber(port) > 65535 then
    return false
  end
  host = host or authority
  local literal = host:match("^%[([%x:.]+)%]$")
  if literal then
    -- Numeric-only parsing checks bracketed IPv6 without resolving any name.
    return vim.uv.getaddrinfo(literal, "0", { family = "inet6", numerichost = true }) ~= nil
  end
  return host:match("^[%w_\128-\255][%w_.%-\128-\255]*$") ~= nil and not host:find("..", 1, true)
end

-- Only structured sources consume the budget. A later duplicate can fill in
-- missing metadata even after the list is full.
---@param count integer
function M.sources(count)
  ---@type Neoagent.WebSearchEntry[]
  local entries = {}
  ---@type table<string, Neoagent.WebSearchEntry>
  local urls = {}
  local sources = { entries = entries }
  ---@param url unknown
  ---@param title unknown
  ---@param snippet? unknown
  function sources.add(url, title, snippet)
    if not M.source_url(url) then
      return
    end
    local entry = urls[url]
    if not entry then
      if #entries >= count then
        return
      end
      entry = { title = url, url = url, summary = "" }
      urls[url] = entry
      entries[#entries + 1] = entry
    end
    if entry.title == url and M.valid_text(title) and M.has_text(title) then
      entry.title = title
    end
    if entry.summary == "" and M.valid_text(snippet) and M.has_text(snippet) then
      entry.summary = snippet
    end
  end
  return sources
end

return M
