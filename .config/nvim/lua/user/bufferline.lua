local status_ok, bufferline = pcall(require, "bufferline")
if not status_ok then return end

local ui = require("user.editor_palette")
local project = require("user.project")
local function close(buf) Snacks.bufdelete({ buf = buf }) end
local highlights = {
  fill = { fg = ui.muted, bg = ui.bar },
  background = { fg = ui.muted, bg = ui.bar },
  buffer_visible = { fg = ui.text, bg = ui.bar },
  buffer_selected = { fg = ui.bright, bg = ui.active, bold = true, italic = false },
  indicator_selected = { fg = ui.blue, bg = ui.active },
  indicator_visible = { bg = ui.bar },
  offset_separator = { fg = ui.divider, bg = ui.bar },
  tab = { fg = ui.muted, bg = ui.bar },
  tab_selected = { fg = ui.bright, bg = ui.active },
  tab_close = { fg = ui.muted, bg = ui.bar },
}
for _, suffix in ipairs({ "", "_visible", "_selected" }) do
  local bg = suffix == "_selected" and ui.active or ui.bar
  highlights["close_button" .. suffix] = { fg = ui.muted, bg = bg }
  highlights["modified" .. suffix] = { fg = ui.green, bg = bg }
  highlights["duplicate" .. suffix] = { fg = ui.muted, bg = bg, italic = false }
  highlights["separator" .. suffix] = { fg = ui.divider, bg = ui.bar }
end

bufferline.setup({
  options = {
    numbers = "none",
    custom_filter = function(buf) return not project.is_placeholder(buf) end,
    close_command = close,
    right_mouse_command = close,
    left_mouse_command = "buffer %d",
    indicator = { style = "icon", icon = "▎" },
    buffer_close_icon = "×",
    modified_icon = "●",
    close_icon = "×",
    left_trunc_marker = "‹",
    right_trunc_marker = "›",
    max_name_length = 30,
    max_prefix_length = 18,
    tab_size = 14,
    diagnostics = false,
    offsets = {
      { filetype = "snacks_layout_box", text = "Project", text_align = "left",
        highlight = "UserPanelHeading", separator = true },
    },
    show_buffer_icons = true,
    show_buffer_close_icons = true,
    show_close_icon = true,
    show_tab_indicators = true,
    persist_buffer_sort = true,
    separator_style = "thin",
    enforce_regular_tabs = false,
    always_show_bufferline = true,
    themable = false,
  },
  highlights = highlights,
})
