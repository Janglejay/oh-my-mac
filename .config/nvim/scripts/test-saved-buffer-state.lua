-- Run with the normal config: nvim --headless -i NONE -n '+luafile scripts/test-saved-buffer-state.lua'
local api = vim.api
local path = vim.fn.tempname()
local ok, err = xpcall(function()
  require("lazy").load({ plugins = { "bufferline.nvim" } })
  vim.fn.writefile({ "original" }, path)
  vim.cmd.edit(path)
  local buf = api.nvim_get_current_buf()
  local writes = 0
  api.nvim_create_autocmd("BufWritePost", {
    buffer = buf,
    callback = function() writes = writes + 1 end,
  })
  local function edit(line)
    vim.cmd.normal({ bang = true, args = { "cc" .. line .. "\027" } })
    api.nvim_exec_autocmds("TextChanged", { buffer = buf })
  end
  local function saved(line)
    return vim.wait(1000, function()
      return not vim.bo[buf].modified and vim.fn.readfile(path)[1] == line
    end, 10)
  end
  local function tab_has_dot()
    assert(vim.o.tabline:find("bufferline", 1, true), "Bufferline is not active")
    vim.cmd.redrawtabline()
    return api.nvim_eval_statusline(vim.o.tabline, { use_tabline = true, maxwidth = 120 }).str:find("●", 1, true) ~= nil
  end

  edit("first edit")
  assert(saved("first edit"), "Auto-save did not save the edit")
  vim.cmd.undo()
  api.nvim_exec_autocmds("TextChanged", { buffer = buf })
  assert(saved("original"), "Undo after auto-save did not clear the modified flag")
  assert(writes == 2, "Both auto-saves must emit BufWritePost")
  assert(not tab_has_dot(), "Bufferline displayed a green dot after saving the undo")

  api.nvim_buf_set_lines(buf, 0, 1, false, { "focus edit" })
  api.nvim_exec_autocmds("FocusLost", {})
  assert(saved("focus edit") and writes == 3, "Focus-loss auto-save must emit BufWritePost")
  edit("another edit")
  assert(saved("another edit") and writes == 4, "Auto-save rejected its own previous focus-loss write")

  vim.fn.writefile({ "external edit" }, path)
  edit("reverted")
  vim.wait(250, function() return false end, 10)
  assert(vim.bo[buf].modified and vim.fn.readfile(path)[1] == "external edit",
    "Auto-save overwrote a newer external edit")
  assert(tab_has_dot(), "Bufferline hid genuine unsaved changes")

  print("Saved buffer state: undo, focus-loss auto-save and external-write protection passed")
end, debug.traceback)
vim.fn.delete(path)
if not ok then print(err); vim.cmd.cquit(1) else vim.cmd("qa!") end
