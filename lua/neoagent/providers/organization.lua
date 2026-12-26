local async = require("neoagent.async")
local provider_state = require("neoagent.provider_state")

local M = {}

---@class Neoagent.OrganizationCost
---@field currency string
---@field value number

---@class Neoagent.OrganizationReport
---@field costs Neoagent.OrganizationCost[]
---@field usage Neoagent.ProviderListBlock

---@class Neoagent.OrganizationDashboard
---@field id string
---@field name string
---@field endpoint string
---@field report? fun(message: string, level: integer)
---@field load async fun(ctx: Neoagent.ProviderAuthContext): Neoagent.OrganizationReport?, Neoagent.Error?

---@param value number
---@return string
function M.grouped(value)
  local digits = tostring(math.floor(value))
  while true do
    local next_value, count = digits:gsub("^(%d+)(%d%d%d)", "%1,%2")
    if count == 0 then
      return digits
    end
    digits = next_value
  end
end

---@param entry Neoagent.OrganizationCost
---@return string
local function currency(entry)
  local code = entry.currency:upper()
  if code == "USD" then
    return string.format("$%.2f", entry.value)
  end
  return string.format("%.2f %s", entry.value, code)
end

---@param opts Neoagent.OrganizationDashboard
---@return Neoagent.ProviderService
function M.new(opts)
  ---@type Neoagent.OrganizationReport?
  local report
  local destroyed = false

  ---@param status? Neoagent.ProviderStatusBlock
  ---@return Neoagent.ProviderBlock[]
  local function blocks(status)
    ---@type Neoagent.ProviderBlock[]
    local result = {}
    if status then
      result[#result + 1] = status
    end
    result[#result + 1] = { type = "field", label = "Endpoint", value = opts.endpoint }
    if report then
      for _, cost in ipairs(report.costs) do
        result[#result + 1] = { type = "field", label = "30-day cost", value = currency(cost) }
      end
      result[#result + 1] = report.usage
    end
    return result
  end

  local dashboard = provider_state.new({ blocks = blocks() }, { report = opts.report })
  ---@param status? Neoagent.ProviderStatusBlock
  local function publish(status)
    if not destroyed then
      assert(dashboard:push({ blocks = blocks(status) }))
    end
  end

  ---@class Neoagent.OrganizationService: Neoagent.ProviderService
  local service = { id = opts.id, name = opts.name .. " API", operations = {} }

  function service:state()
    return dashboard:state()
  end

  function service:subscribe(listener)
    return dashboard:subscribe(listener)
  end

  service.operations.refresh = {
    label = "Refresh organization data",
    description = "Load 30-day organization usage and costs",
    mutating = false,
    run = function(ctx)
      return async.run(function()
        ctx.interact.progress({
          id = "refresh",
          label = "Refresh organization data",
          state = "running",
          message = "Loading " .. opts.name .. " organization usage and costs",
        })
        local refreshed, err = opts.load(ctx)
        local status = err and rawget(err, "status")
        if refreshed then
          report = refreshed
          publish()
        elseif err and (status == 401 or status == 403) then
          publish({
            type = "status",
            text = opts.name .. " organization reporting is unavailable for this API key: " .. err.message,
            level = "warn",
          })
        else
          publish({
            type = "status",
            text = "Organization refresh failed: " .. (err and err.message or "unknown error"),
            level = "error",
          })
          error(err, 0)
        end
        return { ok = true }
      end, { error_kind = "provider" })
    end,
  }

  function service:destroy()
    if not destroyed then
      destroyed = true
      dashboard:destroy()
    end
  end

  return service
end

return M
