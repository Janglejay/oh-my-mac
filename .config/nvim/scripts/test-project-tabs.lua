-- nvim --headless -i NONE -n '+luafile scripts/test-project-tabs.lua'
local api = vim.api
local tmp, cwd = vim.fn.tempname(), vim.fn.getcwd()
vim.fn.mkdir(tmp, "p")
tmp = assert(vim.uv.fs_realpath(tmp))
local ok, err = xpcall(function()
  assert(not vim.g.neovide)
  vim.o.columns, vim.o.lines = 180, 42
  local function project(name)
    local root = tmp .. "/" .. name
    vim.fn.mkdir(root, "p")
    vim.fn.writefile({ "base", "second line" }, root .. "/README.md")
    return root
  end
  local a, b = project("local"), project("remote hint")
  local function git(...)
    local result = vim.system({ "git", "-C", a, "-c", "user.name=Test", "-c", "user.email=test@example.com",
      "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false", ... }):wait()
    assert(result.code == 0, result.stderr)
  end
  git("init", "-q", "-b", "main")
  git("add", "README.md")
  git("commit", "-qm", "base")
  vim.fn.writefile({ "changed", "second line" }, a .. "/README.md")
  vim.fn.mkdir(b .. "/.git", "p")
  local windows = require("user.project_windows")
  local hints = { { root = b, pid = 111, focused_at = 1 }, { root = a, pid = 222, focused_at = 2 } }
  windows.open = function() return hints end
  windows.terminals = function() return {} end
  local calls = 0
  windows.focus = function() calls = calls + 1; return false end
  local function wait(check, why)
    assert(vim.wait(2500, check, 10), why)
  end
  local function keys(input) api.nvim_feedkeys(vim.keycode(input), "mx", false) end
  local function switch(expected)
    keys("gw")
    local picker
    wait(function()
      for _, p in ipairs(Snacks.picker.get()) do
        if p.opts.title == "Switch Project" then picker = p end
      end
      return picker and picker:current() and picker.list:count() == 2
    end, "Expected one row per project")
    assert(picker:current().root == expected, "Wrong previous project")
    picker:action("confirm")
    wait(function() return vim.fn.getcwd() == expected end, "Unexpected local directory")
    assert(require("user.navigation").root() == expected)
    assert(calls == 0, "Terminal attempted to activate a GUI")
  end
  vim.cmd.cd(a)
  vim.cmd.edit(a .. "/README.md")
  local first = api.nvim_get_current_tabpage()
  local tree = Snacks.explorer({ cwd = a })
  wait(function() return tree.list.win:win_valid() end, "Missing explorer")
  vim.cmd.wincmd("l")
  api.nvim_win_set_cursor(0, { 2, 3 })
  switch(b)
  local second = api.nvim_get_current_tabpage()
  assert(second ~= first and api.nvim_buf_get_name(0) == b .. "/README.md")
  assert(vim.fn.haslocaldir(-1, 0) == 1 and vim.fn.getcwd(-1, -1) == a)
  local other = Snacks.explorer({ cwd = b })
  wait(function() return other.list.win:win_valid() end, "Missing second explorer")
  vim.cmd.wincmd("l")
  hints = {}
  switch(a)
  assert(api.nvim_get_current_tabpage() == first and #api.nvim_list_tabpages() == 2)
  assert(vim.deep_equal(api.nvim_win_get_cursor(0), { 2, 3 }))
  assert(tree:cwd() == a and other:cwd() == b, "Project trees changed roots")
  keys("gt")
  assert(vim.fn.getcwd() == b and tree:cwd() == a and other:cwd() == b, "gt changed the background tree")
  keys("gT")
  assert(vim.fn.getcwd() == a and tree:cwd() == a and other:cwd() == b, "gT changed the background tree")
  keys(",gl")
  local review
  wait(function()
    local lib = package.loaded["codediff.ui.lifecycle"]
    review = lib and lib.get_session(api.nvim_get_current_tabpage())
    return review and review.stored_diff_result and review.panel.view
  end, "No CodeDiff review")
  local review_tab = api.nvim_get_current_tabpage()
  api.nvim_set_current_win(review.modified_win)
  switch(b)
  assert(api.nvim_get_current_tabpage() == second)
  switch(a)
  assert(api.nvim_get_current_tabpage() == review_tab and #api.nvim_list_tabpages() == 3)
  assert(require("codediff.ui.lifecycle").get_session(review_tab) == review)
  assert(tree:cwd() == a and other:cwd() == b)
  print("Terminal projects: local tabs, directory isolation, cursor, no GUI activation and Diff return passed")
end, debug.traceback)
vim.cmd.cd(cwd)
vim.fn.delete(tmp, "rf")
if not ok then print(err); vim.cmd.cquit(1) else vim.cmd("qa!") end
