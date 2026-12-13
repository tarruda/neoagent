local provider = require("neoagent.web_search.provider")
local search_tool = require("neoagent.tools.web_search")
local util = require("neoagent.util")
local M = {}

local defaults = {
  ["openai-codex"] = "codex",
  openai = "openai",
}

---@param auth Neoagent.AuthManager
---@param runtimes Neoagent.ProviderRuntimes
---@param session_id string
---@return Neoagent.BindAgentToolContext
function M.new(auth, runtimes, session_id)
  local execute = provider.new(auth, runtimes, session_id)

  -- The executor can delegate to a different Run. The invocation still owns
  -- the search, even if the executor never awaits it.
  ---@param selected string
  ---@param admitted Neoagent.WebSearchRequest
  ---@param grant? Neoagent.SearchAccess
  ---@return Neoagent.WebSearch, fun()
  local function invocation(selected, admitted, grant)
    local used, closed = false, false
    ---@type Neoagent.Run<Neoagent.WebSearchResult, nil>?
    local pending
    local function close()
      closed = true
      if pending then
        pending:cancel()
        pending = nil
      end
    end
    ---@param request Neoagent.WebSearchRequest
    ---@return Neoagent.Run<Neoagent.WebSearchResult, nil>, string
    local function start(request)
      assert(not used and not closed, "Web search capability has expired")
      used = true
      if not vim.deep_equal(request, admitted) then
        error(util.error("tool", "Web search arguments changed after validation"), 0)
      end
      local run = execute(selected, admitted, grant)
      -- Provider acquisition may notify a subscriber that stops this Agent.
      if closed then
        run:cancel()
      else
        pending = run
      end
      return run, selected
    end
    return start, close
  end

  return function(context, selection, tools)
    local enabled = false
    for _, tool in ipairs(tools) do
      if search_tool.backend(tool) then
        enabled = true
        break
      end
    end
    if not enabled then
      return nil
    end
    local id, model = selection.provider, selection.model
    local default = defaults[id] or "deepseek"
    local runtime = defaults[id] and runtimes[id]
    return function(inference)
      local conflict = inference and inference.provider ~= id
      local access
      if runtime then
        access = require("neoagent.web_search.access").bind(model, inference, runtime)
      end
      return function(tool, arguments)
        local backend = search_tool.backend(tool)
        if not backend then
          return context
        end
        if backend == "auto" and conflict then
          error(util.error("provider", "Automatic web search cannot match the selected provider to inference"), 0)
        end
        local selected = backend == "auto" and default or backend
        local admitted = search_tool.request(arguments)
        local bound = util.shallow_copy(context)
        local close
        bound.web_search, close = invocation(selected, admitted, selected == default and access or nil)
        return bound, close
      end
    end
  end
end

return M
