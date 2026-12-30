--[[
SyncTeX: which line of the LaTeX source a point of the PDF comes from. TeX
writes this for each PDF, and it is kept with the download.
]]

local util = require("ol/util")

local SyncTex = {}

local POINT = 65781.76 -- a PDF point in TeX's units (72.27 * 65536 / 72)

--- KOReader can read zip files but not gzip, which SyncTeX files are. Both
-- have the same data inside, so this makes a zip file of it.
-- @return contents of a file for open(), or nil
function SyncTex.toZip(gz)
    if gz:sub(1, 4) ~= "\31\139\8\0" then return nil end
    local data, crc, size = gz:sub(11, -9), gz:sub(-8, -5), gz:sub(-4)
    local length = string.char(#data % 256, math.floor(#data / 256) % 256, math.floor(#data / 65536) % 256,
        math.floor(#data / 16777216))
    return "PK\3\4\20\0\0\0\8\0\0\0\0\0" .. crc .. length .. size .. "\1\0\0\0" .. "s" .. data
end

--- @return function(page, h, v) giving { file = , line = } or nil for a point
--   in PDF points from the top-left corner; or nil when there is no such file
function SyncTex.open(path)
    local reader = require("ffi/archiver").Reader:new()
    local entry = reader:open(path) and reader:next()
    local text = entry and reader:extractToMemory(entry.index)
    reader:close()
    return text and function(page, h, v) return SyncTex.source(text, page, h, v) end
end

--- As the function that open() returns, for the text of a SyncTeX file.
function SyncTex.source(text, page, h, v)
    local _, from = text:find("\n{" .. page .. "\n", 1, true)
    local to = from and text:find("\n}" .. page .. "\n", from, true)
    if not to then return nil end
    h, v = h * POINT, v * POINT

    -- The smallest line of text (a horizontal box) around the point, and in it
    -- what is nearest to the point.
    local open, best = {}, nil
    for kind, rest in text:sub(from, to):gmatch("\n([%[%(%]%)hvxgk$])([^\n]*)") do
        if kind == "]" or kind == ")" then
            local box = table.remove(open)
            if box and box.around and box.near and (not best or box.size < best.size) then best = box end
        else
            local tag, line, x, y, w, height, depth = rest:match("^(%d+),(%d+):(%-?%d+),(%-?%d+):?(%-?%d*),?(%-?%d*),?(%-?%d*)")
            x, y, w, height, depth = tonumber(x), tonumber(y), tonumber(w), tonumber(height), tonumber(depth)
            local parent = open[#open]
            if parent and parent.around and x then
                local distance = math.abs(x - h)
                if not parent.near or distance < parent.distance then
                    parent.near, parent.distance = { tag = tag, line = tonumber(line) }, distance
                end
            end
            if kind == "[" or kind == "(" then
                open[#open + 1] = { size = w and w * (height + depth),
                    around = kind == "(" and w and h >= x and h <= x + w and v >= y - height and v <= y + depth }
            end
        end
    end
    if not best then return nil end
    local file = text:match("\nInput:" .. best.near.tag .. ":([^\n]+)")
    return file and { file = util.projectPath(file) or file, line = best.near.line }
end

return SyncTex
