-- nvim --headless -i NONE -n '+luafile scripts/test-project-switch.lua'
local api = vim.api
local tmp, config = vim.fn.tempname(), vim.fn.stdpath("config")
vim.fn.mkdir(tmp, "p")
tmp = assert(vim.uv.fs_realpath(tmp))
local jobs = {}

local ok, err = xpcall(function()
  -- Keep the picker and all child servers in a private window registry.
  vim.env.XDG_STATE_HOME = tmp
  assert(vim.fn.stdpath("state") == tmp .. "/" .. (vim.env.NVIM_APPNAME or "nvim"))
  package.loaded["user.project_windows"] = nil
  local windows = require("user.project_windows")
  vim.g.neovide = true
  local function call(job, code, ...)
    return vim.rpcrequest(job, "nvim_exec_lua", code, { ... })
  end
  local function start(name)
    local root = tmp .. "/" .. name
    vim.fn.mkdir(root .. "/.git", "p")
    vim.fn.writefile({ "first" }, root .. "/first.txt")
    vim.fn.writefile({ "last", "cursor" }, root .. "/last.txt")
    local job = vim.fn.jobstart({ vim.v.progpath, "--embed", "--headless", "-u", "NONE", "-i", "NONE", "-n" },
      { rpc = true, cwd = tmp, env = { XDG_STATE_HOME = tmp } })
    assert(job > 0)
    jobs[job] = true
    -- Exercise real Neovim UI and RPC paths without opening macOS windows.
    vim.rpcrequest(job, "nvim_set_client_info", "neovide", { major = 1 }, "ui", vim.empty_dict(), vim.empty_dict())
    vim.rpcrequest(job, "nvim_ui_attach", 100, 30, { rgb = true })
    call(job, [[
      local config, root, state = ...
      assert(vim.fn.stdpath("state") == state)
      vim.opt.runtimepath:prepend(config)
      vim.g.neovide = true
      vim.o.titlestring = "%F"
      vim.g.focus_count = 0
      vim.api.nvim_create_user_command("NeovideFocus", function()
        vim.g.focus_count = vim.g.focus_count + 1
      end, {})
      vim.cmd.cd(root)
      vim.cmd.edit(root .. "/first.txt")
      vim.cmd.tabedit(root .. "/last.txt")
      vim.api.nvim_win_set_cursor(0, { 2, 2 })
      require("user.project").setup()
    ]], config, root, vim.fn.stdpath("state"))
    assert(vim.wait(2000, function() return windows.find(root) ~= nil end, 10), "Missing project registration")
    return job
  end
  local function stop(job)
    vim.fn.jobstop(job)
    assert(vim.fn.jobwait({ job }, 2000)[1] ~= -1)
    jobs[job] = nil
  end
  local function focus(job)
    call(job, [[vim.api.nvim_exec_autocmds("FocusGained", {})]])
  end
  local function picker(expected, count)
    api.nvim_feedkeys("gw", "mx", false)
    local view
    assert(vim.wait(2000, function()
      view = Snacks.picker.get()[1]
      return view and view:current() and view.list:count() == count
    end, 10), "gw did not list the live windows")
    assert(view:current().text == expected, "gw selected " .. view:current().text .. " instead of " .. expected)
    return view
  end
  vim.o.columns, vim.o.lines = 140, 36
  local alpha, zebra, beta = start("alpha"), start("zebra"), start("beta")
  assert(call(zebra, "return vim.o.titlestring") == "zebra — %t", "Missing project in native tab title")
  local current = tmp .. "/current"
  vim.fn.mkdir(current, "p")
  local record = vim.fn.stdpath("state") .. "/project-windows/open/" .. vim.uv.os_getpid() .. ".json"
  vim.fn.writefile({ vim.json.encode({ root = current, pid = vim.uv.os_getpid(),
    socket = vim.v.servername, focused_at = vim.uv.hrtime() }) }, record)
  local view = picker("beta", 4)
  assert(view:items()[4].root == current)
  view:close()
  assert(call(beta, "return vim.g.focus_count") == 0, "Cancelling switched windows")
  focus(zebra)
  assert(windows.recent().root == tmp .. "/zebra")
  call(alpha, [[vim.cmd.edit("first.txt")]])
  picker("zebra", 4):action("confirm")
  assert(call(zebra, "return vim.g.focus_count") == 1, "Confirmation did not focus the previous project")
  assert(call(zebra, [[return vim.fn.tabpagenr() == 2 and vim.fn.expand("%:t") == "last.txt"
    and vim.deep_equal(vim.api.nvim_win_get_cursor(0), { 2, 2 })]]), "Focus changed the target tab, buffer or cursor")
  local other = picker("zebra", 4)
  other.list:move(3, true, true)
  assert(other:current().text == "alpha")
  other:action("confirm")
  assert(windows.recent().root == tmp .. "/alpha", "Confirmed switch did not update recent project")
  picker("alpha", 4):close()
  focus(zebra)
  focus(beta)
  local result = vim.system({ vim.v.progpath, "-i", "NONE", "-l", config .. "/scripts/open-project.lua" },
    { cwd = tmp, env = { PATH = tmp }, timeout = 4000 }):wait()
  assert(result.code == 0 and call(beta, "return vim.g.focus_count") == 1, "vim did not focus the recent project")
  stop(beta)
  picker("zebra", 3):close()
  stop(zebra)
  stop(alpha)
  picker("current", 1):close()
  print("Project switch: focus order, cancel, confirm, last view, launcher and closed windows passed")
end, debug.traceback)
for job in pairs(jobs) do vim.fn.jobstop(job) end
vim.fn.jobwait(vim.tbl_keys(jobs), 2000)
vim.fn.delete(tmp, "rf")
if not ok then print(err); vim.cmd.cquit(1) else vim.cmd("qa!") end
