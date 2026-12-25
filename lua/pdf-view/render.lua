--- Showing a page: ask mutool for its size, render the page (or the part of it that is on screen), hand the PNG
--- to the terminal and redraw the placeholder cells, then render the pages next to it ahead of time. Always
--- latest-wins: every request bumps `session.gen`, and results from older generations are dropped, except that a
--- render which was overtaken is still shown on the way to the latest one (`present_late`): with a key held down,
--- every render is overtaken, and the page would stand still until the key is let go.
local config = require("pdf-view.config")
local kitty = require("pdf-view.kitty")
local layout = require("pdf-view.layout")
local mupdf = require("pdf-view.mupdf")
local overlay = require("pdf-view.overlay")
local placeholder = require("pdf-view.placeholder")
local positioned = require("pdf-view.positioned")
local search = require("pdf-view.search")
local session = require("pdf-view.session")
local terminal = require("pdf-view.terminal")

local M = {}

local uv = vim.uv
local ns, augroup, sessions = session.ns, session.augroup, session.sessions
local define_highlight = session.define_highlight
local match_colors = session.match_colors
local recolor_spec = session.recolor_spec
local stamp_of = session.stamp_of
local layout_key = session.layout_key
local write_buffer = session.write_buffer
local remember = session.remember
local known_info, remember_info = session.known_info, session.remember_info
local window_for = session.window_for
local text_area = session.text_area
local uses_viewport = session.uses_viewport
local update_winbar = session.update_winbar
local apply_window_options = session.apply_window_options
local display_message = session.display_message

local RELOAD_RETRY_DELAY = 300
local RESIZE_DELAY = 60

--- Milliseconds after which a page that is not on screen yet is said to be rendering, in the winbar.
M.slow_after = 300

local png_counter = 0
local image_counter = 0

--- Which of the session's image ids to show `png` with, and whether the terminal already holds it there. The id on
--- screen is never chosen, so the page on screen stays until the next one is placed. In zellij the pages alternate
--- between two ids and are always sent; elsewhere the terminal keeps the latest pages, and the least recently shown
--- one makes room.
---@param s PdfView.Session
---@param png string
---@return integer slot, boolean held
local function choose_image(s, png)
  if terminal.placement() == "positioned" then
    return s.slot == 1 and 2 or 1, false
  end
  local on_screen = s.ids[s.slot]
  local oldest
  for slot, id in ipairs(s.ids) do
    if id ~= on_screen then
      if s.images[id] == png then
        return slot, true
      end
      if not oldest or (s.image_used[id] or 0) < (s.image_used[s.ids[oldest]] or 0) then
        oldest = slot
      end
    end
  end
  return oldest, false
end

--- Neovim's own temp dir, which it removes on exit. Asked for every time: when a cleaner has deleted the directory
--- under a long-running Neovim, `tempname()` makes a new one.
---@return string
local function temp_dir()
  return vim.fs.dirname(vim.fn.tempname())
end

--- Whether the file `path` of the render cache holds bare pixels rather than a PNG (see `terminal.raw()`).
---@param path string
---@return boolean
local function is_raw(path)
  return path:sub(-4) == ".rgb"
end

---@param s PdfView.Session
---@param win integer
---@param png string
---@param info PdfView.PageInfo
---@param fit PdfView.Fit|PdfView.Viewport how the image maps onto cells; a viewport also records where it is looking
---@param rows integer window height the fit was computed for
local function present(s, win, png, info, fit, rows)
  if not (vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == s.buf) then
    return
  end

  local slot, held = choose_image(s, png)
  local id = s.ids[slot]
  if held then
    kitty.send(kitty.unplace(id)) -- the terminal still has the page: only its placement is made again
  elseif not terminal.printed() then -- an iTerm2 or sixel image is sent as it is printed (see `positioned`)
    local size = is_raw(png) and { fit.width, fit.height } or nil
    local sent, commands = pcall(kitty.transmit, id, png, terminal.transmission(), size)
    if not sent then
      return display_message(s, win, "pdf-view: " .. tostring(commands))
    end
    kitty.send(kitty.delete(id)) -- drop the page this id held before
    kitty.send(commands)
    -- zellij forgets an image once nothing shows it, so only a terminal with placeholders keeps pages for later
    s.images[id] = terminal.placement() ~= "positioned" and png or nil
  end
  image_counter = image_counter + 1
  s.image_used[id] = image_counter
  s.win = win

  if terminal.placement() == "positioned" then
    -- the buffer is blank, as tall as the window; the image is placed over it
    local grid_key = "positioned:" .. rows
    if s.grid_key ~= grid_key then
      s.grid, s.grid_key = nil, grid_key
      local lines = {}
      for index = 1, rows do
        lines[index] = ""
      end
      write_buffer(s, lines)
    end
    vim.api.nvim_buf_clear_namespace(s.buf, ns, 0, -1)
    -- zellij gives a pane the pixel size of its cells, so a page drawn for that size needs no scaling
    local cell = terminal.cell_size()
    local exact = cell.source == "ioctl"
      and math.abs(fit.width - fit.cols * cell.w) < 0.5
      and math.abs(fit.height - fit.rows * cell.h) < 0.5
    positioned.show(s, {
      id = id,
      path = png,
      cols = fit.cols,
      rows = fit.rows,
      width = fit.width,
      height = fit.height,
      row = fit.pad_top,
      col = fit.pad_left,
      exact = exact,
    })
  else
    kitty.send(kitty.place(id, fit.cols, fit.rows))
    define_highlight(id)

    local grid_key = table.concat({ fit.cols, fit.rows, fit.pad_left, fit.pad_top, rows }, "x")
    if s.grid_key ~= grid_key then
      s.grid = placeholder.build(fit.cols, fit.rows, fit.pad_left, fit.pad_top, rows)
      s.grid_key = grid_key
      write_buffer(s, s.grid.lines)
    end
    local grid = s.grid --[[@as PdfView.Placeholders]]
    vim.api.nvim_buf_clear_namespace(s.buf, ns, 0, -1)
    vim.api.nvim_buf_set_extmark(s.buf, ns, grid.row, grid.col, {
      end_row = grid.end_row,
      end_col = grid.end_col,
      hl_group = "PdfViewImage" .. id,
    })
  end

  s.frames = (s.frames or 0) + 1
  s.slow = nil
  s.slot, s.page, s.count, s.target = slot, info.page, info.count, nil
  s.target_layout = nil
  s.last, s.parts, s.label = info.last or info.page, info.parts, info.label
  s.laid_out = info.layout and { key = table.concat(info.layout, "x"), size = info.layout } or nil
  s.geom = { w = info.width, h = info.height, box = info.content }
  s.fit = fit
  if fit.cx then
    s.cx, s.cy = fit.cx, fit.cy -- what was reachable, after clamping to the page
  end
  update_winbar(s, win)
  session.announce_page(s)
  pcall(vim.api.nvim_win_set_cursor, win, { 1, 0 })
end

-- where the viewer is, or is going: what `present` sets to the page it shows
local PLACE = { "page", "label", "count", "target", "target_layout", "last", "parts", "laid_out", "geom", "cx", "cy" }

--- `present()` for a render that a newer request has overtaken: the picture and the winbar show it, but the viewer
--- stays where the newer request has moved it to.
---@param s PdfView.Session
---@param win integer
---@param png string
---@param info PdfView.PageInfo
---@param fit PdfView.Fit|PdfView.Viewport
---@param rows integer
local function present_late(s, win, png, info, fit, rows)
  local place = {}
  for _, name in ipairs(PLACE) do
    place[name] = s[name]
  end
  present(s, win, png, info, fit, rows)
  for _, name in ipairs(PLACE) do
    s[name] = place[name]
  end
end

--- Say in the winbar that the page is rendering, once nothing new has been on screen for `M.slow_after` ms while
--- something is asked for.
---@param s PdfView.Session
local function note_slow(s)
  if s.slow_pending or s.slow then
    return
  end
  s.slow_pending = true
  local frames = s.frames
  vim.defer_fn(function()
    s.slow_pending = nil
    if s.closed or not s.job then
      return
    end
    if s.frames ~= frames then
      return note_slow(s)
    end
    local win = window_for(s)
    if win then
      s.slow = true
      update_winbar(s, win)
    end
  end, M.slow_after)
end

--- The highlights drawn onto page `page` of `s`: its search matches, where a forward search landed, and the text
--- selected with the mouse.
---@param s PdfView.Session
---@param page integer
---@return string? highlights as `worker.js` takes them, nil for none
---@return string key changes whenever the highlights would, for render caches
local function page_highlights(s, page)
  local highlights, highlights_key = nil, ""
  local colors = match_colors()
  -- the matches found in another layout of a reflowable document are on other pages
  if s.search and not (s.reflowable and s.search.layout ~= table.concat(s.reflow or {}, "x")) then
    highlights, highlights_key = search.highlights(s.search, page, colors)
  end
  local synced = s.synced
  if synced and synced.page == page then
    -- where a forward search landed, in the colour of the current match
    local parts = { highlights }
    for _, rect in ipairs(synced.rects) do
      parts[#parts + 1] = ("%.2f,%.2f,%.2f,%.2f,%s"):format(rect[1], rect[2], rect[3], rect[4], colors.current)
    end
    highlights = table.concat(parts, ";")
    highlights_key = ("%s:sync%d:%s"):format(highlights_key, synced.id, colors.current)
  end
  local selection = s.selection
  if selection and selection.page == page then
    local color = config.options.highlight.selection:sub(2)
    local parts = { highlights }
    for _, rect in ipairs(selection.rects) do
      parts[#parts + 1] = ("%.2f,%.2f,%.2f,%.2f,%s"):format(rect[1], rect[2], rect[3], rect[4], color)
    end
    highlights = #parts > 0 and table.concat(parts, ";") or nil
    highlights_key = ("%s:sel%d:%s"):format(highlights_key, selection.id, color)
  end
  return highlights, highlights_key
end

--- How the pages of a spread are drawn into an image of `width` x `height` pixels that shows the sheet scaled by
--- (`scale_x`, `scale_y`) from its pixel (`x`, `y`) on: the parts of the render, and their cache key.
---@param s PdfView.Session
---@param info PdfView.PageInfo a sheet, with `parts`, or a page
---@param band? number[] `{ top, bottom }`: the rows of the image the sheet may draw on, all of them when missing
---@return PdfView.SheetPart[] parts, string key
local function sheet_parts(s, info, scale_x, scale_y, x, y, width, height, band)
  local parts, keys = {}, {}
  local top, bottom = band and band[1] or 0, band and band[2] or height
  for _, part in ipairs(info.parts or { { page = info.page, x = 0, y = 0, width = info.width, height = info.height } }) do
    local dx, dy = part.x * scale_x - x, part.y * scale_y - y
    local clip = {
      math.max(0, dx),
      math.max(0, dy, top),
      math.min(width, dx + part.width * scale_x),
      math.min(height, dy + part.height * scale_y, bottom),
    }
    if clip[3] > clip[1] and clip[4] > clip[2] then -- not scrolled out of view
      local highlights, highlights_key = page_highlights(s, part.page)
      parts[#parts + 1] = {
        page = part.page,
        scale_x = scale_x,
        scale_y = scale_y,
        dx = dx,
        dy = dy,
        clip = clip,
        highlights = highlights,
        rotation = s.rotation,
        width = part.width, -- the size of the turned page, for a click on it (`actions.point_at`)
        height = part.height,
      }
      keys[#keys + 1] = part.page .. "=" .. highlights_key
    end
  end
  return parts, table.concat(keys, ",")
end

--- How page `info` is drawn into a window of `cols` x `rows` cells, with the centre of a zoomed view at (`cx`, `cy`):
--- how the image maps onto cells, the render cache key, and the render. `info` may be a sheet of facing pages
--- (`layout.sheet()`), which is drawn as one page.
---@param s PdfView.Session
---@param info PdfView.PageInfo
---@param stamp string
---@param cols integer
---@param rows integer
---@param cell { w: number, h: number }
---@param cx number
---@param cy number
---@return PdfView.Fit|PdfView.Viewport fit
---@return string cache_key
---@return fun(out: string, cb: fun(err?: string)): PdfView.Job render
local function plan(s, info, stamp, cols, rows, cell, cx, cy)
  local recolor = recolor_spec(s)

  -- A whole fitted page is stretched to its cells. A zoomed or width/height-fitted page renders just the part that is
  -- on screen. Highlights are drawn by the same render.
  if uses_viewport(s) then
    local view =
      layout.viewport(info.width, info.height, cols, rows, cell.w, cell.h, s.zoom, cx, cy, s.mode, info.content)
    if info.parts then
      local parts, parts_key = sheet_parts(s, info, view.scale, view.scale, view.x, view.y, view.width, view.height)
      local cache_key = table.concat(
        { stamp, "sheet", ("%.5f"):format(view.scale), view.x, view.y, view.width, view.height, parts_key, recolor },
        ":"
      )
      return view,
        cache_key,
        function(out, cb)
          return mupdf.render_sheet(s.path, view.width, view.height, parts, out, cb, recolor)
        end
    end
    local highlights, highlights_key = page_highlights(s, info.page)
    local cache_key = table.concat({
      stamp,
      info.page,
      ("%.5f"):format(view.scale),
      view.x,
      view.y,
      view.width,
      view.height,
      highlights_key,
      recolor,
    }, ":")
    return view,
      cache_key,
      function(out, cb)
        local clip = {
          scale_x = view.scale,
          scale_y = view.scale,
          x = view.x,
          y = view.y,
          width = view.width,
          height = view.height,
          highlights = highlights,
          recolor = recolor,
          rotation = s.rotation,
        }
        return mupdf.render_clip(s.path, info.page, clip, out, cb)
      end
  end

  local fit = layout.fit(info.width, info.height, cols, rows, cell.w, cell.h, config.options.max_pixels)
  if info.parts then
    local parts, parts_key =
      sheet_parts(s, info, fit.width / info.width, fit.height / info.height, 0, 0, fit.width, fit.height)
    local cache_key = table.concat({ stamp, "sheet", fit.width, fit.height, parts_key, recolor }, ":")
    return fit,
      cache_key,
      function(out, cb)
        return mupdf.render_sheet(s.path, fit.width, fit.height, parts, out, cb, recolor)
      end
  end
  local highlights, highlights_key = page_highlights(s, info.page)
  local cache_key = table.concat({ stamp, info.page, fit.width, fit.height, highlights_key, recolor }, ":")
  return fit,
    cache_key,
    function(out, cb)
      if highlights then
        local clip = {
          scale_x = fit.width / info.width,
          scale_y = fit.height / info.height,
          x = 0,
          y = 0,
          width = fit.width,
          height = fit.height,
          highlights = highlights,
          recolor = recolor,
          rotation = s.rotation,
        }
        return mupdf.render_clip(s.path, info.page, clip, out, cb)
      end
      return mupdf.render(s.path, info.page, fit.width, fit.height, out, cb, recolor, s.rotation)
    end
end

--- The pages `first` to `last` as one sheet (`layout.sheet()`), with their geometry read from the file where it is
--- not known yet. `track` is handed each request to mutool, to stop it with.
---@param s PdfView.Session
---@param stamp string
---@param first integer
---@param last integer
---@param content boolean whether the part of the pages with content on it is needed
---@param track fun(job: PdfView.Job)
---@param cb fun(err?: string, sheet?: PdfView.PageInfo)
local function sheet_of(s, stamp, first, last, content, track, cb)
  local infos = {}
  local function step(page)
    if page > last then
      return cb(nil, layout.sheet(infos, session.SPREAD_GAP))
    end
    local known = known_info(s, stamp, page)
    if known and known.page == page and (known.content or not content) then
      infos[#infos + 1] = known
      return step(page + 1)
    end
    session.use_layout(s)
    track(mupdf.info(s.path, page, function(err, info)
      if err or not info then
        return cb(err or "mutool returned no page information")
      end
      if not s.closed then
        remember_info(s, stamp, info)
      end
      infos[#infos + 1] = info
      step(page + 1)
    end, content, nil, s.rotation))
  end
  step(first)
end

--- The render cache key of an image: pages as PNGs and as bare pixels are kept apart.
---@param key string
---@return string
local function cache_name(key)
  return terminal.raw() and key .. ":raw" or key
end

---@class PdfView.Rendering
---@field waiters fun(err?: string, png?: string)[] called when the render is done
---@field job? PdfView.Job the request to mutool, set once it is made
---@field late? fun(err?: string, png?: string) called instead when the render is done and nothing waits for it any more
---@field leave fun(waiter: fun(err?: string, png?: string), late?: boolean) stop waiting with `waiter`: once nothing
--- waits, the render is stopped (see `mupdf`: one the worker is busy with is given the rest of `mupdf.kill_after` to
--- finish). With `late`, `waiter` is still told when it does finish

--- Render into the render cache under `key`, calling `done` and whoever waits on `s.rendering[key]` when it is done.
---@param s PdfView.Session
---@param key string
---@param render fun(out: string, cb: fun(err?: string)): PdfView.Job
---@param done fun(err?: string, png?: string)
---@param late? boolean call `done` as well when the render finishes although it was let go of
---@return PdfView.Job
local function start_render(s, key, render, done, late)
  png_counter = png_counter + 1
  local out = ("%s/pdf-view-%d-%d.%s"):format(temp_dir(), s.buf, png_counter, terminal.raw() and "rgb" or "png")
  ---@type PdfView.Rendering
  local entry
  entry = {
    waiters = { done },
    leave = function(waiter, tell_late)
      if tell_late then
        entry.late = waiter
      end
      for index, other in ipairs(entry.waiters) do
        if other == waiter then
          table.remove(entry.waiters, index)
          break
        end
      end
      if #entry.waiters > 0 then
        return
      end
      -- something that waits on it from now on, such as a page turned back to, keeps it going
      local stopped = entry.job and entry.job:kill(15, function()
        return #entry.waiters > 0
      end)
      if stopped and s.rendering[key] == entry then
        s.rendering[key] = nil -- nobody else may wait on it now
      end
    end,
  }
  s.rendering[key] = entry
  session.use_layout(s)
  entry.job = render(out, function(err)
    if s.rendering[key] == entry then
      s.rendering[key] = nil
    end
    if err or s.closed then
      os.remove(out) -- a failed render can leave an empty file behind
    else
      remember(s, key, out)
    end
    for _, waiter in ipairs(entry.waiters) do
      waiter(err or (s.closed and "closed" or nil), out)
    end
    if #entry.waiters == 0 and entry.late and not s.closed then
      entry.late(err, out)
    end
  end)
  return {
    --- `done` is not called (unless `late`). A render the worker is busy with may still finish (see `mupdf`), and is then kept in
    --- the render cache. One that is stopped is no longer waited on.
    kill = function()
      entry.leave(done, late)
    end,
  }
end

--- Continuous scrolling: the sheet at the top of the window, and the sheets below it that the window reaches into,
--- for a view centred on `s.cy` of `sheet`, which scrolling may have moved past the sheet's edges. `cb` gets the
--- sheets, top first, and the centre of the view on the first one; no centre when that sheet is not taller than the
--- window, which is then shown as usual. `track` is handed each request to mutool.
---@param s PdfView.Session
---@param stamp string
---@param sheet PdfView.PageInfo
---@param cols integer
---@param rows integer
---@param cell { w: number, h: number }
---@param track fun(job: PdfView.Job)
---@param cb fun(err?: string, sheets?: PdfView.PageInfo[], cy?: number)
local function strip(s, stamp, sheet, cols, rows, cell, track, cb)
  local content = s.mode == "content"
  local function view_of(info, cy)
    return layout.viewport(
      info.width,
      info.height,
      cols,
      rows,
      cell.w,
      cell.h,
      s.zoom,
      s.cx,
      cy,
      s.mode,
      info.content,
      true
    )
  end
  --- the sheet that holds `page`
  local function fetch(page, done)
    local first, last = session.spread_range(s, page, sheet.count)
    sheet_of(s, stamp, first, last, content, track, function(err, found)
      if err or not found then
        return cb(err or "mutool returned no page information")
      end
      done(found)
    end)
  end

  local function settle(top, cy)
    local view = view_of(top, cy)
    if not view.scroll_y then
      return cb(nil, { top }, nil)
    end
    local gap = session.SPREAD_GAP * view.scale
    local bottom = view.min_y + view.reach_h
    local last = top.last or top.page
    if view.vy >= bottom + gap and last < top.count then
      -- the window starts below this sheet: on the next one, as far down it as it is past this one
      return fetch(last + 1, function(below)
        local v = view_of(below, 0.5)
        settle(below, (v.min_y + view.vy - bottom - gap + v.view_h / 2) / v.full_h)
      end)
    end
    if view.vy < view.min_y and top.page > 1 then
      -- the window starts above this sheet: on the previous one, as far up its end
      return fetch(top.page - 1, function(above)
        local v = view_of(above, 0.5)
        local vy = v.min_y + v.reach_h + session.SPREAD_GAP * v.scale + view.vy - view.min_y
        settle(above, (vy + v.view_h / 2) / v.full_h)
      end)
    end
    -- not past the ends of the document
    local vy = view.vy
    if top.page == 1 then
      vy = math.max(vy, view.min_y)
    end
    if last >= top.count then
      vy = math.min(vy, view.max_y)
    end
    local sheets = { top }
    local function fill(start, from)
      if start >= view.view_h or from > top.count then
        return cb(nil, sheets, (vy + view.view_h / 2) / view.full_h)
      end
      fetch(from, function(below)
        sheets[#sheets + 1] = below
        local v = view_of(below, 0.5)
        fill(start + v.reach_h + session.SPREAD_GAP * v.scale, (below.last or below.page) + 1)
      end)
    end
    fill(bottom - vy + gap, last + 1)
  end
  settle(sheet, s.cy)
end

--- How the sheets of a continuous view (`strip()`) are drawn, one below the other, into a window of `cols` x `rows`
--- cells: as for `plan()`.
---@param s PdfView.Session
---@param sheets PdfView.PageInfo[]
---@param stamp string
---@param cols integer
---@param rows integer
---@param cell { w: number, h: number }
---@param cy number the centre of the view on the first sheet
---@return PdfView.Viewport fit
---@return string cache_key
---@return fun(out: string, cb: fun(err?: string)): PdfView.Job render
local function plan_strip(s, sheets, stamp, cols, rows, cell, cy)
  local recolor = recolor_spec(s)
  local top = sheets[1]
  local view =
    layout.viewport(top.width, top.height, cols, rows, cell.w, cell.h, s.zoom, s.cx, cy, s.mode, top.content, true)
  local parts, keys = {}, { stamp, "strip", view.width, view.height, recolor }
  local start -- where the next sheet's content starts in the image, in pixels
  for index, sheet in ipairs(sheets) do
    local v = index == 1 and view
      or layout.viewport(
        sheet.width,
        sheet.height,
        cols,
        rows,
        cell.w,
        cell.h,
        s.zoom,
        s.cx,
        0.5,
        s.mode,
        sheet.content
      )
    local y = index == 1 and view.vy or v.min_y - start -- the sheet's pixel at the top of the image
    local x = v.x - (view.width - v.width) / 2 -- a narrower sheet is centred
    local band = { v.min_y - y, v.min_y + v.reach_h - y }
    local own, own_key = sheet_parts(s, sheet, v.scale, v.scale, x, y, view.width, view.height, band)
    vim.list_extend(parts, own)
    keys[#keys + 1] = ("%d:%.5f:%.1f:%.1f:%s"):format(sheet.page, v.scale, x, y, own_key)
    start = band[2] + session.SPREAD_GAP * v.scale
  end
  view.parts = parts -- which page each pixel shows, for a click (`actions.point_at`)
  return view,
    table.concat(keys, ":"),
    function(out, cb)
      return mupdf.render_sheet(s.path, view.width, view.height, parts, out, cb, recolor)
    end
end

-- the pages drawn ahead of time after a page is shown: the next one first, starting at its top as a page turn
-- does, then the previous one, at its bottom
local NEIGHBOURS = { { 1, 0 }, { -1, 1 } }

--- Render the pages next to the one on screen into the render cache, one after the other, so that turning to them
--- shows them at once. A newer `show()` stops this before it asks for anything (`s.prefetch.stopped`) and lets go of
--- what is being rendered then; that is still finished and kept when `show()` waits for it, wanting that page, and
--- stopped like any render nobody waits for otherwise.
---@param s PdfView.Session
---@param stamp string
---@param cols integer
---@param rows integer
---@param cell { w: number, h: number }
local function prefetch(s, stamp, cols, rows, cell)
  local run = { stopped = false }
  s.prefetch = run
  local todo = {}
  for _, neighbour in ipairs(NEIGHBOURS) do
    local page = session.spread_step(s, s.page, neighbour[1])
    if page >= 1 and page <= (s.count or 0) and page ~= s.page then
      todo[#todo + 1] = { page = page, cy = neighbour[2] }
    end
  end
  local content = s.mode == "content"

  local function step()
    run.job = nil
    local next_page = table.remove(todo, 1)
    if run.stopped or s.closed or not next_page then
      if s.prefetch == run then
        s.prefetch = nil
        if not s.closed then
          M.on_idle(s)
        end
      end
      return
    end
    -- the geometry is kept even when stopped meanwhile: it is read once
    local first, last = session.spread_range(s, next_page.page, s.count)
    sheet_of(s, stamp, first, last, content, function() end, function(err, info)
      -- a continuous view is drawn wherever scrolling leaves it, so only the geometry is read ahead
      if run.stopped or s.closed or err or not info or session.continuous(s) then
        return step()
      end
      local _, key, render = plan(s, info, stamp, cols, rows, cell, s.cx, next_page.cy)
      key = cache_name(key)
      local cached = s.cache[key]
      if s.rendering[key] then
        return step()
      end
      if cached and uv.fs_stat(cached) then
        session.touch(s, key)
        return step()
      end
      run.job = start_render(s, key, render, function()
        step()
      end)
    end)
  end
  step()
end

--- Ask for the password of a password-protected document, which mutool would not open without one (`why` is
--- "missing") or with the one it was given ("wrong"), and call `retry` with it set. Cancelling the prompt, or an
--- empty answer, leaves a message in the window instead, which stays there without asking again until `reload`.
---@param s PdfView.Session
---@param win integer
---@param why "missing"|"wrong"
---@param retry fun()
local function unlock(s, win, why, retry)
  if s.unlocking then
    return -- the prompt is open already, and shows the page again once it is answered
  end
  local name = vim.fn.fnamemodify(s.path, ":t")
  local message = ("pdf-view: %s is password-protected. :edit to enter the password"):format(name)
  if s.locked then
    return display_message(s, win, message)
  end
  local prompt = why == "wrong" and ("Wrong password for %s, try again: "):format(name)
    or ("Password for %s: "):format(name)
  s.unlocking = true
  local ok, password = pcall(vim.fn.inputsecret, prompt)
  s.unlocking = false
  -- clear the prompt from the command line: it would stay there until something else is shown
  vim.api.nvim_echo({ { "" } }, false, {})
  if s.closed then
    return
  end
  if not ok or password == "" then
    mupdf.set_password(s.path, nil) -- a wrong one is not tried again on :edit
    s.locked = true
    return display_message(s, win, message)
  end
  mupdf.set_password(s.path, password)
  retry()
end

--- In a terminal that cannot show pages: `reason` in the window, and under it the text of the page, which the page
--- keys turn like pages. A document is still readable over a plain SSH session.
---@param s PdfView.Session
---@param win integer
---@param page? integer
---@param reason string
local function show_text_instead(s, win, page, reason)
  s.gen = s.gen + 1
  local gen = s.gen
  if s.job then
    s.job:kill(15)
    s.job = nil
  end
  if s.page_text ~= reason then
    display_message(s, win, reason) -- until the text is read, and for good when it cannot be
  end
  -- `relayout()` shows the text again only when the window or the file changes
  local cols, rows = text_area(win)
  local stat = uv.fs_stat(s.path)
  s.requested_key, s.requested_stamp = layout_key(cols, rows, terminal.cell_size()), stat and stamp_of(stat)
  local function shown_here()
    return gen == s.gen and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == s.buf
  end
  --- The reason alone; a password-protected document asks for its password first, and is read again with it.
  local function fail(err)
    local locked = mupdf.password_error(err)
    if locked then
      return unlock(s, win, locked, function()
        show_text_instead(s, win, page, reason)
      end)
    end
    display_message(s, win, reason)
  end
  session.use_layout(s)
  s.job = mupdf.info(s.path, page or s.target or s.page, function(err, info)
    if gen ~= s.gen then
      return
    end
    s.job = nil
    if err or not info then
      return fail(err)
    end
    session.use_layout(s)
    s.job = mupdf.text(s.path, info.page, function(text_err, text)
      if gen ~= s.gen then
        return
      end
      s.job = nil
      if not shown_here() then
        return display_message(s, win, reason)
      end
      if text_err then
        return fail(text_err)
      end
      text = vim.trim(text or "")
      display_message(s, win, reason .. "\n\n" .. (text ~= "" and text or "(no text on this page)"))
      s.page_text = reason
      s.page, s.count, s.target = info.page, info.count, nil
      s.target_layout = nil
      update_winbar(s, win)
      session.announce_page(s)
    end)
  end)
end

---@param s PdfView.Session
---@param page? integer defaults to the current page
---@param opts? { retries?: integer, keep?: boolean, asked?: boolean } `retries`: attempts left after a failure; `keep`: on
--- failure leave the old page on screen; `asked`: the terminal was just asked what it can draw
local function show(s, page, opts)
  opts = opts or {}
  if s.closed then
    return
  end
  if page then
    s.target_layout = nil -- an explicit page replaces a pending jump into a different layout
  end

  if not terminal.ui_attached() then
    -- loading a file given on the command line happens before the TUI attaches
    if not s.waiting_for_ui then
      s.waiting_for_ui = true
      vim.api.nvim_create_autocmd("UIEnter", {
        group = augroup,
        once = true,
        callback = function()
          s.waiting_for_ui = false
          show(s, page, opts)
        end,
      })
    end
    return
  end

  local win = window_for(s)
  if not win then
    return
  end
  s.win = win
  apply_window_options(s, win)

  local supported, reason = terminal.check()
  if supported == nil and opts.asked then
    -- asked already, and the answer did not settle it: do not ask again and again
    supported, reason =
      false,
      "pdf-view: the terminal's answers do not tell whether it can show pages. "
        .. "Set `protocol` or `force = true` in setup()."
  end
  if supported == nil then
    -- the terminal is asked what it draws (see `terminal.ask()`); the latest page asked for meanwhile is shown then
    local first = not s.waiting_for_terminal
    s.waiting_for_terminal = { page = page, opts = opts }
    if first then
      terminal.ask(function()
        local latest = s.waiting_for_terminal
        s.waiting_for_terminal = nil
        if latest then
          show(s, latest.page, vim.tbl_extend("force", latest.opts, { asked = true }))
        end
      end)
    end
    return
  end
  if not supported then
    return show_text_instead(s, win, page, reason --[[@as string]])
  end
  s.page_text = nil
  terminal.prepare()

  s.gen = s.gen + 1
  local gen = s.gen
  if s.job then
    s.job:kill(15)
    s.job = nil
  end
  local run = s.prefetch
  if run then
    run.stopped = true -- it asks for nothing more
    s.prefetch = nil
    local job = run.job
    if job then
      -- what it is rendering now is let go of once this `show()` has had the chance to wait for it, which it does
      -- at once when it wants that page and knows its geometry
      vim.schedule(function()
        job:kill(15)
      end)
    end
  end

  local cols, rows = text_area(win)
  local cell = terminal.cell_size()
  local key = layout_key(cols, rows, cell)
  -- a reflowable document is laid out to fill the window; other documents ignore this
  local reflow = layout.reflow(cols, rows, cell.w, cell.h, config.options.text_scale)
  local reflow_key = table.concat(reflow, "x")
  s.reflow = reflow
  mupdf.set_layout(s.path, reflow)

  local function fail(message)
    if gen ~= s.gen then
      return
    end
    s.shown_gen = gen -- a render that was overtaken does not replace what is said here
    if s.slow then
      s.slow = nil
      update_winbar(s, win)
    end
    local locked = mupdf.password_error(message)
    if locked then
      return unlock(s, win, locked, function()
        show(s, page, opts)
      end)
    end
    if (opts.retries or 0) > 0 then
      -- most likely a PDF that is still being written
      vim.defer_fn(function()
        if gen == s.gen then
          show(s, page, { retries = opts.retries - 1, keep = opts.keep })
        end
      end, RELOAD_RETRY_DELAY)
    elseif opts.keep then
      vim.notify("pdf-view: " .. message, vim.log.levels.WARN)
    else
      display_message(s, win, "pdf-view: " .. message)
    end
  end

  local stat = uv.fs_stat(s.path)
  if not stat then
    return fail("file not found: " .. s.path)
  end
  -- what the page geometry and the renders are kept under: the file, the layout of a reflowable one, and how far the
  -- pages are turned
  local file_stamp = stamp_of(stat)
  s.requested_key, s.requested_stamp = key, file_stamp
  local turned = s.rotation ~= 0 and ("@r%d"):format(s.rotation) or ""
  local stamp = file_stamp .. (s.reflowable and "@" .. reflow_key or "") .. turned

  local draw

  ---@param err? string
  ---@param info? PdfView.PageInfo
  local function on_info(err, info)
    if gen ~= s.gen then
      return
    end
    s.job = nil
    if err or not info then
      return fail(err or "mutool returned no page information")
    end
    if info.reflowable then
      if not s.reflowable then
        s.reflowable = true
        stamp = file_stamp .. "@" .. reflow_key .. turned
      end
      info.layout = reflow
    end
    remember_info(s, stamp, info)
    local first, last = session.spread_range(s, info.page, info.count)
    if first ~= info.page or last ~= info.page then
      -- facing pages: the spread that holds the page, drawn as one
      return sheet_of(s, stamp, first, last, s.mode == "content", function(job)
        s.job = job
      end, function(sheet_err, sheet)
        if gen ~= s.gen then
          return
        end
        s.job = nil
        if sheet_err or not sheet then
          return fail(sheet_err or "mutool returned no page information")
        end
        draw(sheet)
      end)
    end
    draw(info)
  end

  --- The pages of the document as small pictures, those around the selected one, drawn as one image.
  ---@param count integer
  ---@param sample { width: number, height: number } the size of a page
  local function draw_overview(count, sample)
    local overview = s.overview --[[@as PdfView.Overview]]
    overview.selected = math.max(1, math.min(overview.selected, count))
    s.count = count
    local grid =
      layout.grid(count, overview.selected, cols, rows, cell.w, cell.h, math.max(0.2, sample.width / sample.height))
    local shrink = math.min(1, config.options.max_pixels / math.max(grid.cols * cell.w, grid.rows * cell.h))
    local w, h = cell.w * shrink, cell.h * shrink -- a cell in the image
    ---@type PdfView.Fit
    local fit = {
      cols = grid.cols,
      rows = grid.rows,
      width = math.max(1, math.floor(grid.cols * w + 0.5)),
      height = math.max(1, math.floor(grid.rows * h + 0.5)),
      pad_left = grid.pad_left,
      pad_top = grid.pad_top,
    }
    local parts = {} ---@type PdfView.SheetPart[]
    local recolor = recolor_spec(s)
    local key_parts = { stamp, "overview", grid.first, grid.last, grid.slot_cols, fit.width, fit.height, recolor }
    local cache_key = cache_name(table.concat(key_parts, ":"))

    local function shown(err, png)
      if gen ~= s.gen then
        return
      end
      s.job = nil
      if err then
        return fail(err)
      end
      s.shown_gen = gen
      present_late(s, win, png, { count = count, page = s.page, width = 1, height = 1, reflowable = false }, fit, rows)
      M.on_overview(s, win, grid)
    end
    local cached = s.cache[cache_key]
    if cached and uv.fs_stat(cached) then
      session.touch(s, cache_key)
      return shown(nil, cached)
    end

    local function add(number)
      if number > grid.last then
        s.job = start_render(s, cache_key, function(out, cb)
          return mupdf.render_sheet(s.path, fit.width, fit.height, parts, out, cb, recolor)
        end, shown)
        return note_slow(s)
      end
      sheet_of(s, stamp, number, number, false, function(job)
        s.job = job
      end, function(err, info)
        if gen ~= s.gen then
          return
        end
        s.job = nil
        if err or not info then
          return fail(err or "mutool returned no page information")
        end
        local row, col = layout.slot(grid, number)
        -- inside the slot, above the row of the number, in the middle
        local room_w, room_h = math.max(1, grid.slot_cols - 2) * w, math.max(1, grid.slot_rows - 2) * h
        local scale = math.min(room_w / info.width, room_h / info.height)
        local page_w, page_h = info.width * scale, info.height * scale
        local x = (col - grid.pad_left) * w + (grid.slot_cols * w - page_w) / 2
        local y = (row - grid.pad_top + 1) * h + (room_h - page_h)
        parts[#parts + 1] = {
          page = number,
          scale_x = scale,
          scale_y = scale,
          dx = x,
          dy = y,
          clip = { x, y, x + page_w, y + page_h },
          rotation = s.rotation,
        }
        add(number + 1)
      end)
      note_slow(s)
    end
    add(grid.first)
  end

  ---@param info PdfView.PageInfo
  draw = function(info, sheets, cy)
    if s.overview then
      return draw_overview(info.count, info.parts and info.parts[1] or info)
    end
    if session.continuous(s) and s.scrolled and not sheets then
      -- scrolled past the page's edges: from the page at the top of the window into the ones below it
      return strip(s, stamp, info, cols, rows, cell, function(job)
        s.job = job
      end, function(strip_err, found, top_cy)
        if gen ~= s.gen then
          return
        end
        s.job = nil
        if strip_err or not found then
          return fail(strip_err or "mutool returned no page information")
        end
        if not top_cy then
          s.scrolled = nil
        end
        draw(found[1], found, top_cy)
      end)
    end
    local fit, cache_key, render
    if sheets and #sheets > 1 then
      fit, cache_key, render = plan_strip(s, sheets, stamp, cols, rows, cell, cy)
    else
      fit, cache_key, render = plan(s, info, stamp, cols, rows, cell, s.cx, cy or s.cy)
    end

    cache_key = cache_name(cache_key)

    local function shown(png)
      s.shown_gen = gen
      local before = s.laid_out
      present(s, win, png, info, fit, rows)
      M.on_shown(s)
      if before and s.laid_out and before.key ~= s.laid_out.key then
        M.on_reflow(s)
      end
      if s.page == info.page and not s.closed then
        prefetch(s, stamp, cols, rows, cell)
      end
    end

    ---@param render_err? string
    ---@param png? string
    local function rendered(render_err, png)
      if gen ~= s.gen then
        -- overtaken: shown all the same when nothing newer is on screen, unless the window or the file changed
        local current = key == s.requested_key and file_stamp == s.requested_stamp and not s.page_text
        if png and not render_err and current and gen > (s.shown_gen or 0) then
          s.shown_gen = gen
          present_late(s, win, png, info, fit, rows)
        end
        return
      end
      s.job = nil
      if render_err then
        return fail(render_err)
      end
      shown(png)
    end

    local cached = s.cache[cache_key]
    if cached and uv.fs_stat(cached) then
      session.touch(s, cache_key)
      return shown(cached)
    end

    local pending = s.rendering[cache_key]
    if pending then
      -- the page is being drawn ahead of time: wait for that
      pending.waiters[#pending.waiters + 1] = rendered
      s.job = {
        kill = function()
          pending.leave(rendered, true)
        end,
      }
      return note_slow(s)
    end

    s.job = start_render(s, cache_key, render, rendered, true)
    note_slow(s)
  end

  -- a page's geometry only changes with the file, so mutool is asked for it once, and for where its content is
  -- the first time that is needed
  local wanted = page or s.target or s.page
  local content = s.mode == "content"
  -- a reflowable document laid out again has other pages: stay at the same point of the text
  local laid_out = s.laid_out
  if s.reflowable and not page then
    local from = s.target_layout or (laid_out and laid_out.size)
    if from and table.concat(from, "x") ~= reflow_key then
      s.job = mupdf.info(s.path, wanted, on_info, content, from, s.rotation)
      return note_slow(s)
    end
  end
  local known = known_info(s, stamp, wanted)
  if known and (known.content or not content) then
    return on_info(nil, known)
  end
  s.job = mupdf.info(s.path, wanted, on_info, content, nil, s.rotation)
  note_slow(s)
end

--- Show the page again if the window changed size or the file changed on disk since it was last rendered.
---@param s PdfView.Session
local function relayout(s)
  if s.closed then
    return
  end
  local win = window_for(s)
  if not win then
    return
  end
  local cols, rows = text_area(win)
  local key = layout_key(cols, rows, terminal.cell_size())
  local stat = uv.fs_stat(s.path)
  if stat and s.requested_stamp and stamp_of(stat) ~= s.requested_stamp then
    M.on_file_changed(s) -- before the watcher does, which then finds nothing new
  elseif key ~= s.requested_key then
    show(s)
  elseif s.overview and s.overview.windows then
    overlay.move(win, s.overview.windows, s.overview.labels)
  end
end

local resize_pending = false

local function schedule_relayout()
  if resize_pending or next(sessions) == nil then
    return
  end
  resize_pending = true
  vim.defer_fn(function()
    resize_pending = false
    for _, s in pairs(sessions) do
      relayout(s)
    end
  end, RESIZE_DELAY)
end

---@diagnostic disable-next-line: duplicate-set-field (a hook the module leaves empty)
positioned.rerender = function(s)
  show(s)
end

-- pages already sent by path never showed: send them again, now as bytes
---@diagnostic disable-next-line: duplicate-set-field (a hook the module leaves empty)
terminal.on_fallback = function()
  for _, s in pairs(sessions) do
    s.images = {}
    show(s)
  end
end

-- tmux was attached from another terminal, which has none of the pages: send them again, from the render cache
---@diagnostic disable-next-line: duplicate-set-field (a hook the module leaves empty)
terminal.on_reattach = function()
  for _, s in pairs(sessions) do
    s.images = {}
    s.requested_key = nil -- a viewer in no window is sent again when a window shows it (BufWinEnter)
    relayout(s)
  end
end

--- Called when a reflowable document laid out again is on screen, its text moved to other pages. `actions` searches
--- again here. Not any sooner: the search may finish before the new layout, and showing its matches would ask for
--- the layout, and so for the search, over again.
---@type fun(s: PdfView.Session)
M.on_reflow = function() end

--- Called when the file of `s` changed on disk since its page was asked for. `viewer` reloads it here, as live
--- reload does.
---@type fun(s: PdfView.Session)
M.on_file_changed = function(s)
  show(s)
end

--- Called when the page on screen and the ones next to it are drawn. `actions` reads the outline here.
---@type fun(s: PdfView.Session)
M.on_idle = function() end

--- Called when a page was put on screen, or another part of it. `viewer` saves the position here.
---@type fun(s: PdfView.Session)
M.on_shown = function() end

--- Called when the overview is on screen, laid out as `grid`. `actions` puts the numbers on the pages here.
---@type fun(s: PdfView.Session, win: integer, grid: PdfView.Grid)
M.on_overview = function() end

M.show = show
M.relayout = relayout
M.schedule_relayout = schedule_relayout

return M
