-- Cache positive Lathe responses only. Reference previews always get a fresh query.
local M = {}
local uv = vim.uv
local generation, memory, disk_allowed = 0, {}, true
local function invalidate()
  generation, memory, disk_allowed = generation + 1, {}, false
end
local group = vim.api.nvim_create_augroup("LatheNavigationCache", { clear = true })
vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "BufWritePost", "FileChangedShellPost",
  "BufFilePost", "BufDelete" }, {
  group = group, pattern = { "*.java", "*.groovy", "*.kt", "*.xml", "*.gradle", "lombok.config" },
  callback = invalidate,
})
vim.api.nvim_create_autocmd({ "FocusGained", "DirChanged" }, { group = group, callback = invalidate })

local function stamp(path)
  local s = uv.fs_stat(path)
  if s then return table.concat({ s.ino, s.size, s.ctime.sec, s.ctime.nsec }, ":") end
end

local function context(buf, win, method)
  if vim.bo[buf].filetype ~= "java" or vim.bo[buf].modified then return end
  local clients = vim.lsp.get_clients({ bufnr = buf, method = "textDocument/" .. method })
  if #clients ~= 1 or clients[1].name ~= "lathe" or not clients[1].initialized then return end
  local client = clients[1]
  local ctx = require("user.lathe_live").from_client(client.id)
  if not ctx or ctx.status ~= "ready" or ctx.partial_model or ctx.navigation_only then return end
  local path = vim.api.nvim_buf_get_name(buf)
  local file, model = stamp(path), stamp(ctx.analysis .. "/.lathe/workspace.json")
  if not file or not model or not vim.startswith(path, ctx.source .. "/") then return end
  local head = ""
  for _, p in ipairs(ctx.watch or {}) do
    if vim.endswith(p, "/HEAD") then head = stamp(p) or ""; break end
  end
  local pos = vim.api.nvim_win_get_cursor(win)
  local key = vim.fn.sha256(table.concat({ method, ctx.source, model, head, path, file, pos[1], pos[2],
    client.offset_encoding }, "\n"))
  local slot = tonumber(key:sub(1, 4), 16) % 32
  return { key = key, slot = slot, generation = generation, client = client.id, buf = buf,
    tick = vim.api.nvim_buf_get_changedtick(buf), root = ctx.source,
    disk = ctx.state .. "/navigation-" .. slot .. ".json" }
end

local function current(c)
  return c and c.generation == generation and vim.api.nvim_buf_is_loaded(c.buf)
    and vim.api.nvim_buf_get_changedtick(c.buf) == c.tick
end

local function hit(c)
  local e = memory[c.slot]
  if e and e.key == c.key and e.client == c.client and e.tick == c.tick and e.buf == c.buf
      and uv.now() < e.expires then return e end
end

local function save(c, value, ttl)
  memory[c.slot] = { key = c.key, client = c.client, tick = c.tick, buf = c.buf,
    expires = uv.now() + ttl, value = value }
end

function M.definition(buf, win)
  local c = context(buf, win, "definition")
  if not c then return end
  local entry = hit(c)
  if entry then
    local v = entry.value
    local target = vim.fn.bufnr(v.path)
    if stamp(v.path) == v.stamp and (target < 1 or not vim.bo[target].modified) then
      return c, v.results
    end
  end
  return c
end

function M.remember(c, results, defs)
  if not current(c) or #defs ~= 1 or not results[c.client] then return end
  local uri = defs[1].uri or defs[1].targetUri
  if not uri or not vim.startswith(uri, "file:") then return end
  local path = vim.uri_to_fname(uri)
  local target = vim.fn.bufnr(path)
  if not vim.startswith(path, c.root .. "/") or target > 0 and vim.bo[target].modified then return end
  local s = stamp(path)
  if s then save(c, { path = path, stamp = s, results = results }, 3000) end
end

-- Persist positions only. Do not serialize source lines, buffer handles or queries.
local function persist(c, rows)
  local positions = {}
  for i, row in ipairs(rows) do
    positions[i] = { file = row.file, pos = row.pos, end_pos = row.end_pos, stamp = row.stamp }
  end
  local payload = vim.json.encode({ key = c.key, rows = positions })
  if #payload > 65536 then return end
  local fd, tmp = uv.fs_mkstemp(c.disk .. ".XXXXXX")
  if not fd then return end
  local written = uv.fs_write(fd, payload, 0)
  uv.fs_close(fd)
  if written ~= #payload or not uv.fs_rename(tmp, c.disk) then uv.fs_unlink(tmp) end
end

local function read_disk(c)
  if not disk_allowed then return end
  local s = uv.fs_lstat(c.disk)
  if not s or s.type ~= "file" or s.size > 65536 then return end
  local data = vim.json.decode(vim.fn.readfile(c.disk, "", 1)[1])
  if data.key == c.key then return data.rows end
end

local function preview(c, filter)
  local cached = hit(c)
  local rows = cached and cached.value or read_disk(c)
  if not rows or #rows > 128 then return end
  local items, stamps = {}, {}
  for _, row in ipairs(rows) do
    local path = row.file
    if not vim.startswith(path, c.root .. "/") or vim.fs.normalize(path) ~= path then return end
    local buf = vim.fn.bufnr(path)
    if buf > 0 and vim.bo[buf].modified then return end
    stamps[path] = stamps[path] or stamp(path)
    if not stamps[path] or stamps[path] ~= row.stamp then return end
    items[#items + 1] = { filename = path, lnum = row.pos[1] }
  end
  local resolved = {}
  for i, loc in ipairs(items) do
    local row = rows[i]
    local line = row.line
    if not line then
      local buf = vim.fn.bufnr(loc.filename)
      if buf > 0 and vim.api.nvim_buf_is_loaded(buf) then
        line = vim.api.nvim_buf_get_lines(buf, loc.lnum - 1, loc.lnum, false)[1]
      else
        if loc.lnum > 5000 or #rows > 32 then return end
        line = vim.fn.readfile(loc.filename, "", loc.lnum)[loc.lnum]
      end
    end
    if not line then return end
    local item = { file = row.file, text = row.file .. " " .. line, line = line,
      pos = vim.deepcopy(row.pos), end_pos = vim.deepcopy(row.end_pos) }
    if filter:match(item) then resolved[#resolved + 1] = item end
  end
  return resolved
end

function M.references(opts, ctx)
  local filter, picker = ctx.filter, ctx.picker
  local source = require("snacks.picker.source.lsp")
  local c = context(filter.current_buf, filter.current_win, "references")
  if not c then return source.references(opts, ctx) end
  if not picker.lathe_checked then
    picker.lathe_checked = true
    local ok, rows = pcall(preview, c, filter)
    if ok and rows and #rows > 0 then
      vim.defer_fn(function()
        if not picker.closed then picker:find() end
      end, 60)
      return rows
    end
  end
  local find = source.references(opts, ctx)
  return function(add)
    local rows = {}
    find(function(item)
      if rows then
        if #rows >= 128 or not item.file or not vim.startswith(item.file, c.root .. "/")
            or not item.pos or #(item.line or "") > 1024 then
          rows = nil
        else
          rows[#rows+1] = { file = item.file, pos = item.pos, end_pos = item.end_pos, line = item.line, stamp = stamp(item.file) }
        end
      end
      add(item)
    end)
    if ctx.async:aborted() then return end
    local function commit()
      if not current(c) then return end
      if rows and #rows > 0 then
        save(c, rows, 30000)
        pcall(persist, c, rows)
      else
        disk_allowed = false
        memory[c.slot] = nil
      end
    end
    if vim.in_fast_event() then vim.schedule(commit) else commit() end
  end
end

return M
