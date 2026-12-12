--- Reading positions and named marks, kept across Neovim restarts in a JSON file under `stdpath("state")`. Keyed by the
--- absolute path of the PDF; only the `LIMIT` most recently left files are kept.
local rotation = require("pdf-view.rotation")

local M = {}

--- Where a viewer was left. `layout` is how an e-book (EPUB, FB2, MOBI) was laid out then: its pages follow the window,
--- so `page` only means a point of its text together with the layout it was a page of.
---@class PdfView.Position
---@field page integer
---@field mode PdfView.FitMode
---@field zoom number
---@field cx number
---@field cy number
---@field rotation? PdfView.Rotation
---@field layout? PdfView.Layout
---@field scrolled? boolean the view can extend onto the next page in continuous mode

---@class PdfView.Remembered: PdfView.Position
---@field marks? table<string, PdfView.Position>

local uv = vim.uv

local LIMIT = 100
local MODES = { page = true, width = true, height = true, content = true }

--- The JSON file. Tests point it somewhere else.
---@type string?
M.file = nil

local function file()
  return M.file or (vim.fn.stdpath("state") .. "/pdf-view/positions.json")
end

---@return table<string, table>
local function load()
  local fd = io.open(file(), "rb")
  if not fd then
    return {}
  end
  local data = fd:read("*a")
  fd:close()
  local ok, decoded = pcall(vim.json.decode, data)
  return ok and type(decoded) == "table" and not vim.islist(decoded) and decoded or {}
end

local function finite(value)
  return type(value) == "number" and math.abs(value) < math.huge
end

--- A position read from the file, or nil when it is missing or malformed. A rotation that is missing (a position
--- written before pages could be turned) or not one of the four is 0.
---@param entry any
---@return PdfView.Position?
local function sanitize(entry)
  if type(entry) ~= "table" then
    return nil
  end
  local page, mode, zoom, cx, cy = entry.page, entry.mode, entry.zoom, entry.cx, entry.cy
  if not finite(page) or page < 1 or not MODES[mode] or not finite(zoom) or not finite(cx) or not finite(cy) then
    return nil
  end
  local turned = rotation.valid(entry.rotation) and entry.rotation or 0
  local position = { page = math.floor(page), mode = mode, zoom = zoom, cx = cx, cy = cy, rotation = turned }
  position.scrolled = entry.scrolled == true or nil
  local size = entry.layout
  if type(size) == "table" and #size == 3 then
    local valid = true
    for index = 1, 3 do
      if type(size[index]) ~= "number" or not (size[index] > 0 and size[index] < math.huge) then
        valid = false
      end
    end
    position.layout = valid and { size[1], size[2], size[3] } or nil
  end
  return position
end

--- Only named marks belong in the file. A bad mark leaves the other marks and the reading position usable.
---@return table<string, PdfView.Position>
local function named_marks(entry)
  local marks = {}
  if type(entry) == "table" and type(entry.marks) == "table" then
    for name, where in pairs(entry.marks) do
      if type(name) == "string" and name:match("^[a-z]$") then
        marks[name] = sanitize(where)
      end
    end
  end
  return marks
end

--- The position and marks of `path`, if remembered.
---@param path string absolute
---@return PdfView.Remembered?
function M.get(path)
  local entry = load()[path]
  local position = sanitize(entry)
  if not position then
    return nil
  end
  local marks = named_marks(entry)
  return vim.tbl_extend("force", position, { marks = next(marks) and marks or nil })
end

--- Write one file's entry, dropping the oldest entries past `LIMIT`.
local function save(entries, path, position, marks)
  entries[path] = vim.tbl_extend("force", position, { time = os.time() })
  entries[path].marks = next(marks) and marks or nil

  local paths = vim.tbl_keys(entries)
  if #paths > LIMIT then
    local function time(key)
      return type(entries[key]) == "table" and tonumber(entries[key].time) or 0
    end
    table.sort(paths, function(a, b)
      if a == b then
        return false -- a comparator must never call an entry less than itself
      end
      local ta, tb = time(a), time(b)
      if ta ~= tb then
        return ta > tb
      end
      if a == path or b == path then
        return a == path -- the entry just written survives a tie
      end
      return a < b
    end)
    for index = LIMIT + 1, #paths do
      entries[paths[index]] = nil
    end
  end

  local target = file()
  vim.fn.mkdir(vim.fs.dirname(target), "p")
  -- write a temp file and rename it, so another Neovim reading the file never sees half of it
  local temp = ("%s.%d.tmp"):format(target, uv.os_getpid())
  local data = vim.json.encode(entries)
  local fd = io.open(temp, "wb")
  if not fd then
    return false
  end
  local written = fd:write(data)
  if not fd:close() or not written or not uv.fs_rename(temp, target) then
    os.remove(temp)
    return false
  end
  return true
end

--- Saving the reading position must leave marks set or removed in another split alone.
---@param path string absolute
---@param position PdfView.Position
function M.set(path, position)
  local entries = load()
  return save(entries, path, position, named_marks(entries[path]))
end

--- Save a single change as it happens. Each split has its own copy of the marks, which can go stale.
---@param path string absolute
---@param name string a to z
---@param where? PdfView.Position nil to remove the mark
function M.set_mark(path, name, where)
  local entries = load()
  local position = sanitize(entries[path]) or where
  if not position then
    return true
  end
  local marks = named_marks(entries[path])
  marks[name] = where
  return save(entries, path, position, marks)
end

return M
