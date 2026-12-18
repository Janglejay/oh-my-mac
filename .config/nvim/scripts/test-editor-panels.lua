-- nvim --headless -i NONE -n '+luafile scripts/test-editor-panels.lua'
local api = vim.api
local cwd = vim.fn.getcwd()
local root = vim.fn.tempname()
vim.fn.mkdir(root .. "/app", "p")
root = assert(vim.uv.fs_realpath(root))
local live = require("user.lathe_live")
local status = live.status

local ok, err = xpcall(function()
  local function wait(check, message)
    assert(vim.wait(2500, check, 10), message)
  end
  local function keys(text)
    api.nvim_feedkeys(api.nvim_replace_termcodes(text, true, false, true), "mx", false)
  end
  vim.o.columns, vim.o.lines = 140, 38
  require("lazy").load({ plugins = { "bufferline.nvim", "lualine.nvim" } })
  local layout = require("user.panel_layout")
  local palette = require("user.editor_palette")
  local long = "配置文件百分号%测试长文件名示例.xml"
  for _, width in ipairs({ 8, 11, 20, 44 }) do
    local label = layout.abbreviate(long, width, 4)
    assert(api.nvim_strwidth(label) <= width and vim.endswith(label, ".xml"), label)
  end
  assert(vim.fn.writefile({ "<app>", "    <enabled>true</enabled>", "</app>" }, root .. "/app/" .. long) == 0)
  vim.fn.writefile({ "Demo" }, root .. "/README.md")
  vim.cmd.cd(root)
  vim.cmd.edit(vim.fn.fnameescape(root .. "/README.md"))
  vim.cmd.edit(vim.fn.fnameescape(root .. "/app/" .. long))
  local editor = api.nvim_get_current_win()
  local buf = api.nvim_get_current_buf()
  assert(vim.wo.number and vim.wo.breakindent and vim.wo.numberwidth == 3 and vim.o.cmdheight == 1)
  assert(Snacks.indent.enabled and Snacks.config.indent.filter(buf, editor))
  local function statusline()
    require("lualine").refresh({ force = true })
    return api.nvim_eval_statusline(vim.o.statusline, { highlights = true })
  end
  assert(not statusline().str:find("Lathe"), "Idle language server prompt occupies the statusline")
  for state, color in pairs({ ready = palette.green, warning = palette.amber, busy = palette.blue, error = palette.red }) do
    live.status = function() return state, "Lathe 40% · " .. state end
    local bar = statusline()
    local at = assert(bar.str:find("Lathe 40% · " .. state, 1, true), bar.str) - 1
    local hl
    for _, part in ipairs(bar.highlights) do
      if part.start <= at then hl = part.group end
    end
    assert(api.nvim_get_hl(0, { name = hl, link = false }).fg == tonumber(color:sub(2), 16), state)
  end
  vim.o.columns = 82
  live.status = function() return "error", "Lathe Setup failed · " .. string.rep("example-", 12) .. " · See :LatheLog" end
  local short = statusline().str
  assert(short:find("Lathe Setup failed", 1, true) and short:find(":LatheLog", 1, true), short)
  vim.o.columns = 140
  live.status = status

  local project = Snacks.explorer({ cwd = root })
  local function settled()
    return not project.finder:running() and not project.matcher.task:running() and project.list:count() > 0
  end
  wait(function() return project.list.win:win_valid() and settled() and project:current().file == root .. "/app/" .. long end,
    "Project did not follow the active file")
  local win = project.list.win.win
  assert(project.layout:is_hidden("input"), "Explorer opened with a redundant input box")
  local tabs = api.nvim_eval_statusline(vim.o.tabline, { use_tabline = true, maxwidth = vim.o.columns }).str
  assert(tabs:find("Project", 1, true) and tabs:find("README.md", 1, true), tabs)
  assert(api.nvim_win_get_position(win)[1] == api.nvim_win_get_position(editor)[1])
  assert(not Snacks.config.indent.filter(project.list.win.buf, win))
  local item = project:current()
  local text = project.list:format(item)
  assert(vim.fn.strdisplaywidth(text) <= api.nvim_win_get_width(win), text)
  assert(text:find("…", 1, true) and vim.endswith(text, ".xml"), text)
  assert(item.file == root .. "/app/" .. long)
  local count = project.list:count()
  for _ = 1, 3 do project:find() end
  wait(settled, "Overlapping refreshes never settled")
  assert(project.list:count() == count, "Stale finders appended duplicate files")
  api.nvim_set_current_win(win)
  keys("/")
  wait(function() return project.input.win:win_valid() and api.nvim_get_current_win() == project.input.win.win end,
    "Slash did not open project search")
  assert(api.nvim_win_get_height(project.input.win.win) == 1)
  project.input:set("README", "")
  project:find()
  wait(function()
    if not settled() then return false end
    for index = 1, project.list:count() do
      if project.list:get(index).file == root .. "/README.md" then return true end
    end
  end, "Project search could not find README")
  project:close()
  api.nvim_set_current_win(editor)
  assert(not vim.bo[buf].modified and api.nvim_buf_get_name(buf) == root .. "/app/" .. long)
  local term = require("user.snacks").terminal({ "cat" })
  wait(function() return term:win_valid() end, "Terminal did not open")
  local title = api.nvim_eval_statusline(vim.wo[term.win].winbar, { winid = term.win, use_winbar = true }).str
  assert(title:find("Terminal", 1, true) and title:find("Local", 1, true) and not title:find("term://"), title)
  assert(not Snacks.config.indent.filter(term.buf, term.win))
  vim.fn.chansend(vim.bo[term.buf].channel, string.char(4))
  wait(function() return not term:win_valid() end, "Test terminal did not exit")
  assert(vim.v.errmsg == "", vim.v.errmsg)
  print("Editor panels: tabs, project search and refresh, UTF-8 names, Lathe colors and terminal passed")
end, debug.traceback)

live.status = status
vim.cmd.cd(cwd)
vim.fn.delete(root, "rf")
if not ok then print(err); vim.cmd.cquit(1) else vim.cmd("qa!") end
