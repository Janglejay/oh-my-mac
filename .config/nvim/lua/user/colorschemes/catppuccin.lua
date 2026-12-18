-- Catppuccin 配色配置
-- 柔和奶油风，语义高亮出色

local ui = require("user.editor_palette")

return {
  name = "catppuccin",
  repo = "catppuccin/nvim",
  setup = function()
    require("catppuccin").setup({
      flavour = "mocha", -- mocha, macchiato, frappe, latte
      transparent_background = false,
      show_end_of_buffer = false,
      term_colors = true,
      color_overrides = {
        mocha = {
          base = ui.editor, mantle = ui.panel, crust = "#14171b",
          surface0 = ui.divider, surface1 = "#434b58", surface2 = "#596475",
          text = ui.text, subtext0 = ui.muted, overlay0 = ui.quiet,
        },
      },
      dim_inactive = {
        enabled = false,
      },
      styles = {
        comments = { "italic" },
        conditionals = { "italic" },
        loops = {},
        functions = { "bold" },
        keywords = { "italic" },
        strings = {},
        variables = {},
        numbers = { "bold" },
        booleans = { "bold" },
        properties = {},
        types = { "bold" },
        operators = {},
      },
      highlight_overrides = {
        mocha = function(colors)
          return {
            LineNr = { fg = ui.quiet },
            CursorLine = { bg = ui.line },
            CursorLineNr = { fg = ui.bright, bold = true },
            WinSeparator = { fg = ui.divider },
            Visual = { bg = ui.active },
            UserPanelHeading = { bg = ui.bar, fg = ui.bright, bold = true },
            UserPanelLabel = { bg = ui.bar, fg = ui.muted },
            SnacksPickerList = { bg = ui.panel, fg = ui.text },
            SnacksPickerGitStatusModified = { fg = ui.blue },
            SnacksPickerGitStatusUntracked = { fg = ui.green },
            UserProjectRoot = { fg = ui.bright, bold = true },
            UserProjectFolder = { fg = ui.text },
            UserProjectIcon = { fg = ui.muted },
            SnacksPickerListCursorLine = { bg = ui.selected },
            SnacksPickerTree = { fg = ui.quiet },
            SnacksIndent = { fg = ui.guide },
            GitSignsChange = { fg = ui.blue },
            -- Keep XML structure distinct from literal values and attributes.
            xmlTag = { fg = ui.amber },
            xmlEndTag = { fg = ui.amber },
            xmlTagName = { fg = ui.amber },
            ["@tag.xml"] = { fg = ui.amber },
            ["@tag.delimiter.xml"] = { fg = ui.amber },
            -- LSP tag=Unnecessary: dim only declarations identified by the language server.
            DiagnosticUnnecessary = { fg = colors.overlay0, italic = true },
            -- 函数和方法更加突出
            ["@function"] = { fg = colors.blue, style = { "bold" } },
            ["@function.call"] = { fg = colors.blue, style = { "bold" } },
            ["@function.builtin"] = { fg = colors.blue, style = { "bold", "italic" } },
            ["@method"] = { fg = colors.blue, style = { "bold" } },
            ["@method.call"] = { fg = colors.blue, style = { "bold" } },
            -- 类和类型
            ["@type"] = { fg = colors.yellow, style = { "bold" } },
            ["@type.builtin"] = { fg = colors.yellow, style = { "bold" } },
            ["@type.definition"] = { fg = colors.yellow, style = { "bold" } },
            ["@class"] = { fg = colors.yellow, style = { "bold" } },
            -- 变量和参数
            ["@parameter"] = { fg = colors.maroon, style = { "italic" } },
            ["@variable"] = { fg = colors.text },
            ["@variable.parameter"] = { fg = colors.maroon, style = { "italic" } },
            -- 关键字
            ["@keyword"] = { fg = colors.mauve, style = { "bold" } },
            ["@keyword.function"] = { fg = colors.mauve, style = { "bold" } },
            ["@keyword.return"] = { fg = colors.mauve, style = { "bold" } },
            -- 字符串
            ["@string"] = { fg = colors.green },
            ["@string.documentation"] = { fg = colors.green, style = { "italic" } },
            -- 常量
            ["@constant"] = { fg = colors.peach, style = { "bold" } },
            ["@constant.builtin"] = { fg = colors.peach, style = { "bold" } },
            -- 属性/字段
            ["@property"] = { fg = colors.lavender },
            ["@field"] = { fg = colors.lavender },
            -- 命名空间/模块
            ["@namespace"] = { fg = colors.flamingo, style = { "italic" } },
            ["@module"] = { fg = colors.flamingo, style = { "italic" } },
          }
        end,
      },
      integrations = {
        treesitter = true,
        native_lsp = {
          enabled = true,
          virtual_text = {
            errors = { "italic" },
            hints = { "italic" },
            warnings = { "italic" },
            information = { "italic" },
          },
          underlines = {
            errors = { "underline" },
            hints = { "underline" },
            warnings = { "underline" },
            information = { "underline" },
          },
        },
        cmp = true,
        gitsigns = true,
        snacks = true,
        bufferline = true,
        lualine = true,
      },
    })
  end,
}
