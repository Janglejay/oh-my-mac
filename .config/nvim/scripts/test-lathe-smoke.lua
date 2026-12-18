-- Optional end-to-end smoke test with the installed Lathe, Maven and Java.
-- nvim --headless -i NONE -n '+luafile scripts/test-lathe-smoke.lua'
-- A synthetic project must not send its dependency coordinates to a mirror.
vim.env.LATHE_MAVEN_MIRROR_ID = nil
vim.env.LATHE_MAVEN_MIRROR_URL = nil
vim.schedule(function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir .. "/project/src/main/java/demo", "p")
  dir = vim.uv.fs_realpath(dir)
  local live = require("user.lathe_live")
  local config = require("user.lathe_config")
  local root = dir .. "/project"
  local file = root .. "/src/main/java/demo/Sample.java"
  local ok, err = xpcall(function()
    config.state_root = dir .. "/state"
    vim.fn.writefile({
      '<project xmlns="http://maven.apache.org/POM/4.0.0"><modelVersion>4.0.0</modelVersion>',
      '<groupId>example</groupId><artifactId>nav-smoke</artifactId><version>1</version>',
      '<build><plugins><plugin><groupId>org.apache.maven.plugins</groupId>',
      '<artifactId>maven-compiler-plugin</artifactId><version>3.8.1</version>',
      '</plugin></plugins></build></project>',
    }, root .. "/pom.xml")
    vim.fn.writefile({ "package demo;", "public class Sample {",
      "  int value() { return 1; }", "  int read() { return value(); }", "}" }, file)
    vim.cmd.edit(file)
    local buf = vim.api.nvim_get_current_buf()
    live.ensure(buf, function() live.attach(buf) end)
    local start = vim.uv.hrtime()
    local function attached()
      local client = vim.lsp.get_clients({ name = "lathe", bufnr = buf })[1]
      return client and client.initialized and client
    end
    assert(vim.wait(100000, function()
      local ctx = live.context(buf)
      return attached() or ctx and ctx.status == "failed"
    end, 50), "Lathe startup timeout")
    local client = assert(attached(), select(2, live.status()))
    assert(vim.startswith(client.config.root_dir, dir .. "/"))
    print("Build + connection (ms)", (vim.uv.hrtime() - start) / 1e6)
    local function timed(key)
      local at = vim.uv.hrtime()
      local picker = vim.fn.maparg(key, "n", false, true).callback()
      if key == "gd" then
        assert(vim.wait(10000, function() return vim.api.nvim_win_get_cursor(0)[1] == 3 end, 2), "No definition")
      else
        assert(picker and vim.wait(10000, function() return picker.list:count() > 0 end, 2), "No references")
        assert(picker:current().pos[1] == 4)
      end
      print(key, "first result (ms)", (vim.uv.hrtime() - at) / 1e6)
      if picker then
        vim.wait(150, function() return false end)
        picker:close()
        assert(vim.wait(1000, function() return vim.api.nvim_get_current_buf() == buf end, 5))
      end
    end
    for _ = 1, 2 do
      vim.api.nvim_win_set_cursor(0, { 4, 23 })
      timed("gd")
    end
    for _ = 1, 2 do
      vim.api.nvim_win_set_cursor(0, { 3, 7 })
      timed(",gr")
    end
    assert(vim.fn.glob(dir .. "/state/projects/*/navigation-*.json") ~= "", "Reference cache not written")
    local before = vim.uv.hrtime()
    client:stop(true)
    assert(vim.wait(20000, function()
      local restarted = attached()
      return restarted and restarted.id ~= client.id
    end, 20), "Client did not reconnect")
    print("Reconnect (ms)", (vim.uv.hrtime() - before) / 1e6)
    vim.api.nvim_win_set_cursor(0, { 4, 23 })
    timed("gd")
    local messages = vim.api.nvim_exec2("messages", { output = true }).output
    assert(not messages:find("E5560", 1, true) and not messages:find("Unhandled async error", 1, true))
  end, debug.traceback)
  live.stop()
  for _, c in ipairs(vim.lsp.get_clients({ name = "lathe" })) do
    if vim.startswith(c.config.root_dir, dir .. "/") then c:stop() end
  end
  vim.fn.delete(dir, "rf")
  if not ok then print(err); vim.cmd.cquit(1) else vim.cmd("qa!") end
end)
