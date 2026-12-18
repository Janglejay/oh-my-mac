-- nvim --headless -i NONE -n '+luafile scripts/test-startup-buffer.lua'
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp .. "/demo", "p")
tmp = assert(vim.uv.fs_realpath(tmp))
vim.fn.writefile({}, tmp .. "/demo/empty.txt")
local jobs = {}
local function start(gui, ...)
  local cmd = { vim.v.progpath, "--embed", "-n", "-i", "NONE" }
  if gui then vim.list_extend(cmd, { "--cmd", "let g:neovide = v:true" }) end
  vim.list_extend(cmd, { ... })
  local job = vim.fn.jobstart(cmd, { rpc = true, cwd = tmp, env = { XDG_STATE_HOME = tmp } })
  assert(job > 0)
  jobs[#jobs + 1] = job
  vim.rpcrequest(job, "nvim_set_client_info", gui and "neovide" or "nvim-tui",
    { major = 1 }, "ui", vim.empty_dict(), vim.empty_dict())
  vim.rpcrequest(job, "nvim_ui_attach", 150, 40, { rgb = true })
  local function run(code)
    return vim.rpcrequest(job, "nvim_exec_lua", code, {})
  end
  assert(vim.wait(3500, function()
    return run([[return vim.v.vim_did_enter == 1 and package.loaded["user.bufferline"] ~= nil]])
  end, 20), "Bufferline did not load")
  run([[
    assert(vim.v.errmsg == "", vim.v.errmsg)
    function tabs()
      return vim.api.nvim_eval_statusline(vim.o.tabline, { use_tabline = true, maxwidth = 150 }).str
    end
  ]])
  return run
end

local ok, err = xpcall(function()
  assert(vim.v.errmsg == "", vim.v.errmsg)
  local dir = start(false, "demo")
  dir([[
    local api = vim.api
    local tree = assert(Snacks.picker.get({ source = "explorer" })[1])
    assert(not tabs():find("[No Name]", 1, true), tabs())
    api.nvim_set_current_win(tree.main)
    assert(vim.bo.buftype == "" and api.nvim_buf_get_name(0) == "")
    vim.cmd("normal! idraft")
    assert(tabs():find("[No Name]", 1, true) and vim.bo.modified, tabs())
    vim.cmd("hide edit demo/empty.txt")
    assert(tabs():find("empty.txt", 1, true) and tabs():find("[No Name]", 1, true), tabs())
    vim.cmd.bprevious()
    assert(api.nvim_get_current_line() == "draft" and vim.bo.modified)
  ]])
  local gui = start(true)
  gui([[
    assert(not tabs():find("[No Name]", 1, true), tabs())
    vim.api.nvim_feedkeys(vim.keycode("<D-n>"), "mx", false)
    assert(tabs():find("[No Name]", 1, true), "Explicit new file hidden")
  ]])
  local blank = start(false)
  blank([[
    assert(not tabs():find("[No Name]", 1, true), tabs())
    vim.cmd("file named.txt")
    assert(tabs():find("named.txt", 1, true), tabs())
  ]])
  local file = start(false, "demo/empty.txt")
  file([[
    assert(tabs():find("empty.txt", 1, true) and not tabs():find("[No Name]", 1, true), tabs())
    Snacks.bufdelete()
    assert(not tabs():find("[No Name]", 1, true), tabs())
    vim.cmd("edit demo/empty.txt")
    vim.cmd.bnext()
    assert(vim.fn.expand("%:t") == "empty.txt", "Buffer cycling returned to the placeholder")
    vim.cmd("buffer #")
    assert(vim.bo.buflisted and vim.api.nvim_buf_get_name(0) == "")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, {})
    assert(vim.bo.modified and tabs():find("[No Name]", 1, true), "Blank edit lost its modified tab")
    vim.cmd.undo()
    assert(tabs():find("[No Name]", 1, true), "Edited draft lost after undo")
    vim.cmd.enew()
    assert(tabs():find("[No Name]", 1, true), "Explicit :enew hidden")
  ]])
  local gui_dir = start(true, "demo")
  gui_dir([[
    local tree = assert(Snacks.picker.get({ source = "explorer" })[1])
    assert(not tabs():find("[No Name]", 1, true), tabs())
    vim.api.nvim_set_current_win(tree.main)
    vim.cmd("edit demo/empty.txt")
    assert(tabs():find("empty.txt", 1, true) and not tabs():find("[No Name]", 1, true), tabs())
  ]])
  print("Startup buffers: directory, empty launch, drafts, explicit new and named files passed")
end, debug.traceback)
for _, job in ipairs(jobs) do vim.fn.jobstop(job) end
vim.fn.jobwait(jobs, 2000)
vim.fn.delete(tmp, "rf")
if not ok then print(err); vim.cmd.cquit(1) else vim.cmd("qa!") end
