-- Run with the normal config: nvim --headless -i NONE -n '+luafile scripts/test-lathe-refresh.lua'
vim.schedule(function()
  local root = vim.fn.tempname()
  vim.fn.mkdir(root, "p")
  root = assert(vim.uv.fs_realpath(root))
  local options = require("user.lathe_config")
  local old_state, old_trees = options.state_root, options.worktree_root
  options.state_root, options.worktree_root = root .. "/state", root .. "/worktrees"
  local function model(source)
    local id = vim.fn.sha256(source):sub(1, 20)
    local state = options.state_root .. "/projects/" .. id
    return { id = id, source = source, state = state, analysis = state .. "/live", cache = state .. "/cache" }
  end
  local project = model(root)
  local state, analysis = project.state, project.analysis
  local marker = "/.in-use-" .. vim.fn.getpid()
  local pom = root .. "/pom.xml"
  local dependency = root .. "/dependency.pom"
  local function write(path, data)
    vim.fn.writefile({ vim.json.encode(data) }, path)
  end

  local live = require("user.lathe_live")
  local system = vim.system
  local ok, err = xpcall(function()
    vim.fn.mkdir(state, "p")
    vim.fn.mkdir(analysis .. "/.lathe", "p")
    write(analysis .. "/.lathe/workspace.json", {})
    vim.fn.writefile({ "<project/>" }, pom)
    live.stop()
    live.setup()
    local requests, kills = {}, 0
    vim.system = function(cmd, opts, callback)
      if not (cmd[2] and vim.endswith(cmd[2], "/lathe-model.py")) then return system(cmd, opts, callback) end
      requests[#requests + 1] = { command = cmd, action = cmd[3], clean = vim.tbl_contains(cmd, "--clean"), callback = callback }
      return { kill = function(_, sig) assert(sig == 15); kills = kills + 1 end, wait = function() return {} end }
    end
    local function press(key)
      vim.fn.maparg(key, "n", false, true).callback()
    end
    local function take(action, clean, source)
      assert(vim.wait(1000, function() return #requests > 0 end, 5), "Missing request: " .. action)
      local request = table.remove(requests, 1)
      assert(request.action == action and request.clean == clean, vim.inspect(request))
      if action == "prepare" then
        assert(vim.tbl_contains(request.command, source or root), "Refresh targeted a different Maven project")
      end
      return function(code, data)
        request.callback({ code = code, stdout = vim.json.encode(data), stderr = "" })
      end
    end
    local function tick()
      live.tick()
      live.tick()
    end
    local ready = { status = "ready", watch = { dependency }, watch_values = { dependency .. ":missing" } }
    local failed = { status = "failed", missing_dependency = "example:dependency:1", watch = ready.watch,
      watch_values = ready.watch_values }
    local inspect = vim.tbl_extend("force", ready, project)
    write(state .. "/state.json", ready)
    write(state .. "/last-used", {})
    assert(vim.uv.fs_utime(state .. "/last-used", 1, 1))
    write(state .. "/.in-use-99999999", {})
    live.ensure_directory(root)
    assert(#requests == 1, "An ordinary checkout lost directory prewarming")
    vim.cmd.edit(pom)
    local attached = false
    live.ensure(0, function() attached = true end)
    press(",lR")
    take("inspect", false)(0, inspect)
    local initial = take("prepare", true)
    assert(vim.uv.fs_stat(state .. marker), "A reused model had no lease before refresh")
    initial(0, ready)
    local ctx = live.context(0)
    assert(vim.wait(1000, function() return ctx.status == "ready" end, 5))
    assert(attached, "The manual rebuild must not replace a pending attachment callback")
    assert(live.status() == "ready", "A published model is ready even before a Java client attaches")
    ctx.partial_model = true
    assert(live.status() == "warning", "A partial model should be a warning")
    ctx.partial_model = false
    ctx.navigation_only = true
    assert(live.status() == "warning", "Compilation errors with a usable index should be a warning")
    ctx.navigation_only = false

    -- Lathe opens JAR sources in an external temporary directory with no POM.
    local windows = require("user.project_windows")
    local old_root = windows.root
    windows.root = root
    local external = vim.fn.tempname() .. "/lathe-ext-123/example/External.java"
    local temp_buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(temp_buf, external)
    vim.api.nvim_set_current_buf(temp_buf)
    assert(not live.context(temp_buf))
    press(",lr")
    local refresh = take("prepare", false)
    press(",lR")
    assert(ctx.followup_clean, "Rebuild was lost in a dependency source buffer")
    refresh(0, ready)
    take("prepare", true)(0, ready)
    assert(vim.wait(1000, function() return ctx.status == "ready" end, 5))
    assert(not live.context(temp_buf), "External sources must not be registered as Maven projects")
    -- A virtual CodeDiff buffer must use this window even with another known model.
    live.contexts.other = { source = root .. "/other", analysis = root .. "/other/live",
      cache = root .. "/other/cache", dormant = true }
    local diff = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(diff, "codediff://fixture/Example.java")
    vim.api.nvim_set_current_buf(diff)
    press(",lr")
    take("prepare", false)(0, ready)
    assert(vim.wait(1000, function() return ctx.status == "ready" end, 5))
    assert(not live.contexts.other.job and not live.contexts.other.queued)
    live.contexts.other = nil
    windows.root = old_root
    vim.cmd.edit(pom)

    -- A clean request during an incremental job runs afterward.
    press(",lr")
    local incremental = take("prepare", false)
    assert(live.status() == "busy")
    press(",lR")
    incremental(0, ready)
    local clean = take("prepare", true)

    -- A stale state from another process must not absorb the clean request.
    clean(75, { status = "busy" })
    assert(vim.wait(1000, function() return ctx.waiting end, 5))
    tick()
    take("prepare", true)(1, failed)
    assert(vim.wait(1000, function() return ctx.status == "failed" end, 5))
    local level, label = live.status()
    assert(level == "error" and label:find("using previous model", 1, true)
      and label:find("example:dependency:1", 1, true))
    assert(live.root(0) == analysis, "The failed refresh must keep the last usable model")
    tick()
    assert(#requests == 0, "An unchanged missing dependency must not cause a retry loop")

    -- A missing POM arriving in the cache triggers one retry from a usable partial index.
    press(",lr")
    local partial = vim.tbl_extend("force", ready, {
      partial_model = true, missing_dependency = failed.missing_dependency,
    })
    take("prepare", false)(0, partial)
    assert(vim.wait(1000, function() return ctx.status == "ready" end, 5))
    local warning, partial_label = live.status()
    assert(warning == "warning" and partial_label:find("Partial index", 1, true)
      and partial_label:find(failed.missing_dependency, 1, true))
    assert(live.root(0) == analysis)
    ctx.dormant = true
    vim.fn.writefile({ "<project/>" }, dependency)
    tick()
    local stat = assert(vim.uv.fs_stat(dependency))
    ready.watch_values = { ("%s:%d:%d:%d"):format(dependency, stat.size, stat.mtime.sec, stat.mtime.nsec) }
    ready.partial_model = false
    take("prepare", false)(0, ready)
    assert(vim.wait(1000, function() return ctx.status == "ready" end, 5))
    assert(not ctx.missing_dependency)
    tick()
    assert(#requests == 0)

    -- Another editor's completed incremental run can satisfy this request.
    press(",lr")
    take("prepare", false)(75, { status = "busy" })
    assert(vim.wait(1000, function() return ctx.waiting end, 5))
    write(state .. "/state.json", ready)
    tick()
    assert(ctx.status == "ready" and #requests == 0)
    local health = vim.fn.maparg(",ls", "n", false, true).callback()
    assert(health[3] == "Model · available" and vim.fn.maparg(",lo", "n") ~= "")
    -- A hung local build is stopped once. Wait for its callback before restarting.
    press(",lr")
    local stalled = take("prepare", false)
    ctx.progress_at = vim.uv.now() - 631000
    press(",lR")
    tick()
    assert(kills == 1 and #requests == 0 and ctx.cancelling)
    stalled(1, { status = "failed", error = "cancelled" })
    take("prepare", true)(0, ready)
    assert(vim.wait(1000, function() return ctx.status == "ready" end, 5))

    -- Retry only transient failures with a bounded backoff and preserve clean intent.
    press(",lR")
    for n = 1, 4 do
      take("prepare", true)(1, { status = "failed", error = "timeout", retryable = true })
      assert(vim.wait(1000, function() return ctx.status == "failed" end, 5))
      tick()
      assert(#requests == 0 and live.root(0) == analysis)
      if n < 4 then
        assert(ctx.retry_at > vim.uv.now() and ctx.retries == n)
        ctx.retry_at = vim.uv.now() - 1
        tick()
      else assert(not ctx.retry_at) end
    end
    press(",lr")
    take("prepare", false)(0, ready)
    assert(vim.wait(1000, function() return ctx.status == "ready" end, 5))
    assert(ctx.retries == 0 and not ctx.retry_at)

    -- A stale PID is rechecked through the real prepare lock; never signal the other owner.
    press(",lr")
    take("prepare", false)(75, { status = "busy" })
    assert(vim.wait(1000, function() return ctx.waiting end, 5))
    write(state .. "/state.json", { status = "preparing", pid = vim.fn.getpid() })
    tick()
    assert(#requests == 0)
    ctx.wait_since = vim.uv.now() - 31000
    tick()
    take("prepare", false)(0, ready)
    assert(vim.wait(1000, function() return ctx.status == "ready" end, 5) and kills == 1)

    -- Simulate an unexpected server detach on a managed Java buffer.
    local java = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(java, root .. "/Demo.java")
    vim.cmd("noautocmd call setbufvar(" .. java .. ", '&filetype', 'java')")
    local attach, starts = live.attach, 0
    live.attach = function(b) assert(b == java); starts = starts + 1 end
    local from_client = live.from_client
    local event = { group = "LatheLiveSource", buffer = java, data = { client_id = 123456 } }
    live.from_client = function(id) if id == 123456 then return ctx end end
    ctx.dormant, ctx.next_connect = false, nil
    vim.api.nvim_exec_autocmds("LspAttach", event)
    live.from_client = from_client
    vim.api.nvim_exec_autocmds("LspDetach", event)
    assert(vim.wait(1200, function() return starts == 1 end, 10), "No restart after LSP exit")
    tick()
    assert(starts == 1, "Reconnect storm")
    ctx.dormant, ctx.next_connect = true, nil
    tick()
    assert(starts == 1, "Dormant project restarted")
    live.attach = attach

    -- Temporary checkouts stay cold on startup, directory changes and tab prewarm.
    local checkout = model(options.worktree_root .. "/review/service")
    vim.fn.mkdir(checkout.source, "p")
    vim.fn.writefile({ "<project/>" }, checkout.source .. "/pom.xml")
    local cwd = vim.fn.getcwd()
    vim.cmd.lcd(checkout.source)
    vim.api.nvim_exec_autocmds("VimEnter", { group = "LatheLiveSource" })
    live.ensure_directory(checkout.source)
    local drained = false
    vim.schedule(function() drained = true end)
    assert(vim.wait(500, function() return drained end, 5) and #requests == 0, "Prewarmed a temporary checkout")
    vim.cmd("noautocmd lcd " .. vim.fn.fnameescape(cwd))

    local first = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(first, checkout.source .. "/First.java")
    live.attach = function(b) assert(b == first) end
    live.ensure(first)
    take("inspect", false)(0, checkout)
    local publish = take("prepare", false, checkout.source)
    assert(not vim.uv.fs_stat(checkout.state), "Inspect created a state before prepare")
    vim.fn.mkdir(checkout.analysis .. "/.lathe", "p")
    write(checkout.analysis .. "/.lathe/workspace.json", {})
    publish(0, { status = "ready" })
    assert(vim.wait(500, function() return live.root(first) == checkout.analysis end, 5))
    assert(vim.uv.fs_stat(checkout.state .. marker), "First build had no lease")
    live.attach = attach

    -- A manual refresh can rebuild evicted caches, even if stale metadata remains.
    local expired = model(options.worktree_root .. "/older/service")
    vim.fn.mkdir(expired.source, "p")
    vim.fn.writefile({ "<project/>" }, expired.source .. "/pom.xml")
    vim.fn.mkdir(expired.analysis .. "/.lathe", "p")
    write(expired.analysis .. "/.lathe/workspace.json", {})
    write(expired.state .. "/.cache-evicted", {})
    vim.cmd.edit(expired.source .. "/pom.xml")
    press(",lr")
    take("inspect", false)(0, expired)
    local restore = take("prepare", false, expired.source)
    assert(not live.root(0), "Attached to evicted cache")
    assert(vim.uv.fs_unlink(expired.state .. "/.cache-evicted"))
    restore(0, { status = "ready" })
    assert(vim.wait(500, function() return live.root(0) == expired.analysis end, 5))
    assert(vim.uv.fs_stat(expired.state .. marker))
    vim.api.nvim_exec_autocmds("VimLeavePre", { group = "LatheLiveSource" })
    for _, item in ipairs({ project, checkout, expired }) do assert(not vim.uv.fs_stat(item.state .. marker)) end
    assert(vim.uv.fs_stat(state .. "/.in-use-99999999"), "Removed another process's lease")
    assert(vim.uv.fs_stat(state .. "/last-used").mtime.sec > 1, "Exit did not renew last-used")
    print("Lathe refresh: routing, recovery, lock ownership, reconnect, clean queue, retry limits, lazy worktrees and leases passed")
  end, debug.traceback)
  live.stop()
  options.state_root, options.worktree_root = old_state, old_trees
  vim.system = system
  vim.fn.delete(root, "rf")
  if not ok then print(err); vim.cmd.cquit(1) else vim.cmd("qa!") end
end)
