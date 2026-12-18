-- CodeDiff owns the tree, alignment and edits. Keep the review in two panes.
local M = {}
local api = vim.api
local layout = require("user.panel_layout")
local panes = {}
local bar = "%{%v:lua.require'user.codediff_panel'.title()%}"
local ns = api.nvim_create_namespace("user-codediff-replacements")

local function colors()
  local dark = vim.o.background ~= "light"
  local function color(night, day) return dark and night or day end
  local muted = color("#929bad", "#637083")
  local blue = color("#82b6fa", "#205fb7")
  local header = color("#191c27", "#edf1f6")
  local fg = color("#cbd0dc", "#343c48")
  local groups = {
    UserDiffMeta = { fg = muted },
    UserDiffFolder = { fg = fg },
    UserDiffTree = { fg = fg, bg = color("#1a1c28", "#f6f8fb") },
    UserDiffCursor = { bg = color("#2b3345", "#e3effb") },
    UserDiffTitle = { fg = fg, bg = header },
    UserDiffRef = { fg = blue, bg = header },
    UserDiffAdded = { fg = color("#8aca9b", "#24703e"), bg = header },
    UserDiffDeleted = { fg = color("#f19099", "#b93946"), bg = header },
    UserDiffTool = { fg = color("#abb6cb", "#51627a"), bg = header },
    UserDiffChanged = { bg = color("#25374a", "#dfedfc") },
    UserDiffToken = { bg = color("#3b5977", "#b1d5ff") },
    CodeDiffFiller = { fg = color("#424759", "#cbd2de") },
    CodeDiffExplorerSelected = { bg = color("#343f54", "#d5e6fb") },
    CodeDiffExplorerTreeGroup = { fg = fg, bold = true },
    CodeDiffStatusModified = { fg = blue },
    CodeDiffStatusAdded = { fg = color("#8aca9b", "#24703e") },
    CodeDiffStatusUntracked = { link = "CodeDiffStatusAdded" },
    CodeDiffStatusDeleted = { fg = color("#f19099", "#b93946") },
  }
  for name, spec in pairs(groups) do api.nvim_set_hl(0, name, spec) end
end

local function arrow(ctx)
  return ctx.expanded and "▾ " or "▸ "
end

function M.group(ctx)
  local row = require("codediff.ui.explorer.formatters").group(ctx)
  row.left[1].segments = { { text = " " .. arrow(ctx), hl = "UserDiffMeta" } }
  for _, part in ipairs(row.left[3].segments) do
    if part.hl == "CodeDiffExplorerTreeGroup" then part.hl = "UserDiffMeta" end
  end
  return row
end

-- Keep the first levels distinct, then spend only one cell per level in
-- deep package trees. Reserve room for the filename and its status.
local function indent(ctx)
  local depth = #ctx.indent / 2
  return string.rep(" ", math.min(#ctx.indent, depth + 2, math.floor(layout.sidebar() / 3)))
end

function M.folder(ctx)
  local count = ctx.file_count or 0
  local prefix = indent(ctx) .. arrow(ctx) .. ctx.icon .. " "
  local suffix = count == 1 and "  1 file" or ("  %d files"):format(count)
  local view = require("codediff.ui.lifecycle").get_panel_view(api.nvim_get_current_tabpage())
  local width = view and view.winid and api.nvim_win_is_valid(view.winid) and api.nvim_win_get_width(view.winid) or layout.sidebar()
  if vim.fn.strdisplaywidth(prefix .. ctx.name .. suffix) > width then suffix = "" end
  return {
    left = {
      { segments = { { text = prefix, hl = "UserDiffMeta" } } },
      { segments = { { text = ctx.name, hl = "UserDiffFolder" } }, truncate_priority = 2 },
      { segments = { { text = suffix, hl = "UserDiffMeta" } }, truncate_priority = 1 },
    },
    right = {},
  }
end

function M.file(ctx)
  local row = require("codediff.ui.explorer.formatters").file(ctx)
  row.left[1].segments[1].text = indent(ctx) .. "  "
  local name = row.left[2].segments[1]
  name.hl = ctx.status_hl or "Normal"
  -- Keep the extension legible when the native layout elides a long name.
  local stem, ext = ctx.filename:match("^(.+)(%.[%w_]+)$")
  if ext and #ext <= 8 then
    name.text = stem
    table.insert(row.left, 3, { segments = { { text = ext, hl = name.hl } } })
  end
  row.min_gap = 1
  return row
end

-- Only tint paired replacements. Pure insertions and deletions retain their
-- native colors. The marks exist only in this window for the current redraw.
local function replacements(_, win, buf, top, bottom)
  local pane = panes[win]
  if not pane or pane.buf ~= buf then return false end
  local session, side = pane.session, pane.side
  local result = session.stored_diff_result
  local changes = result and result.changes
  if not changes or session.merge or session.single_side or session[side .. "_bufnr"] ~= buf then return false end
  -- The mappings are ordered. Skip everything above the viewport.
  local lo, hi = 1, #changes
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    if changes[mid][side].end_line - 1 <= top then lo = mid + 1 else hi = mid - 1 end
  end
  for i = lo, #changes do
    local change = changes[i]
    local range = change[side]
    if range.start_line - 1 >= bottom then break end
    if range.end_line > range.start_line then
      local paired = change.original.end_line > change.original.start_line and change.modified.end_line > change.modified.start_line
      local tint = side == "original" and "CodeDiffLineDelete" or "CodeDiffLineInsert"
      api.nvim_buf_set_extmark(buf, ns, range.start_line - 1, 0, {
        ephemeral = true, strict = false, end_row = range.end_line - 1, end_col = 0,
        -- Pure additions/deletions can also carry native character marks.
        -- Cover those with their line color, leaving only paired tokens blue.
        hl_eol = true, hl_group = paired and "UserDiffChanged" or tint, priority = paired and 110 or 201,
      })
    end
  end
  return false
end

local function revision(session, side)
  local ref = (session.source_revisions or {})[side] or session[side .. "_revision"]
  if not ref and not session.git_root then return side == "original" and "Original" or "Modified" end
  if not ref or ref == "WORKING" then return "Working Tree" end
  if ref == ":0" then return "Index" end
  if #ref >= 40 and ref:match("^%x+$") then return ref:sub(1, 8) end
  return ref
end

-- Follow native file navigation: skip collapsed folders, and distinguish
-- the staged and working copies of the same path.
local function file_progress(pane)
  local panel = pane.session.panel
  local view = panel and panel.name == "explorer" and panel.view
  if not view or not view.tree or not view.bufnr or not api.nvim_buf_is_loaded(view.bufnr) then return end
  local tick = api.nvim_buf_get_changedtick(view.bufnr)
  local data = panel.data
  if pane.tick ~= tick or pane.view ~= view or pane.path ~= data.current_file_path or pane.group ~= data.current_file_group then
    pane.tick, pane.view, pane.path, pane.group = tick, view, data.current_file_path, data.current_file_group
    pane.progress = nil
    local files = require("codediff.ui.explorer.tree").get_all_files(view.tree)
    for i, file in ipairs(files) do
      if file.data.path == pane.path and file.data.group == pane.group then
        pane.progress = ("%d/%d"):format(i, #files)
        break
      end
    end
  end
  return pane.progress
end

local function escape(text)
  return vim.fn.strtrans(text):gsub("%%", "%%%%")
end

local function button(id, icon)
  return "%#UserDiffTool#%" .. id .. "@v:lua.UserDiffNavigate@ " .. icon .. " %T"
end

function M.title()
  local win = tonumber(vim.g.statusline_winid) or api.nvim_get_current_win()
  local pane = panes[win]
  if not pane or api.nvim_win_get_buf(win) ~= pane.buf then return "" end
  local session, side = pane.session, pane.side
  local width = api.nvim_win_get_width(win)
  local original = side == "original"
  if session.single_side and session.single_side ~= side then
    return original and "%#UserDiffTitle# No previous version %=%#UserDiffAdded# Added  "
      or "%#UserDiffTitle# No current version %=%#UserDiffDeleted# Deleted  "
  end
  local path = session[side] or {}
  local file = vim.fs.basename(path.relative ~= "" and path.relative or path.absolute or "")
  local ref = revision(session, side)
  local title = "%#UserDiffRef# " .. escape(ref) .. " %#UserDiffTitle#%<"
  if original or session.single_side or path.relative ~= (session.original or {}).relative then
    title = title .. " " .. escape(file)
  end
  title = title .. "%="
  if (original or session.single_side) and width >= 42 then
    local progress = file_progress(pane)
    if progress then title = title .. button(1, "←") .. "%#UserDiffRef#" .. progress .. button(2, "→") end
  elseif not original and not session.single_side and width >= 28 then
    local changes = session.stored_diff_result and session.stored_diff_result.changes
    if changes then
      local label = #changes == 1 and " change" or " changes"
      title = title .. "%#UserDiffTool#" .. #changes .. (width < 40 and "" or label)
      if #changes > 0 then title = title .. " " .. button(3, "↑") .. button(4, "↓") end
    end
  end
  return title .. " "
end

local actions = { "prev_file", "next_file", "prev_hunk", "next_hunk" }
local function navigate(id, clicks, button_name)
  if clicks ~= 1 or button_name ~= "l" or not actions[id] then return end
  local win = vim.fn.getmousepos().winid
  local pane = panes[win]
  if not pane or not api.nvim_win_is_valid(win) or vim.wo[win].winbar ~= bar
      or api.nvim_win_get_buf(win) ~= pane.buf or pane.session.merge then return end
  api.nvim_set_current_win(win)
  require("codediff")[actions[id]]()
end

local function restore(win, pane)
  panes[win] = nil
  if not api.nvim_win_is_valid(win) or api.nvim_win_get_buf(win) ~= pane.buf then return end
  local wo = vim.wo[win][0]
  for name, value in pairs(pane.owned) do
    if wo[name] == value then wo[name] = pane.previous[name] end
  end
end

function M.close(tab)
  for win, pane in pairs(panes) do
    if pane.tab == tab then restore(win, pane) end
  end
end

local sides = { "original", "modified" }

-- CodeDiff discards a suspended session if either buffer has been wiped.
-- Retain only our scratch and the plugin's temporary Git version during jumps.
local retained = {}
local function release_unused()
  local lib = require("codediff.ui.lifecycle")
  for buf, name in pairs(retained) do
    if not lib.is_buffer_shared(buf) then
      retained[buf] = nil
      if api.nvim_buf_is_valid(buf) and api.nvim_buf_get_name(buf) == name
          and not vim.bo[buf].modified and vim.bo[buf].bufhidden == "hide" then
        vim.bo[buf].bufhidden = "wipe"
        if #vim.fn.win_findbuf(buf) == 0 then pcall(api.nvim_buf_delete, buf, {}) end
      end
    end
  end
end

-- CodeDiff 4.0.8 keeps the missing version as an empty scratch buffer but
-- closes its split. Reuse that buffer, leaving single_side and Git refs intact.
local function show_missing_side(tab, session)
  local side = session.single_side
  if not side or not session.single_pane or tab ~= api.nvim_get_current_tabpage()
      or not session.panel or session.panel.name ~= "explorer" then return end
  local other = side == "modified" and "original" or "modified"
  local win, buf = session[side .. "_win"], session[other .. "_bufnr"]
  if session[other .. "_win"] or not win or not api.nvim_win_is_valid(win)
      or api.nvim_win_get_buf(win) ~= session[side .. "_bufnr"] or not buf or not api.nvim_buf_is_valid(buf)
      or vim.bo[buf].buftype ~= "nofile" or api.nvim_buf_get_name(buf) ~= ""
      or not session[other] or session[other].absolute ~= "" then return end
  local split = other == "original" and "left" or "right"
  local ok, blank = pcall(api.nvim_open_win, buf, false, { win = win, split = split })
  if not ok then return end -- keep CodeDiff's native view if space is exhausted
  -- An unnamed scratch can be reused by :edit on the next selection.
  api.nvim_buf_set_name(buf, "codediff-empty://" .. tab .. "/" .. buf)
  vim.bo[buf].modifiable, vim.bo[buf].readonly, vim.bo[buf].bufhidden = false, true, "hide"
  retained[buf] = api.nvim_buf_get_name(buf)
  local content = session[side .. "_bufnr"]
  local name = api.nvim_buf_get_name(content)
  if name:match("^codediff://") and vim.bo[content].bufhidden == "wipe" then
    retained[content], vim.bo[content].bufhidden = name, "hide"
  end
  vim.w[blank].codediff_restore = 1
  session[other .. "_win"], session.single_pane = blank, nil
  require("codediff.ui.layout").arrange(tab)
end

-- A jump to a definition replaces the displayed buffer. The native selector
-- skips an unchanged file, even when the displayed buffer no longer matches.
local function reselect(event)
  local tab = event.data and event.data.tabpage
  local session = tab and require("codediff.ui.lifecycle").get_session(tab)
  local side = session and session.single_side
  if not side or session.merge or session.layout ~= "side-by-side" or tab ~= api.nvim_get_current_tabpage()
      or not session.panel or session.panel.name ~= "explorer" then return end
  local file = session.panel.data.current_selection
  if not file then return end
  local comparison = require("codediff.ui.refresh.panel").comparison(session.panel, file)
  if not comparison or comparison.single_side ~= side or not vim.deep_equal(comparison[side], session[side])
      or not vim.deep_equal(comparison.source_revisions, session.source_revisions) then return end
  local restore_buffers = {}
  for _, key in ipairs(sides) do
    local win, buf = session[key .. "_win"], session[key .. "_bufnr"]
    if win and api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) ~= buf then
      if not buf or not api.nvim_buf_is_valid(buf) then return end
      if vim.bo[api.nvim_win_get_buf(win)].modified then
        vim.notify("Save the current edits before returning to the diff.", vim.log.levels.WARN)
        return
      end
      restore_buffers[win] = buf
    end
  end
  for win, buf in pairs(restore_buffers) do api.nvim_win_set_buf(win, buf) end
end

function M.refresh(tab, session)
  if next(retained) then release_unused() end
  if session.layout ~= "side-by-side" or session.merge or session.result_win
      or (session.single_pane and not session.single_side) or session.original_win == session.modified_win then
    return M.close(tab)
  end
  show_missing_side(tab, session)
  -- Do not leave an asymmetric header when a jump replaces a diff buffer.
  local visible = session.single_pane and session.single_side and { session.single_side } or sides
  for _, side in ipairs(visible) do
    local win = session[side .. "_win"]
    if not win or not api.nvim_win_is_valid(win) or api.nvim_win_get_buf(win) ~= session[side .. "_bufnr"] then
      return M.close(tab)
    end
  end
  for win, pane in pairs(panes) do
    if pane.tab == tab and (pane.session ~= session or (session.single_pane and pane.side ~= session.single_side)
        or session[pane.side .. "_win"] ~= win
        or session[pane.side .. "_bufnr"] ~= pane.buf) then restore(win, pane) end
  end
  for _, side in ipairs(visible) do
    local win = session[side .. "_win"]
    local wo = vim.wo[win][0]
    local blank = session.single_side and side ~= session.single_side
    if blank then wo.number, wo.relativenumber, wo.cursorline, wo.foldcolumn = false, false, false, "0" end
    if not panes[win] then
      local owned = { winbar = bar, numberwidth = 2, signcolumn = blank and "no" or "auto:1" }
      local remap = "CodeDiffCharInsert:UserDiffToken,CodeDiffCharDelete:UserDiffToken"
      owned.winhighlight = wo.winhighlight == "" and remap or wo.winhighlight .. "," .. remap
      local previous = {}
      for name in pairs(owned) do previous[name] = wo[name] end
      panes[win] = { tab = tab, session = session, side = side, buf = api.nvim_win_get_buf(win), previous = previous, owned = owned }
      for name, value in pairs(owned) do wo[name] = value end
    end
    -- CodeDiff clears both winbars synchronously on window/buffer changes.
    if wo.winbar ~= bar then wo.winbar = bar end
  end
end

function M.style_tree(win)
  api.nvim_win_call(win, function()
    vim.opt_local.winhighlight:append({ Normal = "UserDiffTree", NormalNC = "UserDiffTree", CursorLine = "UserDiffCursor" })
    vim.opt_local.fillchars:append({ eob = " " })
  end)
end

function M.setup(group)
  colors()
  api.nvim_create_autocmd("ColorScheme", { group = group, callback = colors })
  api.nvim_create_autocmd("User", { group = group, pattern = "CodeDiffFileSelect", callback = reselect })
  api.nvim_create_autocmd("User", { group = group, pattern = "CodeDiffClose", callback = function()
    if next(retained) then vim.schedule(release_unused) end
  end })
  -- The virtual-file event is emitted before CodeDiff schedules its render.
  -- Refresh the headers after it has committed both new buffer numbers.
  api.nvim_create_autocmd("User", { group = group, pattern = "CodeDiffVirtualFileLoaded", callback = function(event)
    local tab, buf = api.nvim_get_current_tabpage(), event.data and event.data.buf
    vim.schedule(function()
      vim.schedule(function()
        local session = require("codediff.ui.lifecycle").get_session(tab)
        if session and (buf == session.original_bufnr or buf == session.modified_bufnr) then
          require("user.codediff_review").refresh(tab)
        end
      end)
    end)
  end })
  api.nvim_create_autocmd("VimResized", { group = group, callback = function()
    local options = require("codediff.config").options
    options.explorer.width, options.history.height = layout.sidebar(), layout.bottom()
  end })
  api.nvim_create_autocmd({ "BufLeave", "BufWinLeave" }, { group = group, callback = function(event)
    local win = api.nvim_get_current_win()
    if panes[win] and panes[win].buf == event.buf then restore(win, panes[win]) end
  end })
  -- Neovim can copy window-local values from a second window showing the
  -- same buffer, even across tabs. Undo that copy before it becomes a default.
  api.nvim_create_autocmd({ "BufEnter", "WinEnter" }, { group = group, callback = function(event)
    local win = api.nvim_get_current_win()
    if panes[win] or vim.wo[win].winbar ~= bar then return end
    for _, pane in pairs(panes) do
      if pane.buf == event.buf then return restore(win, pane) end
    end
  end })
  api.nvim_set_decoration_provider(ns, { on_win = replacements })
  _G.UserDiffNavigate = navigate
end

return M
