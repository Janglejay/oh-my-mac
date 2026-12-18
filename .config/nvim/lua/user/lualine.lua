local status_ok, lualine = pcall(require, "lualine")
if not status_ok then return end

local ui = require("user.editor_palette")
local panels = require("user.panel_layout")
local theme = {}
for name, color in pairs({
  normal = ui.blue, insert = ui.green, visual = ui.violet, command = ui.amber,
  replace = ui.red, terminal = ui.green, inactive = ui.muted,
}) do
  theme[name] = {
    a = { fg = color, bg = ui.bar, gui = "bold" },
    b = { fg = ui.text, bg = ui.bar },
    c = { fg = ui.muted, bg = ui.bar },
  }
end

local lathe_state = "none"
local function hide_in_width()
  return vim.fn.winwidth(0) > 80 and (lathe_state == "none" or vim.o.columns >= 125)
end

local diagnostics = {
  "diagnostics",
  sources = { "nvim_diagnostic" },
  sections = { "error", "warn" },
  symbols = { error = " ", warn = " " },
  colored = true,
  update_in_insert = false,
  always_visible = false,
}

local diff = {
  "diff",
  colored = true,
  diff_color = { added = { fg = ui.green }, modified = { fg = ui.blue }, removed = { fg = ui.red } },
  symbols = { added = "+", modified = "~", removed = "-" },
  cond = hide_in_width,
}

local branch = {
  "branch",
  icon = "",
  fmt = function(text)
    -- Lualine escapes percent signs before calling fmt. Trim the plain text.
    local name = text:gsub("%%%%", "%%")
    local limit = math.max(10, math.min(40, math.floor(vim.o.columns / 4)))
    name = panels.abbreviate(name, limit, math.max(4, limit - 9))
    return (name:gsub("%%", "%%%%"))
  end,
}

-- Lathe 由准备任务直接触发 redrawstatus；LSP 连入/退出时补充刷新。
vim.api.nvim_create_autocmd({ "LspAttach", "LspDetach" }, {
  group = vim.api.nvim_create_augroup("UserLatheStatusline", { clear = true }),
  callback = function() vim.schedule(function() pcall(vim.cmd, "redrawstatus") end) end,
})
local lathe_colors = {
  ready = ui.green, warning = ui.amber, error = ui.red, busy = ui.blue, none = ui.muted,
}

local lsp_progress = {
  function()
    local state, text = require("user.lathe_live").status()
    lathe_state = state
    if state == "none" then return "" end
    -- Keep both the status and the retry/log hint when the dependency is long.
    local width = math.max(24, math.floor(vim.o.columns * 0.46) - 4)
    text = panels.abbreviate(text, width, math.max(10, math.floor(width * 0.4)))
    return (text:gsub("%%", "%%%%"))
  end,
  color = function() return { fg = lathe_colors[lathe_state] or ui.muted } end,
}

local function editing()
  return vim.bo.buftype == "" and vim.o.columns >= (lathe_state == "none" and 110 or 190)
end

lualine.setup({
  options = {
    icons_enabled = true,
    theme = theme,
    globalstatus = true,
    component_separators = { left = "", right = "" },
    section_separators = { left = "", right = "" },
    disabled_filetypes = { "alpha", "dashboard", "snacks_picker_list", "snacks_layout_box", "aerial" },
    always_divide_middle = true,
  },
  sections = {
    lualine_a = { "mode" },
    lualine_b = { branch, diagnostics },
    lualine_c = { lsp_progress },
    lualine_x = {
      diff,
      { function() return (vim.bo.expandtab and "Spaces " or "Tabs ") .. vim.fn.shiftwidth() end, cond = editing },
      { "encoding", fmt = string.upper, cond = editing },
      { "filetype", icons_enabled = false, cond = function() return vim.bo.buftype == "" end },
    },
    lualine_y = { "location" },
    lualine_z = { { "progress", cond = hide_in_width } },
  },
  inactive_sections = { lualine_c = { "filename" }, lualine_x = { "location" } },
  tabline = {},
  extensions = {},
})
