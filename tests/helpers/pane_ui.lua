local Applet = require("applet")
local Domain = Applet.InteractionDomain
local ui = Applet.Pane.nodes
local widgets = Applet.Pane.widgets

local get_extmarks = vim.api.nvim_buf_get_extmarks
---@cast get_extmarks fun(buffer: integer, namespace: integer, first: integer|integer[], last: integer|integer[], options: vim.api.keyset.get_extmarks): [integer, integer, integer, vim.api.keyset.set_extmark][]
local get_extmark_by_id = vim.api.nvim_buf_get_extmark_by_id
---@cast get_extmark_by_id fun(buffer: integer, namespace: integer, id: integer, options: vim.api.keyset.get_extmark): [integer, integer, vim.api.keyset.set_extmark]

---@param message string
---@param revision? string|number
---@return Applet.Tree
local function tree(message, revision)
  return {
    root = ui.column({
      key = "root",
      gap = 1,
      children = {
        ui.region({
          key = "message",
          revision = revision,
          child = ui.target({
            key = "message:target",
            group = "messages",
            action = ui.action("open", { message = message }),
            focus_style = "Visual",
            child = ui.text({ key = "message:text", text = message }),
          }),
        }),
        ui.region({
          key = "footer",
          child = ui.text({ key = "footer:text", text = "footer" }),
        }),
      },
    }),
    chrome = {
      title = { { text = " Applet " } },
      options = { cursorline = true },
    },
    view = { scroll = "preserve", initial_target = "message:target" },
  }
end

---@param name string
---@param floating? boolean
---@return Applet.PaneSurface<Applet.Pane>, fun(): integer
local function surface(name, floating)
  local buffer = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buffer, name)
  local window
  if floating then
    window = vim.api.nvim_open_win(buffer, true, {
      relative = "editor",
      row = 1,
      col = 1,
      width = 40,
      height = 8,
      style = "minimal",
      border = "single",
    })
  else
    window = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(window, buffer)
  end
  return {
    buffer = buffer,
    window = function() return window end,
    owns_buffer = true,
    buffer_options = { buftype = "nofile", filetype = "applet-test" },
    window_options = { wrap = false },
  }, function() return window end
end

---@param buffer integer
local function lines(buffer)
  return vim.api.nvim_buf_get_lines(buffer, 0, -1, false)
end

---@param overrides? Partial<Applet.ImageBackend>
---@return Applet.ImageBackend
local function image_backend(overrides)
  local value = {
    name = "test",
    available = true,
    cell_dimensions = function() return { width = 1, height = 1 } end,
    replace = function() end,
    clear = function() end,
    release = function() end,
    redraw = function() return false end,
    destroy = function() end,
  }
  for key, item in pairs(overrides or {}) do value[key] = item end
  return value
end

---@param buffer integer
---@param mode string
---@param lhs string
---@return {lhs: string, callback?: fun(), desc?: string}?
local function mapping(buffer, mode, lhs)
  for _, value in ipairs(vim.api.nvim_buf_get_keymap(buffer, mode)) do
    ---@cast value {lhs: string, callback?: fun(), desc?: string}
    if value.lhs == lhs then return value end
  end
end

return function()
  ---@type Applet.Pane[]
  local panes = {}
  local floating_windows = {}
  ---@type Applet.ImageSystem[]
  local image_systems = {}

  after_each(function()
    for _, value in ipairs(floating_windows) do
      if vim.api.nvim_win_is_valid(value.window) then
        vim.api.nvim_win_close(value.window, true)
      end
      if vim.api.nvim_buf_is_valid(value.buffer) then
        vim.api.nvim_buf_delete(value.buffer, { force = true })
      end
    end
    for key in pairs(floating_windows) do floating_windows[key] = nil end
    for _, pane in ipairs(panes) do pane:destroy() end
    panes = {}
    for _, system in ipairs(image_systems) do system:destroy() end
    for key in pairs(image_systems) do image_systems[key] = nil end
    vim.cmd("silent! only")
    vim.cmd("stopinsert")
  end)

  ---@param overrides Partial<Applet.ImageSystem>
  ---@return Applet.ImageSystem
  local function new_image_system(overrides)
    local system = Applet.ImageSystem.new({ backend = image_backend() })
    image_systems[#image_systems + 1] = system
    for key, value in pairs(overrides) do rawset(system, key, value) end
    return system
  end

  ---@param images table<string, Applet.CompiledImage>
  ---@return Applet.PaneLayout
  local function image_layout(images)
    local layout = require("applet.pane.compile").compile({
      width = 40, tree = ui.text({ key = "empty", text = "" }),
    })
    layout.images = images
    return layout
  end

  ---@generic S
  ---@param opts Applet.PaneOptions<S>
  ---@return Applet.Pane<S>
  local function pane(opts)
    local value = Applet.Pane.new(opts)
    panes[#panes + 1] = value
    return value
  end

  return {
    tree = tree,
    surface = surface,
    lines = lines,
    image_backend = image_backend,
    mapping = mapping,
    new_image_system = new_image_system,
    image_layout = image_layout,
    pane = pane,
    image_systems = image_systems,
    floating_windows = floating_windows,
    Domain = Domain,
    ui = ui,
    widgets = widgets,
    get_extmarks = get_extmarks,
    get_extmark_by_id = get_extmark_by_id,
  }
end
