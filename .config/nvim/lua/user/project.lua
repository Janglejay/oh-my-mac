-- 保留当前实际使用的自动项目根定位，不依赖项目管理插件或 LSP 后端。
local M = {}
local markers = { ".git", "_darcs", ".hg", ".bzr", ".svn", "Makefile", "package.json" }
local project_markers = { ".git", "pom.xml", "build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts", "package.json", "Makefile" }
local entry_files = { "README.md", "README.rst", "README", "pom.xml", "build.gradle.kts", "build.gradle", "package.json", "Cargo.toml", "go.mod", "Makefile" }
local recent = {}
local home = vim.uv.fs_realpath(vim.fn.expand("~"))

local function path_for(value)
  if not value or value == "" then return nil end
  if value:match("^%a[%w+.-]*://") then return nil end
  local path = vim.fn.fnamemodify(value, ":p")
  local stat = vim.uv.fs_stat(path)
  if not stat or stat.type ~= "directory" then path = vim.fs.dirname(path) end
  return path and vim.uv.fs_realpath(path) or path
end

---Return the Git root when available, otherwise the nearest build/project root.
---This is intentionally separate from root(): changing the automatic cwd
---semantics would be surprising in an existing Neovim session.
---@param value string|nil a file or directory
---@return string|nil
function M.find_project_root(value)
  local path = path_for(value)
  if not path then return nil end
  local git = vim.fs.root(path, { ".git" })
  if git and git ~= home then return git end
  local root = vim.fs.root(path, project_markers)
  if root ~= home then return root end
end

local function existing_file(path)
  if path == "" or path:match("^%a[%w+.-]*://") then return end
  local real = vim.uv.fs_realpath(path)
  local stat = real and vim.uv.fs_stat(real)
  if stat and stat.type == "file" and not real:find("/.git/", 1, true) and vim.fn.filereadable(real) == 1 then
    return real
  end
end

local function remember(bufnr)
  if vim.bo[bufnr].buftype ~= "" or not vim.bo[bufnr].buflisted then return end
  local file = existing_file(vim.api.nvim_buf_get_name(bufnr))
  if not file or recent[1] == file then return end
  for i, previous in ipairs(recent) do
    if previous == file then table.remove(recent, i); break end
  end
  table.insert(recent, 1, file)
  recent[101] = nil
end

local function history()
  local files = vim.list_extend({}, recent)
  -- ShaDa's numbered file marks record the last file of each editing session.
  local numbered = {}
  for _, mark in ipairs(vim.fn.getmarklist()) do
    local digit = mark.mark:match("^'(%d)$")
    if digit then numbered[tonumber(digit)] = mark.file end
  end
  for i = 0, 9 do if numbered[i] then files[#files + 1] = numbered[i] end end
  return vim.list_extend(files, vim.v.oldfiles)
end

local function recent_file(root)
  for _, name in ipairs(history()) do
    local file = existing_file(name)
    if file and (not root or vim.startswith(file, root .. "/")) then
      local actual = M.find_project_root(file)
      if actual and (not root or actual == root) then return file end
    end
  end
end

function M.entry_file(root)
  local file = recent_file(root)
  if file then return file end
  for _, name in ipairs(entry_files) do
    file = existing_file(root .. "/" .. name)
    if file and vim.startswith(file, root .. "/") and M.find_project_root(file) == root then return file end
  end
  if vim.fn.executable("rg") ~= 1 then return end
  local ok, job = pcall(vim.system, { "rg", "--no-config", "--files", "--null", "--sort", "path",
    "-g", "!**/target/**", "-g", "!**/node_modules/**", "-g", "!**/build/**" }, { cwd = root, timeout = 1000 })
  if not ok then return end
  local result = job:wait()
  if result.code ~= 0 then return end
  for name in (result.stdout or ""):gmatch("[^%z]+") do
    file = existing_file(root .. "/" .. name)
    if file and vim.startswith(file, root .. "/") and M.find_project_root(file) == root then
      local fd = vim.uv.fs_open(file, "r", 0)
      if fd then
        local sample = vim.uv.fs_read(fd, 1024, 0)
        vim.uv.fs_close(fd)
        if sample and not sample:find("\0", 1, true) then return file end
      end
    end
  end
end

function M.is_placeholder(buf)
  return vim.api.nvim_buf_get_name(buf) == "" and vim.bo[buf].buftype == "" and not vim.bo[buf].modified
    and vim.b[buf].project_placeholder_tick == vim.api.nvim_buf_get_changedtick(buf)
end

-- Keep the editor window. Editing (even followed by undo) changes the tick.
local function mark_placeholder(buf)
  local api = vim.api
  if not api.nvim_buf_is_loaded(buf) or api.nvim_buf_get_name(buf) ~= "" or not vim.bo[buf].buflisted
      or vim.bo[buf].buftype ~= "" or vim.bo[buf].modified or api.nvim_buf_line_count(buf) ~= 1
      or api.nvim_buf_get_lines(buf, 0, 1, false)[1] ~= "" then return end
  vim.b[buf].project_placeholder_tick = api.nvim_buf_get_changedtick(buf)
  -- Exclude abandoned placeholders from :bnext, but allow explicit reuse via :buffer #.
  api.nvim_create_autocmd("BufHidden", { buffer = buf, callback = function()
    if not M.is_placeholder(buf) then return true end
    vim.bo[buf].buflisted = false
    api.nvim_create_autocmd("BufWinEnter", { buffer = buf, once = true, callback = function()
      vim.bo[buf].buflisted = true
    end })
  end })
end

local function open_recent()
  if not vim.g.neovide or vim.fn.argc() > 0 or vim.v.this_session ~= "" or vim.tbl_contains(vim.v.argv, "-") then return end
  if vim.api.nvim_buf_get_name(0) ~= "" or vim.bo.buftype ~= "" or vim.bo.modified
      or vim.api.nvim_buf_line_count(0) ~= 1 or vim.api.nvim_get_current_line() ~= "" then return end
  local recent_project = require("user.project_windows").recent()
  local file = recent_project and recent_project.file and existing_file(recent_project.file) or recent_file()
  local root = recent_project and recent_project.root or M.find_project_root(file or vim.fn.getcwd())
  if root and require("user.project_windows").find(root) then return end
  if root and (not file or M.find_project_root(file) ~= root) then file = M.entry_file(root) end
  if file and root then
    vim.api.nvim_set_current_dir(root)
    vim.cmd.edit({ args = { file }, magic = { file = false, bar = false } })
  end
end

local function set_tab_root(root)
  if vim.fn.getcwd(-1, 0) ~= root or vim.fn.haslocaldir(-1, 0) == 0 then
    -- Snacks listens for DirChanged in every open Explorer, including other tabs.
    vim.cmd.tcd({ args = { root }, magic = { file = false, bar = false }, mods = { noautocmd = true } })
    if package.loaded["snacks.picker"] then
      for _, explorer in ipairs(Snacks.picker.get({ source = "explorer" })) do
        if explorer:cwd() ~= root then
          explorer:set_cwd(root)
          explorer:find()
        end
      end
    end
    local lathe = package.loaded["user.lathe_live"]
    if lathe then lathe.ensure_directory(root) end
  end
end

local function tab_root(tab)
  local diff = package.loaded["codediff.ui.lifecycle"]
  local session = diff and diff.get_session(tab)
  if session and session.git_root then return session.git_root end
  if vim.t[tab].project_root then return vim.t[tab].project_root end
  local win = vim.api.nvim_tabpage_get_win(tab)
  local buf = vim.api.nvim_win_get_buf(win)
  local root = vim.bo[buf].buftype == "" and M.find_project_root(vim.api.nvim_buf_get_name(buf))
  if root then return root end
  -- Opening a directory with vi leaves the editor unnamed. Snacks owns the
  -- directory, and the shell's working directory may be its parent.
  if package.loaded["snacks.picker"] then
    for _, tree in ipairs(Snacks.picker.get({ source = "explorer", tab = false })) do
      local list = tree.list.win
      if list:win_valid() and vim.api.nvim_win_get_tabpage(list.win) == tab then
        local dir = vim.uv.fs_realpath(tree:cwd())
        if dir and dir ~= home then return M.find_project_root(dir) or dir end
      end
    end
  end
  return M.find_project_root(vim.fn.getcwd(-1, vim.api.nvim_tabpage_get_number(tab)))
end

-- Switch a live workspace without unloading buffers or sourcing a session script.
local function open_local(item)
  if vim.fn.isdirectory(item.root) ~= 1 then
    vim.notify("Switch Project: directory no longer exists", vim.log.levels.WARN)
    return
  end
  local current = vim.api.nvim_get_current_tabpage()
  local tab = item.tab
  if tab == current then return end
  local source = tab_root(current)
  if source and vim.fn.isdirectory(source) == 1 then
    vim.t.project_root = source
    set_tab_root(source)
  end
  if tab and vim.api.nvim_tabpage_is_valid(tab) and tab_root(tab) == item.root then
    vim.api.nvim_set_current_tabpage(tab)
    vim.t.project_root = item.root
    set_tab_root(item.root)
    return
  end
  local file = item.entry or (M.find_project_root(item.root) and M.entry_file(item.root))
  vim.cmd.tabnew()
  vim.t.project_root = item.root
  set_tab_root(item.root)
  if file then
    vim.cmd.edit({ args = { file }, magic = { file = false, bar = false } })
  else
    mark_placeholder(vim.api.nvim_get_current_buf())
    Snacks.explorer({ cwd = item.root })
  end
end

local function projects(windows)
  local items, seen = {}, {}
  local pid = vim.uv.os_getpid()
  local function add(root, item)
    item.root, item.text, item.file = root, vim.fs.basename(root), root
    item.priority = item.current and 0 or item.tab and 2 or 1
    local index = seen[root] or #items + 1
    items[index], seen[root] = item, index
  end
  for _, window in ipairs(windows.open()) do
    local root = window.root
    if not seen[root] or window.pid == pid then
      add(root, { window = window, current = window.pid == pid, time = tonumber(window.focused_at) or 0 })
    end
  end
  if not vim.g.neovide then
    -- A GUI project is only a directory suggestion here. Local tabs win,
    -- including the most recently visited Diff tab for the same checkout.
    for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
      local root = tab_root(tab)
      local previous = items[seen[root]]
      local current = tab == vim.api.nvim_get_current_tabpage()
      local time = vim.t[tab].project_visit or 0
      if root and (current or not previous or not previous.tab or (not previous.current and time > previous.time)) then
        add(root, { tab = tab, current = current, time = time })
      end
    end
    -- A terminal in another process can suggest a directory, never an RPC target.
    for _, peer in ipairs(windows.terminals()) do
      if peer.pid ~= pid and not seen[peer.root] and vim.fn.isdirectory(peer.root) == 1 then
        add(peer.root, { time = tonumber(peer.focused_at) or 0 })
      end
    end
    local directories = {}
    for _, buf in ipairs(vim.fn.getbufinfo({ buflisted = 1 })) do
      if vim.bo[buf.bufnr].buftype == "" and buf.name ~= "" then
        local dir = vim.fs.dirname(buf.name)
        if directories[dir] == nil then directories[dir] = M.find_project_root(buf.name) or false end
        local root = directories[dir]
        if root and not seen[root] then add(root, { entry = buf.name, time = 0 }) end
      end
    end
  end
  table.sort(items, function(a, b)
    if a.priority ~= b.priority then return a.priority > b.priority end
    if a.time == b.time then return seen[a.root] < seen[b.root] end
    return a.time > b.time
  end)
  return items
end

function M.switch()
  local windows = require("user.project_windows")
  local items = projects(windows)
  if #items == 0 then
    vim.notify("Switch Project: no open project windows", vim.log.levels.INFO)
    return
  end
  Snacks.picker({
    title = "Switch Project",
    items = items,
    preview = "none",
    layout = { preset = "select", preview = false },
    matcher = { fuzzy = true, filename_bonus = false },
    format = function(item)
      return { { item.text, "Title" }, { "  " .. vim.fn.fnamemodify(item.root, ":~"), "Comment" } }
    end,
    actions = {
      confirm = function(picker, item)
        picker:close()
        if not item then return end
        if not vim.g.neovide then return open_local(item) end
        local window = windows.find(item.root, item.window.pid)
        if not window or not windows.focus(window) then
          vim.notify("Switch Project: the project window is unavailable", vim.log.levels.WARN)
        end
      end,
    },
  })
end

function M.root(bufnr)
  bufnr = bufnr or 0
  if not vim.api.nvim_buf_is_valid(bufnr) then return nil end
  local buftype = vim.bo[bufnr].buftype
  if buftype ~= "" and buftype ~= "acwrite" then return nil end
  local filename = vim.api.nvim_buf_get_name(bufnr)
  if filename == "" or filename:match("^%a[%w+.-]*://") then return nil end
  if vim.g.neovide then
    local root = require("user.project_windows").root or M.find_project_root(filename)
    if root then return root end
  end
  local directory = vim.fs.dirname(filename)
  if not directory or not vim.uv.fs_stat(directory) then return nil end
  -- 同组标记按目录距离匹配，保持旧配置“最近项目根”的语义。
  local root = vim.fs.root(directory, { markers })
  if not vim.g.neovide or root ~= home then return root end
end

function M.update(bufnr)
  if vim.t.project_root and vim.fn.isdirectory(vim.t.project_root) == 1 then
    set_tab_root(vim.t.project_root)
    return vim.t.project_root
  end
  local root = M.root(bufnr)
  if root then
    if vim.g.neovide then
      set_tab_root(root)
    elseif vim.fn.getcwd() ~= root then
      vim.api.nvim_set_current_dir(root)
    end
  end
  return root
end

function M.setup()
  vim.opt.autochdir = false
  local group = vim.api.nvim_create_augroup("UserProjectRoot", { clear = true })
  if not vim.g.neovide then
    require("user.project_windows").track_terminal(group, function()
      return tab_root(vim.api.nvim_get_current_tabpage())
    end)
    vim.api.nvim_create_autocmd("TabLeave", { group = group, callback = function()
      vim.t.project_visit = vim.uv.hrtime()
    end })
  end
  vim.api.nvim_create_autocmd({ "VimEnter", "BufEnter" }, {
    group = group,
    nested = not not vim.g.neovide,
    callback = function(ev)
      if vim.v.vim_did_enter == 1 then
        remember(ev.buf)
        M.update(ev.buf)
      end
    end,
  })
  -- Snacks may already have moved focus to the tree by VimEnter.
  local initial = vim.api.nvim_get_current_buf()
  -- Closing the last file with Snacks creates an already loaded empty buffer.
  -- Explicit :enew buffers aren't loaded yet at BufNew.
  vim.api.nvim_create_autocmd("BufNew", { group = group, callback = function(ev)
    if ev.file == "" and vim.v.vim_did_enter == 1 then mark_placeholder(ev.buf) end
  end })
  vim.api.nvim_create_autocmd("VimEnter", { group = group, once = true, nested = true, callback = function()
    open_recent()
    if vim.v.this_session == "" and not vim.tbl_contains(vim.v.argv, "-") then
      mark_placeholder(initial)
    end
  end })
  if vim.g.neovide then
    local windows = require("user.project_windows")
    local function register()
      local file = existing_file(vim.api.nvim_buf_get_name(0))
      local root = windows.root or M.find_project_root(vim.api.nvim_buf_get_name(0))
        or M.find_project_root(vim.fn.getcwd())
      if root then
        windows.register(root, file and M.find_project_root(file) == root and file or nil)
      end
    end
    vim.api.nvim_create_autocmd({ "VimEnter", "UIEnter", "BufEnter" }, { group = group, callback = function()
      if vim.v.vim_did_enter == 1 then vim.schedule(register) end
    end })
    vim.api.nvim_create_autocmd("FocusGained", { group = group, callback = windows.focused })
    vim.api.nvim_create_autocmd("UILeave", { group = group, callback = function()
      windows.unregister(vim.v.event.chan)
    end })
    vim.api.nvim_create_autocmd("VimLeavePre", { group = group, callback = function() windows.unregister() end })
    if vim.v.vim_did_enter == 1 then vim.schedule(register) end
  end
  vim.api.nvim_create_user_command("ProjectRoot", function() M.update(0) end,
    { desc = "Set current project root", force = true })
  vim.api.nvim_create_user_command("SwitchProject", M.switch,
    { desc = "Switch projects in the current editor", force = true })
end

return M
