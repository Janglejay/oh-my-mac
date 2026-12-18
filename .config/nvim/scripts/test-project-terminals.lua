-- nvim --headless -i NONE -n '+luafile scripts/test-project-terminals.lua'
-- Two independent TUI processes opened on directories outside the shell cwd.
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
tmp = assert(vim.uv.fs_realpath(tmp))
local jobs = {}
local function call(job, code, ...)
  return vim.rpcrequest(job, "nvim_exec_lua", code, { ... })
end
local function wait(check, reason)
  assert(vim.wait(3500, check, 20), reason)
end
local function start(name)
  local root = tmp .. "/" .. name
  vim.fn.mkdir(root, "p")
  vim.fn.writefile({ "example" }, root .. "/file.txt")
  local job = vim.fn.jobstart({ vim.v.progpath, "--embed", "-i", "NONE", "-n", root }, {
    cwd = tmp, rpc = true, env = { XDG_STATE_HOME = tmp },
  })
  assert(job > 0)
  jobs[job] = true
  vim.rpcrequest(job, "nvim_set_client_info", "nvim-tui", { major = 1 }, "ui", vim.empty_dict(), vim.empty_dict())
  vim.rpcrequest(job, "nvim_ui_attach", 150, 40, { rgb = true })
  wait(function()
    return call(job, [[return vim.v.vim_did_enter == 1 and #Snacks.picker.get({source="explorer"}) == 1]])
  end, "Directory did not open a project tree")
  call(job, [[
    assert(vim.fn.stdpath("state") == ...)
    local api = vim.api
    for _,win in ipairs(api.nvim_tabpage_list_wins(0)) do
      local buf = api.nvim_win_get_buf(win)
      if vim.bo[buf].buftype == "" and api.nvim_win_get_config(win).relative == "" then
        api.nvim_set_current_win(win)
        break
      end
    end
    assert(api.nvim_buf_get_name(0) == "", "Expected the unnamed editor")
  ]], tmp .. "/" .. (vim.env.NVIM_APPNAME or "nvim"))
  return job
end

local ok, err = xpcall(function()
  local a = start("alpha")
  local b = start("beta no markers")
  wait(function() return call(a, [[return #require("user.project_windows").terminals()]]) == 2 end, "TUI discovery")
  assert(call(a, [[return #require("user.project_windows").open()]]) == 0, "TUI leaked into GUI registry")
  call(b, [[vim.api.nvim_set_current_line("unsaved draft")]])
  local function choose(expected)
    call(a, [[vim.api.nvim_feedkeys("gw", "mx", false)]])
    wait(function()
      return call(a, [[
        for _, p in ipairs(Snacks.picker.get()) do
          if p.opts.title == "Switch Project" and p.list:count() == 2 and p:current() then
            assert(p:current().text == ..., "Wrong project selected")
            p:action("confirm")
            return true
          end
        end
      ]], expected)
    end, "Missing project")
    wait(function()
      return call(a, [[return #vim.api.nvim_list_tabpages() == 2 and vim.fn.getcwd() == ...]], tmp .. "/" .. expected)
    end, "Expected a local tab for the selected directory")
  end
  choose("beta no markers")
  choose("alpha")
  assert(call(b, [[return #vim.api.nvim_list_tabpages() == 1 and vim.bo.modified
    and vim.api.nvim_get_current_line() == "unsaved draft"]]), "Peer editor changed")
  vim.rpcrequest(b, "nvim_ui_detach")
  wait(function() return call(a, [[return #require("user.project_windows").terminals()]]) == 1 end, "Detached TUI listed")
  print("Project terminals: unnamed editors, isolated TUI registration, local tab switching and detach passed")
end, debug.traceback)
for job in pairs(jobs) do vim.fn.jobstop(job) end
vim.fn.jobwait(vim.tbl_keys(jobs), 2000)
vim.fn.delete(tmp, "rf")
if not ok then print(err); vim.cmd.cquit(1) else vim.cmd("qa!") end
