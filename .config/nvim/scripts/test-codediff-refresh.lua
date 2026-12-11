-- Run with the normal config: nvim --headless -i NONE -n '+luafile scripts/test-codediff-refresh.lua'
local api = vim.api
local cwd = vim.fn.getcwd()
local root = vim.fn.tempname()
vim.fn.mkdir(root, "p")

local ok, err = xpcall(function()
  vim.o.columns = 240
  local function git(...)
    return vim.system({ "git", "-C", root, "-c", "user.name=Test",
      "-c", "user.email=test@example.com", ... }, { text = true }):wait()
  end
  local function commit(text)
    vim.fn.writefile({ "unchanged header", text, "unchanged footer" }, root .. "/Merge.txt")
    assert(git("add", "Merge.txt").code == 0)
    assert(git("commit", "-qm", text).code == 0)
  end
  local function idle()
    local done = false
    vim.schedule(function() done = true end)
    assert(vim.wait(1000, function() return done end, 1))
  end
  local function press(key)
    api.nvim_feedkeys(key, "mx", false)
  end

  assert(git("init", "-q", "-b", "main").code == 0)
  commit("base")
  assert(git("switch", "-qc", "incoming").code == 0)
  commit("incoming")
  assert(git("switch", "-q", "main").code == 0)
  commit("current")
  assert(git("merge", "incoming").code == 1)
  vim.cmd.cd(root)
  vim.cmd.CodeDiff()

  local lifecycle = require("codediff.ui.lifecycle")
  local tab, session
  assert(vim.wait(3000, function()
    tab = api.nvim_get_current_tabpage()
    session = lifecycle.get_session(tab)
    return session and session.result_bufnr and session.conflict_blocks and #session.conflict_blocks == 1
  end, 10), "CodeDiff did not load the conflicted file")
  api.nvim_set_current_win(session.result_win)
  api.nvim_win_set_cursor(session.result_win, { 2, 0 })
  local review = require("user.codediff_review")
  local controls = require("user.codediff_merge_controls")
  review.refresh(tab)
  controls.refresh(true)
  idle()
  assert(vim.fn.maparg("mf", "n", false, true).buffer == 1)
  assert(vim.wo[session.result_win].winbar:find("1 unresolved", 1, true))

  local scopes, counts = 0, 0
  local begin_scope, remaining = lifecycle.begin_keymap_scope, controls.remaining
  lifecycle.begin_keymap_scope = function(...)
    scopes = scopes + 1
    return begin_scope(...)
  end
  controls.remaining = function(...)
    counts = counts + 1
    return remaining(...)
  end
  for i = 1, 30 do
    api.nvim_win_set_cursor(session.result_win, { i % 3 + 1, 0 })
    api.nvim_exec_autocmds("CursorMoved", { modeline = false })
  end
  idle()
  assert(scopes == 0 and counts == 0, "Cursor motion repeated keymap or conflict refreshes")
  lifecycle.begin_keymap_scope, controls.remaining = begin_scope, remaining

  api.nvim_win_set_cursor(session.result_win, { 2, 0 })
  press("ml")
  assert(vim.wait(2000, function()
    return vim.wo[session.result_win].winbar:find("0 unresolved", 1, true)
  end, 10), "Resolving the conflict did not update the winbar")
  press("mz")
  assert(vim.wait(2000, function()
    return vim.wo[session.result_win].winbar:find("1 unresolved", 1, true)
  end, 10), "Undo did not update the conflict count")
  press("ml")
  api.nvim_buf_set_lines(session.result_bufnr, -1, -1, false, { "manual edit" })
  press("mf")
  assert(vim.wait(3000, function()
    local file = session.panel.data.current_selection
    return not session.merge and file and file.path == "Merge.txt" and file.group == "staged"
  end, 10), "Apply Changes did not open the staged diff")
  assert(git("ls-files", "--unmerged").stdout == "")
  assert(git("show", ":Merge.txt").stdout == "unchanged header\ncurrent\nunchanged footer\nmanual edit\n")
  print("CodeDiff: stable refresh, conflict count, undo, and Apply Changes passed")
end, debug.traceback)

vim.cmd.cd(cwd)
vim.fn.delete(root, "rf")
if not ok then print(err); vim.cmd.cquit(1) else vim.cmd("qa!") end
