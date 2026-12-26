-- Exercise the command facade with an independently constructed Agent.
-- The test still owns the Agent after its Applet is replaced.
---@param agent Neoagent.Agent
---@return Neoagent.Agent?
return function(agent)
  local owner = require("neoagent.applet").new({ agents = { agent } })
  local previous = require("neoagent")._set_default_applet(owner)
  if previous and not previous:is_destroyed() then
    local selected = previous:default_agent()
    previous:destroy()
    return selected
  end
end
