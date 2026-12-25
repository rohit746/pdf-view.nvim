--- Search results: parsing what `scripts/worker.js` finds, stepping between matches, and describing the matches on
--- one page as highlight rectangles. Pure data handling, no editor state.
local M = {}

---@class PdfView.Match
---@field page integer 1-based
---@field width number page width in points
---@field height number
---@field rects number[][] one `{ x0, y0, x1, y1 }` per line the match covers, in points from the page's top-left
---@field cx number centre of the match as a fraction of the page width
---@field cy number centre as a fraction of the page height
---@field text string the line of text the match starts on, cut down around the match when it is long; "" when unknown

---@class PdfView.Search
---@field id integer distinguishes one search from the next, for cache keys
---@field needle string
---@field matches PdfView.Match[] in reading order
---@field by_page table<integer, integer[]> indices into `matches`, per page
---@field truncated boolean the hit limit was reached, so there may be more matches
---@field dir 1|-1 the direction of the search, `n` repeats it and `N` reverses it
---@field current? integer index of the match on screen
---@field layout? string the layout of a reflowable document whose pages the matches are on
---@field partial? boolean the search is still running: matches on pages it has not come to yet are missing

local next_id = 0

--- Parse the hits that the "search" command of `scripts/worker.js` finds, one per line.
---@param stdout string
---@return PdfView.Match[] matches, boolean truncated
function M.parse(stdout)
  local matches, truncated = {}, false
  for line in (stdout or ""):gmatch("[^\r\n]+") do
    if line == "truncated" then
      truncated = true
    else
      local page, width, height, quads = line:match("^(%d+) %d+ ([%d%.]+) ([%d%.]+) ([^\t]+)")
      if page then
        local text = line:match("\t(.*)$") or ""
        local rects = {}
        for x0, y0, x1, y1 in quads:gmatch("(-?[%d%.]+),(-?[%d%.]+),(-?[%d%.]+),(-?[%d%.]+)") do
          rects[#rects + 1] = { tonumber(x0), tonumber(y0), tonumber(x1), tonumber(y1) }
        end
        width, height = tonumber(width), tonumber(height)
        if #rects > 0 and width > 0 and height > 0 then
          local first = rects[1]
          matches[#matches + 1] = {
            page = tonumber(page),
            width = width,
            height = height,
            rects = rects,
            cx = (first[1] + first[3]) / 2 / width,
            cy = (first[2] + first[4]) / 2 / height,
            text = vim.trim(text),
          }
        end
      end
    end
  end
  return matches, truncated
end

---@param needle string
---@param matches PdfView.Match[]
---@param truncated boolean
---@param dir? 1|-1
---@return PdfView.Search
function M.new(needle, matches, truncated, dir)
  next_id = next_id + 1
  local by_page = {}
  for index, match in ipairs(matches) do
    local list = by_page[match.page]
    if not list then
      list = {}
      by_page[match.page] = list
    end
    list[#list + 1] = index
  end
  return {
    id = next_id,
    needle = needle,
    matches = matches,
    by_page = by_page,
    truncated = truncated,
    dir = dir or 1,
  }
end

--- The match to start from when a search is issued on `page`: the first one on that page or after it (going
--- forward), or the last one on that page or before it (going backward), wrapping around the document. With `y`, a
--- match on that page itself counts only from there on: at or below that fraction of the page's height going forward,
--- at or above it going backward.
---@param search PdfView.Search
---@param page integer
---@param dir 1|-1
---@param y? number
---@return integer? index nil when there are no matches
---@return boolean wrapped whether no match lay that way, so it wrapped around the document
function M.start(search, page, dir, y)
  local matches = search.matches
  if #matches == 0 then
    return nil, false
  end
  if dir > 0 then
    for index, match in ipairs(matches) do
      if match.page > page or (match.page == page and (not y or match.cy >= y)) then
        return index, false
      end
    end
    return 1, true
  end
  for index = #matches, 1, -1 do
    local match = matches[index]
    if match.page < page or (match.page == page and (not y or match.cy <= y)) then
      return index, false
    end
  end
  return #matches, true
end

--- The match after (`dir` 1) or before (`dir` -1) `current`, wrapping around the document.
---@param search PdfView.Search
---@param current integer
---@param dir 1|-1
---@return integer? index nil when there are no matches
---@return boolean wrapped whether the step passed the end (or start) of the document
function M.step(search, current, dir)
  local count = #search.matches
  if count == 0 then
    return nil, false
  end
  local index = current + dir
  if index > count then
    return 1, true
  elseif index < 1 then
    return count, true
  end
  return index, false
end

--- Highlight rectangles for the matches on `page`, in the form `scripts/worker.js` takes.
---@param search PdfView.Search
---@param page integer
---@param colors { match: string, current: string } hex colours without the leading `#`
---@return string? highlights nil when the page has no matches
---@return string key changes whenever the highlights for this page would, for render caches
function M.highlights(search, page, colors)
  local indices = search.by_page[page]
  if not indices then
    return nil, ""
  end
  local parts = {}
  local current_here = 0
  for position, index in ipairs(indices) do
    local color = colors.match
    if index == search.current then
      color = colors.current
      current_here = position -- not the index, which grows while a search still finds matches on earlier pages
    end
    for _, rect in ipairs(search.matches[index].rects) do
      parts[#parts + 1] = ("%.2f,%.2f,%.2f,%.2f,%s"):format(rect[1], rect[2], rect[3], rect[4], color)
    end
  end
  return table.concat(parts, ";"), ("%d:%d:%s:%s"):format(search.id, current_here, colors.match, colors.current)
end

--- How the picker of matches shows match `index`: its page, padded to the width of the last page with a match, and
--- the line of text it is on, e.g. "p.  12  …the viewport is a window-sized crop of…".
---@param search PdfView.Search
---@param index integer
---@return string
function M.describe(search, index)
  local matches = search.matches
  local match = matches[index]
  local width = #tostring(matches[#matches].page)
  local page = ("p. %" .. width .. "d"):format(match.page)
  return match.text ~= "" and ("%s  %s"):format(page, match.text) or page
end

--- "3/17" for the winbar: the position of the current match, with "+" when the hit limit cut the list short, and "…" while the
--- search is still finding more.
---@param search PdfView.Search
---@return string
function M.progress(search)
  local total = #search.matches
  if total == 0 then
    return "no matches"
  end
  return ("%d/%d%s"):format(search.current or 0, total, search.partial and "…" or search.truncated and "+" or "")
end

return M
