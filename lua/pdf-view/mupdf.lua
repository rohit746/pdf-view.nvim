--- Thin async wrapper around the `mutool` command line. Page geometry, rendering, page text, links and the
--- outline go to a worker per document (`scripts/worker.js`), which keeps the document open between requests; searches
--- go to a second one, the finder, so that they do not hold up the pages.
local config = require("pdf-view.config")

local M = {}

local ROOT = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2))))
local WORKER = vim.fs.joinpath(ROOT, "scripts", "worker.js")

local MAX_PAGE = 2 ^ 31 - 1

--- Points of paper kept around the content of a page, so that fitting the content does not put text against the
--- edge of the window.
local CONTENT_MARGIN = 8

---@class PdfView.Job
---@field kill fun(self: PdfView.Job, signal?: integer, wanted?: fun(): boolean): boolean? true when the job stopped, so
--- that its callback gets an error; a request the worker is busy with may be stopped later instead, unless `wanted()`
--- then says that something waits for it again (see `ask()`)

---@class PdfView.PageInfo
---@field count integer pages in the document
---@field page integer the requested page, clamped to the document
---@field width number page width in points, turned by the rotation it was asked with
---@field height number page height in points
---@field label? string what the document itself calls the page ("xii"), when it numbers its pages
---@field reflowable boolean the document is laid out to a page size (EPUB, FB2, MOBI), so its pages follow the layout
---@field content? number[] `{ x0, y0, x1, y1 }`: the part of the page with something drawn on it, in points from the
--- page's top-left corner, with a margin of `CONTENT_MARGIN` (the whole page when it is blank). Only read when asked for
---@field layout? PdfView.Layout the layout a reflowable document was laid out to (set by `render`, not by
--- mutool)
---@field parts? PdfView.SheetLayout[] a spread of facing pages (`layout.sheet()`, not mutool): where each lies
---@field last? integer the spread's last page

--- The line of mutool's stderr that says why it failed: the last error, or else the last line. mutool ends with a
--- summary such as "cannot draw 'file.pdf'" that does not say why, and a script's exception is followed by its stack.
---@param stderr? string
---@return string
local function reason(stderr)
  local last, last_error
  for line in (stderr or ""):gmatch("[^\r\n]+") do
    if line:match("%S") then
      last = line
      if line:match("^%a* ?[Ee]rror: ") then
        last_error = line
      end
    end
  end
  local message = (last_error or last or "mutool failed"):gsub("^%a* ?[Ee]rror: ", "")
  return message
end

---@class PdfView.Request
---@field id integer
---@field lines string[] the request as `worker.js` reads it
---@field cb fun(err?: string, result?: string)
---@field part? fun(result: string) called with what the worker says before it is done
---@field done? boolean
---@field started? number when the worker was handed it, from `vim.uv.hrtime()`
---@field deadline? boolean it was killed before it had run for `M.kill_after`: it is stopped once it has
---@field wanted? fun(): boolean what the last `kill()` was given: true when something waits for it again

---@class PdfView.WorkerProcess
---@field system? vim.SystemObj
---@field current? PdfView.Request the request it is working on
---@field stdout string what it printed that is not a whole line yet
---@field stderr string the end of what it printed on stderr, for the reason it failed
---@field gone? boolean stopped on purpose: what it still says is not listened to

---@class PdfView.Worker
---@field path string
---@field last_request? integer id of the last request it was given
---@field stamp? string the file as of when the running process opened it
---@field exe? string the mutool it runs
---@field queue PdfView.Request[] requests waiting for the process
---@field process? PdfView.WorkerProcess
---@field finder? boolean a killed request stops it at once, and it is stopped once it has been idle for a while

--- One worker per document: a `mutool run worker.js` that keeps the document open between requests.
---@type table<string, PdfView.Worker>
local workers = {}
--- The workers that search documents, started when they are first asked.
---@type table<string, PdfView.Worker>
local finders = {}

---@alias PdfView.Layout number[] `{ width, height, em }`: the page size in points and the text size a reflowable
--- document is laid out with

--- The layout of each document, as set by `set_layout()`: every request about the document carries it.
---@type table<string, PdfView.Layout>
local layouts = {}
--- The password of each password-protected document, as set by `set_password()`, for the rest of the Neovim
--- session. It reaches mutool on standard input, never as an argument, where `ps` would show it.
---@type table<string, string>
local passwords = {}
local next_request = 0

-- longest line `worker.js` is sent: its readline() reads at most 255 bytes
local LINE = 200
-- what is kept of a worker's stderr
local STDERR_LIMIT = 4096

--- Milliseconds a request may have been worked on before killing it stops its worker. A request killed sooner is
--- given the rest of that time to finish: starting another worker opens and parses the document again, which costs
--- more than most renders.
M.kill_after = 1000

--- Milliseconds a finder may be idle before it is stopped, which frees the text of the pages it searched.
M.finder_idle = 30000

---@param path string
---@return string
local function file_stamp(path)
  local stat = vim.uv.fs_stat(path)
  return stat and ("%d.%09d:%d"):format(stat.mtime.sec, stat.mtime.nsec, stat.size) or ""
end

--- A request as lines of at most `LINE` bytes, cut between characters: "+" starts every line but the last, ":" the
--- last.
---@param request any[]
---@return string[]
local function encode(request)
  local json = vim.json.encode(request)
  local lines, position = {}, 1
  while true do
    local stop = position + LINE - 1
    if stop >= #json then
      lines[#lines + 1] = ":" .. json:sub(position) .. "\n"
      return lines
    end
    while stop > position and json:byte(stop + 1) >= 0x80 and json:byte(stop + 1) < 0xC0 do
      stop = stop - 1 -- the next byte continues a character
    end
    lines[#lines + 1] = "+" .. json:sub(position, stop) .. "\n"
    position = stop + 1
  end
end

---@param request PdfView.Request
---@param err? string
---@param result? string
local function finish(request, err, result)
  if request.done then
    return
  end
  request.done = true
  request.cb(err, result)
end

local pump, stop

--- Stop the finder `w` if it does nothing for `M.finder_idle` milliseconds.
---@param w PdfView.Worker
local function stop_when_idle(w)
  local process = w.process
  if not (w.finder and process) then
    return
  end
  local last = w.last_request
  vim.defer_fn(function()
    if w.process == process and not process.current and w.last_request == last then
      stop(w, "mutool was killed (signal 15)")
    end
  end, M.finder_idle)
end

---@param w PdfView.Worker
---@param process PdfView.WorkerProcess
---@param line string
local function on_answer(w, process, line)
  local request = process.current
  local id, status, result = line:match("^@(%d+) (%a+) ?(.*)$")
  -- id 0 answers a request the worker could not read; it answers in order, so that is the current one
  if process.gone or not request or (tonumber(id) ~= request.id and tonumber(id) ~= 0) then
    return
  end
  if status == "part" then
    if request.part then
      request.part(result)
    end
    return
  end
  process.current = nil
  if status == "ok" then
    finish(request, nil, result)
  else
    finish(request, (result:gsub("^%a* ?[Ee]rror: ", "")))
  end
  pump(w)
  if not process.current then
    stop_when_idle(w)
  end
end

---@param w PdfView.Worker
---@param process PdfView.WorkerProcess
---@param result vim.SystemCompleted
local function on_exit(w, process, result)
  if w.process == process then
    w.process = nil
  end
  if process.gone then
    return
  end
  process.gone = true
  local request = process.current
  process.current = nil
  if request then
    local why = result.signal ~= 0 and ("mutool was killed (signal %d)"):format(result.signal) or nil
    finish(request, process.stderr:match("%S") and reason(process.stderr) or why or "mutool exited")
  end
  pump(w)
end

--- Start the process of `w`.
---@param w PdfView.Worker
---@return PdfView.WorkerProcess? process
---@return string? err why it could not be started
local function spawn(w)
  ---@type PdfView.WorkerProcess
  local process = { stdout = "", stderr = "" }
  local function on_stdout(_, data)
    if not data then
      return
    end
    local text = process.stdout .. data
    local start = 1
    while true do
      local newline = text:find("\n", start, true)
      if not newline then
        break
      end
      if text:byte(start) == 64 then -- "@": an answer; the rest is padding
        local line = text:sub(start, newline - 1)
        vim.schedule(function()
          on_answer(w, process, line)
        end)
      end
      start = newline + 1
    end
    -- padding needs no keeping, only the start of a line that may be an answer
    local rest = text:sub(start)
    process.stdout = rest:byte(1) == 64 and rest or ""
  end
  local function on_stderr(_, data)
    if data then
      process.stderr = (process.stderr .. data):sub(-STDERR_LIMIT)
    end
  end
  w.stamp, w.exe = file_stamp(w.path), config.options.mutool
  local cmd = { w.exe, "run", WORKER, w.path }
  local started, system = pcall(vim.system, cmd, {
    stdin = true,
    stdout = on_stdout,
    stderr = on_stderr,
  }, function(result)
    vim.schedule(function()
      on_exit(w, process, result)
    end)
  end)
  if not started then
    return nil, ("cannot run `%s`: %s"):format(cmd[1], system)
  end
  process.system = system
  return process
end

--- Stop the process of `w`, failing the request it is working on.
---@param w PdfView.Worker
---@param why string
stop = function(w, why)
  local process = w.process
  if not process then
    return
  end
  w.process, process.gone = nil, true
  pcall(process.system.kill, process.system, 15)
  local request = process.current
  process.current = nil
  if request then
    finish(request, why)
  end
end

--- Hand the next request to the process of `w`, starting one first if needed.
---@param w PdfView.Worker
pump = function(w)
  if w.process and w.process.current then
    return
  end
  local request = table.remove(w.queue, 1)
  if not request then
    return
  end
  -- a worker that has the file open as it was, or runs another mutool, is replaced
  if w.process and (w.stamp ~= file_stamp(w.path) or w.exe ~= config.options.mutool) then
    stop(w, "the file changed")
  end
  if not w.process then
    local process, err = spawn(w)
    if not process then
      finish(request, err)
      return pump(w)
    end
    w.process = process
  end
  w.process.current, request.started = request, vim.uv.hrtime()
  local ok, err = pcall(function()
    for _, line in ipairs(request.lines) do
      w.process.system:write(line)
    end
  end)
  if not ok then
    stop(w, "cannot talk to mutool: " .. tostring(err))
    pump(w)
  end
end

--- Ask the worker of `path` for something. `cb` is called on the main loop, also when the request is killed.
---@param path string
---@param request any[] command and arguments, as `worker.js` takes them
---@param cb fun(err?: string, result?: string)
---@param opts? { finder?: boolean, part?: fun(result: string) } `finder`: ask the finder of `path` instead; `part` is
--- called with each part of an answer that comes in parts
---@return PdfView.Job
local function ask(path, request, cb, opts)
  opts = opts or {}
  local list = opts.finder and finders or workers
  local w = list[path]
  if not w then
    w = { path = path, queue = {}, finder = opts.finder }
    list[path] = w
  end
  next_request = next_request + 1
  w.last_request = next_request
  table.insert(request, 1, passwords[path] or vim.NIL)
  table.insert(request, 1, layouts[path] or vim.NIL)
  table.insert(request, 1, next_request)
  ---@type PdfView.Request
  local entry = { id = next_request, lines = encode(request), cb = cb, part = opts.part }
  w.queue[#w.queue + 1] = entry
  vim.schedule(function()
    pump(w)
  end)
  return {
    --- A waiting request is dropped. One that is being worked on has its worker stopped once it has run for
    --- `M.kill_after` milliseconds, at once when it has already, so that a page that is slow to draw does not hold up
    --- the next one, and the next request starts another worker. Until then it may still finish, and `cb` gets its
    --- result. It is not stopped while `wanted()` says that something waits for it again: kill it once more when
    --- nothing does.
    ---@param wanted? fun(): boolean
    ---@return boolean killed
    kill = function(_, _, wanted)
      if entry.done then
        return false
      end
      entry.wanted = wanted
      for index, queued in ipairs(w.queue) do
        if queued == entry then
          table.remove(w.queue, index)
          vim.schedule(function()
            finish(entry, "mutool was killed (signal 15)")
          end)
          return true
        end
      end
      if w.process and w.process.current == entry then
        if wanted and wanted() then
          return false
        end
        local left = w.finder and 0 or M.kill_after - (vim.uv.hrtime() - entry.started) / 1e6
        if left > 0 then
          if not entry.deadline then
            entry.deadline = true
            vim.defer_fn(function()
              entry.deadline = nil
              local process = w.process
              if entry.done or not process or process.current ~= entry or (entry.wanted and entry.wanted()) then
                return
              end
              stop(w, "mutool was killed (signal 15)")
              pump(w)
            end, math.ceil(left))
          end
          return false
        end
        stop(w, "mutool was killed (signal 15)")
        vim.schedule(function()
          pump(w)
        end)
        return true
      end
      return false
    end,
  }
end

--- Stop the workers of `path`, if it has any, and drop what it was asked. The next request starts another.
---@param path string
function M.release(path)
  layouts[path] = nil
  for _, list in ipairs({ workers, finders }) do
    local w = list[path]
    if w then
      list[path] = nil
      local queue = w.queue
      w.queue = {}
      stop(w, "mutool was killed (signal 15)")
      for _, request in ipairs(queue) do
        finish(request, "mutool was killed (signal 15)")
      end
    end
  end
end

--- Stop the worker process of `path` if it is idle, freeing the parsed document. Unlike `release()`, the layout is
--- kept, and the next request starts another process.
---@param path string
---@return boolean busy the worker is working on a request or has some waiting, so it was left running
function M.stop_idle(path)
  local w = workers[path]
  if not w then
    return false
  end
  if #w.queue > 0 or (w.process and w.process.current) then
    return true
  end
  stop(w, "mutool was killed (signal 15)")
  return false
end

--- Unlock `path` with `password` from the next request on; nil forgets it. It is kept until Neovim exits, also after
--- `release()`, so that the document opens again without asking.
---@param path string
---@param password? string
function M.set_password(path, password)
  passwords[path] = password
end

-- what the scripts fail with without a password, and with one that does not unlock the document
M.LOCKED = "this PDF is password-protected"
M.WRONG_PASSWORD = "wrong password"

--- Whether `err`, from any request about a document, means that it needs a password: "missing" when none was
--- given, "wrong" when the one given does not unlock it.
---@param err? string
---@return "missing"|"wrong"|nil
function M.password_error(err)
  if err == M.LOCKED then
    return "missing"
  elseif err == M.WRONG_PASSWORD then
    return "wrong"
  end
end

--- Lay `path` out with `layout` from the next request on, if it is a reflowable document. Other documents ignore it.
---@param path string
---@param layout PdfView.Layout
function M.set_layout(path, layout)
  layouts[path] = layout
end

--- Whether `path` has a worker process running, for tests.
---@param path string
---@param finder? boolean the one that searches it instead
---@return boolean
function M.has_worker(path, finder)
  local w = (finder and finders or workers)[path]
  return w ~= nil and w.process ~= nil
end

--- What a render request answers with: an error, or success once a non-empty PNG exists.
---@param out string
---@param cb fun(err?: string, notes?: string) `notes` is what the worker said, e.g. "highlights: multiply"
---@return fun(err?: string, result?: string)
local function rendered(out, cb)
  return function(err, result)
    if err then
      return cb(err)
    end
    local stat = vim.uv.fs_stat(out)
    if not stat or stat.size == 0 then
      return cb("mutool did not produce an image")
    end
    cb(nil, vim.trim(result or ""))
  end
end

--- Page count and geometry of one page.
---@param path string
---@param page integer 1-based; clamped to the document
---@param cb fun(err?: string, info?: PdfView.PageInfo)
---@param content? boolean also find the part of the page that has content (`info.content`), which renders the page
---@param of? PdfView.Layout `page` is a page of a reflowable document as it was laid out this way: the answer is the
--- page that now holds the point of the text it starts at
---@param rotation? PdfView.Rotation measure the page turned clockwise by this many degrees: its size and content
---@return PdfView.Job
function M.info(path, page, cb, content, of, rotation)
  local request =
    { "info", math.min(math.max(math.floor(page), 1), MAX_PAGE), content == true, of or vim.NIL, rotation or 0 }
  return ask(path, request, function(err, result)
    if err then
      return cb(err)
    end
    local numbers, label = (result or ""):match("^([^\t]*)\t?(.*)$")
    local fields = vim.split(vim.trim(numbers or ""), "%s+")
    local count, resolved, width, height =
      tonumber(fields[1]), tonumber(fields[2]), tonumber(fields[3]), tonumber(fields[4])
    if not count or count < 1 or not resolved or not width or not height or width <= 0 or height <= 0 then
      return cb("could not read the page geometry (is mutool built with JavaScript support?)")
    end
    local info = { count = count, page = resolved, width = width, height = height, reflowable = fields[5] == "1" }
    info.label = label ~= "" and label or nil
    if content then
      local x0, y0, x1, y1 = tonumber(fields[6]), tonumber(fields[7]), tonumber(fields[8]), tonumber(fields[9])
      if not (x0 and y0 and x1 and y1 and x1 > x0 and y1 > y0) then
        x0, y0, x1, y1 = 0, 0, width, height
      end
      info.content = {
        math.max(0, x0 - CONTENT_MARGIN),
        math.max(0, y0 - CONTENT_MARGIN),
        math.min(width, x1 + CONTENT_MARGIN),
        math.min(height, y1 + CONTENT_MARGIN),
      }
    end
    cb(nil, info)
  end)
end

---@class PdfView.Clip
---@field scale_x number device pixels per point, horizontally
---@field scale_y number device pixels per point, vertically (equal to `scale_x` unless a page is stretched to cells)
---@field x integer left edge of the rectangle, in device pixels from the page's top-left corner
---@field y integer top edge
---@field width integer
---@field height integer
---@field highlights? string rectangles to multiply onto the page, as built by `search.highlights()`
---@field recolor? string how to recolour the image, as built by `session.recolor_spec()`: "" (or nil) for not at all
---@field rotation? PdfView.Rotation the page is drawn turned clockwise by this many degrees; the rectangle is of the
--- turned page, `highlights` are of the page before it is turned

--- Render a rectangle of a page to a PNG of exactly `clip.width` x `clip.height` pixels. Only that rectangle is
--- rasterised, so the cost does not grow with the zoom level.
---@param path string
---@param page integer
---@param clip PdfView.Clip
---@param out string destination PNG
---@param cb fun(err?: string, notes?: string) `notes` says how highlights were drawn: "highlights: multiply" or "highlights: translucent"
---@return PdfView.Job
function M.render_clip(path, page, clip, out, cb)
  local request = {
    "render",
    page,
    clip.scale_x,
    clip.scale_y,
    math.floor(clip.x),
    math.floor(clip.y),
    math.floor(clip.width),
    math.floor(clip.height),
    out,
    clip.highlights or "",
    clip.recolor or "",
    clip.rotation or 0,
  }
  return ask(path, request, rendered(out, cb))
end

---@class PdfView.SheetPart
---@field page integer
---@field scale_x number device pixels per point
---@field scale_y number
---@field dx number where the page's top-left corner lands in the image, in pixels
---@field dy number
---@field clip number[] `{ x0, y0, x1, y1 }`: the part of the image the page may draw on, in pixels
---@field highlights? string as for `PdfView.Clip`
---@field rotation? PdfView.Rotation as for `PdfView.Clip`
---@field width? number the size of the page in points, turned (not sent to mutool: for finding a point on it)
---@field height? number

--- Render several pages into one PNG of exactly `width` x `height` pixels, such as two facing pages side by side.
---@param path string
---@param width integer
---@param height integer
---@param parts PdfView.SheetPart[]
---@param out string destination PNG
---@param cb fun(err?: string, notes?: string)
---@param recolor? string as for `PdfView.Clip`
---@return PdfView.Job
function M.render_sheet(path, width, height, parts, out, cb, recolor)
  local list = {}
  for index, part in ipairs(parts) do
    list[index] = {
      part.page,
      part.scale_x,
      part.scale_y,
      part.dx,
      part.dy,
      part.clip[1],
      part.clip[2],
      part.clip[3],
      part.clip[4],
      part.highlights or "",
      part.rotation or 0,
    }
  end
  local request = { "sheet", math.floor(width), math.floor(height), out, recolor or "", list }
  return ask(path, request, rendered(out, cb))
end

--- Render one page to a PNG of exactly `width` x `height` pixels.
---@param path string
---@param page integer
---@param width integer
---@param height integer
---@param out string destination PNG
---@param cb fun(err?: string)
---@param recolor? string how to recolour the image, as built by `session.recolor_spec()`
---@param rotation? PdfView.Rotation the page is drawn turned clockwise by this many degrees
---@return PdfView.Job
function M.render(path, page, width, height, out, cb, recolor, rotation)
  local done = rendered(out, function(err)
    cb(err)
  end)
  local request = { "draw", page, math.floor(width), math.floor(height), out, recolor or "", rotation or 0 }
  return ask(path, request, done)
end

--- Copy a rectangle of the PNG `png` (a page rendered before), in its pixels, to the PNG `out`, or stretched to
--- `size` (width and height in pixels) when that is given. `out` is a binary PNM instead when its name ends in
--- ".pnm". It runs in the worker of `path`, which needs not open the document for it.
---@param path string the document the PNG is a page of
---@param png string
---@param crop { x: integer, y: integer, w: integer, h: integer }
---@param out string destination PNG or PNM
---@param cb fun(err?: string)
---@param size? integer[]
---@return PdfView.Job
function M.crop(path, png, crop, out, cb, size)
  local done = rendered(out, function(err)
    cb(err)
  end)
  local request = { "crop", png, math.floor(crop.x), math.floor(crop.y), math.floor(crop.w), math.floor(crop.h), out }
  if size then
    request[#request + 1] = math.floor(size[1])
    request[#request + 1] = math.floor(size[2])
  end
  return ask(path, request, done)
end

--- The text of one page: a line per line of text and an empty line after each block, in reading order. Empty for a
--- page without text, such as a scanned one.
---@param path string
---@param page integer 1-based; clamped to the document
---@param cb fun(err?: string, text?: string)
---@return PdfView.Job
function M.text(path, page, cb)
  return ask(path, { "text", math.min(math.max(math.floor(page), 1), MAX_PAGE) }, function(err, result)
    if err then
      return cb(err)
    end
    local ok, text = pcall(vim.json.decode, result or "")
    if not ok or type(text) ~= "string" then
      return cb("could not read the text of the page")
    end
    cb(nil, text)
  end)
end

---@class PdfView.Selection
---@field text string
---@field rects number[][] one `{ x0, y0, x1, y1 }` per piece of a line, in points from the page's top-left corner

--- The text of a page from the point (`x0`, `y0`) to (`x1`, `y1`), in points from its top-left corner, in either order.
---@param path string
---@param page integer 1-based; clamped to the document
---@param x0 number
---@param y0 number
---@param x1 number
---@param y1 number
---@param cb fun(err?: string, selection?: PdfView.Selection)
---@return PdfView.Job
function M.select(path, page, x0, y0, x1, y1, cb)
  return ask(path, { "select", page, x0, y0, x1, y1 }, function(err, result)
    if err then
      return cb(err)
    end
    local ok, selection = pcall(vim.json.decode, result or "")
    if not ok or type(selection) ~= "table" then
      return cb("could not read the selected text")
    end
    cb(nil, selection)
  end)
end

---@class PdfView.Link
---@field rect number[] `{ x0, y0, x1, y1 }`: where it is on its page, in points from the page's top-left corner
---@field text string the text under the link, "" for an image
---@field page? integer 1-based page of the document it leads to
---@field x? number where on that page it leads, as a fraction of the page's width from its left edge, when it says
---@field y? number the same as a fraction of the page's height from its top edge
---@field uri? string where it leads otherwise: a web address, an e-mail, another document (`file:other.pdf#page=3`)

--- The links on one page, top to bottom, then left to right. Links that lead nowhere are left out.
---@param path string
---@param page integer 1-based; clamped to the document
---@param cb fun(err?: string, links?: PdfView.Link[])
---@return PdfView.Job
function M.links(path, page, cb)
  return ask(path, { "links", math.min(math.max(math.floor(page), 1), MAX_PAGE) }, function(err, result)
    if err then
      return cb(err)
    end
    local ok, links = pcall(vim.json.decode, result or "")
    if not ok or type(links) ~= "table" then
      return cb("could not read the links of the page")
    end
    cb(nil, links)
  end)
end

---@class PdfView.Destination
---@field page integer 1-based page of the document
---@field x? number where on that page, as a fraction of the page's width from its left edge, when it says
---@field y? number the same as a fraction of the page's height from its top edge

--- Where the fragment of a link from another document leads in `path`: `#page=3&view=Fit`, `#nameddest=intro`. Nil
--- (without an error) when it leads to no page of the document.
---@param path string
---@param fragment string with its `#`
---@param cb fun(err?: string, dest?: PdfView.Destination)
---@return PdfView.Job
function M.destination(path, fragment, cb)
  return ask(path, { "dest", fragment }, function(err, result)
    if err then
      return cb(err)
    end
    local ok, dest = pcall(vim.json.decode, result or "")
    if not ok or (dest ~= vim.NIL and type(dest) ~= "table") then
      return cb("could not read where the link leads")
    end
    cb(nil, dest ~= vim.NIL and dest or nil)
  end)
end

---@class PdfView.SearchOptions
---@field from? integer the page to search first, 1 by default: the search goes on from there around the document
---@field dir? 1|-1 whether it goes forward (the default) or backward
---@field on_matches? fun(matches: PdfView.Match[]) called with all the matches found so far, as they come in

--- Find every occurrence of `needle` in the document (ignoring case). The matches are in reading order, wherever the
--- search started.
---@param path string
---@param needle string
---@param limit integer stop after this many matches
---@param cb fun(err?: string, matches?: PdfView.Match[], truncated?: boolean)
---@param opts? PdfView.SearchOptions
---@return PdfView.Job
function M.search(path, needle, limit, cb, opts)
  opts = opts or {}
  local by_page = {} ---@type table<integer, PdfView.Match[]> a page's matches come together, in reading order
  local function all()
    local pages = vim.tbl_keys(by_page)
    table.sort(pages)
    local matches = {}
    for _, page in ipairs(pages) do
      vim.list_extend(matches, by_page[page])
    end
    return matches
  end
  local request = { "search", needle, limit, opts.from or 1, opts.dir or 1 }
  return ask(path, request, function(err, result)
    if err then
      return cb(err)
    end
    cb(nil, all(), vim.trim(result or "") == "truncated")
  end, {
    finder = true,
    part = function(text)
      local ok, lines = pcall(vim.json.decode, text)
      if not ok or type(lines) ~= "string" then
        return
      end
      for _, match in ipairs((require("pdf-view.search").parse(lines))) do
        by_page[match.page] = by_page[match.page] or {}
        table.insert(by_page[match.page], match)
      end
      if opts.on_matches then
        opts.on_matches(all())
      end
    end,
  })
end

---@class PdfView.OutlineEntry
---@field depth integer 0 for top-level entries
---@field page integer 1-based
---@field x? number where on the page it leads, as a fraction of the page's width from its left edge, when it says
---@field y? number the same as a fraction of the page's height from its top edge
---@field title string

--- The document's outline (bookmarks), empty when it has none.
---@param path string
---@param cb fun(err?: string, entries?: PdfView.OutlineEntry[])
---@return PdfView.Job
function M.outline(path, cb)
  return ask(path, { "outline" }, function(err, result)
    if err then
      return cb(err)
    end
    local ok, entries = pcall(vim.json.decode, result or "")
    if not ok or type(entries) ~= "table" then
      return cb("could not read the outline")
    end
    cb(nil, entries)
  end)
end

--- The page that the document itself calls `label` ("xii"), ignoring case when none is called exactly that. Nil,
--- without an error, when there is none.
---@param path string
---@param label string
---@param cb fun(err?: string, page?: integer)
---@return PdfView.Job
function M.labelled(path, label, cb)
  return ask(path, { "label", label }, function(err, result)
    local page = tonumber(result)
    cb(err, page and page > 0 and page or nil)
  end)
end

return M
