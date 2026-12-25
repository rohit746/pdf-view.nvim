--- What the keys do: turning pages, scrolling (also with the mouse wheel), zooming, fitting, rotating, searching,
--- bookmarks, links, page text, jumps and marks, SyncTeX, facing pages and recolouring. Each action changes the session
--- and asks `render` to show it.
local config = require("pdf-view.config")
local cursor = require("pdf-view.cursor")
local layout = require("pdf-view.layout")
local mupdf = require("pdf-view.mupdf")
local overlay = require("pdf-view.overlay")
local positions = require("pdf-view.positions")
local render = require("pdf-view.render")
local rotation = require("pdf-view.rotation")
local search = require("pdf-view.search")
local sections = require("pdf-view.sections")
local session = require("pdf-view.session")
local synctex = require("pdf-view.synctex")
local terminal = require("pdf-view.terminal")

local M = {}

local uv = vim.uv
local show = render.show
local stamp_of, purge_cache, window_for, text_area, uses_viewport =
  session.stamp_of, session.purge_cache, session.window_for, session.text_area, session.uses_viewport

--- The count that `require("pdf-view").action()` gave the action that is running, which `action_count()` and
--- `action_count1()` return in place of `v:count`. Actions read their count only through these, so that both a key
--- and `action()` give them one.
---@type integer?
local given_count

--- The count of the action: the one `action()` gave, or `v:count`. 0 for none.
---@return integer
local function action_count()
  return given_count or vim.v.count
end

--- The count of the action, 1 for none, as `v:count1`.
---@return integer
local function action_count1()
  return math.max(action_count(), 1)
end

---@param s PdfView.Session
local function refresh_winbar(s)
  local win = not s.closed and window_for(s)
  if win then
    session.update_winbar(s, win)
  end
end

--- Stop the search that is running, if any. It reports nothing.
---@param s PdfView.Session
local function cancel_search(s)
  if s.search_job then
    s.search_job:kill(15)
  end
  s.search_job, s.search_again = nil, nil
  if s.search and s.search.partial then
    s.search.partial, s.search.truncated = nil, true -- what it found until now stays, and is not all there is
  end
  if s.searching then
    s.searching = nil
    refresh_winbar(s)
  end
end

--- Search the document for `needle`, in place of a search that is still running. `done` is only called for a search
--- that is still the session's own when it finishes: one that was cancelled or replaced reports nothing.
---@param s PdfView.Session
---@param needle string
---@param done fun(err?: string, matches?: PdfView.Match[], truncated?: boolean)
---@param waited? boolean the user is waiting for it, so the winbar says "searching…" until it finishes
---@param opts? PdfView.SearchOptions `on_matches` too is only called while the search is the session's own
local function start_search(s, needle, done, waited, opts)
  cancel_search(s)
  session.use_layout(s)
  s.search_layout = table.concat(s.reflow or {}, "x")
  local job
  job = mupdf.search(s.path, needle, config.options.search_limit, function(...)
    if s.search_job ~= job then
      return
    end
    s.search_job, s.search_again = nil, nil
    if s.searching then
      s.searching = nil
      refresh_winbar(s)
    end
    done(...)
  end, {
    from = opts and opts.from,
    dir = opts and opts.dir,
    on_matches = opts and opts.on_matches and function(matches)
      if s.search_job == job then
        opts.on_matches(matches)
      end
    end or nil,
  })
  s.search_job = job
  s.search_again = function()
    start_search(s, needle, done, waited, opts)
  end
  if waited then
    s.searching = needle
    refresh_winbar(s)
  end
end

--- Search the document again for the active search, after the file changed: pages, text and positions may differ.
--- A viewer in no window only notes that its search is stale, and searches again when a window shows it
--- (`BufWinEnter`): a document rebuilt on every save would otherwise be searched whole each time for nothing.
---@param s PdfView.Session
local function rescan(s)
  s.selection = nil -- of the old text
  if not window_for(s) then
    s.search_stale = s.search_again ~= nil or s.search ~= nil
    return
  end
  s.search_stale = nil
  if s.search_again then
    return s.search_again() -- a search is still running: it read the old file, so it starts over
  end
  local old = s.search
  if not old then
    return
  end
  start_search(s, old.needle, function(err, matches, truncated)
    if s.closed or s.search ~= old or err then
      return -- the next change of the file tries again
    end
    local fresh = search.new(old.needle, matches, truncated, old.dir)
    fresh.layout = s.search_layout
    if fresh.layout ~= old.layout and #matches == #old.matches then
      fresh.current = old.current -- the same text on other pages
    else
      fresh.current = search.start(fresh, s.page, old.dir)
    end
    s.search = fresh
    show(s)
  end)
end

local JUMP_LIMIT = 100 -- as in Vim

--- Take the overview away, for what is shown next instead.
---@param s PdfView.Session
---@return boolean was whether it was there: then something has to be shown
local function leave_overview(s)
  local was = s.overview ~= nil
  session.close_overview(s)
  return was
end

--- Go back to `where`, with the fit, zoom and rotation it had.
---@param s PdfView.Session
---@param where PdfView.Position
local function restore(s, where)
  if s.closed then
    return
  end
  leave_overview(s)
  s.mode, s.zoom, s.cx, s.cy = where.mode, where.zoom, where.cx, where.cy
  s.rotation = where.rotation or s.rotation
  s.scrolled = where.scrolled
  session.clamp_view(s)
  -- A page in a previous layout can be past the end of the current one. Let MuPDF find its text before clamping.
  s.target_layout = where.layout
  s.target = where.layout and where.page or math.max(1, math.min(where.page, s.count or where.page))
  show(s)
end

--- Two marks can point to different parts of one page. Ignore the centre when the whole page is fitted, and
--- allow for the rounding of a position read back from JSON.
---@param a PdfView.Position
---@param b PdfView.Position
local function same_view(a, b)
  local fitted = a.mode == "page" and a.zoom == 1
  return a.page == b.page
    and a.mode == b.mode
    and math.abs(a.zoom - b.zoom) < 1e-9
    and a.rotation == b.rotation
    and (fitted or (math.abs(a.cx - b.cx) < 1e-9 and math.abs(a.cy - b.cy) < 1e-9))
    and vim.deep_equal(a.layout, b.layout)
end

--- Put `where` at the end of the jump list, in place of an older entry for the same view.
---@param s PdfView.Session
---@param where PdfView.Position
local function push_jump(s, where)
  local jumps = s.jumps
  for index = #jumps, 1, -1 do
    if same_view(jumps[index], where) then
      table.remove(jumps, index)
    end
  end
  jumps[#jumps + 1] = where
  if #jumps > JUMP_LIMIT then
    table.remove(jumps, 1)
  end
  s.jump_index = #jumps + 1
end

--- Record a jump that is about to leave the current position: `<C-o>` comes back to it, and so does `''`.
---@param s PdfView.Session
local function record_jump(s)
  local where = session.position(s)
  push_jump(s, where)
  s.marks["'"] = where
end

--- Move `count` entries through the jump list: back for a negative count, forward for a positive one. Past either
--- end of the list the rest of the count goes to Vim's own jump list, as `<C-o>` would: back to the file the viewer
--- was opened from, or forward to the one `<C-o>` came from.
---@param s PdfView.Session
---@param count integer
local function walk_jumps(s, count)
  local jumps = s.jumps
  local index = s.jump_index
  if count < 0 and index > #jumps then
    -- leaving the end of the list: keep the current position so `<C-i>` can come back to it
    push_jump(s, session.position(s))
    index = #jumps
  end
  -- the entries there are in that direction: after a new jump (`#jumps + 1`) there is none forward
  local room = count < 0 and index - 1 or math.max(0, #jumps - index)
  local steps = math.min(math.abs(count), room)
  local rest = math.abs(count) - steps
  if steps > 0 then
    local to = index + (count < 0 and -steps or steps)
    s.marks["'"] = session.position(s)
    s.jump_index = to
    restore(s, jumps[to])
  end
  if rest > 0 then
    vim.api.nvim_feedkeys(rest .. vim.keycode(count < 0 and "<C-o>" or "<C-i>"), "n", false)
  end
end

--- Where on the new page a zoomed view starts, as a fraction of the page. Missing fields keep their value.
---@alias PdfView.Anchor { cx?: number, cy?: number }

local TOP = { cy = 0 }

---@param s PdfView.Session
---@param page integer
---@param anchor? PdfView.Anchor
---@param jump? boolean a jump to a page (`gg`, `G`, a bookmark) moves to `anchor` even on the page that is on screen;
--- a page turn that cannot go further (the last page, the top of the first one) leaves the view where it is
local function go(s, page, anchor, jump)
  if s.closed or (page == math.huge and not s.count) then -- `G` before the last page is known
    return
  end
  if jump then
    record_jump(s)
  end
  page = session.spread_range(s, math.max(1, math.min(page, s.count or page)), s.count)
  if not leave_overview(s) and page == (s.target or s.page) and s.slot ~= 0 then
    if not (jump and anchor and uses_viewport(s)) then
      return
    end
    local cx, cy = anchor.cx or s.cx, anchor.cy or s.cy
    if cx == s.cx and cy == s.cy then
      return
    end
  end
  s.target = page
  if anchor then
    s.cx, s.cy = anchor.cx or s.cx, anchor.cy or s.cy
  end
  s.scrolled = nil
  show(s, page)
end

--- The anchor that brings the point (`x`, `y`) of page `page`, as fractions of it before it is turned, to the top left
--- of the window, where a link or a bookmark leads: the top of the page when it says nothing more, or when the whole
--- page is on screen. The window is measured with the page on screen, which is the size of the other pages of almost
--- every document.
---@param s PdfView.Session
---@param page integer
---@param x? number
---@param y? number
---@return PdfView.Anchor
local function anchor_at(s, page, x, y)
  x, y = rotation.destination(s.rotation, x, y) -- on the page as it is shown
  local win = (x or y) and uses_viewport(s) and s.geom and window_for(s)
  if not win then
    return TOP
  end
  local sheet_x, sheet_y = session.sheet_point(s, page, x or 0, y or 0) -- facing pages are one sheet
  x, y = x and sheet_x, y and sheet_y
  local cols, rows = text_area(win)
  local cell = terminal.cell_size()
  local view = layout.viewport(s.geom.w, s.geom.h, cols, rows, cell.w, cell.h, s.zoom, s.cx, s.cy, s.mode, s.geom.box)
  local anchor = { cy = y and view.scroll_y and y + view.view_h / 2 / view.full_h or 0 }
  if x and view.scroll_x then
    anchor.cx = x + view.view_w / 2 / view.full_w
  end
  return anchor
end

---@param s PdfView.Session
function M.reload(s)
  purge_cache(s)
  s.outline = nil
  s.requested_key, s.requested_stamp = nil, nil
  s.locked = nil -- the password prompt was cancelled: ask again
  s.selection = nil
  show(s)
  rescan(s)
end

--- Fit the whole page ("page"), its width ("width"), its height ("height") or the part of it with content on it
--- ("content") to the window, at zoom 1. A page is read from the top, so a width fit starts at the top and a height fit
--- at the left edge.
---@param s PdfView.Session
---@param mode PdfView.FitMode
local function set_mode(s, mode)
  if not leave_overview(s) and s.mode == mode and s.zoom == 1 then
    return
  end
  s.mode, s.zoom, s.scrolled = mode, 1, nil
  if mode == "width" then
    s.cx, s.cy = 0.5, 0
  elseif mode == "height" then
    s.cx, s.cy = 0, 0.5
  else
    s.cx, s.cy = 0.5, 0.5
  end
  show(s)
end

--- Turn every page `degrees` further clockwise (a multiple of 90; negative turns counter-clockwise). The point in the
--- middle of the window stays there, turned with the page.
---@param s PdfView.Session
---@param degrees integer
local function rotate(s, degrees)
  local turn = rotation.normalize(degrees)
  if turn == 0 then
    return
  end
  s.rotation = rotation.normalize(s.rotation + turn)
  s.cx, s.cy = rotation.fraction(turn, s.cx, s.cy)
  s.scrolled = nil -- the page scrolled into lies elsewhere now: back inside the page
  show(s)
end

---@param s PdfView.Session
---@param zoom number multiplies the fitted size; below 1 steps back from a width/height fit to the whole page
local function set_zoom(s, zoom)
  if zoom < 1 and s.zoom == 1 and s.mode ~= "page" then
    return set_mode(s, "page")
  end
  zoom = math.min(math.max(zoom, 1), config.options.max_zoom)
  if math.abs(zoom - 1) < 0.01 then
    zoom = 1
  end
  if not leave_overview(s) and zoom == s.zoom then
    return
  end
  if (s.mode == "page" or s.mode == "content") and s.zoom == 1 then
    -- the fitted page is centred, wherever an earlier page turn left the stored centre; zooming in on a page with the
    -- current search match goes towards the match instead
    local found = s.search
    local match = found and found.current and found.matches[found.current]
    if match and session.on_screen(s, match.page) then
      s.cx, s.cy = session.sheet_point(s, match.page, rotation.fraction(s.rotation, match.cx, match.cy))
    else
      s.cx, s.cy = 0.5, 0.5
    end
  end
  s.zoom, s.scrolled = zoom, nil
  show(s)
end

--- Scroll a zoomed page by `steps` of `fraction` windows. Returns whether the view moved.
---@param s PdfView.Session
---@param dx -1|0|1
---@param dy -1|0|1
---@param steps integer
---@param fraction number of the window, per step
---@return boolean
local function pan(s, dx, dy, steps, fraction)
  local win = uses_viewport(s) and s.geom and window_for(s)
  if not win then
    return false
  end
  local cols, rows = text_area(win)
  local cell = terminal.cell_size()
  local continuous = session.continuous(s)
  local view = layout.viewport(
    s.geom.w,
    s.geom.h,
    cols,
    rows,
    cell.w,
    cell.h,
    s.zoom,
    s.cx,
    s.cy,
    s.mode,
    s.geom.box,
    continuous and s.scrolled
  )

  local moved = false
  if dx ~= 0 and view.scroll_x then
    local x = math.min(math.max(view.vx + dx * steps * fraction * view.view_w, view.min_x), view.max_x)
    if math.abs(x - view.vx) > 0.5 then
      s.cx, moved = (x + view.view_w / 2) / view.full_w, true
    end
  end
  if dy ~= 0 and view.scroll_y then
    -- continuous scrolling goes on past the page's edges into the pages next to it, up to the ends of the document
    local top, bottom = view.min_y, view.max_y
    if continuous then
      top = s.page > 1 and -math.huge or top
      bottom = (s.last or s.page) < (s.count or 0) and math.huge or bottom
    end
    local y = math.min(math.max(view.vy + dy * steps * fraction * view.view_h, top), bottom)
    if math.abs(y - view.vy) > 0.5 then
      s.cy, moved = (y + view.view_h / 2) / view.full_h, true
      s.scrolled = continuous or nil
    end
  end
  return moved
end

--- Highlight the number of the selected page of the overview.
---@param s PdfView.Session
local function mark_selected(s)
  local overview = s.overview
  if not (overview and overview.grid) then
    return
  end
  for index, window in ipairs(overview.windows or {}) do
    local selected = overview.grid.first + index - 1 == overview.selected
    overlay.highlight(window, selected and "PdfViewHint" or "PdfViewNumber")
  end
end

---@diagnostic disable-next-line: duplicate-set-field (a hook the module leaves empty)
render.on_overview = function(s, win, grid)
  local overview = s.overview --[[@as PdfView.Overview]]
  overlay.clear(overview.windows)
  overview.grid = grid
  local labels = {}
  local width = math.max(1, grid.slot_cols - 2)
  for page = grid.first, grid.last do
    local row, col = layout.slot(grid, page)
    local text = tostring(page):sub(1, width)
    local left = math.floor((width - #text) / 2)
    labels[#labels + 1] = {
      row = row + grid.slot_rows - 1,
      col = col + math.min(1, grid.slot_cols - 1),
      text = (" "):rep(left) .. text .. (" "):rep(width - #text - left),
    }
  end
  overview.windows, overview.labels = overlay.show(win, labels), labels
  mark_selected(s)
end

--- Select page `page` of the overview, clamped to the document.
---@param s PdfView.Session
---@param page integer
local function select_page(s, page)
  local overview = s.overview --[[@as PdfView.Overview]]
  overview.selected = math.max(1, math.min(page, s.count or page))
  local grid = overview.grid
  if s.job or not grid or overview.selected < grid.first or overview.selected > grid.last then
    return show(s) -- another windowful
  end
  mark_selected(s)
  refresh_winbar(s)
end

--- A movement key scrolls the page when it can, and otherwise turns it, landing at the start of the next page
--- or the end of the previous one. Without zoom nothing can scroll, so these are plain page turns.
---@param s PdfView.Session
---@param dx -1|0|1
---@param dy -1|0|1
---@param fraction? number of the window per key press, `config.pan_step` by default
local function move(s, dx, dy, fraction)
  local steps = action_count1()
  if s.overview then
    local columns = s.overview.grid and s.overview.grid.columns or 1
    return select_page(s, s.overview.selected + (dx + dy * columns) * steps)
  end
  if pan(s, dx, dy, steps, fraction or config.options.pan_step) then
    return show(s)
  end
  local forward = dx + dy > 0
  local anchor ---@type PdfView.Anchor
  if forward then
    anchor = dx ~= 0 and { cx = 0, cy = 0 } or TOP
  else
    anchor = dx ~= 0 and { cx = 1, cy = 1 } or { cy = 1 }
  end
  go(s, session.spread_step(s, s.target or s.page, forward and steps or -steps), anchor)
end

--- The mouse wheel moves the viewer it is over, as `move` does. These keys are mapped in each viewer, and while a
--- viewer is open also globally (`set_global_wheel`), so the wheel moves a viewer the cursor is not in. Over any other
--- window the wheel does what it would do there without the mappings.
--- Run by `action()` instead of a key, they move the viewer they are given, as `move` does.
---@param s? PdfView.Session the focused viewer; nil for the global mappings
---@param dx -1|0|1
---@param dy -1|0|1
---@param lhs? string the key that was pressed; nil from `action()`
local function wheel(s, dx, dy, lhs)
  local win = vim.fn.getmousepos().winid
  if s and (win == 0 or not lhs) then -- no mouse position: the key came from a script or another mapping
    return move(s, dx, dy)
  end
  local over = win ~= 0 and session.sessions[vim.api.nvim_win_get_buf(win)]
  if over and not over.closed then
    return move(over, dx, dy)
  end
  if lhs then
    vim.api.nvim_feedkeys(vim.keycode(lhs), "n", false)
  end
end

--- Half a window down or up, as `move` does. The text shown instead of a page (a terminal that cannot show pages)
--- scrolls as any text does with `<C-d>` and `<C-u>`.
---@param s PdfView.Session
---@param dy -1|1
local function half(s, dy)
  if s.page_text then
    local count = action_count() > 0 and action_count() or ""
    return vim.cmd("normal! " .. count .. vim.keycode(dy > 0 and "<C-d>" or "<C-u>"))
  end
  move(s, 0, dy, 0.5)
end

--- A small step down or up, as `move` does. The text shown instead of a page scrolls by lines, as any text does.
---@param s PdfView.Session
---@param dy -1|1
local function scroll_line(s, dy)
  if s.page_text then
    return vim.cmd("normal! " .. action_count1() .. vim.keycode(dy > 0 and "<C-e>" or "<C-y>"))
  end
  move(s, 0, dy, config.options.pan_step / 4)
end

---@param message string
---@param level? integer
local function notify(message, level)
  vim.notify("pdf-view: " .. message, level or vim.log.levels.INFO)
end

--- Whether a match already lies inside the part of the page that is on screen.
---@param s PdfView.Session
---@param match PdfView.Match
---@return boolean
local function match_visible(s, match)
  local win = session.pages_in_view(s)[match.page] and s.geom and window_for(s)
  if not win then
    return false
  end
  local strip = s.fit and s.fit.parts
  if strip then -- a continuous view: the pages one below the other, each in its part of the image
    for _, part in ipairs(strip) do
      if part.page == match.page then
        for _, unturned in ipairs(match.rects) do
          local rect = rotation.rect(s.rotation, match.width, match.height, unturned)
          local x0, y0 = part.dx + rect[1] * part.scale_x, part.dy + rect[2] * part.scale_y
          local x1, y1 = part.dx + rect[3] * part.scale_x, part.dy + rect[4] * part.scale_y
          local clip = part.clip
          if x0 < clip[1] or y0 < clip[2] or x1 > clip[3] or y1 > clip[4] then
            return false
          end
        end
        return true
      end
    end
    return false
  end
  local cols, rows = text_area(win)
  local cell = terminal.cell_size()
  if not uses_viewport(s) then
    return true -- the whole page is on screen
  end
  local view = layout.viewport(s.geom.w, s.geom.h, cols, rows, cell.w, cell.h, s.zoom, s.cx, s.cy, s.mode, s.geom.box)
  local ox, oy = 0, 0 -- where the page lies on a sheet of facing pages
  for _, part in ipairs(s.parts or {}) do
    if part.page == match.page then
      ox, oy = part.x, part.y
    end
  end
  for _, unturned in ipairs(match.rects) do
    local rect = rotation.rect(s.rotation, match.width, match.height, unturned)
    local inside = (ox + rect[1]) * view.scale >= view.vx
      and (ox + rect[3]) * view.scale <= view.vx + view.view_w
      and (oy + rect[2]) * view.scale >= view.vy
      and (oy + rect[4]) * view.scale <= view.vy + view.view_h
    if not inside then
      return false
    end
  end
  return true
end

--- Make match `index` the current one and bring it into view.
---@param s PdfView.Session
---@param index integer
local function goto_match(s, index)
  local match = s.search.matches[index]
  leave_overview(s)
  record_jump(s)
  s.search.current = index
  if match_visible(s, match) then
    return show(s) -- where it is, with the match marked
  end
  s.cx, s.cy = session.sheet_point(s, match.page, rotation.fraction(s.rotation, match.cx, match.cy))
  s.scrolled = nil
  s.target = match.page
  show(s, match.page)
end

--- How far down the page a search starts, as a fraction of its height: at the top of the window going forward, at its
--- bottom going backward. Nil for the whole page: when it is on screen whole, turned, or one of two facing pages, where
--- the reading order does not follow the height.
---@param s PdfView.Session
---@param dir 1|-1
---@return number?
local function search_edge(s, dir)
  local win = not s.target and s.geom and not s.parts and s.rotation == 0 and uses_viewport(s) and window_for(s)
  if not win then
    return nil
  end
  local cols, rows = text_area(win)
  local cell = terminal.cell_size()
  local free = session.continuous(s) and s.scrolled
  local view =
    layout.viewport(s.geom.w, s.geom.h, cols, rows, cell.w, cell.h, s.zoom, s.cx, s.cy, s.mode, s.geom.box, free)
  return (view.vy + (dir < 0 and view.view_h or 0)) / view.full_h
end

--- Search the whole document for `needle` and jump to the first match from what is on screen on. The search starts at
--- the page on screen, and the jump is made as soon as that match is found, while the rest is still being searched.
---@param s PdfView.Session
---@param needle string
---@param dir 1|-1
local function run_search(s, needle, dir)
  local page, edge = s.target or s.page, search_edge(s, dir)
  local shown ---@type PdfView.Search? what this search has put on screen

  --- Take in the matches found so far, `partial` while there are more to come.
  local function update(matches, truncated, partial)
    local found = search.new(needle, matches, truncated, dir)
    found.partial, found.layout = partial or nil, s.search_layout
    local old = shown
    if not old then
      local first, wrapped = search.start(found, page, dir, edge)
      if not first or (wrapped and partial) then
        return -- a match nearer to where the search started may still come
      end
      s.search, shown = found, found
      return goto_match(s, first)
    end
    -- the current match is the one it was, which `n` may have changed, wherever it is in the longer list
    local current = old.matches[old.current]
    for index, match in ipairs(matches) do
      if match == current then
        found.current = index
        break
      end
    end
    found.current = found.current or search.start(found, s.page, dir) -- another search: the file has changed
    local redraw = false
    for in_view in pairs(session.pages_in_view(s)) do
      redraw = redraw or #(found.by_page[in_view] or {}) ~= #(old.by_page[in_view] or {})
    end
    found.id = redraw and found.id or old.id -- the same highlights: the pages rendered with them are kept
    s.search, shown = found, found
    if redraw then
      show(s)
    else
      refresh_winbar(s)
    end
  end

  start_search(
    s,
    needle,
    function(err, matches, truncated)
      if s.closed then
        return
      end
      if err then
        return notify("search failed: " .. err, vim.log.levels.WARN)
      end
      if #matches == 0 then
        notify(("no matches for `%s`"):format(needle), vim.log.levels.WARN)
        if s.search then
          s.search = nil
          show(s) -- an earlier search's highlights should not outlive a failed one
        end
        return
      end
      update(matches, truncated, false)
      if truncated then
        notify(("stopped at the first %d matches"):format(#matches), vim.log.levels.WARN)
      end
    end,
    true,
    {
      from = page,
      dir = dir,
      on_matches = function(matches)
        update(matches, false, true)
      end,
    }
  )
end

--- Prompt for text and search for it. The text goes into the search history (`:history /`); an empty answer searches
--- again for the last text searched in this viewer, as `/<CR>` does in Vim.
---@param s PdfView.Session
---@param dir 1|-1
local function prompt_search(s, dir)
  vim.ui.input({ prompt = dir > 0 and "/" or "?" }, function(input)
    if s.closed then
      return -- an input plugin that asks asynchronously leaves time to close the viewer before the answer
    end
    if input == "" then
      input = s.last_needle
    end
    if input and input ~= "" then
      s.last_needle = input
      vim.fn.histadd("search", input)
      run_search(s, input, dir)
    end
  end)
end

--- Step to the next match in the direction of the search (`reverse` false) or against it.
---@param s PdfView.Session
---@param reverse boolean
local function step_match(s, reverse)
  local found = s.search
  if not found then
    return notify("no search yet: press / to search")
  end
  local sign = reverse and -found.dir or found.dir
  local index = found.current
  if
    index
    and not (session.on_screen(s, found.matches[index].page) or session.pages_in_view(s)[found.matches[index].page])
  then
    index = nil -- the user has moved on: continue from where they are, not from the old match
  end
  local wrapped, steps = false, action_count1()
  if not index then
    index, wrapped = search.start(found, s.target or s.page, sign, search_edge(s, sign))
    steps = steps - 1 -- landing on the first match from here is the first step
  end
  for _ = 1, index and steps or 0 do
    local w
    index, w = search.step(found, index --[[@as integer]], sign)
    wrapped = wrapped or w
  end
  if wrapped and found.partial then
    return notify(("still searching for `%s`"):format(found.needle)) -- there may be more matches that way
  end
  if wrapped then
    vim.api.nvim_echo({
      { sign > 0 and "search hit BOTTOM, continuing at TOP" or "search hit TOP, continuing at BOTTOM", "WarningMsg" },
    }, false, {})
  end
  if index then
    goto_match(s, index)
  end
end

--- Pick one of the matches of the search from a list of them, each with its page and line of text, and go to it as
--- `n` would.
---@param s PdfView.Session
local function pick_match(s)
  local found = s.search
  if s.searching then
    return notify(("still searching for `%s`"):format(s.searching))
  end
  if not found then
    return notify("no search yet: press / to search")
  end
  local indices = {}
  for index = 1, #found.matches do
    indices[index] = index
  end
  local count = #found.matches .. (found.truncated and "+" or "")
  vim.ui.select(indices, {
    prompt = ("Matches for `%s` (%s)"):format(found.needle, count),
    kind = "pdf-view.matches",
    format_item = function(index)
      return search.describe(found, index)
    end,
  }, function(index)
    -- a picker that answers later leaves time to close the viewer, or to search again (or the file to change)
    if not index or s.closed then
      return
    end
    if s.search ~= found then
      return notify("the search has changed since the list was shown: list its matches again")
    end
    goto_match(s, index)
  end)
end

---@param s PdfView.Session
local function clear_search(s)
  if s.selection then
    s.selection = nil
    return show(s) -- the search stays until the next time
  end
  cancel_search(s)
  if s.search or s.synced then
    s.search, s.synced = nil, nil
    show(s)
  end
end

local next_sync = 0

--- Show where a forward search landed in the viewer `s`: the page of the first box, with the boxes on it highlighted
--- and, when the page is zoomed or fitted to its width, in the middle of the window. A jump, so `<C-o>` comes back.
---@param s PdfView.Session
---@param boxes PdfView.SyncBox[]
local function show_synced(s, boxes)
  local page = boxes[1].page
  local rects = {}
  for _, box in ipairs(boxes) do
    if box.page == page then
      rects[#rects + 1] = box.rect
    end
  end
  session.use_layout(s)
  mupdf.info(s.path, page, function(err, info)
    if s.closed then
      return
    end
    if err or not info then
      return notify("cannot read page " .. page .. ": " .. tostring(err), vim.log.levels.WARN)
    end
    leave_overview(s)
    record_jump(s)
    next_sync = next_sync + 1
    s.synced = { id = next_sync, page = info.page, rects = rects }
    local first = rects[1]
    if uses_viewport(s) then
      -- the boxes are in the points of the page before it is turned, as `info` measures it
      local x, y = (first[1] + first[3]) / 2 / info.width, (first[2] + first[4]) / 2 / info.height
      local cx, cy = session.sheet_point(s, info.page, rotation.fraction(s.rotation, x, y))
      s.cy = cy
      local win = window_for(s)
      if win then
        local cols, rows = text_area(win)
        local cell = terminal.cell_size()
        -- facing pages are measured with the sheet on screen
        local spread = session.spread_mode(s) ~= "off" and s.geom
        local turned_w, turned_h = rotation.size(s.rotation, info.width, info.height)
        local w, h = spread and s.geom.w or turned_w, spread and s.geom.h or turned_h
        local view = layout.viewport(w, h, cols, rows, cell.w, cell.h, s.zoom, s.cx, s.cy, s.mode, nil)
        if view.scroll_x then
          s.cx = cx
        end
      end
    end
    s.target = session.spread_range(s, info.page, info.count)
    s.scrolled = nil
    show(s, s.target)
  end)
end

--- The PDFs a forward search from `file` tries, most likely first: the one vimtex builds, those open in viewers (on
--- screen first), and the PDF of the same name next to the file.
---@param file string
---@return string[]
local function sync_candidates(file)
  local candidates, seen = {}, {}
  local function add(path)
    if type(path) ~= "string" or path == "" then
      return
    end
    path = vim.fn.fnamemodify(path, ":p")
    if not seen[path] and vim.fn.filereadable(path) == 1 then
      seen[path] = true
      candidates[#candidates + 1] = path
    end
  end
  if vim.fn.exists("b:vimtex") == 1 then -- not `vim.b.vimtex`: its functions do not convert to Lua
    local ok, out = pcall(vim.api.nvim_eval, "b:vimtex.out()")
    if ok then
      add(out)
    end
  end
  local tab = vim.api.nvim_get_current_tabpage()
  local shown, hidden = {}, {}
  for _, s in pairs(session.sessions) do
    local on_screen = false
    for _, win in ipairs(vim.fn.win_findbuf(s.buf)) do
      on_screen = on_screen or vim.api.nvim_win_get_tabpage(win) == tab
    end
    table.insert(on_screen and shown or hidden, s.path)
  end
  table.sort(shown)
  table.sort(hidden)
  vim.list_extend(shown, hidden)
  for _, path in ipairs(shown) do
    add(path)
  end
  add(vim.fn.fnamemodify(file, ":r") .. ".pdf")
  return candidates
end

--- Forward search (SyncTeX): show where line `line`, column `col` of the TeX file `file` (the current buffer and
--- cursor by default) is typeset, in the viewer of `pdf`. Without `pdf`, the PDFs of `sync_candidates()` are tried in
--- turn. A PDF that is in no window of the current tab opens in a vertical split; the cursor stays in the source.
---@param opts? { pdf?: string, file?: string, line?: integer, col?: integer }
function M.forward_search(opts)
  opts = opts or {}
  local file = opts.file or vim.api.nvim_buf_get_name(0)
  if file == "" then
    return notify("forward search: the buffer has no file", vim.log.levels.WARN)
  end
  file = vim.fn.fnamemodify(file, ":p")
  local pos = vim.api.nvim_win_get_cursor(0)
  local line, col = opts.line or pos[1], opts.col or (pos[2] + 1)
  local candidates = opts.pdf and { vim.fn.fnamemodify(opts.pdf, ":p") } or sync_candidates(file)
  if #candidates == 0 then
    return notify(("forward search: no PDF found for %s"):format(vim.fn.fnamemodify(file, ":~:.")), vim.log.levels.WARN)
  end
  local source_win = vim.api.nvim_get_current_win()
  local last_err
  local function try(index)
    local pdf = candidates[index]
    if not pdf then
      local where = ("%s:%d"):format(vim.fn.fnamemodify(file, ":t"), line)
      return notify(
        last_err and ("forward search: %s"):format(last_err)
          or ("forward search: %s is not in the SyncTeX data of %s (build with `-synctex=1`)"):format(
            where,
            table.concat(
              vim.tbl_map(function(path)
                return vim.fn.fnamemodify(path, ":t")
              end, candidates),
              ", "
            )
          ),
        vim.log.levels.WARN
      )
    end
    synctex.view(pdf, file, line, col, function(err, boxes)
      if err or not boxes or #boxes == 0 then
        last_err = err and err:match("^cannot run") and err or last_err
        return try(index + 1)
      end
      -- by the file, not the name: a symlink and the PDF it points to share the viewer. Of several views of it
      -- (windows of their own, see `viewer.separate`), one on screen in this tab, and of those the one used last.
      local real = vim.uv.fs_realpath(pdf) or pdf
      local tab = vim.api.nvim_get_current_tabpage()
      local s, shown
      for _, candidate in pairs(session.sessions) do
        if (vim.uv.fs_realpath(candidate.path) or candidate.path) == real and not candidate.closed then
          local in_tab = false
          for _, win in ipairs(vim.fn.win_findbuf(candidate.buf)) do
            in_tab = in_tab or vim.api.nvim_win_get_tabpage(win) == tab
          end
          local better = not s
            or (in_tab and not shown)
            or (
              in_tab == shown
              and (
                candidate.entered > s.entered
                or (candidate.entered == s.entered and s.own_view and not candidate.own_view)
              )
            )
          if better then
            s, shown = candidate, in_tab
          end
        end
      end
      if not shown then
        -- next to the source, and back to it: the cursor stays where the search started
        local from = vim.api.nvim_win_is_valid(source_win) and source_win or 0
        vim.api.nvim_win_call(from, function()
          vim.cmd("vertical rightbelow split")
          -- a viewer on screen in another tab stays there: this window gets a view of its own
          s = session.sessions[require("pdf-view.viewer").open(pdf)]
        end)
        -- the viewer's BufEnter hid the cursor, and nvim_win_call comes back without the BufLeave that shows it
        local current = vim.api.nvim_get_current_buf()
        if session.sessions[current] then
          cursor.hide(current)
        else
          cursor.show()
        end
      end
      if s then
        show_synced(s, boxes)
      end
    end)
  end
  try(1)
end

--- The page under the cell at `row`, `col` (0-based, in the window's text area) of the viewer `s`, and the point of
--- it there, in points from the top-left corner of the page as it is shown (turned), with the size of that page. Nil
--- off the page. With `on`, the point of that page nearest to the cell, wherever that is.
---@param s PdfView.Session
---@param row integer
---@param col integer
---@param on? integer a page that is on screen
---@return integer? page, number? x, number? y, number? width, number? height
local function point_at(s, row, col, on)
  local fit, geom = s.fit, s.geom
  if not (fit and geom) then
    return nil
  end
  local cx, cy = col - fit.pad_left + 0.5, row - fit.pad_top + 0.5
  if not on and (cx < 0 or cy < 0 or cx > fit.cols or cy > fit.rows) then
    return nil
  end
  local function nearest(page, x, y, width, height)
    return page, math.max(0, math.min(x, width)), math.max(0, math.min(y, height)), width, height
  end
  if fit.parts then -- a continuous view: the pages one below the other
    local px, py = cx * fit.width / fit.cols, cy * fit.height / fit.rows
    for _, part in ipairs(fit.parts) do
      local clip = part.clip
      if on == part.page then
        local x, y = (px - part.dx) / part.scale_x, (py - part.dy) / part.scale_y
        return nearest(on, x, y, part.width, part.height)
      end
      if not on and px >= clip[1] and px <= clip[3] and py >= clip[2] and py <= clip[4] then
        return part.page, (px - part.dx) / part.scale_x, (py - part.dy) / part.scale_y, part.width, part.height
      end
    end
    return nil -- between the pages
  end
  local x, y
  if fit.scale then -- a viewport: the cells show its pixels from (x, y) on
    x, y = (fit.x + cx * fit.width / fit.cols) / fit.scale, (fit.y + cy * fit.height / fit.rows) / fit.scale
  else
    x, y = cx / fit.cols * geom.w, cy / fit.rows * geom.h
  end
  for _, part in ipairs(s.parts or {}) do -- facing pages: the one under the cell
    if on == part.page then
      return nearest(on, x - part.x, y - part.y, part.width, part.height)
    end
    if not on and x >= part.x and x <= part.x + part.width and y >= part.y and y <= part.y + part.height then
      return part.page, x - part.x, y - part.y, part.width, part.height
    end
  end
  if s.parts then
    return nil -- between the pages
  end
  return nearest(s.page, x, y, geom.w, geom.h)
end

--- The point of a page under the mouse, on the page before it is turned (see `point_at`), and the cell of the window's
--- text area it is at. Nil off the page.
---@param s PdfView.Session
---@param mouse table from `getmousepos()`, over a window of `s`
---@param on? integer
---@return { page: integer, x: number, y: number, row: integer, col: integer }?
local function mouse_point(s, mouse, on)
  local info = vim.fn.getwininfo(mouse.winid)[1] -- `winrow` counts the winbar, `wincol` the sign and number columns
  local row, col = mouse.winrow - 1 - info.winbar, mouse.wincol - 1 - info.textoff
  if not on and (row < 0 or col < 0 or row >= info.height or col >= info.width - info.textoff) then
    return nil -- on the winbar, the status line or the line between two windows
  end
  local page, x, y, width, height = point_at(s, row, col, on)
  if not (page and x and y and width and height) then
    return nil
  end
  x, y = rotation.unpoint(s.rotation, width, height, x, y)
  return { page = page, x = x, y = y, row = row, col = col }
end

--- Open `source` at its line: in a window of the current tab that shows it, else in the previous window when that is
--- a normal window with a file in it, else in a vertical split.
---@param source PdfView.SyncSource
local function open_source(source)
  local target, buf
  -- not bufnr(): it takes a pattern, and matches another buffer with this path inside its name
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(b) == source.file then
      buf = b
      break
    end
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if buf and vim.api.nvim_win_get_buf(win) == buf then
      target = win
      break
    end
  end
  if not target then
    local previous = vim.fn.win_getid(vim.fn.winnr("#"))
    local current = vim.api.nvim_get_current_win()
    -- not a sidebar, quickfix, help or terminal window, nor one that :edit cannot change or a floating one
    if
      previous ~= 0
      and previous ~= current
      and vim.api.nvim_win_get_config(previous).relative == ""
      and not vim.wo[previous].winfixbuf
      and vim.bo[vim.api.nvim_win_get_buf(previous)].buftype == ""
      and not session.sessions[vim.api.nvim_win_get_buf(previous)]
    then
      target = previous
    end
  end
  if target then
    vim.api.nvim_set_current_win(target)
    if vim.api.nvim_win_get_buf(target) ~= buf then
      vim.cmd.edit(vim.fn.fnameescape(source.file))
    end
  else
    vim.cmd("vertical leftabove split " .. vim.fn.fnameescape(source.file))
  end
  local last = vim.api.nvim_buf_line_count(0)
  pcall(vim.api.nvim_win_set_cursor, 0, { math.min(source.line, last), math.max(0, source.column - 1) })
  vim.cmd("normal! zv")
end

--- Inverse search (SyncTeX): open the TeX source at the line that the point under the mouse was typeset from.
---@param s PdfView.Session
---@param lhs? string the key that was pressed, which does what it would do without the mapping off a viewer
local function inverse_search(s, lhs)
  local mouse = vim.fn.getmousepos()
  local over = mouse.winid ~= 0 and session.sessions[vim.api.nvim_win_get_buf(mouse.winid)]
  if not over then
    if lhs then
      vim.api.nvim_feedkeys(vim.keycode(lhs), "n", false)
    end
    return
  end
  s = over
  local at = mouse_point(s, mouse) -- SyncTeX knows the page before it is turned
  if not at then
    return
  end
  synctex.edit(s.path, at.page, at.x, at.y, function(err, source)
    if s.closed then
      return
    end
    if err then
      return notify("inverse search: " .. err, vim.log.levels.WARN)
    end
    if not source then
      return notify(("inverse search: SyncTeX knows no source for this point of page %d"):format(at.page))
    end
    open_source(source)
  end)
end

--- What the outline of `s` is read from: the file, and the layout of a reflowable one, which its pages follow.
---@param s PdfView.Session
---@return string
local function outline_stamp(s)
  local stat = uv.fs_stat(s.path)
  return (stat and stamp_of(stat) or "") .. (s.laid_out and "@" .. s.laid_out.key or "")
end

--- Read the outline of `s`, unless it was read already, and call `use` once `s.outline` has it.
---@param s PdfView.Session
---@param use fun()
---@param quiet? boolean say nothing when it cannot be read
local function with_outline(s, use, quiet)
  local stamp = outline_stamp(s)
  if s.outline and s.outline.stamp == stamp then
    return use()
  end
  session.use_layout(s)
  mupdf.outline(s.path, function(err, entries)
    if s.closed then
      return
    end
    if err or not entries then
      if not quiet then
        notify("cannot read the outline: " .. tostring(err), vim.log.levels.WARN)
      end
      return
    end
    s.outline = { stamp = stamp, entries = entries, order = sections.order(entries) }
    use()
  end)
end

--- Show the pages of the document as small pictures, or go back to the page.
---@param s PdfView.Session
local function toggle_overview(s)
  if leave_overview(s) then
    return show(s)
  end
  if s.page_text or terminal.printed() then
    -- a printed page would be cut and printed anew around the number of every page
    return notify("the overview needs a terminal with Kitty graphics", vim.log.levels.WARN)
  end
  s.overview = { selected = s.target or s.page }
  show(s)
end

--- Go to the page selected in the overview.
---@param s PdfView.Session
local function open_selected(s)
  if s.overview then
    go(s, s.overview.selected, TOP, true)
  end
end

--- Pick one of the document's bookmarks and go to where it leads. The section on screen is marked.
---@param s PdfView.Session
local function pick_outline(s)
  with_outline(s, function()
    local entries = s.outline.entries
    if #entries == 0 then
      return notify("this document has no outline")
    end
    local current = sections.at(s)
    local index
    for position, entry in ipairs(entries) do
      index = entry == current and position or index
    end
    vim.ui.select(entries, {
      prompt = "Outline",
      kind = "pdf-view.outline",
      format_item = function(entry)
        local here = entry == current and "  ●" or ""
        return ("%s%s  (p. %d)%s"):format(("  "):rep(entry.depth), entry.title, entry.page, here)
      end,
      -- snacks.nvim's picker takes its own options here: open on the section on screen. Other pickers ignore this.
      snacks = index and {
        on_show = function(picker)
          pcall(function()
            picker.list:set_target(index)
          end)
        end,
      } or nil,
    }, function(entry)
      if entry then
        go(s, entry.page, anchor_at(s, entry.page, entry.x, entry.y), true)
      end
    end)
  end)
end

--- Go to the next section of the outline, or the previous one, as a jump.
---@param s PdfView.Session
---@param dir 1|-1
local function step_section(s, dir)
  local count = action_count1()
  with_outline(s, function()
    if #s.outline.entries == 0 then
      return notify("this document has no outline")
    end
    local jump = s.section_jump
    local entry = sections.step(s, dir, count, jump and jump.gen == s.gen and jump.entry or nil)
    if not entry then
      return notify(dir > 0 and "no section after this one" or "no section before this one")
    end
    go(s, entry.page, anchor_at(s, entry.page, entry.x, entry.y), true)
    s.section_jump = { entry = entry, gen = s.gen }
  end)
end

--- Read the outline ahead of time, for the section in the winbar. Not that of a book, which mutool has to lay out whole.
---@param s PdfView.Session
---@diagnostic disable-next-line: duplicate-set-field (a hook the module leaves empty)
render.on_idle = function(s)
  local stamp = outline_stamp(s)
  if not config.options.winbar or s.reflowable or s.outline_asked == stamp then
    return
  end
  s.outline_asked = stamp
  with_outline(s, function()
    refresh_winbar(s)
  end, true)
end

--- Go to the page that the document itself calls `label`, or else to that page number.
---@param s PdfView.Session
---@param label string
local function goto_label(s, label)
  label = vim.trim(label)
  local number = label:match("^%d+$") and tonumber(label)
  session.use_layout(s)
  mupdf.labelled(s.path, label, function(err, page)
    if s.closed then
      return
    end
    page = page or number
    if not page or (s.count and (page < 1 or page > s.count)) then
      return notify(err or ("there is no page `%s`"):format(label), vim.log.levels.WARN)
    end
    go(s, page, TOP, true)
  end)
end

--- Prompt for a page and go to it.
---@param s PdfView.Session
local function prompt_page(s)
  vim.ui.input({ prompt = "Go to page: " }, function(input)
    if input and vim.trim(input) ~= "" and not s.closed then
      goto_label(s, input)
    end
  end)
end

--- What `results` holds for each page on screen (two facing pages, or one), as `fetch` reads it, in page order.
--- Stops at the first error.
---@generic T
---@param s PdfView.Session
---@param fetch fun(path: string, page: integer, cb: fun(err?: string, result?: T))
---@param done fun(err?: string, results?: T[])
---@param pages? integer[] these pages instead
local function for_pages_on_screen(s, fetch, done, pages)
  pages = pages or vim.fn.range(s.page, s.last or s.page)
  local results = {}
  local function step(index)
    local page = pages[index]
    if not page then
      return done(nil, results)
    end
    session.use_layout(s)
    fetch(s.path, page, function(err, result)
      if s.closed then
        return
      end
      if err or result == nil then
        return done(err or "no answer")
      end
      results[#results + 1] = result
      step(index + 1)
    end)
  end
  step(1)
end

--- "page 3", or "pages 3-4" for facing pages.
---@param s PdfView.Session
---@return string
local function pages_on_screen(s)
  return (s.last and s.last ~= s.page and "pages " or "page ") .. session.pages_label(s)
end

--- The scheme of an address, in lower case ("https" for "HTTPS://example.com"), or nil when it has none.
---@param uri string
---@return string?
local function scheme_of(uri)
  local scheme = uri:match("^(%a[%w+.-]*):")
  return scheme and scheme:lower()
end

--- Open the address of a link with `vim.ui.open()`. An address whose scheme is not in `link_schemes` (a `file:`
--- address, which a PDF's Launch action becomes too, or a custom scheme) can start a program on this machine, so the
--- user is asked first, with the whole address.
---@param uri string
local function open_address(uri)
  local scheme = scheme_of(uri)
  local trusted = scheme ~= nil
    and vim.tbl_contains(config.options.link_schemes, function(allowed)
      return allowed:lower() == scheme
    end, { predicate = true })
  if not trusted then
    local answer = vim.fn.confirm(
      ("pdf-view: this link can start a program. Open it?\n%s"):format(uri),
      "&Open\n&Cancel",
      2,
      "Warning"
    )
    if answer ~= 1 then
      return
    end
  end
  local _, open_err = vim.ui.open(uri)
  if open_err then
    notify(("cannot open %s: %s"):format(uri, open_err), vim.log.levels.WARN)
  end
end

---@class PdfView.DocumentLink
---@field name string the file as the link names it, decoded ("other.pdf")
---@field path string the file, absolute: a relative name is resolved against the directory of the linking document
---@field fragment? string where in the file it leads, with its `#` ("#page=3&view=Fit", "#nameddest=intro")
---@field page? integer the page of `#page=N`
---@field dest? string the name of `#nameddest=...`, decoded

--- `%20` and the like decoded.
---@param text string
---@return string
local function percent_decode(text)
  return (text:gsub("%%(%x%x)", function(hex)
    return string.char(tonumber(hex, 16))
  end))
end

--- The document that the address `uri` of a link in the viewer `s` leads to, when the viewer can open it: a `file:`
--- address, or one without a scheme, of a local file with one of the `extensions`. A link to another PDF (`/GoToR`)
--- reaches here as `file:other.pdf#page=3&view=Fit`. Nil for any other address.
---@param s PdfView.Session
---@param uri string
---@return PdfView.DocumentLink?
local function document_link(s, uri)
  local scheme = scheme_of(uri)
  local rest = uri
  if scheme == "file" then
    rest = uri:sub(#"file:" + 1)
    local host = rest:match("^//([^/]*)")
    if host then
      if host ~= "" and host:lower() ~= "localhost" then
        return nil -- a file on another machine
      end
      rest = rest:sub(#host + 3)
    end
  elseif scheme then
    return nil
  end
  local file, fragment = rest:match("^([^#]*)(#?.*)$")
  local name = percent_decode(file)
  if
    name == ""
    or not vim.tbl_contains(config.options.extensions, function(extension)
      return extension:lower() == vim.fn.fnamemodify(name, ":e"):lower()
    end, { predicate = true })
  then
    return nil
  end
  local base = vim.fn.fnamemodify(s.path, ":p:h")
  local path = name:sub(1, 1) == "/" and name or vim.fs.joinpath(base, name)
  ---@type PdfView.DocumentLink
  local link = { name = name, path = vim.fs.normalize(path), fragment = #fragment > 1 and fragment or nil }
  for param in fragment:sub(2):gmatch("[^&]+") do
    local key, value = param:match("^([^=]*)=(.*)$")
    if key == "page" then
      link.page = tonumber(value:match("^%d+$"))
    elseif key == "nameddest" then
      link.dest = percent_decode(value)
    end
  end
  return link
end

--- How the picker shows where a link to another document leads: "other.pdf, p. 3".
---@param link PdfView.DocumentLink
---@return string
local function document_label(link)
  if link.page then
    return ("%s, p. %d"):format(link.name, link.page)
  end
  return link.dest and ("%s, %s"):format(link.name, link.dest) or link.name
end

--- Follow a link from the viewer `s` to another document: open it in a viewer in the same window, at the page it leads
--- to. `<C-o>` past the start of the new viewer's jump list comes back to `s`, through Vim's jump list.
---@param s PdfView.Session
---@param link PdfView.DocumentLink
local function open_document(s, link)
  local real = vim.uv.fs_realpath(link.path)
  local stat = real and vim.uv.fs_stat(real)
  if not stat or stat.type ~= "file" then
    return notify(("cannot read %s"):format(vim.fn.fnamemodify(link.path, ":~:.")), vim.log.levels.WARN)
  end
  local target = s
  if real ~= (vim.uv.fs_realpath(s.path) or s.path) then
    local win = window_for(s)
    if win and win ~= vim.api.nvim_get_current_win() then
      vim.api.nvim_set_current_win(win)
    end
    vim.cmd("normal! m'") -- `<C-o>` comes back here
    local ok, buf = pcall(require("pdf-view.viewer").open, link.path)
    if not ok then
      return notify(tostring(buf), vim.log.levels.WARN)
    end
    target = session.sessions[buf]
  end
  if not link.fragment or not target then
    return
  end
  session.use_layout(target)
  mupdf.destination(target.path, link.fragment, function(err, dest)
    if target.closed then
      return
    end
    if err then
      if not mupdf.password_error(err) then -- the viewer asks for the password itself
        notify(("cannot follow the link to %s: %s"):format(link.name, err), vim.log.levels.WARN)
      end
      return
    end
    if not dest then
      return notify(("%s has no %s"):format(link.name, link.fragment), vim.log.levels.WARN)
    end
    -- in the same document a jump, so `<C-o>` comes back; a new viewer's first page is not one
    go(target, dest.page, anchor_at(target, dest.page, dest.x, dest.y), target == s)
  end)
end

--- Follow a link of the viewer `s`: a link into the document jumps to where it leads, a link
--- to another document that the viewer opens (a PDF) opens it in this window at the page it leads to, any other opens
--- with `vim.ui.open()`, a web address or an e-mail right away, another address once the user agrees.
---@param s PdfView.Session
---@param link PdfView.Link
local function follow(s, link)
  if link.page then
    return go(s, link.page, anchor_at(s, link.page, link.x, link.y), true)
  end
  -- before `link_schemes`: a document the viewer opens itself starts no program, so it needs no question
  local document = document_link(s, link.uri)
  if document then
    return open_document(s, document)
  end
  open_address(link.uri)
end

--- Pick one of the links on the page on screen from a list, and follow it. Facing pages offer the links of both.
---@param s PdfView.Session
local function follow_link(s)
  local label = pages_on_screen(s)
  for_pages_on_screen(s, mupdf.links, function(err, per_page)
    if err or not per_page then
      return notify("cannot read the links of the page: " .. tostring(err), vim.log.levels.WARN)
    end
    local links = {}
    for _, list in ipairs(per_page) do
      vim.list_extend(links, list)
    end
    if #links == 0 then
      return notify(("%s has no links"):format(label))
    end
    vim.ui.select(links, {
      prompt = "Links",
      format_item = function(link)
        local document = link.uri and document_link(s, link.uri)
        local target = link.page and ("p. %d"):format(link.page) or document and document_label(document) or link.uri
        return link.text ~= "" and ("%s  (%s)"):format(link.text, target) or target
      end,
    }, function(link)
      if link then
        follow(s, link)
      end
    end)
  end)
end

--- The name typed for one of the labels `windows`, which are called `names`: labels it can no longer be go away as it is
--- typed. Nil when another key is pressed.
---@param names string[]
---@param windows integer[]
---@return integer? index
local function read_name(names, windows)
  local typed = ""
  while true do
    vim.cmd.redraw()
    local ok, key = pcall(vim.fn.getcharstr)
    if not ok then
      return nil
    end
    typed = typed .. key:lower()
    local left = false
    for index, name in ipairs(names) do
      if name == typed then
        return index
      elseif vim.startswith(name, typed) then
        left = true
      else
        overlay.clear({ windows[index] })
      end
    end
    if not left then
      return nil
    end
  end
end

--- Show letters on the links that are on screen, and follow the one whose letters are typed. Any other key does nothing.
---@param s PdfView.Session
local function link_hints(s)
  if s.page_text or terminal.printed() then
    return follow_link(s) -- a printed page would have to be cut and printed anew around every label
  end
  local pages = vim.tbl_keys(session.pages_in_view(s))
  table.sort(pages)
  local gen = s.gen
  for_pages_on_screen(s, mupdf.links, function(err, per_page)
    if err or not per_page then
      return notify("cannot read the links of the page: " .. tostring(err), vim.log.levels.WARN)
    end
    local win = window_for(s)
    if not win or gen ~= s.gen or win ~= vim.api.nvim_get_current_win() then
      return -- moved on meanwhile
    end
    local links, labels = {}, {}
    for index, list in ipairs(per_page) do
      local known = s.info and s.info.pages[pages[index]]
      for _, link in ipairs(list) do
        local rect = link.rect
        if known and s.rotation ~= 0 then
          -- `known` is measured turned, the link is not
          local w, h = rotation.size(s.rotation, known.width, known.height)
          rect = rotation.rect(s.rotation, w, h, rect)
        end
        local cells = session.cells_of(s, pages[index], rect)
        if cells then
          links[#links + 1] = link
          labels[#labels + 1] = { row = cells.row, col = cells.col }
        end
      end
    end
    if #links == 0 then
      return notify("there are no links on screen")
    end
    local names = overlay.names(#links)
    for index, label in ipairs(labels) do
      label.text = names[index]
    end
    local windows = overlay.show(win, labels)
    local ok, chosen = pcall(read_name, names, windows)
    overlay.clear(windows)
    if ok and chosen and not s.closed then
      follow(s, links[chosen])
    end
  end, pages)
end

-- a click that entered the viewer's window went down no longer ago than this when the mouse starts to drag, in ns
local CLICK_AGE = 2e9
local next_selection = 0

--- Pass the key `lhs` on to Neovim, as if it was not mapped.
---@param lhs? string
local function pass_on(lhs)
  if lhs then
    vim.api.nvim_feedkeys(vim.keycode(lhs), "n", false)
  end
end

--- The page of the overview of `s` under the mouse.
---@param s PdfView.Session
---@param mouse table from `getmousepos()`
---@return integer?
local function page_in_overview(s, mouse)
  local grid = s.overview.grid
  local info = vim.fn.getwininfo(mouse.winid)[1]
  if not grid then
    return nil
  end
  local row, col = mouse.winrow - 1 - info.winbar - grid.pad_top, mouse.wincol - 1 - info.textoff - grid.pad_left
  if row < 0 or col < 0 or row >= grid.rows or col >= grid.cols then
    return nil
  end
  local page = grid.first + math.floor(row / grid.slot_rows) * grid.columns + math.floor(col / grid.slot_cols)
  return page <= grid.last and page or nil
end

--- The left mouse button went down: on a page of the overview it goes to that page; on a page, a drag from here selects its text. Anywhere else (another window, a
--- status line to drag) the key does what it does without the mapping.
---@param s PdfView.Session the focused viewer
---@param lhs? string
local function mouse_press(s, lhs)
  local mouse = vim.fn.getmousepos()
  local over = mouse.winid ~= 0 and session.sessions[vim.api.nvim_win_get_buf(mouse.winid)]
  if over and over.overview then
    local page = page_in_overview(over, mouse)
    if page then
      vim.api.nvim_set_current_win(mouse.winid)
      over.overview.selected = page
      s.press, over.press = nil, nil
      return open_selected(over)
    end
  end
  local at = over and not (over.closed or over.page_text or over.overview) and mouse_point(over, mouse)
  s.press = nil
  if not at then
    s.press = { native = true }
    return pass_on(lhs)
  end
  if mouse.winid ~= vim.api.nvim_get_current_win() then
    vim.api.nvim_set_current_win(mouse.winid)
  end
  over.press = at
end

--- Select the text of the page from where the button went down to where the mouse is now.
---@param s PdfView.Session
---@param lhs? string
local function mouse_drag(s, lhs)
  local mouse = vim.fn.getmousepos()
  local press = s.press
  if not press then
    -- the click that came into this window from another one, where the button is not mapped
    local entered = s.entered_with
    if not entered or uv.hrtime() - entered.time > CLICK_AGE then
      return
    end
    local here = entered.mouse.winid ~= 0 and vim.api.nvim_win_is_valid(entered.mouse.winid)
    here = here and vim.api.nvim_win_get_buf(entered.mouse.winid) == s.buf and not (s.page_text or s.overview)
    press = here and mouse_point(s, entered.mouse) or { native = true }
    s.press = press
  end
  if press.native then
    return pass_on(lhs)
  end
  if mouse.winid == 0 or vim.api.nvim_win_get_buf(mouse.winid) ~= s.buf or not session.pages_in_view(s)[press.page] then
    return -- the selection stays as it is while the mouse is elsewhere
  end
  local at = mouse_point(s, mouse, press.page)
  if not at or (not press.moved and at.row == press.row and at.col == press.col) then
    return
  end
  press.moved = true
  if s.select_job then
    s.select_job:kill(15)
  end
  session.use_layout(s)
  local job
  job = mupdf.select(s.path, press.page, press.x, press.y, at.x, at.y, function(err, selection)
    if s.closed or s.select_job ~= job then
      return
    end
    s.select_job = nil
    if err or not selection or vim.deep_equal(selection.rects, (s.selection or { rects = {} }).rects) then
      return
    end
    next_selection = next_selection + 1
    s.selection = #selection.rects > 0
        and { id = next_selection, page = press.page, rects = selection.rects, text = selection.text }
      or nil
    show(s)
  end)
  s.select_job = job
end

--- The left mouse button was let go. Without a drag that was a click: it takes the selection away, and follows the link
--- under the mouse.
---@param s PdfView.Session
---@param lhs? string
local function mouse_release(s, lhs)
  local press = s.press
  s.press = nil
  if not press then
    return -- the click that came into this window from another one
  elseif press.native then
    return pass_on(lhs)
  elseif press.moved then
    return
  end
  if s.selection then
    s.selection = nil
    show(s)
  end
  local x0, y0 =
    press.x, --[[@as number]]
    press.y --[[@as number]]
  -- the mouse is only known to be somewhere in its cell
  local _, x, y = point_at(s, press.row, press.col, press.page)
  local _, next_x, next_y = point_at(s, press.row + 1, press.col + 1, press.page)
  local slack = math.max(math.abs(next_x - x), math.abs(next_y - y)) / 2
  session.use_layout(s)
  mupdf.links(s.path, press.page, function(err, links)
    if err or not links or s.closed then
      return
    end
    local best, best_distance
    for _, link in ipairs(links) do
      local rect = link.rect
      local dx = math.max(rect[1] - x0, 0, x0 - rect[3])
      local dy = math.max(rect[2] - y0, 0, y0 - rect[4])
      local distance = math.max(dx, dy)
      if distance <= slack and (not best or distance < best_distance) then
        best, best_distance = link, distance
      end
    end
    if best then
      follow(s, best)
    end
  end)
end

--- Read the text of the page on screen and hand its lines to `use`, without the empty lines at its end, with what it
--- is called ("page 3", "pages 3-4" for facing pages, whose texts follow each other). A page without text, such as a
--- scanned one, only gets a notification.
---@param s PdfView.Session
---@param use fun(lines: string[], label: string)
local function with_page_text(s, use)
  local label = pages_on_screen(s)
  for_pages_on_screen(s, mupdf.text, function(err, texts)
    if err or not texts then
      return notify("cannot read the text of the page: " .. tostring(err), vim.log.levels.WARN)
    end
    local lines = {}
    for _, text in ipairs(texts) do
      local own = vim.split(text, "\n", { plain = true })
      while #own > 0 and not own[#own]:match("%S") do
        own[#own] = nil
      end
      if #own > 0 and #lines > 0 then
        lines[#lines + 1] = ""
      end
      vim.list_extend(lines, own)
    end
    if #lines == 0 then
      return notify(("%s has no text"):format(label))
    end
    use(lines, label)
  end)
end

--- Put the text selected with the mouse into the register the key was given (`"+y` for the clipboard), or without one the
--- text of the page, linewise. The selection goes, as Vim's does.
---@param s PdfView.Session
local function yank_text(s)
  local register = vim.v.register
  if s.selection then
    local lines = vim.split(vim.trim(s.selection.text), "\r?\n")
    vim.fn.setreg(register, lines, "v")
    s.selection = nil
    show(s)
    return notify(('selection yanked into "%s'):format(register))
  end
  with_page_text(s, function(lines, label)
    vim.fn.setreg(register, lines, "l")
    notify(('%s: %d lines yanked into "%s'):format(label, #lines, register))
  end)
end

--- Show the text of the page in a scratch buffer, in a split next to the viewer. Each document has one such buffer,
--- named after the page it holds: `t` on another page fills it again, renames it and focuses its window.
---@param s PdfView.Session
local function show_text(s)
  with_page_text(s, function(lines, label)
    local buf
    for _, candidate in ipairs(vim.api.nvim_list_bufs()) do
      if vim.b[candidate].pdf_view_text_of == s.path then
        buf = candidate
      end
    end
    if not buf then
      buf = vim.api.nvim_create_buf(false, true)
      vim.bo[buf].bufhidden = "wipe"
      vim.b[buf].pdf_view_text_of = s.path
    end
    local old_name = vim.api.nvim_buf_get_name(buf)
    local name = ("pdf-view://%s (%s)"):format(vim.fn.fnamemodify(s.path, ":t"), label)
    if old_name ~= name and not pcall(vim.api.nvim_buf_set_name, buf, name) then
      -- another document of the same file name holds that name: the full path tells them apart
      pcall(vim.api.nvim_buf_set_name, buf, ("pdf-view://%s (%s)"):format(s.path, label))
    end
    if old_name ~= "" and old_name ~= vim.api.nvim_buf_get_name(buf) then
      -- renaming leaves an empty alternate buffer under the old name, as `:file` does
      for _, other in ipairs(vim.api.nvim_list_bufs()) do
        if other ~= buf and not vim.api.nvim_buf_is_loaded(other) and vim.api.nvim_buf_get_name(other) == old_name then
          vim.api.nvim_buf_delete(other, { force = true })
        end
      end
    end
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modified = false
    local win = vim.fn.bufwinid(buf)
    if win ~= -1 then
      vim.api.nvim_set_current_win(win)
    else
      vim.api.nvim_open_win(buf, true, { vertical = true, win = window_for(s) or 0 })
    end
  end)
end

--- Read the name of a mark after `m`, `'` or `` ` ``. Nil when the key is not one: <Esc> cancels quietly.
---@param allowed string Lua pattern of the names
---@return string?
local function read_mark(allowed)
  local ok, key = pcall(vim.fn.getcharstr)
  if not ok or key == "\27" then
    return nil
  end
  if not key:match("^" .. allowed .. "$") then
    notify(("`%s` is not a mark: use a to z"):format(vim.fn.keytrans(key)), vim.log.levels.WARN)
    return nil
  end
  return key
end

--- Change one named mark in this view and, when enabled, in the state file.
---@param s PdfView.Session
---@param name string
---@param where? PdfView.Position nil to remove it
local function change_mark(s, name, where)
  s.marks[name] = where
  if config.options.remember_position then
    local ok, saved = pcall(positions.set_mark, s.path, name, where)
    if not ok or not saved then
      notify(("could not save the change to mark `%s` on disk"):format(name), vim.log.levels.WARN)
    end
  end
end

---@param s PdfView.Session
local function set_mark(s)
  local name = read_mark("[a-z]")
  if name and not s.closed then
    change_mark(s, name, session.position(s))
  end
end

--- Jump to mark a to z, or with `''` (or ``` `` ```) back to where the latest jump started.
---@param s PdfView.Session
---@param name string
local function jump_to_mark(s, name)
  local where = s.marks[name == "`" and "'" or name]
  if not where then
    return notify(("mark `%s` is not set"):format(name), vim.log.levels.WARN)
  end
  record_jump(s)
  restore(s, where)
end

--- Keep the positions the picker showed. An asynchronous picker may answer after a mark has been replaced.
---@param s PdfView.Session
---@param remove boolean
local function pick_mark(s, remove)
  local marks = vim.tbl_extend("force", {}, s.marks)
  marks["'"] = nil -- the start of the last jump is not a named mark
  local names = vim.tbl_keys(marks)
  if #names == 0 then
    return notify("no marks set in this viewer")
  end
  table.sort(names)
  vim.ui.select(names, {
    prompt = remove and "Remove mark" or "Go to mark",
    kind = "pdf-view.marks",
    format_item = function(name)
      local where = marks[name]
      local old = where.layout and not vim.deep_equal(where.layout, s.reflow)
      return ("%s  p. %d%s%s"):format(name, where.page, old and " (saved layout)" or "", session.view_label(where))
    end,
  }, function(name)
    if not name or s.closed then
      return
    end
    if s.marks[name] ~= marks[name] then
      return notify(("mark `%s` changed while the list was open"):format(name))
    end
    if remove then
      change_mark(s, name, nil)
    else
      jump_to_mark(s, name)
    end
  end)
end

local ACTION_ORDER = {
  "down",
  "up",
  "half_down",
  "half_up",
  "line_down",
  "line_up",
  "right",
  "left",
  "scroll_down",
  "scroll_up",
  "scroll_right",
  "scroll_left",
  "next",
  "prev",
  "first",
  "last",
  "goto_page",
  "section_next",
  "section_prev",
  "zoom_in",
  "zoom_out",
  "zoom_reset",
  "fit_width",
  "fit_height",
  "fit_content",
  "rotate",
  "rotate_back",
  "search",
  "search_back",
  "search_next",
  "search_prev",
  "search_clear",
  "search_list",
  "outline",
  "follow_link",
  "link_hints",
  "mouse_press",
  "mouse_drag",
  "mouse_release",
  "yank_text",
  "show_text",
  "jump_back",
  "jump_forward",
  "mark",
  "goto_mark",
  "mark_list",
  "mark_delete",
  "inverse_search",
  "spread",
  "overview",
  "open_page",
  "recolor",
  "reload",
  "close",
  "help",
}

--- What each action of `keymaps` does. `lhs` is the key that was pressed, nil when `action()` runs it.
---@type table<string, { desc: string, run: fun(s: PdfView.Session, lhs?: string) }>
local ACTIONS = {}

ACTIONS.down = {
  desc = "scroll down, or next page ({count} times)",
  run = function(s)
    move(s, 0, 1)
  end,
}

ACTIONS.up = {
  desc = "scroll up, or previous page",
  run = function(s)
    move(s, 0, -1)
  end,
}

ACTIONS.half_down = {
  desc = "scroll down half a window, or next page ({count} halves)",
  run = function(s)
    half(s, 1)
  end,
}

ACTIONS.half_up = {
  desc = "scroll up half a window, or previous page",
  run = function(s)
    half(s, -1)
  end,
}

ACTIONS.line_down = {
  desc = "scroll down a little, or next page",
  run = function(s)
    scroll_line(s, 1)
  end,
}

ACTIONS.line_up = {
  desc = "scroll up a little, or previous page",
  run = function(s)
    scroll_line(s, -1)
  end,
}

ACTIONS.right = {
  desc = "scroll right, or next page",
  run = function(s)
    move(s, 1, 0)
  end,
}

ACTIONS.left = {
  desc = "scroll left, or previous page",
  run = function(s)
    move(s, -1, 0)
  end,
}

ACTIONS.scroll_down = {
  desc = "scroll down, or next page",
  run = function(s, lhs)
    wheel(s, 0, 1, lhs)
  end,
}

ACTIONS.scroll_up = {
  desc = "scroll up, or previous page",
  run = function(s, lhs)
    wheel(s, 0, -1, lhs)
  end,
}

ACTIONS.scroll_right = {
  desc = "scroll right, or next page",
  run = function(s, lhs)
    wheel(s, 1, 0, lhs)
  end,
}

ACTIONS.scroll_left = {
  desc = "scroll left, or previous page",
  run = function(s, lhs)
    wheel(s, -1, 0, lhs)
  end,
}

ACTIONS.next = {
  desc = "next page ({count} pages ahead)",
  run = function(s)
    go(s, session.spread_step(s, s.target or s.page, action_count1()), TOP)
  end,
}

ACTIONS.prev = {
  desc = "previous page ({count} pages back)",
  run = function(s)
    go(s, session.spread_step(s, s.target or s.page, -action_count1()), TOP)
  end,
}

ACTIONS.first = {
  desc = "first page, or page {count}",
  run = function(s)
    go(s, action_count() > 0 and action_count() or 1, TOP, true)
  end,
}

ACTIONS.last = {
  desc = "last page, or page {count}",
  run = function(s)
    go(s, action_count() > 0 and action_count() or math.huge, TOP, true)
  end,
}

ACTIONS.goto_page = {
  desc = "go to a page by its number, or by what the document calls it (xii)",
  run = prompt_page,
}

ACTIONS.section_next = {
  desc = "next section of the outline ({count} sections ahead)",
  run = function(s)
    step_section(s, 1)
  end,
}

ACTIONS.section_prev = {
  desc = "start of the section, or the previous one",
  run = function(s)
    step_section(s, -1)
  end,
}

ACTIONS.zoom_in = {
  desc = "zoom in ({count} steps)",
  run = function(s)
    set_zoom(s, s.zoom * config.options.zoom_step ^ action_count1())
  end,
}

ACTIONS.zoom_out = {
  desc = "zoom out",
  run = function(s)
    set_zoom(s, s.zoom / config.options.zoom_step ^ action_count1())
  end,
}

ACTIONS.zoom_reset = {
  desc = "fit the whole page to the window",
  run = function(s)
    set_mode(s, "page")
  end,
}

ACTIONS.fit_width = {
  desc = "fit the page's width to the window",
  run = function(s)
    set_mode(s, "width")
  end,
}

ACTIONS.fit_height = {
  desc = "fit the page's height to the window",
  run = function(s)
    set_mode(s, "height")
  end,
}

ACTIONS.fit_content = {
  desc = "fit the page's content to the window, without its margins",
  run = function(s)
    set_mode(s, "content")
  end,
}

ACTIONS.rotate = {
  desc = "turn the pages clockwise ({count} quarter turns)",
  run = function(s)
    rotate(s, 90 * action_count1())
  end,
}

ACTIONS.rotate_back = {
  desc = "turn the pages counter-clockwise",
  run = function(s)
    rotate(s, -90 * action_count1())
  end,
}

ACTIONS.search = {
  desc = "search forward",
  run = function(s)
    prompt_search(s, 1)
  end,
}

ACTIONS.search_back = {
  desc = "search backward",
  run = function(s)
    prompt_search(s, -1)
  end,
}

ACTIONS.search_next = {
  desc = "next match ({count} matches ahead)",
  run = function(s)
    step_match(s, false)
  end,
}

ACTIONS.search_prev = {
  desc = "previous match",
  run = function(s)
    step_match(s, true)
  end,
}

ACTIONS.search_clear = {
  desc = "remove the selection, or the search highlights",
  run = clear_search,
}

ACTIONS.search_list = {
  desc = "list the matches of the search, with their text, and go to one",
  run = pick_match,
}

ACTIONS.outline = {
  desc = "jump to a bookmark",
  run = pick_outline,
}

ACTIONS.follow_link = {
  desc = "pick a link on the page and follow it",
  run = follow_link,
}

ACTIONS.link_hints = {
  desc = "show letters on the links, and follow the one typed",
  run = link_hints,
}

ACTIONS.mouse_press = {
  desc = "click a link to follow it",
  run = mouse_press,
}

ACTIONS.mouse_drag = {
  desc = "select text, for y to yank",
  run = mouse_drag,
}

ACTIONS.mouse_release = {
  desc = "end of a click or a selection",
  run = mouse_release,
}

ACTIONS.yank_text = {
  desc = "yank the selection, or the page's text (\"+y: to the clipboard)",
  run = yank_text,
}

ACTIONS.show_text = {
  desc = "show the page's text in a split",
  run = show_text,
}

ACTIONS.jump_back = {
  desc = "back to where the previous jump started ({count} jumps)",
  run = function(s)
    walk_jumps(s, -action_count1())
  end,
}

ACTIONS.jump_forward = {
  desc = "forward in the jump list",
  run = function(s)
    walk_jumps(s, action_count1())
  end,
}

ACTIONS.mark = {
  desc = "m{a-z}: mark the page, fit and zoom",
  run = set_mark,
}

ACTIONS.goto_mark = {
  desc = "'{a-z}: go to a mark; '' to where the latest jump started",
  run = function(s)
    local name = read_mark("[a-z'`]")
    if name and not s.closed then
      jump_to_mark(s, name)
    end
  end,
}

ACTIONS.mark_list = {
  desc = "pick a mark and go to it",
  run = function(s)
    pick_mark(s, false)
  end,
}

ACTIONS.mark_delete = {
  desc = "pick a mark to remove",
  run = function(s)
    pick_mark(s, true)
  end,
}

ACTIONS.inverse_search = {
  desc = "go to the TeX source of the point under the mouse (SyncTeX)",
  run = inverse_search,
}

ACTIONS.spread = {
  desc = "show facing pages side by side, or one page at a time",
  run = function(s)
    if session.spread_mode(s) ~= "off" then
      s.spread = "off"
    else
      local configured = config.options.spread
      s.spread = configured ~= "off" and configured or "on"
    end
    -- the spread that holds the page on screen; one page at a time, the page that was on the left
    s.target = session.spread_range(s, s.target or s.page, s.count)
    show(s, s.target)
  end,
}

ACTIONS.overview = {
  desc = "show the pages as small pictures, or go back to the page",
  run = toggle_overview,
}

ACTIONS.open_page = {
  desc = "in the overview: go to the page selected",
  run = open_selected,
}

ACTIONS.recolor = {
  desc = "recolour the pages, or stop (dark mode)",
  run = function(s)
    if session.recolor_mode(s) ~= "off" then
      s.recolor = "off"
    else
      local configured = config.options.recolor
      s.recolor = configured ~= "off" and configured or "invert"
    end
    show(s)
  end,
}

ACTIONS.reload = { desc = "re-render the page", run = M.reload }

ACTIONS.close = {
  desc = "close the viewer",
  run = function(s)
    vim.api.nvim_buf_delete(s.buf, { force = true })
  end,
}

ACTIONS.help = {
  desc = "show this help",
  run = function()
    local lines = {}
    for _, action in ipairs(ACTION_ORDER) do
      local keys = (config.options.keymaps or {})[action]
      if keys and #keys > 0 then
        lines[#lines + 1] = (" %-24s %s"):format(table.concat(keys, " "), ACTIONS[action].desc)
      end
    end
    require("pdf-view.help").open(lines)
  end,
}

--- The direction of each wheel action, as `wheel` takes it.
local WHEEL = { scroll_down = { 0, 1 }, scroll_up = { 0, -1 }, scroll_right = { 1, 0 }, scroll_left = { -1, 0 } }

--- The global wheel mappings that `set_global_wheel` made, to remove them again.
---@type { mode: string, lhs: string, callback: function }[]
local global_wheel = {}

--- The global (not buffer-local) mapping of `lhs` in `mode`, if there is one.
---@param mode string
---@param lhs string
---@return table?
local function global_mapping(mode, lhs)
  local raw = vim.keycode(lhs)
  for _, map in ipairs(vim.api.nvim_get_keymap(mode)) do
    if map.lhsraw == raw or map.lhsrawalt == raw then
      return map
    end
  end
end

--- While a viewer is open, map the wheel keys of the `scroll_*` actions globally, in normal and insert mode, so the
--- wheel over a viewer moves it while the cursor is in another window (the TeX or Typst source beside its PDF). Over
--- other windows the key is passed on unmapped. A key the user has mapped globally is left alone, and only keys of
--- the wheel itself are mapped. The mappings are removed when the last viewer closes.
local function set_global_wheel()
  for _, done in ipairs(global_wheel) do
    local map = global_mapping(done.mode, done.lhs)
    if map and map.callback == done.callback then -- not replaced by the user's own mapping since
      pcall(vim.keymap.del, done.mode, done.lhs)
    end
  end
  global_wheel = {}
  local keymaps = config.options.keymaps
  if not keymaps or next(session.sessions) == nil then
    return
  end
  for action, dir in pairs(WHEEL) do
    for _, lhs in ipairs(keymaps[action] or {}) do
      if lhs:lower():find("scrollwheel", 1, true) then
        for _, mode in ipairs({ "n", "i" }) do
          if not global_mapping(mode, lhs) then
            local function callback()
              wheel(nil, dir[1], dir[2], lhs)
            end
            local desc = "PDF: " .. ACTIONS[action].desc .. " in the viewer under the mouse"
            vim.keymap.set(mode, lhs, callback, { silent = true, desc = desc })
            global_wheel[#global_wheel + 1] = { mode = mode, lhs = lhs, callback = callback }
          end
        end
      end
    end
  end
end

-- the actions that move the selection of the overview or leave it as it is; any other takes it away first
local IN_OVERVIEW = { "down", "up", "left", "right", "half_down", "half_up", "line_down", "line_up" }
vim.list_extend(IN_OVERVIEW, { "scroll_down", "scroll_up", "scroll_left", "scroll_right" })
vim.list_extend(IN_OVERVIEW, { "overview", "open_page", "mouse_press", "mouse_drag", "mouse_release" })
vim.list_extend(IN_OVERVIEW, { "rotate", "rotate_back", "recolor", "reload", "help" })

--- What the action `name` does in the overview instead of what it does on a page.
---@param s PdfView.Session
---@param name string
---@return boolean done
local function run_in_overview(s, name)
  local overview = s.overview --[[@as PdfView.Overview]]
  local grid = overview.grid
  local windowful = grid and grid.columns * grid.lines or 1
  if name == "next" then
    select_page(s, overview.selected + action_count1() * windowful)
  elseif name == "prev" then
    select_page(s, overview.selected - action_count1() * windowful)
  elseif name == "first" then
    select_page(s, action_count1())
  elseif name == "last" then
    select_page(s, action_count() > 0 and action_count() or s.count or 1)
  elseif name == "close" or name == "search_clear" then
    toggle_overview(s)
  else
    if not vim.tbl_contains(IN_OVERVIEW, name) then
      toggle_overview(s)
    end
    return false
  end
  return true
end

--- Run the action `name` of `ACTIONS` in the viewer `s`, as its key does. `n` stands in for the count typed before
--- the key (nil: `v:count`), and `lhs` is the key that was pressed (nil when no key was).
---@param s PdfView.Session
---@param name string
---@param n? integer
---@param lhs? string
local function run(s, name, n, lhs)
  local outer = given_count
  given_count = n
  local ok, err = pcall(function()
    if not (s.overview and run_in_overview(s, name)) then
      ACTIONS[name].run(s, lhs)
    end
  end)
  given_count = outer
  if not ok then
    error(err, 0)
  end
end

--- Run the action `name` in the viewer `s` for `require("pdf-view").action()`: in a window that shows the viewer,
--- the current one when it does, as if its key was pressed there.
---@param s PdfView.Session
---@param name string
---@param n? integer the count, `v:count` when nil
function M.run(s, name, n)
  local win = window_for(s)
  if win and win ~= vim.api.nvim_get_current_win() then
    return vim.api.nvim_win_call(win, function()
      run(s, name, n)
    end)
  end
  run(s, name, n)
end

--- Whether `name` is an action.
---@param name string
---@return boolean
function M.exists(name)
  return ACTIONS[name] ~= nil
end

--- The names of the actions, sorted.
---@return string[]
function M.names()
  local names = vim.tbl_keys(ACTIONS)
  table.sort(names)
  return names
end

--- Go to page `page` (clamped to the document), at its top. A jump: `<C-o>` comes back.
---@param s PdfView.Session
---@param page integer
function M.goto_page(s, page)
  go(s, page, TOP, true)
end

M.goto_label = goto_label

--- Zoom to `zoom` times the fitted size, between 1 and `max_zoom`.
---@param s PdfView.Session
---@param zoom number
function M.set_zoom(s, zoom)
  set_zoom(s, math.max(zoom, 1))
end

M.set_fit = set_mode

--- Search for `needle`, as `/` (`dir` 1) or `?` (-1) does after the text was typed: an empty `/` searches for it again.
---@param s PdfView.Session
---@param needle string
---@param dir 1|-1
function M.search(s, needle, dir)
  s.last_needle = needle
  run_search(s, needle, dir)
end

--- Map the keys of `config.options.keymaps` in the viewer's buffer, replacing the ones mapped before (`setup()` may
--- have changed them since), and the global wheel keys.
---@param s PdfView.Session
local function set_keymaps(s)
  for _, lhs in ipairs(s.mapped or {}) do
    pcall(vim.keymap.del, "n", lhs, { buffer = s.buf })
  end
  s.mapped = {}
  local keymaps = config.options.keymaps
  if not keymaps then
    return set_global_wheel()
  end
  for action, keys in pairs(keymaps) do
    for _, lhs in ipairs(keys) do
      vim.keymap.set("n", lhs, function()
        run(s, action, nil, lhs)
      end, { buffer = s.buf, nowait = true, silent = true, desc = "PDF: " .. ACTIONS[action].desc })
      s.mapped[#s.mapped + 1] = lhs
    end
  end
  set_global_wheel()
end

M.rescan = rescan
-- a reflowable document laid out again has its matches on other pages
render.on_reflow = rescan
M.set_keymaps = set_keymaps
M.set_global_wheel = set_global_wheel

return M
