-- Run with the normal config: nvim --headless -i NONE -n '+luafile scripts/test-codediff-navigation.lua'
local api = vim.api
local root, cwd = vim.fn.tempname(), vim.fn.getcwd()
vim.fn.mkdir(root, "p")

local ok, err = xpcall(function()
  vim.o.columns, vim.o.lines = 200, 40
  local function run_git(...)
    local result = vim.system({ "git", "-C", root, "-c", "user.name=Test", "-c", "user.email=test@example.com",
      "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false", ... }, { text = true }):wait()
    return result
  end
  local function git(...)
    local result = run_git(...)
    assert(result.code == 0, result.stderr)
  end
  local function commit(message)
    git("add", ".")
    git("commit", "-qm", message)
  end
  local function keys(input)
    api.nvim_feedkeys(api.nvim_replace_termcodes(input, true, false, true), "mx", false)
  end

  local first, second, target = root .. "/First.txt", root .. "/Second.txt", root .. "/Target.txt"
  local lines = { "call Target" }
  for i = 2, 180 do lines[i] = ("line %d"):format(i) end
  vim.fn.writefile(lines, first)
  vim.fn.writefile({ "old" }, second)
  vim.fn.writefile(lines, target)
  local conflict, second_conflict = root .. "/Merge.txt", root .. "/ZMerge.txt"
  local base_lines = vim.deepcopy(lines)
  base_lines[140] = "base conflict"
  vim.fn.writefile(base_lines, conflict)
  vim.fn.writefile({ "base" }, second_conflict)
  git("init", "-q", "-b", "main")
  commit("Base")
  table.insert(lines, 3, "inserted line")
  vim.fn.writefile(lines, first)
  vim.fn.writefile({ "new" }, second)
  vim.cmd.cd(root)
  vim.cmd("CodeDiff HEAD")
  local lifecycle = require("codediff.ui.lifecycle")
  local tab, session
  assert(vim.wait(3000, function()
    tab = api.nvim_get_current_tabpage()
    session = lifecycle.get_session(tab)
    return session and vim.uv.fs_realpath(api.nvim_buf_get_name(session.modified_bufnr)) == vim.uv.fs_realpath(first)
      and vim.wo[session.original_win].scrollbind and vim.wo[session.modified_win].scrollbind
  end, 10), "CodeDiff did not render the first file")

  local client = { id = 1, offset_encoding = "utf-8", server_capabilities = {} }
  local position = { line = 99, character = 0 }
  vim.lsp.get_clients = function() return { client } end
  vim.lsp.get_client_by_id = function() return client end
  vim.lsp.buf_request_all = function(_, method, _, callback)
    assert(method == "textDocument/definition")
    vim.schedule(function()
      callback({ [client.id] = { result = {
        uri = vim.uri_from_fname(target), range = { start = position, ["end"] = position },
      } } })
    end)
    return function() end
  end

  local function top(win)
    return api.nvim_win_call(win, vim.fn.winsaveview).topline
  end
  local function select_file(name, mouse)
    local explorer = session.panel.view
    api.nvim_set_current_win(explorer.winid)
    for line = 1, api.nvim_buf_line_count(explorer.bufnr) do
      local node = explorer.tree:get_node(line)
      if node and node.data and node.data.path == name then
        api.nvim_win_set_cursor(explorer.winid, { line, 0 })
        if mouse then
          -- Invoke the same buffer-local action as double-click on this row.
          assert(vim.fn.maparg("<2-LeftMouse>", "n", false, true).callback)()
        else
          keys("<CR>")
        end
        return
      end
    end
    error("Missing explorer row for " .. name)
  end
  local function at_target()
    return vim.uv.fs_realpath(api.nvim_buf_get_name(0)) == vim.uv.fs_realpath(target)
  end
  local function bound()
    return vim.wo[session.original_win].scrollbind and vim.wo[session.modified_win].scrollbind
  end
  local function jump(win)
    api.nvim_set_current_win(win or session.modified_win)
    api.nvim_win_set_cursor(0, { 1, 5 })
    vim.cmd.redraw()
    keys("gd")
    assert(vim.wait(2000, at_target, 10), "gd did not reach its definition")
  end

  api.nvim_set_current_win(session.modified_win)
  require("user.lsp.handlers").on_attach(client, session.modified_bufnr)
  vim.cmd.redraw()
  local peer_top = top(session.original_win)
  jump()
  keys("20<C-e>")
  vim.cmd.redraw()
  assert(top(session.original_win) == peer_top, "A definition buffer scrolled the comparison pane")
  assert(not vim.wo[session.modified_win].scrollbind, "The definition buffer inherited scrollbind")
  keys("<C-o>")
  assert(vim.wait(2000, function()
    return api.nvim_get_current_buf() == session.modified_bufnr and bound()
  end, 10), "Ctrl-O did not restore the working diff")
  assert(lifecycle.get_session(tab) == session and top(session.original_win) == peer_top)
  assert(vim.deep_equal(api.nvim_win_get_cursor(0), { 1, 5 }), "Ctrl-O lost the source position")
  local left, right = top(session.original_win), top(session.modified_win)
  keys("20<C-e>")
  vim.cmd.redraw()
  assert(top(session.original_win) - left == 19 and top(session.modified_win) - right == 20,
    "Both panes must scroll together after returning, accounting for the inserted line")

  jump()
  vim.cmd.tabnew()
  api.nvim_set_current_tabpage(tab)
  assert(at_target(), "Tab switch replaced the temporary definition")
  keys("<C-o>")
  assert(vim.wait(2000, function()
    return api.nvim_get_current_buf() == session.modified_bufnr and bound()
  end, 10), "Ctrl-O did not restore the diff after switching tabs")

  jump()
  select_file("First.txt", true)
  assert(vim.wait(2000, function()
    return api.nvim_win_get_buf(session.modified_win) == session.modified_bufnr and bound()
  end, 10), "Selecting the same file did not restore its comparison")
  select_file("Second.txt", false)
  assert(vim.wait(2000, function()
    return vim.uv.fs_realpath(api.nvim_buf_get_name(session.modified_bufnr)) == vim.uv.fs_realpath(second)
      and session.stored_diff_result and bound()
  end, 10), "Selecting another file did not refresh both diff panes")
  assert(api.nvim_buf_get_lines(session.original_bufnr, 0, 1, false)[1] == "old")
  assert(api.nvim_buf_get_lines(session.modified_bufnr, 0, 1, false)[1] == "new")

  select_file("First.txt", false)
  assert(vim.wait(2000, function()
    return vim.uv.fs_realpath(api.nvim_buf_get_name(session.modified_bufnr)) == vim.uv.fs_realpath(first)
      and session.stored_diff_result and bound()
  end, 10), "Selecting the original file again did not reestablish its diff")
  jump()
  select_file("Second.txt", true)
  assert(vim.wait(2000, function()
    return vim.uv.fs_realpath(api.nvim_buf_get_name(session.modified_bufnr)) == vim.uv.fs_realpath(second)
      and session.stored_diff_result and bound()
  end, 10), "The explorer could not replace a detached comparison with another file")

  local old_tab, old_session = tab, session
  local old_panel = session.panel.view
  api.nvim_win_close(session.modified_win, false)
  if api.nvim_win_is_valid(session.original_win) then api.nvim_win_close(session.original_win, false) end
  assert(vim.wait(2000, function()
    return not lifecycle.get_session(old_tab) and api.nvim_win_is_valid(old_panel.winid)
      and vim.fn.maparg("<CR>", "n", false, true).desc == "Reopen Diff or Toggle Directory"
  end, 10), "Closing the comparison panes left an unusable explorer")
  for line = 1, api.nvim_buf_line_count(old_panel.bufnr) do
    local node = old_panel.tree:get_node(line)
    if node and node.data and node.data.type == "group" then
      api.nvim_win_set_cursor(old_panel.winid, { line, 0 })
      local expanded = node:is_expanded()
      keys("<CR>")
      assert(node:is_expanded() ~= expanded, "Enter did not toggle the remaining explorer group")
      keys("<CR>")
      assert(node:is_expanded() == expanded, "Enter did not restore the explorer group")
      break
    end
  end
  select_file("First.txt", false)
  assert(vim.wait(2000, function()
    tab = api.nvim_get_current_tabpage()
    local candidate = lifecycle.get_session(tab)
    if not candidate or candidate == old_session or not candidate.stored_diff_result then return false end
    session = candidate
    return vim.uv.fs_realpath(api.nvim_buf_get_name(session.modified_bufnr)) == vim.uv.fs_realpath(first) and bound()
  end, 10), "Enter in the remaining explorer did not reopen the selected comparison")
  assert(not api.nvim_tabpage_is_valid(old_tab), "The old explorer-only tab was left behind")
  assert(session.panel.data.base_revision == old_session.panel.data.base_revision, "Reopening changed the comparison base")
  lifecycle.close(tab)
  commit("Review changes")
  git("switch", "-qc", "codex/test-incoming")
  local incoming = vim.deepcopy(base_lines)
  incoming[140] = "incoming conflict"
  table.insert(incoming, 30, "unrelated incoming insertion")
  table.insert(incoming, 30, "another incoming insertion")
  vim.fn.writefile(incoming, conflict)
  vim.fn.writefile({ "theirs" }, second_conflict)
  commit("Incoming")
  git("switch", "-q", "main")
  local ours = vim.deepcopy(base_lines)
  ours[140] = "current conflict"
  table.remove(ours, 80)
  vim.fn.writefile(ours, conflict)
  vim.fn.writefile({ "ours" }, second_conflict)
  commit("Current")
  local function merge_and_open()
    local merge = run_git("merge", "codex/test-incoming")
    assert(merge.code == 1 and merge.stdout:find("CONFLICT", 1, true), "The test merge must create a conflict")
    vim.cmd.CodeDiff()
    assert(vim.wait(3000, function()
      tab = api.nvim_get_current_tabpage()
      session = lifecycle.get_session(tab)
      return session and session.result_bufnr and bound() and vim.wo[session.result_win].scrollbind
    end, 10), "CodeDiff did not render the merge result")
  end
  merge_and_open()
  local result = session.result_bufnr
  local function abort_with(key, before_answer)
    local getcharstr = vim.fn.getcharstr
    local prompted = false
    vim.fn.getcharstr = function()
      prompted = true
      if before_answer then before_answer() end
      return key
    end
    keys("mB")
    vim.fn.getcharstr = getcharstr
    return prompted
  end
  assert(vim.bo[result].modified, "CodeDiff must mark the generated Result modified")
  assert(abort_with("N"), "mB must prompt when the only modified buffer is the generated Result")
  assert(run_git("rev-parse", "--verify", "MERGE_HEAD").code == 0, "N must leave the merge in progress")
  local block = assert(session.conflict_blocks[1])
  assert(#session.conflict_blocks == 1, "Expected one conflict plus independent changes")
  local tracking = require("codediff.ui.conflict.tracking")
  local function conflict_row()
    vim.cmd.redraw()
    local rows = {}
    for _, side in ipairs({ "original", "result", "modified" }) do
      local win, buf = session[side .. "_win"], session[side .. "_bufnr"]
      rows[#rows + 1] = vim.fn.screenpos(win, tracking.get_block_start_line(session, block, buf), 1).row
    end
    assert(rows[1] > 0 and rows[1] == rows[2] and rows[2] == rows[3],
      "The three conflict blocks must occupy the same visible screen row: " .. vim.inspect(rows))
    return rows[2]
  end
  assert(vim.wait(2000, function()
    return vim.wo[session.result_win].winbar:find("Conflict #1/1", 1, true)
  end, 10), "Merge view did not expose the conflict locator")
  conflict_row()
  api.nvim_set_current_win(session.result_win)
  keys("gg")
  keys("mc")
  local row = conflict_row()
  keys("3<C-e>")
  assert(conflict_row() == row - 3, "All three panes must scroll the conflict together")
  keys("gg")
  keys("142G")
  conflict_row()
  keys("gg")
  keys("]c]c]c")
  conflict_row()
  api.nvim_buf_set_lines(result, 0, 0, false, { "unsaved merge edit" })
  assert(not abort_with("Y"), "mB must protect a manually edited Result")
  assert(run_git("rev-parse", "--verify", "MERGE_HEAD").code == 0)
  require("user.lsp.handlers").on_attach(client, result)
  jump(session.result_win)
  assert(not vim.wo[session.result_win].scrollbind)
  keys("<C-o>")
  assert(vim.wait(2000, function()
    return api.nvim_get_current_buf() == result and bound() and vim.wo[session.result_win].scrollbind
  end, 10), "Ctrl-O did not restore all three merge panes")
  assert(vim.bo[result].modified and api.nvim_buf_get_lines(result, 0, 1, false)[1] == "unsaved merge edit")
  assert(vim.api.nvim_win_get_cursor(0)[1] == 1, "Returning from gd must preserve the jump position")
  keys("mc")
  conflict_row()
  keys("ml")
  assert(vim.wait(2000, function()
    return require("user.codediff_merge_controls").remaining(session) == 0
  end, 10), "Accept Left did not resolve the conflict")
  conflict_row()
  keys("mf")
  assert(vim.wait(3000, function()
    return run_git("ls-files", "--unmerged", "--", "Merge.txt").stdout == ""
  end, 20), "Apply Changes did not mark the file as resolved in Git")
  local staged = run_git("show", ":Merge.txt").stdout
  assert(staged:find("current conflict", 1, true) and not staged:find("incoming conflict", 1, true))
  assert(staged:find("unsaved merge edit", 1, true), "Apply Changes lost the manual edit")
  assert(vim.wait(3000, function()
    local selection = session.panel.data.current_selection
    return not session.merge and selection and selection.path == "Merge.txt" and selection.group == "staged"
  end, 10), "Apply Changes did not return to the staged comparison")
  print("CodeDiff: navigation, explorer reopening, three-pane conflict alignment and Apply Changes passed")

  assert(lifecycle.close(tab))
  git("merge", "--abort")
  vim.cmd.checktime()
  merge_and_open()
  result = session.result_bufnr
  assert(abort_with("Y", function()
    api.nvim_buf_set_lines(result, 0, 0, false, { "edit during confirmation" })
  end))
  assert(run_git("rev-parse", "--verify", "MERGE_HEAD").code == 0, "mB discarded an edit made during confirmation")
  assert(api.nvim_buf_get_lines(result, 0, 1, false)[1] == "edit during confirmation")
  api.nvim_buf_set_lines(result, 0, 1, false, {})

  select_file("ZMerge.txt", false)
  assert(vim.wait(3000, function()
    return session.result_bufnr ~= result
      and vim.fs.basename(api.nvim_buf_get_name(session.result_bufnr)) == "ZMerge.txt"
  end, 10), "The second conflict did not open")
  local other_result = session.result_bufnr
  assert(vim.bo[result].modified and vim.bo[other_result].modified, "Both generated results must still be loaded")
  local regular = vim.fn.bufadd(second)
  vim.fn.bufload(regular)
  api.nvim_buf_set_lines(regular, 0, 0, false, { "unrelated unsaved edit" })
  api.nvim_set_current_win(session.panel.view.winid)
  assert(not abort_with("Y"), "mB must protect other unsaved files in the repository")
  assert(api.nvim_buf_get_lines(regular, 0, 1, false)[1] == "unrelated unsaved edit")
  api.nvim_buf_call(regular, function() vim.cmd("edit!") end)

  assert(abort_with("Y"), "mB from the explorer must accept both untouched Results")
  assert(run_git("rev-parse", "--verify", "MERGE_HEAD").code ~= 0, "Y did not abort the Git merge")
  assert(run_git("ls-files", "--unmerged").stdout == "", "The index still has conflicts")
  assert(vim.deep_equal(vim.fn.readfile(conflict), ours))
  assert(vim.deep_equal(api.nvim_buf_get_lines(result, 0, -1, false), ours) and not vim.bo[result].modified)
  assert(vim.deep_equal(api.nvim_buf_get_lines(other_result, 0, -1, false), { "ours" }) and not vim.bo[other_result].modified)
  assert(not lifecycle.get_session(tab), "The aborted merge view was left open")
  print("CodeDiff: Abort Merge confirmation, unsaved guards, multiple Results and view cleanup passed")
end, debug.traceback)
vim.cmd.cd(cwd)
vim.fn.delete(root, "rf")
if not ok then print(err); vim.cmd.cquit(1) else vim.cmd("qa!") end
