local async = require("neoagent.async")
local util = require("neoagent.util")
local M = {}

---@return number
function M.now()
  return vim.uv.hrtime() / 1000000
end

---@async
---@param predicate fun(): boolean
---@param deadline number
---@param now? fun(): number
function M.until_ready(predicate, deadline, now)
  now = now or M.now
  local run = assert(async.current())
  while true do
    local ready = not run:is_cancelled() and predicate()
    if run:is_cancelled() then
      error(async.cancelled_error, 0)
    end
    local remaining = deadline - now()
    if remaining <= 0 then
      error(util.error("files", "Image preparation timed out"), 0)
    end
    if ready then
      return
    end
    async.sleep(math.min(25, math.max(1, math.floor(remaining))))
  end
end

-- Subscribe without adopting the producer as a child Run: another request
-- may still need it after this waiter cancels or reaches its own deadline.
---@async
---@generic T, E
---@param run Neoagent.Run<T, E>
---@param deadline number
---@param now fun(): number
---@return Neoagent.RunResult<T>
function M.completed(run, deadline, now)
  local remaining = deadline - now()
  if remaining <= 0 then
    error(util.error("files", "Image preparation timed out"), 0)
  end
  if not run:is_done() then
    local completion = async.notification()
    run:_listen(completion.notify)
    if not completion.wait(math.ceil(remaining)) or deadline <= now() then
      error(util.error("files", "Image preparation timed out"), 0)
    end
  end
  return assert(run:result())
end

return M
