local assert = require("luassert")
local config = require("neoagent.config")
local ui = require("neoagent.ui")
local view_handles = require("tests.helpers.view_handles")

local get_extmarks = vim.api.nvim_buf_get_extmarks
---@cast get_extmarks fun(buffer: integer, namespace: integer, first: integer|integer[], last: integer|integer[], options: vim.api.keyset.get_extmarks): [integer, integer, integer, vim.api.keyset.set_extmark][]

---@class Neoagent.TestViewHighlight: vim.api.keyset.highlight
---@field ctermfg? integer
---@field ctermbg? integer
---@type fun(namespace: integer, options: vim.api.keyset.get_highlight): Neoagent.TestViewHighlight
local get_highlight = vim.api.nvim_get_hl --[[@as fun(namespace: integer, options: vim.api.keyset.get_highlight): Neoagent.TestViewHighlight]]

---@param view Neoagent.View
local function text(view)
  local lines = vim.api.nvim_buf_get_lines((assert(view_handles.buffer(view, "transcript"))), 0, -1, false)
  for _, namespace in ipairs({
    view.transcript.pane.namespace,
    view.transcript and view.transcript.pane.virtual_namespace,
  }) do
    for _, mark in ipairs(get_extmarks(
      (assert(view_handles.buffer(view, "transcript"))), namespace, 0, -1, { details = true }
    )) do
      for _, virtual in ipairs(mark[4].virt_lines or {}) do
        lines[#lines + 1] = table.concat(vim.tbl_map(
          function(chunk) return chunk[1] end, virtual))
      end
    end
  end
  return table.concat(lines, "\n")
end

---@param view Neoagent.View
---@param name string
local function has_line_group(view, name)
  local id = vim.api.nvim_get_hl_id_by_name(name)
  for _, mark in ipairs(get_extmarks((assert(view_handles.buffer(view, "transcript"))), view.transcript.pane.namespace, 0, -1, { details = true })) do
    local group = mark[4].line_hl_group
    if group == name or group == id then return true end
  end
  return false
end

---@param view Neoagent.View
---@param row integer
local function line_has_background(view, row)
  for _, mark in ipairs(get_extmarks((assert(view_handles.buffer(view, "transcript"))), view.transcript.pane.namespace, 0, -1, { details = true })) do
    if mark[2] == row and mark[4].line_hl_group then return true end
  end
  return false
end

---@param keys string
local function feed(keys)
  vim.api.nvim_feedkeys(
    vim.api.nvim_replace_termcodes(keys, true, false, true), "x", false)
end

---@param window integer
---@param field "title"|"footer"
local function chrome_text(window, field)
  local value = vim.api.nvim_win_get_config(window)[field] or ""
  if type(value) == "string" then return value end
  return table.concat(vim.tbl_map(function(chunk)
    return type(chunk) == "table" and chunk[1] or chunk
  end, value))
end

---@param view Neoagent.View
local function close_details(view)
  local window = view_handles.window(view, "details")
  assert.is_not_nil(window)
  feed("<C-c>")
  assert(vim.wait(1000, function()
    return view_handles.window(view, "details") == nil and not vim.api.nvim_win_is_valid((assert(window)))
  end))
end

---@param marker string
---@param glyph? string
local function continuation_cells(marker, glyph)
  glyph = glyph or ">"
  vim.api.nvim__inspect_cell(1, 0, 0)
  vim.cmd("redraw!")
  local matches = {}
  for grid = 1, 512 do
    local valid = pcall(vim.api.nvim__inspect_cell, grid, 0, 0)
    if valid then
      for row = 0, vim.o.lines - 1 do
        local characters = {}
        ---@type integer?
        local glyph_col
        for col = 0, vim.o.columns - 1 do
          local ok, cell = pcall(
            vim.api.nvim__inspect_cell, grid, row, col)
          if not ok or not cell[1] then break end
          characters[#characters + 1] = cell[1]
          if cell[1] == glyph then glyph_col = col end
        end
        if glyph_col
            and table.concat(characters):find(marker, 1, true) then
          matches[#matches + 1] = {
            grid = grid,
            attributes = vim.api.nvim__inspect_cell(
              grid, row, glyph_col)[2],
          }
        end
      end
    end
  end
  return matches
end

return function()
  ---@type Neoagent.View[]
  local views = {}
  ---@type Neoagent.TestViewHighlight
  local normal_highlight
  ---@type Neoagent.TestViewHighlight
  local nontext_highlight
  ---@type Neoagent.TestViewHighlight
  local user_background_highlight
  ---@type Neoagent.TestViewHighlight
  local tool_success_background_highlight
  ---@type string
  local showbreak
  before_each(function()
    normal_highlight = get_highlight(0, {
      name = "Normal", link = true,
    })
    nontext_highlight = get_highlight(0, {
      name = "NonText", link = true,
    })
    user_background_highlight = get_highlight(0, {
      name = "NeoagentUserBackground", link = true,
    })
    tool_success_background_highlight = get_highlight(0, {
      name = "NeoagentToolSuccessBackground", link = true,
    })
    showbreak = vim.o.showbreak
    config._reset()
    vim.o.columns = 120
    vim.o.lines = 40
  end)
  after_each(function()
    for _, view in ipairs(views) do view:destroy() end
    for key in pairs(views) do views[key] = nil end
    vim.cmd("silent! only")
    vim.api.nvim_set_hl(0, "Normal", normal_highlight)
    vim.api.nvim_set_hl(0, "NonText", nontext_highlight)
    vim.api.nvim_set_hl(0, "NeoagentUserBackground",
      user_background_highlight)
    vim.api.nvim_set_hl(0, "NeoagentToolSuccessBackground",
      tool_success_background_highlight)
    vim.o.showbreak = showbreak
  end)

  ---@param overrides? Neoagent.UIConfigInput
  ---@param tools? Neoagent.RenderTool[]
  ---@return Neoagent.View
  local function view(overrides, tools)
    local ui_config = config.setup({
      ui = vim.tbl_extend("force", { style = "pi" }, overrides or {}),
    }).ui
    ---@type table<string, Neoagent.RenderTool>
    local lookup = {}
    for _, tool in ipairs(tools or {}) do lookup[tool.name] = tool end
    local result = ui.new({
      config = ui_config,
      resolve_tool = function(name) return lookup[name] end,
    })
    views[#views + 1] = result
    return result
  end

  return {
    text = text,
    has_line_group = has_line_group,
    line_has_background = line_has_background,
    chrome_text = chrome_text,
    close_details = close_details,
    continuation_cells = continuation_cells,
    view = view,
    views = views,
    get_extmarks = get_extmarks,
    get_highlight = get_highlight,
  }
end
