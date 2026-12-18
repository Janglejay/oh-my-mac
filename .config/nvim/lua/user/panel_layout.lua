local M = {}

-- Use screen cells so the same proportions work in a terminal and Neovide.
function M.sidebar()
  return math.max(20, math.min(44, math.floor(vim.o.columns * 0.22 + 0.5)))
end

function M.bottom()
  return math.max(6, math.min(16, math.floor(vim.o.lines * 0.26 + 0.5)))
end

-- Budget in screen cells so Chinese names never overwrite the right-hand
-- status icons. Slice by character, keeping combining marks with their base.
function M.abbreviate(text, width, tail)
  local cells = vim.api.nvim_strwidth
  if cells(text) <= width then return text end
  if width < 3 then return "…" end
  tail = math.min(tail or math.floor(width / 2), width - 2)
  local length = vim.fn.strchars(text, true)
  local function slice(size, from_end)
    for count = math.min(size, length), 1, -1 do
      local part = vim.fn.strcharpart(text, from_end and length - count or 0, count, true)
      if cells(part) <= size then return part end
    end
    return ""
  end
  local suffix = slice(tail, true)
  return slice(width - cells(suffix) - 1, false) .. "…" .. suffix
end

return M
