-- nvim --headless -i NONE -n '+luafile scripts/test-lathe-navigation-cache.lua'
local root = vim.fn.tempname()
vim.fn.mkdir(root .. "/.lathe", "p")
root = vim.uv.fs_realpath(root)
local ok, err = xpcall(function()
  local origin, target = root .. "/Call.java", root .. "/Type.java"
  local model, head = root .. "/.lathe/workspace.json", root .. "/HEAD"
  vim.fn.writefile({ "class Call { Type t; }" }, origin)
  vim.fn.writefile({ "class Type {}" }, target)
  vim.fn.writefile({ "{}" }, model)
  vim.fn.writefile({ "branch-one" }, head)
  vim.cmd.edit(origin)
  local buf, win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
  local live = require("user.lathe_live")
  local project = { status = "ready", state = root, analysis = root, source = root, watch = { head } }
  live.from_client = function() return project end
  local client = { id = 10, name = "lathe", offset_encoding = "utf-16", initialized = true }
  local get = vim.lsp.get_clients
  vim.lsp.get_clients = function(opts)
    if opts and opts.method and opts.bufnr == buf then return { client } end
    return get(opts)
  end
  local cache = require("user.lathe_navigation_cache")
  local loc = { uri = vim.uri_from_fname(target) }
  local result = { [10] = { result = loc } }
  local function warm()
    local key = assert(cache.definition(buf, win))
    cache.remember(key, result, { loc })
    assert(select(2, cache.definition(buf, win)) == result)
  end
  local function miss()
    assert(not select(2, cache.definition(buf, win)), "Stale definition reused")
  end
  warm()
  vim.fn.writefile({ "class Type { int n; }" }, target)
  miss()
  warm()
  vim.fn.writefile({ "branch-two" }, head)
  miss()
  warm()
  vim.fn.writefile({ '{"generation":2}' }, model)
  miss()
  warm()
  client.id = 11
  miss()
  client.id = 10
  project.source = root .. "/other"
  assert(cache.definition(buf, win) == nil, "Cross-project definition")
  project.source = root
  project.partial_model = true
  assert(cache.definition(buf, win) == nil)
  project.partial_model = false
  local count, refresh, second = 0, false, false
  local lsp = require("snacks.picker.source.lsp")
  lsp.references = function()
    return function(add)
      count = count + 1
      add({ file = target, pos = { 1, 6 }, line = "class Type { int n; }" })
      if second then add({ file = origin, pos = { 1, 13 }, line = "class Call { Type t; }" }) end
    end
  end
  local ctx = { filter = { current_buf = buf, current_win = win, match = function() return true end },
    picker = {}, async = { aborted = function() return false end } }
  local function run()
    local rows = cache.references({}, ctx)
    if type(rows) == "table" then return rows end
    local items = {}
    rows(function(row) items[#items+1] = row end)
    return items
  end
  assert(#run() == 1 and count == 1)
  assert(vim.wait(500, function() return vim.fn.glob(root .. "/navigation-*.json") ~= "" end, 5))
  local disk = vim.fn.glob(root .. "/navigation-*.json")
  assert(not vim.fn.readfile(disk)[1]:find("class Type", 1, true))
  package.loaded["user.lathe_navigation_cache"] = nil
  cache = require("user.lathe_navigation_cache")
  second = true
  ctx.picker = { find = function() refresh = #run() == 2 end }
  assert(#run() == 1 and count == 1, "No disk preview")
  assert(vim.wait(500, function() return refresh end, 5) and count == 2, "Missed new reference")
  ctx.picker = { closed = true }
  assert(#run() == 2 and count == 2, "No memory preview")
  warm()
  vim.api.nvim_exec_autocmds("BufWritePost", { pattern = target })
  miss()
  ctx.picker = {}
  assert(#run() == 2 and count == 3, "Other file edit did not invalidate cache")
  -- Exercise the real Snacks picker and its automatic follow-up query.
  local nav = require("user.navigation")
  local picker = assert(nav.references(true))
  assert(vim.wait(1200, function() return picker.list:count() == 2 and count == 4 end, 10),
    "Real picker failed to revalidate cached references")
  picker:close()
  assert(vim.wait(500, function() return vim.api.nvim_get_current_buf() == buf end, 5))
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "class Edit {}" })
  assert(cache.definition(buf, win) == nil)
  vim.lsp.get_clients = get
  print("Lathe cache: targets, branches, models, clients, edits, disk preview and fresh references passed")
end, debug.traceback)
vim.fn.delete(root, "rf")
if not ok then print(err); vim.cmd.cquit(1) else vim.cmd("qa!") end
