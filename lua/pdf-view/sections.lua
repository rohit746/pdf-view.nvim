--- The sections of a document: which bookmark of its outline the viewer is at, and which one is next. Reads the
--- session, and changes nothing.
local M = {}

-- how close to the top of the window a bookmark has to be for the window to be at it, as a fraction of the page
local SLACK = 0.01

--- The bookmarks in the order of the pages, which an outline need not have.
---@param entries PdfView.OutlineEntry[]
---@return PdfView.OutlineEntry[]
function M.order(entries)
  local position = {}
  for index, entry in ipairs(entries) do
    position[entry] = index
  end
  local order = vim.list_extend({}, entries)
  table.sort(order, function(a, b)
    if a.page ~= b.page then
      return a.page < b.page
    elseif (a.y or 0) ~= (b.y or 0) then
      return (a.y or 0) < (b.y or 0)
    end
    return position[a] < position[b]
  end)
  return order
end

--- The page the viewer `s` is on, and which part of it the window shows, as fractions of the page's height: nil when
--- the page is on screen whole, turned, or one of two facing pages.
---@param s PdfView.Session
---@return integer page, number? top, number? height
local function place(s)
  local fit = s.fit --[[@as PdfView.Viewport?]]
  if s.target or not (fit and fit.view_h) or s.rotation ~= 0 or s.parts then
    return s.target or s.page
  end
  return s.page, fit.vy / fit.full_h, fit.view_h / fit.full_h
end

--- The bookmark of the section on screen in `s`: the last one that leads to somewhere above the upper third of the
--- window. Nil before the first one, and while the outline has not been read.
---@param s PdfView.Session
---@return PdfView.OutlineEntry?
function M.at(s)
  local page, top, height = place(s)
  local y = top and top + height / 3 or 1 / 3
  local found
  for _, entry in ipairs(s.outline and s.outline.order or {}) do
    if entry.page > page or (entry.page == page and (entry.y or 0) > y) then
      break
    end
    found = entry
  end
  return found
end

--- The bookmark `count` sections after (`dir` 1) or before (-1) what is on screen in `s`, or the last one there is that
--- way. Going back, the start of the section on screen comes first, when it is not on screen. Nil when there is none.
---
--- `from` is the one gone to last, which counts while it is still on its way to the screen.
---@param s PdfView.Session
---@param dir 1|-1
---@param count integer
---@param from? PdfView.OutlineEntry
---@return PdfView.OutlineEntry?
function M.step(s, dir, count, from)
  local page, top = place(s)
  local list = s.outline.order
  local start ---@type integer?
  if from and s.target then
    for index, entry in ipairs(list) do
      start = entry == from and index + dir or start
    end
  elseif not top then
    -- a page that is on screen whole: its first bookmark stands for all of them
    list = {}
    for _, entry in ipairs(s.outline.order) do
      if #list == 0 or list[#list].page ~= entry.page then
        list[#list + 1] = entry
      end
    end
  end
  if not start then
    local last = s.target and page or (s.last or page)
    local fit = s.fit --[[@as PdfView.Viewport?]]
    -- at the end of the page, the bookmarks further down cannot be brought any higher: they are on screen
    local ended = top and fit and fit.vy >= fit.max_y - 1
    for index, entry in ipairs(list) do
      local after, before
      if top then
        after = entry.page > page or (entry.page == page and not ended and (entry.y or 0) > top + SLACK)
        before = entry.page < page or (entry.page == page and (entry.y or 0) < top - SLACK)
      else
        after, before = entry.page > last, entry.page < page
      end
      if dir < 0 and before then
        start = index
      elseif dir > 0 and after then
        start = index
        break
      end
    end
  end
  if not start or not list[start] then
    return nil
  end
  return list[math.max(1, math.min(start + dir * (count - 1), #list))]
end

return M
