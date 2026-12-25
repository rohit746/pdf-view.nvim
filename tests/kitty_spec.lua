local harness = require("tests.harness")
local eq = harness.eq
local kitty = require("pdf-view.kitty")
local fixture = require("tests.fixture")

local ESC = "\27"

describe("kitty", function()
  it("encodes a command with sorted keys and an APC terminator", function()
    eq(ESC .. "_Ga=p,c=3,i=7,r=2;" .. ESC .. "\\", kitty.sequence({ i = 7, a = "p", c = 3, r = 2 }, ""))
    eq(ESC .. "_Ga=d,i=7" .. ESC .. "\\", kitty.sequence({ i = 7, a = "d" }))
  end)

  it("uploads by path with the file medium", function()
    local commands = kitty.transmit(42, "/tmp/page.png", "file")
    eq(1, #commands)
    eq(ESC .. "_Ga=t,f=100,i=42,q=2,t=f;" .. vim.base64.encode("/tmp/page.png") .. ESC .. "\\", commands[1])
    -- bare pixels need their size
    eq(
      { ESC .. "_Ga=t,f=24,i=42,q=2,s=30,t=f,v=20;" .. vim.base64.encode("/tmp/page.rgb") .. ESC .. "\\" },
      kitty.transmit(42, "/tmp/page.rgb", "file", { 30, 20 })
    )
  end)

  it("uploads bytes in 4096-byte chunks with the direct medium", function()
    local dir = fixture.tmpdir()
    local path = dir .. "/blob.png"
    local blob = string.rep("0123456789", 2000) -- 20 kB -> ~27 kB of base64
    local file = assert(io.open(path, "wb"))
    file:write(blob)
    file:close()

    local commands = kitty.transmit(5, path, "direct")
    eq(true, #commands > 1)

    local payload = {}
    for index, command in ipairs(commands) do
      local keys, data = command:match("^" .. ESC .. "_G([^;]*);(.*)" .. ESC .. "\\$")
      eq(true, #data <= 4096, "chunk size")
      payload[#payload + 1] = data
      local more = index < #commands and "1" or "0"
      eq(more, keys:match("m=(%d)"), "m flag of chunk " .. index)
      eq(index == 1, keys:find("i=5", 1, true) ~= nil, "only the first chunk names the image")
    end
    eq(blob, vim.base64.decode(table.concat(payload)))
  end)

  it("places a virtual placement without moving the cursor", function()
    eq(ESC .. "_GC=1,U=1,a=p,c=80,i=9,q=2,r=24" .. ESC .. "\\", kitty.place(9, 80, 24))
  end)

  it("deletes an image and frees its data", function()
    eq(ESC .. "_Ga=d,d=I,i=9,q=2" .. ESC .. "\\", kitty.delete(9))
  end)

  it("wraps for tmux by doubling every escape", function()
    local plain = ESC .. "_Ga=d,i=1" .. ESC .. "\\"
    eq(plain, kitty.wrap(plain, false))
    eq(ESC .. "Ptmux;" .. ESC .. ESC .. "_Ga=d,i=1" .. ESC .. ESC .. "\\" .. ESC .. "\\", kitty.wrap(plain, true))
  end)

  it("sends each command through the replaceable writer", function()
    local original = kitty.write
    local written = {}
    kitty.write = function(data)
      written[#written + 1] = data
    end
    local saved = vim.env.TMUX
    vim.env.TMUX = nil
    kitty.send({ "a", "b" })
    kitty.send("c")
    vim.env.TMUX = saved
    kitty.write = original
    eq({ "a", "b", "c" }, written)
  end)

  it("writes to the terminal with whichever API this Neovim has", function()
    local api = vim.api
    local original = { uis = api.nvim_list_uis, ui_send = api.nvim_ui_send, chan_send = api.nvim_chan_send }
    local written = {}
    api.nvim_list_uis = function()
      return { {} }
    end
    if original.ui_send then
      api.nvim_ui_send = function(data)
        written[#written + 1] = { "ui", data }
      end
    end
    api.nvim_chan_send = function(channel, data)
      written[#written + 1] = { channel, data }
    end
    local ok, err = pcall(kitty.write, "data")
    api.nvim_list_uis, api.nvim_ui_send, api.nvim_chan_send = original.uis, original.ui_send, original.chan_send
    eq(true, ok, tostring(err))
    -- nvim_ui_send() arrived in Neovim 0.12; before that the terminal is reached through stderr
    eq({ { original.ui_send and "ui" or vim.v.stderr, "data" } }, written)
  end)

  it("places part of an image at the cursor, under the text, without moving the cursor", function()
    eq(
      ESC .. "_GC=1,a=p,h=40,i=9,p=2,q=2,w=30,x=10,y=20,z=-1" .. ESC .. "\\",
      kitty.place_at(9, 2, { x = 10, y = 20, w = 30, h = 40 })
    )
    eq(
      ESC .. "_GC=1,a=p,c=3,h=40,i=9,p=1,q=1,r=2,w=30,x=0,y=0,z=-1" .. ESC .. "\\",
      kitty.place_at(9, 1, { x = 0, y = 0, w = 30, h = 40, cols = 3, rows = 2 }, 1)
    )
  end)

  it("removes one placement or all of them and keeps the image", function()
    eq(ESC .. "_Ga=d,d=i,i=9,p=2,q=2" .. ESC .. "\\", kitty.unplace(9, 2))
    eq(ESC .. "_Ga=d,d=i,i=9,q=2" .. ESC .. "\\", kitty.unplace(9))
  end)
end)

describe("iterm2", function()
  local iterm2 = require("pdf-view.iterm2")

  it("prints an image stretched to a size in cells, without moving the cursor", function()
    eq(
      ESC
        .. "]1337;File=inline=1;size=3;width=40;height=12;preserveAspectRatio=0;doNotMoveCursor=1:"
        .. vim.base64.encode("PNG")
        .. "\a",
      iterm2.image("PNG", 40, 12)
    )
  end)

  it("reads the image from a file", function()
    local path = fixture.tmpdir() .. "/page.png"
    local file = assert(io.open(path, "wb"))
    file:write("\137PNG data")
    file:close()
    eq(iterm2.image("\137PNG data", 3, 2), iterm2.image_file(path, 3, 2))
  end)
end)
