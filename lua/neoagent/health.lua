local M = {}

---@param name string
---@return boolean
local function executable(name)
  if vim.fn.executable(name) == 1 then
    vim.health.ok(name .. " is available")
    return true
  end
  vim.health.error(name .. " is required but was not found")
  return false
end

---@param version number[]
---@param minimum number[]
---@return boolean
local function at_least(version, minimum)
  for index = 1, math.max(#version, #minimum) do
    local actual = version[index] or 0
    local required = minimum[index] or 0
    if actual ~= required then
      return actual > required
    end
  end
  return true
end

local function curl()
  if not executable("curl") then
    return
  end
  local output = vim.fn.system({ "curl", "--disable", "--version" })
  local major, minor, patch = output:match("^curl%s+(%d+)%.(%d+)%.(%d+)")
  if vim.v.shell_error ~= 0 or not major then
    vim.health.error("could not determine the curl version")
  elseif at_least({ assert(tonumber(major)), assert(tonumber(minor)), (assert(tonumber(patch))) }, { 7, 76, 0 }) then
    vim.health.ok(string.format("curl %s.%s.%s satisfies the 7.76+ requirement", major, minor, patch))
  else
    vim.health.error(string.format("curl %s.%s.%s is too old; version 7.76+ is required", major, minor, patch))
  end
end

local function check_processes()
  -- Windows pipes use libuv and Job Objects independently of optional ConPTY.
  local failure = jit.os ~= "Windows" and require("neoagent.subprocess.posix_child").platform_error() or nil
  if failure then
    vim.health.error(failure.message .. "; local command tools are unavailable")
  else
    vim.health.ok("local subprocess platform is supported: " .. jit.os .. "/" .. jit.arch)
  end
end

local function check_configuration()
  local snapshot = require("neoagent.config").get_snapshot()
  local configured = snapshot.config
  local applet, resources
  local ok, err = pcall(function()
    local profiles, default_profile
    local profile_recipes = require("neoagent.profiles")
    profiles, default_profile, resources = profile_recipes.bundled(snapshot, { startup = false })
    applet = require("neoagent.applet").new({
      profiles = profiles,
      default_profile = default_profile,
      resources = resources,
      snapshot = snapshot,
    })
    assert(#applet:agents() == 0, "Profile composition must not construct Agents")
    local resolved = assert(applet:_resolve())
    local tools = require("neoagent.profiles.composition").tools(resolved)
    require("neoagent.agent_loop").validate_toolset(tools)
    local identities = require("neoagent.tools.identities")
    local dependencies = {}
    for _, tool in ipairs(tools) do
      local identity = identities.identity(tool)
      if identity and identity.token == identities.view_image then
        dependencies.magick = true
      elseif identity and identity.token == identities.shell then
        local argv = identity.settings.argv or require("neoagent.tools.command").shell_argv()
        dependencies[assert(argv[1])] = true
      end
    end
    for _, name in ipairs(vim.tbl_keys(dependencies)) do
      executable(name)
    end
    local ids = vim.tbl_keys(resources.runtimes)
    table.sort(ids)
    for _, provider_id in ipairs(ids) do
      local runtime = resources.runtimes[provider_id]
      local credential = runtime.credentials:state()
      local persistence = runtime.catalog:snapshot().persistence
      if credential.usable and persistence and persistence.configured and not persistence.enabled then
        vim.health.warn(
          provider_id
            .. " model catalog cache is unavailable: "
            .. (persistence.error and persistence.error.message or "source identity is unavailable")
        )
      end
    end
    local selected = configured.default_model
    if not selected then
      return
    end
    local runtime = resources.runtimes[selected.provider]
    if not runtime then
      error("Unknown provider: " .. tostring(selected.provider), 0)
    end
    local snapshot = runtime.catalog:snapshot()
    if snapshot.models[selected.model] == nil and type(runtime.definition.catalog.discover) == "function" then
      vim.health.warn(
        "default model "
          .. selected.provider
          .. "/"
          .. selected.model
          .. " awaits the "
          .. selected.provider
          .. " provider catalog"
      )
      return
    end
    require("neoagent.models").resolve(
      selected.provider,
      selected.model,
      configured,
      resources.auth,
      resources.runtimes
    )
  end)
  if applet then
    applet:destroy()
  elseif resources then
    resources:destroy()
  end
  if not ok then
    error(err, 0)
  end
end

local function check_images()
  local images = require("neoagent.config").get().ui.images
  if images == false then
    vim.health.ok("terminal image display is disabled")
    return
  end
  local diagnostics = require("applet").ImageSystem.diagnostics({
    backend = images.backend,
  })
  for _, diagnostic in ipairs(diagnostics) do
    local report = vim.health[diagnostic.level]
    assert(type(report) == "function", "unknown Applet image diagnostic level: " .. tostring(diagnostic.level))
    report(diagnostic.message)
  end
end

function M.check()
  vim.health.start("neoagent")
  if vim.fn.has("nvim-0.10") == 1 then
    vim.health.ok("Neovim 0.10+ detected")
  else
    vim.health.error("Neovim 0.10 or newer is required")
  end
  check_processes()
  curl()
  executable("rg")
  executable("fd")
  check_images()
  local ok, err = pcall(check_configuration)
  if ok then
    vim.health.ok("configuration is valid")
  else
    local failure = require("neoagent.util").normalize_error(err, "configuration")
    vim.health.error("configuration error: " .. failure.message)
  end
end

return M
