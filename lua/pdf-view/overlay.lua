--- Short labels over a page: small floating windows, which work whichever way the page itself is drawn (a page that is
--- placed at its window's position is cut around them, see `positioned`).
local M = {}

vim.api.nvim_set_hl(0, "PdfViewHint", { link = "IncSearch", default = true })

---@class PdfView.Label
---@field row integer 0-based, in the window's text area
---@field col integer
---@field text string
---@field hl? string highlight group, `PdfViewHint` by default

--- Show `labels` over the window `win`.
---@param win integer
---@param labels PdfView.Label[]
---@return integer[] windows one per label, for `clear()`
function M.show(win, labels)
  local origin = vim.fn.screenpos(win, 1, 1) -- knows about borders and the winbar
  local windows = {}
  for index, label in ipairs(labels) do
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = "wipe"
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { label.text })
    windows[index] = vim.api.nvim_open_win(buf, false, {
      relative = "editor",
      row = math.max(origin.row, 1) - 1 + label.row,
      col = math.max(origin.col, 1) - 1 + label.col,
      width = math.max(1, vim.fn.strdisplaywidth(label.text)),
      height = 1,
      style = "minimal",
      border = "none",
      focusable = false,
      noautocmd = true,
      zindex = 60,
    })
    M.highlight(windows[index], label.hl or "PdfViewHint")
  end
  return windows
end

--- Draw the label in `window` in the highlight group `hl`.
---@param window integer
---@param hl string
function M.highlight(window, hl)
  if vim.api.nvim_win_is_valid(window) then
    vim.wo[window].winhighlight = "Normal:" .. hl .. ",NormalFloat:" .. hl
  end
end

---@param windows? integer[]
function M.clear(windows)
  for _, window in ipairs(windows or {}) do
    if vim.api.nvim_win_is_valid(window) then
      vim.api.nvim_win_close(window, true)
    end
  end
end

local LETTERS = "asdfghjklqwertyuiopzxcvbnm"

--- `count` different names to type, all of the same length: letters, the ones under the fingers first.
---@param count integer
---@return string[]
function M.names(count)
  local names = { "" }
  repeat
    local longer = {}
    for _, name in ipairs(names) do
      for letter in LETTERS:gmatch(".") do
        longer[#longer + 1] = name .. letter
      end
    end
    names = longer
  until #names >= count
  return vim.list_slice(names, 1, count)
end

return M
