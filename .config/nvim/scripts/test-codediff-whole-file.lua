-- nvim --headless -i NONE -n '+luafile scripts/test-codediff-whole-file.lua'
local api = vim.api
local root, cwd = vim.fn.tempname(), vim.fn.getcwd()
vim.fn.mkdir(root, "p")
root = vim.uv.fs_realpath(root)

local ok, err = xpcall(function()
  local function git(...)
    local result = vim.system({ "git", "-C", root, "-c", "user.name=Test", "-c", "user.email=test@example.com",
      "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false", ... }):wait()
    assert(result.code == 0, result.stderr)
  end
  local function write(name, text)
    assert(vim.fn.writefile({ text, text .. " two", text .. " three" }, root .. "/" .. name) == 0)
  end
  local function keys(input)
    api.nvim_feedkeys(vim.keycode(input), "mx", false)
  end
  local function wait(check, msg)
    assert(vim.wait(3000, check, 10), msg)
  end
  local function title(win)
    if not win or not api.nvim_win_is_valid(win) then return "" end
    return api.nvim_eval_statusline(vim.wo[win].winbar, { winid = win, use_winbar = true }).str
  end
  vim.o.columns, vim.o.lines = 178, 36
  git("init", "-q", "-b", "main")
  write("Deleted.txt", "deleted")
  write("Modified.txt", "old")
  write("Target.txt", "definition")
  git("add", ".")
  git("commit", "-qm", "base")
  git("update-ref", "refs/remotes/origin/master", "HEAD")
  write("Added.txt", "new")
  git("add", "Added.txt")
  git("commit", "-qm", "addition")
  write("Modified.txt", "changed")
  vim.fn.delete(root .. "/Deleted.txt")
  write("Untracked.txt", "extra")
  vim.cmd.cd(root)
  local tab, session
  local function open(mapping)
    keys(mapping)
    wait(function()
      local lib = package.loaded["codediff.ui.lifecycle"]
      tab = api.nvim_get_current_tabpage()
      session = lib and lib.get_session(tab)
      return session and session.panel and session.panel.data.current_selection
    end, "No review for " .. mapping)
  end
  local function select_file(name, mouse)
    local view = session.panel.view
    api.nvim_set_current_win(view.winid)
    for line = 1, api.nvim_buf_line_count(view.bufnr) do
      local node = view.tree:get_node(line)
      if node and node.data and node.data.path == name then
        api.nvim_win_set_cursor(view.winid, { line, 0 })
        if mouse then
          assert(vim.fn.maparg("<2-LeftMouse>", "n", false, true).callback)()
        else
          keys("<CR>")
        end
        return
      end
    end
    error("Missing file " .. name)
  end
  local function check_file(name, added)
    local side = added and "modified" or "original"
    local other = added and "original" or "modified"
    local message = added and "No previous version" or "No current version"
    local group = added and "CodeDiffLineInsert" or "CodeDiffLineDelete"
    wait(function()
      return session.single_side == side and title(session[side .. "_win"]):find(name, 1, true)
        and title(session[other .. "_win"]):find(message, 1, true)
    end, "Missing comparison for " .. name)
    assert(api.nvim_win_get_position(session.original_win)[2] < api.nvim_win_get_position(session.modified_win)[2])
    local empty, content = session[other .. "_bufnr"], session[side .. "_bufnr"]
    assert(api.nvim_win_get_buf(session[side .. "_win"]) == content)
    assert(api.nvim_win_get_buf(session[other .. "_win"]) == empty)
    assert(not vim.bo[empty].modifiable and vim.bo[empty].readonly and vim.bo[empty].buftype == "nofile")
    assert(vim.deep_equal(api.nvim_buf_get_lines(empty, 0, -1, false), { "" }))
    local ns = api.nvim_create_namespace("codediff-highlight")
    wait(function()
      local marks = api.nvim_buf_get_extmarks(content, ns, 0, -1, { details = true })
      return #marks == 1 and marks[1][2] == 0 and marks[1][4].end_row == 3 and marks[1][4].hl_group == group
    end, "Missing full-file highlighting for " .. name)
  end
  open(",gd")
  check_file("Added.txt", true)
  local target = root .. "/Target.txt"
  local pos = { line = 1, character = 0 }
  vim.keymap.set("n", "gd", function()
    vim.lsp.util.show_document({ uri = vim.uri_from_fname(target), range = { start = pos, ["end"] = pos } },
      "utf-8", { focus = true, reuse_win = false })
  end, { buffer = session.modified_bufnr })
  for _, action in ipairs({ "jump back", "enter", "double click" }) do
    api.nvim_set_current_win(session.modified_win)
    keys("gd")
    wait(function() return api.nvim_buf_get_name(0) == target and title(session.modified_win) == "" end,
      "Definition did not replace the working pane")
    if action == "jump back" then
      keys("1gt")
      assert(api.nvim_get_current_tabpage() ~= tab)
      keys("2gt")
      assert(api.nvim_get_current_tabpage() == tab and api.nvim_buf_get_name(0) == target)
      keys("<C-o>")
    else
      select_file("Added.txt", action == "double click")
    end
    check_file("Added.txt", true)
  end
  local function replace_and_reselect(win, name, added)
    api.nvim_set_current_win(win)
    vim.cmd.edit(target)
    keys("1gt")
    keys("2gt")
    assert(require("codediff.ui.lifecycle").get_session(tab) == session, "A temporary buffer discarded the review")
    select_file(name)
    check_file(name, added)
  end
  replace_and_reselect(session.original_win, "Added.txt", true)
  select_file("Deleted.txt")
  check_file("Deleted.txt", false)
  replace_and_reselect(session.original_win, "Deleted.txt", false)
  select_file("Untracked.txt")
  check_file("Untracked.txt", true)
  select_file("Modified.txt")
  wait(function()
    return title(session.original_win):find("Modified.txt", 1, true) and title(session.modified_win):find("1 change", 1, true)
      and vim.wo[session.original_win].scrollbind and vim.wo[session.modified_win].scrollbind
  end, "Regular comparison did not recover")
  assert(api.nvim_buf_get_lines(session.original_bufnr, 0, 1, false)[1] == "old")
  assert(api.nvim_buf_get_lines(session.modified_bufnr, 0, 1, false)[1] == "changed")
  select_file("Deleted.txt")
  check_file("Deleted.txt", false)
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_get_name(buf):match("^codediff%-empty://") then
      assert(buf == session.modified_bufnr, "Stale empty pane was retained")
    end
  end
  api.nvim_set_current_win(session.modified_win)
  keys("q")
  wait(function() return not api.nvim_tabpage_is_valid(tab) end, "q on empty side did not close review")
  git("add", "Untracked.txt", "Deleted.txt")
  open(",gl")
  select_file("Untracked.txt")
  check_file("Untracked.txt", true)
  select_file("Deleted.txt")
  check_file("Deleted.txt", false)
  print("CodeDiff: added, deleted, untracked, staged, definition return, reselect, tabs and close passed")
end, debug.traceback)
vim.cmd.cd(cwd)
vim.fn.delete(root, "rf")
if not ok then print(err); vim.cmd.cquit(1) else vim.cmd("qa!") end
