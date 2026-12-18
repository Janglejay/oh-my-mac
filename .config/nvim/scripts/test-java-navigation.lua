-- Run with Neovim's normal configuration: nvim --headless -i NONE -n '+luafile scripts/test-java-navigation.lua'
local root = vim.fn.tempname()
local cwd = vim.fn.getcwd()
vim.fn.mkdir(root, "p")

local ok, err = xpcall(function()
  local origin = root .. "/Example.java"
  local other = root .. "/Other.java"
  local line = "class Example { /* 中文 */ int size() { return 1; } int invoke() { return size(); } }"
  local declaration = assert(line:find("size", 1, true)) - 1
  local call = assert(line:find("size", declaration + 5, true)) - 1
  vim.fn.writefile({ line }, origin)
  vim.fn.writefile({ "class Other { int size() { return 2; } }" }, other)
  vim.fn.writefile({ "class PrivateMethod { private java.util.Map<String, Integer> lookup() { return null; } }" },
    root .. "/PrivateMethod.java")
  vim.fn.mkdir(root .. "/src/test/java", "p")
  vim.fn.writefile({ "class TestMethod { private void lookup() {} }" }, root .. "/src/test/java/TestMethod.java")
  local catalog = root .. "/Catalog.java"
  vim.fn.writefile({ "class Catalog { interface DeepNestedQueryService {} private void findActiveRecords() {} }" }, catalog)
  vim.fn.writefile({ "class QueryServiceTests { void findActiveRecords() {} }" }, root .. "/src/test/java/QueryServiceTests.java")
  vim.cmd.cd(root)
  vim.cmd.edit(origin)
  local buf = vim.api.nvim_get_current_buf()
  origin = vim.api.nvim_buf_get_name(buf)

  local search = assert(vim.fn.maparg(",f", "n", false, true).callback())
  assert(vim.wait(1000, function() return search.input.win.buf ~= nil end, 10), "Search did not open")
  assert(search.input:get() == "scope:!test ", "Type a query directly after the scope prefix")
  local function search_count(pattern)
    search.input:set(pattern, "")
    search:find({ refresh = false })
    assert(vim.wait(1000, function()
      return not search.finder:running() and not search.matcher.task:running()
    end, 10), "Java symbol search timed out")
    return search.list:count()
  end
  assert(search_count("scope:!test lookup") == 1, "Search must find the private method in main sources")
  assert(search_count("lookup") == 2, "Removing the scope must include test methods")
  assert(search_count("scope:!test DeepNestedQueryService") == 1, "Nested interface missing")
  assert(search_count("scope:!test dpnstedqueryservice") == 1, "Lowercase fuzzy match missing")
  assert(search_count("scope:!test CatalogfindActive") == 1, "Class and method prefix did not match")
  assert(search_count("scope:!test findActiveRec") == 1, "Method search included tests")
  assert(search_count("findActiveRecords") == 2, "Extending the search lost a test method")
  vim.fn.writefile({ "class Catalog { private void renamedActiveRecords() {} }" }, catalog)
  assert(search_count("scope:!test renamedActiveRecords") == 1, "Changed file used stale symbols")
  assert(search_count("scope:!test DeepNestedQueryService") == 0, "Removed interface was still searchable")
  search:close()
  assert(vim.wait(1000, function() return vim.api.nvim_get_current_buf() == buf end, 10))

  vim.fn.writefile({ "receiver.call(argument)", "receiverZcallargument" }, root .. "/GrepExample.txt")
  local grep = assert(vim.fn.maparg(",F", "n", false, true).callback())
  assert(vim.wait(1000, function() return grep.input.win.buf ~= nil end, 10), "Find in Files did not open")
  local function toggle_regex(mode)
    vim.api.nvim_buf_call(grep.input.win.buf, function()
      local mapping = vim.fn.maparg("<C-r>", mode, false, true)
      assert(mapping.buffer == 1 and mapping.callback, "Find in Files is missing the Ctrl-R mapping")
      mapping.callback()
    end)
  end
  local function matched(expected)
    assert(vim.wait(1000, function()
      return not grep.finder:running() and not grep.matcher.task:running()
        and grep:current() and grep:current().line == expected and grep.list:count() == 1
    end, 10), "Find in Files did not match " .. expected)
  end
  local literal = "UniqueCatalogIdentifier"
  local repeated = "中文 " .. literal .. " " .. literal
  vim.fn.writefile({ repeated, "UniqueCatalogOther" }, root .. "/Literal.txt")
  grep.input:set("", "UniqueCatalog")
  grep:find()
  assert(vim.wait(2000, function()
    return not grep.finder:running() and not grep.matcher.task:running() and grep.list:count() == 2
  end, 5))
  grep.input:set("", literal)
  grep:find({ refresh = false })
  matched(repeated)
  assert(grep:current().pos[2] == #"中文 " and #grep:current().positions == 2 * #literal)
  vim.fn.writefile({ literal }, root .. "/NewMatch.txt")
  assert(vim.wait(2000, function()
    return not grep.finder:running() and not grep.matcher.task:running() and grep.list:count() == 2
  end, 5), "Refined results did not include a newly created file after revalidation")
  local query = "receiver.call(argument)"
  grep.input:set("", query)
  grep:find()
  matched(query)
  assert(grep.opts.regex == false and grep.title:find("[ ] Regex (Ctrl+R)", 1, true))
  toggle_regex("i")
  matched("receiverZcallargument")
  assert(grep.opts.regex and grep.title:find("[x] Regex", 1, true) and grep.input.filter.search == query)
  toggle_regex("n")
  matched(query)
  assert(grep.title:find("[ ] Regex", 1, true))
  grep:close()
  assert(vim.wait(1000, function() return vim.api.nvim_get_current_buf() == buf end, 10))

  local fast = vim.fn.maparg(",gr", "n", false, true)
  assert(fast.nowait == 1 and vim.fn.maparg("gra", "n") ~= "", "Keep longer gr mappings available")
  local called = false
  vim.keymap.set("n", "gr", function() called = true end, { buffer = buf })
  fast.callback()
  assert(called, "Fast references must dispatch the buffer-local action")
  vim.keymap.del("n", "gr", { buffer = buf })

  local live, spring, source = require("user.lathe_live"), require("user.spring_navigation"), require("user.spring_source")
  local context, read, reads = live.context, source.read, 0
  live.context = function() return { ready = true, source = vim.fs.dirname(origin) } end
  source.read = function(path) reads = reads + 1; return read(path) end
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  spring.run(true)
  spring.run(false)
  assert(reads == 1, "gd and gr should share origin syntax facts")
  vim.api.nvim_buf_set_lines(buf, 0, 1, false, { line .. " " })
  spring.run(false)
  assert(reads == 2, "Unsaved edits must invalidate origin syntax facts")
  vim.api.nvim_buf_set_lines(buf, 0, 1, false, { line })
  live.context, source.read = context, read

  local client = { id = 1, offset_encoding = "utf-16", server_capabilities = {} }
  local results, requests, usages, candidates = {}, 0, 0, nil
  vim.lsp.get_clients = function() return { client } end
  vim.lsp.get_client_by_id = function() return client end
  vim.lsp.buf_request_all = function(_, method, _, callback)
    assert(method == "textDocument/definition")
    requests = requests + 1
    vim.schedule(function() callback({ [client.id] = { result = results } }) end)
    return function() end
  end
  local navigation = require("user.navigation")
  navigation.references = function() usages = usages + 1 end
  local picker = Snacks.picker
  Snacks.picker = setmetatable({
    lsp_definitions = function(opts) candidates = opts.finder() end,
  }, { __index = picker })
  require("user.lsp.handlers").on_attach(client, buf)

  local function location(path, text, byte)
    local pos = { line = 0, character = vim.str_utfindex(text, client.offset_encoding, byte) }
    return { uri = vim.uri_from_fname(path), range = { start = pos, ["end"] = pos } }
  end
  local target = location(origin, line, declaration)
  local function gd(col)
    vim.api.nvim_win_set_cursor(0, { 1, col })
    vim.fn.maparg("gd", "n", false, true).callback()
  end
  results = { target }
  gd(call)
  assert(vim.wait(1000, function()
    return vim.api.nvim_win_get_cursor(0)[2] == declaration
  end, 10), "gd must jump from a call to a declaration on the same line")
  assert(usages == 0)
  gd(declaration + 2)
  assert(vim.wait(1000, function() return usages == 1 end, 10), "gd on the declaration must find usages")

  local line_other = vim.fn.readfile(other)[1]
  results = { target, location(other, line_other, assert(line_other:find("size", 1, true)) - 1) }
  gd(call + 1)
  gd(call + 1)
  assert(vim.wait(1000, function() return candidates ~= nil end, 10), "gd must show both definitions")
  assert(#candidates == 2, "The picker dropped a valid same-line definition")
  assert(requests == 3, "The picker or a repeated key ran an extra request")

  print("Java navigation: symbols, literal/regex grep, definitions, usages, UTF-16 and request deduplication passed")
end, debug.traceback)
vim.cmd.cd(cwd)
vim.fn.delete(root, "rf")
if not ok then print(err); vim.cmd.cquit(1) else vim.cmd("qa!") end
