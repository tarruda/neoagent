local identities = require("neoagent.tools.identities")
local M = {}

---@return string
local function plugin_root()
  local source = assert(debug.getinfo(1, "S")).source
  local path = source:sub(1, 1) == "@" and source:sub(2) or source
  path = vim.fn.fnamemodify(path, ":p")
  for _ = 1, 4 do
    path = assert(vim.fs.dirname(path))
  end
  return path
end

---@return string
local function init_path()
  local path = vim.env.MYVIMRC
  if type(path) == "string" and path ~= "" then
    return vim.fn.fnamemodify(path, ":p")
  end
  return vim.fn.stdpath("config") .. "/init.lua"
end

---@type string
local DESCRIPTION = table.concat({
  "Read Neoagent's configuration and composition API map.",
  "Use this only when the user asks about Neoagent, its configuration, or",
  "its Lua APIs. Do not call it for ordinary project work.",
}, " ")

---@param root string
---@param configuration string
---@return Neoagent.ToolResult
local function documentation(root, configuration)
  local text = table.concat({
    "# Neoagent API map",
    "",
    "Search " .. root .. "/doc/neoagent.txt for these help tags:",
    "- neoagent-setup, neoagent-commands, neoagent-ui: interactive setup and use.",
    "- neoagent-built-in-providers, neoagent-provider-config: login, models and endpoints.",
    "- neoagent-agent-api: independent Agent example and Applet methods.",
    "- neoagent-composition: Agent options use decorate_tool; toolsets, the Loop, chat.run and chat.continue accept execute_tool.",
    "- neoagent-workspace-trust, neoagent-sandbox: project access and execution policy.",
    "- neoagent-core-api, neoagent-chat, neoagent-sessions: inference, conversation loops and storage.",
    "",
    "- Plugin root: " .. root,
    "- UI package: " .. root .. "/doc/applet.txt",
    "- Ownership and data flow: " .. root .. "/architecture.md",
    "- Contributor guide: " .. root .. "/AGENTS.md",
    "- Active Neovim configuration: " .. configuration,
  }, "\n")
  return { content = { { type = "text", text = text } } }
end

---@return Neoagent.ToolResult
local function execute()
  return documentation(plugin_root(), init_path())
end

---@return Neoagent.Tool<unknown>
local function new()
  return identities.bind_parent({
    name = "read_agent_documentation",
    description = DESCRIPTION,
    input_schema = {
      type = "object",
      properties = {},
      additionalProperties = false,
    },
    execute = execute,
  })
end

M.new = new
return M
