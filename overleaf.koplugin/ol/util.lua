--[[--
Small helpers shared by the Overleaf plugin: JSON, text encoding, and
parsing of whatever the user pastes as a credential.

This module has no dependency on KOReader's UI, so it can be unit-tested
from the command line.
]]

local json = require("json")

local M = {}

-- LuaJSON (KOReader's "json" module) decodes null to this marker value.
local json_null = json.util.null

function M.jsonEncode(value)
    return json.encode(value)
end

--- Decodes JSON, returning nil (and an error message) on malformed input.
function M.jsonDecode(text)
    if type(text) ~= "string" or text == "" then
        return nil, "empty response"
    end
    local ok, result = pcall(json.decode, text)
    if not ok then
        return nil, tostring(result)
    end
    return result
end

--- True for nil and for JSON null.
function M.isNull(value)
    return value == nil or value == json_null
end

function M.urlEncode(text)
    return (tostring(text):gsub("[^%w%-%._~]", function(c)
        return string.format("%%%02X", c:byte())
    end))
end

function M.urlDecode(text)
    text = text:gsub("+", " ")
    return (text:gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
    end))
end

function M.htmlEscape(text)
    return (tostring(text):gsub("[&<>\"]", {
        ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;",
    }))
end

function M.trim(text)
    return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Text encoding ------------------------------------------------------------

--- Number of bytes in the UTF-8 sequence that starts with this lead byte.
local function sequenceLength(byte)
    if byte < 0x80 then return 1
    elseif byte < 0xE0 then return 2
    elseif byte < 0xF0 then return 3
    else return 4 end
end

--- Length of a UTF-8 string in UTF-16 code units, which is how Overleaf
-- (JavaScript) counts positions.
function M.utf16Length(text, first, last)
    local i = first or 1
    last = last or #text
    local units = 0
    while i <= last do
        local len = sequenceLength(text:byte(i))
        units = units + (len == 4 and 2 or 1)
        i = i + len
    end
    return units
end

--- Converts a 1-based byte index into a 0-based UTF-16 offset.
function M.byteToUtf16(text, byte_index)
    return M.utf16Length(text, 1, byte_index - 1)
end

--- Returns the byte index just past `units` UTF-16 code units, starting
-- at byte index `first`.
function M.skipUtf16(text, first, units)
    local i = first
    while units > 0 and i <= #text do
        local len = sequenceLength(text:byte(i))
        units = units - (len == 4 and 2 or 1)
        i = i + len
    end
    return i
end

--- Overleaf sends document text with every UTF-8 byte written as its own
-- character (U+0000..U+00FF). This turns that back into real UTF-8.
-- Text with a character above U+00FF, which cannot be encoded that way,
-- is returned unchanged.
function M.decodeByteString(text)
    if not text:find("[\128-\255]") then
        return text
    end
    local out = {}
    local i, n = 1, #text
    while i <= n do
        local b = text:byte(i)
        if b < 0x80 then
            out[#out + 1] = string.char(b)
            i = i + 1
        elseif b == 0xC2 or b == 0xC3 then
            local b2 = text:byte(i + 1)
            if not b2 then return text end
            out[#out + 1] = string.char((b - 0xC0) * 64 + (b2 - 0x80))
            i = i + 2
        else
            return text -- a character above U+00FF: not byte-encoded
        end
    end
    return table.concat(out)
end

-- Credentials --------------------------------------------------------------

--- Works out what the user pasted. Accepts a sharing link, a bare session
-- cookie value, a "Cookie:" header, or a whole "Copy as cURL" command.
-- @return {kind="link", project_id=, token=} | {kind="cookie", value=} | nil
function M.parseCredential(text)
    if type(text) ~= "string" then return nil end
    -- Windows "Copy as cURL" escapes characters with carets.
    local cleaned = text:gsub("%^", "")

    local value = cleaned:match("overleaf_session2=([^;%s\"']+)")
    if value then
        return { kind = "cookie", value = value }
    end

    -- The whole row copied from the browser's list of cookies.
    value = cleaned:match("overleaf_session2[\"']?[:%s]+[\"']?(s[%%:][^;%s\"']+)")
    if value then
        return { kind = "cookie", value = value:match("^s:") and M.urlEncode(value) or value }
    end

    local project_id, token = cleaned:match("/project/(%x+)/share#(%x+)")
    if project_id then
        return { kind = "link", project_id = project_id, token = token }
    end

    local bare = M.trim(cleaned)
    if bare:match("^s%%3A[%w%%%.%-_]+$") then
        return { kind = "cookie", value = bare }
    end
    if bare:match("^s:[%w%+/=%.%-_]+$") then
        return { kind = "cookie", value = M.urlEncode(bare) }
    end
    return nil
end

--- Where a file is in the project, from its path on Overleaf's compiler.
-- @return path, or nil when it is not in the project
function M.projectPath(path)
    local parts = {}
    for part in path:gmatch("[^/]+") do
        if part == ".." then
            parts[#parts] = nil
        elseif part ~= "." then
            parts[#parts + 1] = part
        end
    end
    return table.concat(parts, "/"):match("^compile/(.+)$")
end

--- The .tex files of the project in LaTeX's list of what it read (.fls).
-- @return list of paths in the project, or nil when there are none
function M.texFiles(fls)
    local folder = fls:match("^PWD ([^\r\n]+)") or fls:match("\nPWD ([^\r\n]+)") or ""
    local files, seen = {}, {}
    for path in fls:gmatch("INPUT ([^\r\n]+%.tex)%f[\r\n%z]") do
        if path:sub(1, 1) ~= "/" then path = folder .. "/" .. path end
        path = M.projectPath(path)
        if path and not seen[path] then
            seen[path] = true
            files[#files + 1] = path
        end
    end
    return files[1] and files or nil
end

--- Converts an ISO 8601 UTC time such as "2026-11-17T07:40:46.657Z" to
-- seconds since the epoch.
function M.parseIsoUtc(text)
    if type(text) ~= "string" then return nil end
    local y, mo, d, h, mi, s = text:match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
    if not y then return nil end
    -- os.time() reads the table as local time; correct by the UTC offset.
    local now = os.time()
    local offset = os.difftime(now, os.time(os.date("!*t", now)))
    return os.time{ year = tonumber(y), month = tonumber(mo), day = tonumber(d),
        hour = tonumber(h), min = tonumber(mi), sec = tonumber(s), isdst = false } + offset
end

--- A random string from `alphabet`, from the system's random source, so it
-- cannot be predicted from the time it was made.
function M.secretString(alphabet, length)
    local f = assert(io.open("/dev/urandom", "rb"))
    local bytes = f:read(length)
    f:close()
    return (bytes:gsub(".", function(c)
        local k = c:byte() % #alphabet + 1
        return alphabet:sub(k, k)
    end))
end

--- A random lowercase hex string of the given length.
function M.randomHex(length)
    local out = {}
    for i = 1, length do
        out[i] = string.format("%x", math.random(0, 15))
    end
    return table.concat(out)
end

--- A random version-4 UUID.
function M.uuid()
    local variant = string.format("%x", math.random(8, 11))
    return table.concat({
        M.randomHex(8), M.randomHex(4), "4" .. M.randomHex(3),
        variant .. M.randomHex(3), M.randomHex(12),
    }, "-")
end

--- A new id in the 24-hex-digit format Overleaf uses for comment threads:
-- a timestamp followed by random digits.
function M.newObjectId()
    return string.format("%08x", os.time()) .. M.randomHex(16)
end

return M
