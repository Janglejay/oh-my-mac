-- nvim --headless -i NONE -n '+luafile scripts/test-compact-panels.lua'
local api = vim.api
local root, cwd = vim.fn.tempname(), vim.fn.getcwd()
vim.fn.mkdir(root .. "/app/src/main", "p")

local ok, err = xpcall(function()
  local function git(...)
    local result = vim.system({ "git", "-C", root, "-c", "user.name=Test", "-c", "user.email=test@example.com",
      "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false", ... },
      { text = true }):wait()
    assert(result.code == 0, result.stderr)
  end
  local function write(name, lines)
    assert(vim.fn.writefile(lines, root .. "/app/src/main/" .. name) == 0)
  end
  local function wait(check, message)
    assert(vim.wait(2500, check, 10), message)
  end
  local function title(win)
    if not win or not api.nvim_win_is_valid(win) then return "" end
    return api.nvim_eval_statusline(vim.wo[win].winbar, { winid = win, use_winbar = true }).str
  end
  local function click(win, icon)
    wait(function() return title(win):find(icon, 1, true) end, "Control not ready " .. icon)
    vim.cmd("redraw!")
    local pos = api.nvim_win_get_position(win)
    for col = pos[2], pos[2] + api.nvim_win_get_width(win) - 1 do
      if vim.fn.screenstring(pos[1] + 1, col + 1) == icon then
        api.nvim_input_mouse("move", "", "", 0, pos[1], col)
        api.nvim_feedkeys(api.nvim_replace_termcodes("<LeftMouse><LeftRelease>", true, false, true), "mx", false)
        return
      end
    end
    error("Missing control " .. icon .. " in " .. title(win))
  end

  vim.o.columns, vim.o.lines = 180, 40
  -- Activate highlight inspection before drawing, to avoid stale grid ids.
  if api.nvim__inspect_cell then api.nvim__inspect_cell(1, 0, 0) end
  vim.cmd.cd(root)
  git("init", "-q", "-b", "main")
  git("config", "core.quotePath", "true")
  write("First.txt", { "tag old", "same", "line", "tail" })
  write("Second.txt", { "before" })
  git("add", ".")
  git("commit", "-qm", "Initial")
  git("update-ref", "refs/remotes/origin/master", "HEAD")
  write("First.txt", { "tag new", "same", "line", "extra", "tail" })
  write("Second.txt", { "after" })
  write("长文件名百分号%说明文档很长很长.txt", { "new" })
  local original_win = api.nvim_get_current_win()
  local layout = require("user.panel_layout")
  local project = Snacks.explorer({ cwd = root })
  wait(function() return project.list.win:win_valid() and project.list:count() >= 2 end, "Project tree missing")
  assert(api.nvim_win_get_width(project.list.win.win) == layout.sidebar())
  project:close()
  local snacks = require("user.snacks")
  local terminal = snacks.terminal({ "cat" })
  wait(function() return terminal:win_valid() end, "Terminal missing")
  assert(api.nvim_win_get_height(terminal.win) == 10)
  api.nvim_win_set_height(terminal.win, 12)
  snacks.terminal({ "cat" })
  snacks.terminal({ "cat" })
  wait(function() return terminal:win_valid() and api.nvim_win_get_height(terminal.win) == 12 end,
    "Manual terminal resize was lost")
  vim.fn.chansend(vim.bo[terminal.buf].channel, string.char(4))
  wait(function() return not terminal:win_valid() end, "Test terminal did not exit")
  api.nvim_feedkeys(",gd", "mx", false)
  local session
  wait(function()
    local lib = package.loaded["codediff.ui.lifecycle"]
    session = lib and lib.get_session(api.nvim_get_current_tabpage())
    return session and title(session.original_win):find("First.txt", 1, true)
      and title(session.modified_win):find("2 changes", 1, true)
  end, "Missing comparison titles")
  local view = session.panel.view
  assert(title(view.winid):find("origin/master", 1, true))
  assert(title(session.original_win):find("1/3", 1, true))
  assert(title(session.modified_win):find("Working Tree", 1, true))
  assert(vim.wo[view.winid].winhighlight:find("UserDiffTree", 1, true))
  assert(api.nvim_win_get_width(view.winid) == 40)
  local function rows() return api.nvim_buf_get_lines(view.bufnr, 0, -1, false) end
  local tree = rows()
  assert(tree[2]:find("▾", 1, true) and tree[2]:find("app/src/main  3 files", 1, true), vim.inspect(tree))
  assert(tree[5]:match("…%.txt%s+%?%?%s*$"), "Missing extension or status for long CJK name")
  if api.nvim__inspect_cell then
    vim.cmd("redraw!")
    local function background(win, line, col)
      local pos = vim.fn.screenpos(win, line, col)
      return api.nvim__inspect_cell(1, pos.row - 1, pos.col - 1)[2].background
    end
    local function bg(name) return api.nvim_get_hl(0, { name = name, link = false }).bg end
    for _, win in ipairs({ session.original_win, session.modified_win }) do
      assert(background(win, 1, 1) == bg("UserDiffChanged"), "Replacement lost its line tint")
      assert(background(win, 1, 5) == bg("UserDiffToken"), "Replacement lost its word tint")
    end
    assert(background(session.modified_win, 4, 1) == bg("CodeDiffLineInsert"), "Addition was tinted as a replacement")
  end

  click(session.modified_win, "↓")
  wait(function() return api.nvim_win_get_cursor(session.modified_win)[1] == 4 end, "Next change failed")
  click(session.modified_win, "↑")
  wait(function() return api.nvim_win_get_cursor(session.modified_win)[1] == 1 end, "Previous change failed")
  click(session.original_win, "→")
  wait(function() return title(session.original_win):find("Second.txt", 1, true)
    and title(session.original_win):find("2/3", 1, true) end, "Stale file progress")
  click(session.original_win, "→")
  wait(function() return session.single_side == "modified" and title(session.modified_win):find("%说明", 1, true)
    and title(session.modified_win):find("3/3", 1, true) end, "Single-file view or literal percent was lost")
  click(session.modified_win, "←")
  wait(function() return title(session.original_win):find("Second.txt", 1, true)
    and title(session.modified_win):find("1 change", 1, true) end, "Pair did not return")

  vim.o.columns = 104
  api.nvim_exec_autocmds("VimResized", {})
  wait(function() return api.nvim_win_get_width(view.winid) == 23 end, "Explorer did not shrink")
  -- Headless mode does not dispatch WinResized until control returns to the main loop.
  view.tree:render()
  for _, row in ipairs(rows()) do assert(vim.fn.strdisplaywidth(row) <= 23, row) end
  assert(rows()[5]:match("…%.txt%s+%?%?%s*$"))
  assert(not title(session.original_win):find("←", 1, true), "Narrow header still crowded")

  local win = session.modified_win
  api.nvim_set_current_win(win)
  api.nvim_win_set_buf(original_win, session.modified_bufnr)
  api.nvim_win_set_buf(win, api.nvim_create_buf(false, true))
  wait(function() return title(win) == "" and title(session.original_win) == "" end, "Asymmetric headers")
  assert(vim.wo[win].numberwidth == vim.wo[original_win].numberwidth and not vim.wo[win].winhighlight:find("UserDiff"))
  api.nvim_win_set_buf(win, session.modified_bufnr)
  wait(function() return title(win):find("Working Tree", 1, true) end, "Missing header after return")
  require("user.codediff_panel").close(api.nvim_get_current_tabpage())
  assert(title(win) == "" and vim.wo[win].signcolumn == vim.wo[original_win].signcolumn)
  assert(not vim.wo[win].winhighlight:find("UserDiff") and not vim.wo[original_win].winhighlight:find("UserDiff"))
  print("Compact panels: tree, terminal, colors, mouse, single file, resize and shared-buffer cleanup passed")
end, debug.traceback)

vim.cmd.cd(cwd)
vim.fn.delete(root, "rf")
if not ok then
  print(err)
  vim.cmd("cquit 1")
end
vim.cmd("qa!")
