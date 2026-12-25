--- Generates small valid PDFs for tests.
local M = {}

---@class PdfView.FixturePage
---@field w integer width in points
---@field h integer height in points
---@field label? string text drawn on the page
---@field texts? { x: number, y: number, text: string }[] more text, positioned from the bottom-left corner in points
---@field color? number[] background {r, g, b} in 0..1
---@field rotate? integer /Rotate in degrees (a multiple of 90)
---@field links? PdfView.FixtureLink[] link annotations

---@class PdfView.FixtureLink
---@field rect number[] { x0, y0, x1, y1 } in points from the bottom-left corner
---@field page? integer 1-based page it goes to
---@field top? number where on that page, in points from its bottom edge (a /XYZ destination); the whole page without
---@field left? number the same in points from its left edge
---@field uri? string address it opens instead
---@field action? string the link's action dictionary as written in the PDF (`<< /S /Launch /F (app) >>`), instead

---@class PdfView.FixtureOutline
---@field title string
---@field page integer 1-based
---@field top? number as for links
---@field left? number
---@field children? PdfView.FixtureOutline[]

--- The destination array of a link or a bookmark to page object `object`.
---@param object integer
---@param target PdfView.FixtureLink|PdfView.FixtureOutline
---@return string
local function dest(object, target)
  if target.top then
    return ("[%d 0 R /XYZ %s %g null]"):format(object, target.left and ("%g"):format(target.left) or "null", target.top)
  end
  return ("[%d 0 R /Fit]"):format(object)
end

--- Write a PDF with one page per entry of `pages` (a proper xref table, so no repair warnings).
---@param path string
---@param pages PdfView.FixturePage[]
---@param opts? { outline?: PdfView.FixtureOutline[], dests?: table<string, PdfView.FixtureOutline>, labels?: string }
--- bookmarks to add, named destinations (the catalog's /Dests), by name (their `title` is not used), and page labels as
--- the PDF writes them (`0 << /S /r >> 2 << /S /D >>`)
function M.write(path, pages, opts)
  opts = opts or {}
  local objects = {}
  local function add(body)
    objects[#objects + 1] = body
    return #objects
  end

  add("") -- /Catalog, filled in below once the outline exists
  add("") -- /Pages, filled in below once the page objects exist
  add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")

  local page_objects = {}
  local kids = {}
  for index, page in ipairs(pages) do
    local color = page.color or { 0.9, 0.9, 1 }
    local content = ("%g %g %g rg 0 0 %d %d re f 0 g BT /F1 36 Tf 30 %d Td (%s) Tj ET"):format(
      color[1],
      color[2],
      color[3],
      page.w,
      page.h,
      page.h / 2,
      page.label or ("Page " .. index)
    )
    for _, extra in ipairs(page.texts or {}) do
      content = content .. (" BT /F1 36 Tf %d %d Td (%s) Tj ET"):format(extra.x, extra.y, extra.text)
    end
    local contents = add(("<< /Length %d >>\nstream\n%s\nendstream"):format(#content, content))
    local object = add(
      (
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 %d %d] /Rotate %d /Contents %d 0 R "
        .. "/Resources << /Font << /F1 3 0 R >> >>%%s >>"
      ):format(page.w, page.h, page.rotate or 0, contents)
    )
    page_objects[index] = object
    kids[#kids + 1] = object .. " 0 R"
  end
  -- links can lead to any page, so they are added once every page has its object
  for index, page in ipairs(pages) do
    local annots = {}
    for _, link in ipairs(page.links or {}) do
      local action = link.page and "/Dest " .. dest(page_objects[link.page], link)
        or link.action and "/A " .. link.action
        or ("/A << /S /URI /URI (%s) >>"):format(link.uri)
      local annot = add(
        ("<< /Type /Annot /Subtype /Link /Rect [%g %g %g %g] /Border [0 0 0] %s >>"):format(
          link.rect[1],
          link.rect[2],
          link.rect[3],
          link.rect[4],
          action
        )
      )
      annots[#annots + 1] = annot .. " 0 R"
    end
    local object = page_objects[index]
    objects[object] = objects[object]:format(#annots > 0 and (" /Annots [%s]"):format(table.concat(annots, " ")) or "")
  end
  objects[2] = ("<< /Type /Pages /Kids [%s] /Count %d >>"):format(table.concat(kids, " "), #pages)

  local catalog = "<< /Type /Catalog /Pages 2 0 R >>"
  if opts.outline then
    --- Emit the sibling list `items` under object `parent`; returns first, last and the number of items below.
    local function build(items, parent)
      local numbers = {}
      for index = 1, #items do
        numbers[index] = add("")
      end
      local total = #items
      for index, item in ipairs(items) do
        local fields = {
          ("/Title (%s)"):format(item.title),
          ("/Parent %d 0 R"):format(parent),
          "/Dest " .. dest(page_objects[item.page], item),
        }
        if index > 1 then
          fields[#fields + 1] = ("/Prev %d 0 R"):format(numbers[index - 1])
        end
        if index < #items then
          fields[#fields + 1] = ("/Next %d 0 R"):format(numbers[index + 1])
        end
        if item.children then
          local first, last, below = build(item.children, numbers[index])
          fields[#fields + 1] = ("/First %d 0 R /Last %d 0 R /Count %d"):format(first, last, below)
          total = total + below
        end
        objects[numbers[index]] = "<< " .. table.concat(fields, " ") .. " >>"
      end
      return numbers[1], numbers[#numbers], total
    end

    local root = add("")
    local first, last, count = build(opts.outline, root)
    objects[root] = ("<< /Type /Outlines /First %d 0 R /Last %d 0 R /Count %d >>"):format(first, last, count)
    catalog = ("<< /Type /Catalog /Pages 2 0 R /Outlines %d 0 R >>"):format(root)
  end
  if opts.dests then
    local names = vim.tbl_keys(opts.dests)
    table.sort(names)
    local entries = {}
    for _, name in ipairs(names) do
      entries[#entries + 1] = ("/%s %s"):format(name, dest(page_objects[opts.dests[name].page], opts.dests[name]))
    end
    catalog = catalog:gsub(" >>$", (" /Dests << %s >> >>"):format(table.concat(entries, " ")))
  end
  if opts.labels then
    catalog = catalog:gsub(" >>$", (" /PageLabels << /Nums [%s] >> >>"):format(opts.labels))
  end
  objects[1] = catalog

  local out = { "%PDF-1.4\n" }
  local offsets = {}
  local size = #out[1]
  for index, body in ipairs(objects) do
    offsets[index] = size
    local text = ("%d 0 obj\n%s\nendobj\n"):format(index, body)
    out[#out + 1] = text
    size = size + #text
  end
  out[#out + 1] = ("xref\n0 %d\n0000000000 65535 f \n"):format(#objects + 1)
  for _, offset in ipairs(offsets) do
    out[#out + 1] = ("%010d 00000 n \n"):format(offset)
  end
  out[#out + 1] = ("trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n"):format(#objects + 1, size)

  local file = assert(io.open(path, "wb"))
  file:write(table.concat(out))
  file:close()
end

--- Pixel size of a PNG file, read from its IHDR chunk.
---@param path string
---@return integer width, integer height
function M.png_size(path)
  local file = assert(io.open(path, "rb"))
  local header = file:read(24)
  file:close()
  local function u32(offset)
    local a, b, c, d = header:byte(offset, offset + 3)
    return ((a * 256 + b) * 256 + c) * 256 + d
  end
  return u32(17), u32(21)
end

--- RGB values of pixels in a PNG, read with mutool.
---@param path string
---@param points integer[][] list of `{ x, y }`
---@return integer[][] list of `{ r, g, b }`
function M.pixels(path, points)
  local script = vim.fs.joinpath(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)), "pixels.js")
  local cmd = { "mutool", "run", script, path }
  for _, point in ipairs(points) do
    vim.list_extend(cmd, { tostring(point[1]), tostring(point[2]) })
  end
  local result = vim.system(cmd, { text = true }):wait()
  assert(result.code == 0, result.stderr)
  local colours = {}
  for r, g, b in result.stdout:gmatch("(%d+) (%d+) (%d+)") do
    colours[#colours + 1] = { tonumber(r), tonumber(g), tonumber(b) }
  end
  return colours
end

--- Name the colour of a pixel drawn by a search highlight, whichever way MuPDF drew it: multiplied onto a white page
--- (MuPDF 1.27+: yellow is 255,225,77) or laid over it translucently (older: 255,241,175).
---@param rgb integer[]
---@return "white"|"yellow"|"orange"
function M.classify(rgb)
  if rgb[1] >= 250 and rgb[2] >= 250 and rgb[3] >= 250 then
    return "white"
  end
  return rgb[2] <= 215 and "orange" or "yellow"
end

--- Whether the installed mutool multiplies highlights ("multiply") or lays them on translucently ("translucent").
---@return "multiply"|"translucent"
function M.highlight_mode()
  if M._highlight_mode then
    return M._highlight_mode
  end
  local file = vim.fn.tempname() .. ".pdf"
  M.write(file, { { w = 100, h = 100, color = { 1, 1, 1 } } })
  local notes
  local clip = { scale_x = 1, scale_y = 1, x = 0, y = 0, width = 20, height = 20, highlights = "0,0,10,10,ffe14d" }
  require("pdf-view.mupdf").render_clip(file, 1, clip, vim.fn.tempname() .. ".png", function(_, text)
    notes = text or ""
  end)
  vim.wait(10000, function()
    return notes ~= nil
  end, 10)
  assert(
    notes and notes:find("highlights: ", 1, true),
    "the worker did not report a highlight mode: " .. tostring(notes)
  )
  M._highlight_mode = notes:find("multiply", 1, true) and "multiply" or "translucent"
  return M._highlight_mode
end

--- Write an FB2 e-book, a reflowable format: one section per chapter title, each `paragraphs` paragraphs long (or
--- `paragraphs[c]` for chapter c). The text of paragraph i of chapter c is "Chapter c paragraph i" followed by filler:
--- "lorem ipsum dolor sit amet" 12 times, or with `numbered` "lorem ipsum dolor sit amet c.i.k" for k = 1 to 12, so
--- that no two lines of the book are the same.
---@param path string
---@param chapters string[]
---@param paragraphs integer|integer[]
---@param numbered? boolean
function M.write_fb2(path, chapters, paragraphs, numbered)
  local sections = {}
  for c, title in ipairs(chapters) do
    local body = { ("<section><title><p>%s</p></title>"):format(title) }
    for i = 1, type(paragraphs) == "table" and paragraphs[c] or paragraphs do
      local filler = {}
      for k = 1, 12 do
        filler[k] = numbered and ("lorem ipsum dolor sit amet %d.%d.%d "):format(c, i, k)
          or "lorem ipsum dolor sit amet "
      end
      body[#body + 1] = ("<p>Chapter %d paragraph %d %s</p>"):format(c, i, table.concat(filler))
    end
    body[#body + 1] = "</section>"
    sections[#sections + 1] = table.concat(body)
  end
  local file = assert(io.open(path, "wb"))
  file:write(
    '<?xml version="1.0" encoding="utf-8"?>\n'
      .. '<FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0">'
      .. "<description><title-info><book-title>Test</book-title></title-info></description>"
      .. "<body>"
      .. table.concat(sections)
      .. "</body></FictionBook>\n"
  )
  file:close()
end

--- A fresh directory for one test.
---@return string
function M.tmpdir()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  return dir
end

return M
