-- Run with the normal config: nvim --headless -i NONE -n '+luafile scripts/test-codediff-local-review.lua'
local api = vim.api
local root, cwd = vim.fn.tempname(), vim.fn.getcwd()
vim.fn.mkdir(root, "p")
root = assert(vim.uv.fs_realpath(root))

local ok, err = xpcall(function()
  local function git(...)
    local result = vim.system({ "git", "-C", root, "-c", "user.name=Test", "-c", "user.email=test@example.com",
      "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false", ... }, { text = true }):wait()
    assert(result.code == 0, result.stderr)
    return vim.trim(result.stdout)
  end
  local function write(name, content)
    assert(vim.fn.writefile({ content }, root .. "/" .. name) == 0)
  end
  local function press(key)
    api.nvim_feedkeys(key, "mx", false)
  end
  local function open(key, base)
    local previous = api.nvim_get_current_tabpage()
    press(key)
    local session
    assert(vim.wait(3000, function()
      local tab = api.nvim_get_current_tabpage()
      local lifecycle = package.loaded["codediff.ui.lifecycle"]
      session = lifecycle and lifecycle.get_session(tab)
      local data = session and session.panel and session.panel.data
      return tab ~= previous and data and data.base_revision == base and data.status_result
        and (not base or data.target_revision == "WORKING")
    end, 10), "Wrong comparison base for " .. key)
    return session.panel.data.status_result
  end
  local function paths(files)
    local names = vim.tbl_map(function(file) return file.path end, files)
    table.sort(names)
    return names
  end

  git("init", "-q", "-b", "main")
  write("base.txt", "base")
  vim.cmd.cd(root)
  assert(vim.deep_equal(paths(open(",gl").unstaged), { "base.txt" }), "Unborn branch did not show Git status")
  git("add", "base.txt")
  git("commit", "-qm", "root")
  local master = git("rev-parse", "HEAD")
  git("update-ref", "refs/remotes/origin/master", master)

  for _, name in ipairs({ "older.txt", "staged.txt", "unstaged.txt" }) do write(name, "older commit") end
  git("add", ".")
  git("commit", "-qm", "older branch change")
  local parent = git("rev-parse", "HEAD")
  git("config", "remote.origin.url", ".")
  git("config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*")
  git("config", "branch.main.remote", "origin")
  git("config", "branch.main.merge", "refs/heads/main")
  git("update-ref", "refs/remotes/origin/main", parent)
  write("latest.txt", "latest commit")
  git("add", "latest.txt")
  git("commit", "-qm", "latest change")
  write("staged.txt", "staged edit")
  git("add", "staged.txt")
  write("unstaged.txt", "unstaged edit")
  write("untracked.txt", "untracked edit")
  local expected = { "latest.txt", "staged.txt", "unstaged.txt", "untracked.txt" }
  local status = git("status", "--porcelain")
  assert(vim.deep_equal(paths(open(",gl", parent).unstaged), expected), "Local Diff selected the wrong files")
  local divergent = git("commit-tree", "HEAD^{tree}", "-p", parent, "-m", "upstream-only commit")
  git("update-ref", "refs/remotes/origin/main", divergent)
  assert(vim.deep_equal(paths(open(",gl", parent).unstaged), expected), "Diverged branch did not use the merge base")
  assert(require("user.codediff_review").selected_base(root) == "refs/remotes/origin/master",
    "Local Diff changed the branch review base")
  table.insert(expected, 2, "older.txt")
  assert(vim.deep_equal(paths(open(",gd", master).unstaged), expected), "Branch review lost the older branch change")
  assert(git("status", "--porcelain") == status, "Opening a diff changed the index or worktree")
  require("lazy").load({ plugins = { "which-key.nvim" } })
  assert(vim.fn.maparg(",ga", "n", false, true).desc == "Annotate Line", "Line blame mapping is missing")
  git("update-ref", "refs/remotes/origin/main", "HEAD")
  local synced = open(",gl")
  assert(vim.deep_equal(paths(synced.staged), { "staged.txt" }))
  assert(vim.deep_equal(paths(synced.unstaged), { "unstaged.txt", "untracked.txt" }))
  git("config", "--unset", "branch.main.merge")
  local no_upstream = open(",gl")
  assert(vim.deep_equal(paths(no_upstream.staged), paths(synced.staged)))
  assert(vim.deep_equal(paths(no_upstream.unstaged), paths(synced.unstaged)))
  print("CodeDiff: unborn, synced, ahead, diverged, and no-upstream branch behavior passed")
end, debug.traceback)

vim.cmd.cd(cwd)
vim.fn.delete(root, "rf")
if not ok then print(err); vim.cmd.cquit(1) else vim.cmd("qa!") end
