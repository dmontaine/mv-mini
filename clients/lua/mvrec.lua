-- mvrec -- MV Mini records in Lua: dynamic arrays, conversions (oconv / iconv), CSV and JSON.
--
-- The same module serves Lua clients (mvmini.lua), Lua scripts inside mvmini-server, and
-- nginx (lua-nginx-module): it needs nothing but standard Lua, and runs on Lua 5.1 (LuaJIT)
-- to 5.4.  It gives the same answers as the Pascal library (mvmini/mvmini.pas), part for part.
--
--   local R = require "mvrec"
--   local rec = R.join{ "Ann Lee", "Paris" }
--   R.extract(rec, 2)                      --> "Paris"
--   R.oconv("21530", "D4/")                --> "12/11/2026"
--
-- Counting is from 1, as in the other clients: field f, value v, subvalue s; 0 means the whole.
-- A conversion that cannot be done returns nil, a message and MV_BAD_CONVERSION (19).

local M = {}
M.VERSION = "0.3.0.1"

M.FM, M.VM, M.SVM, M.TM, M.IM = "\29", "\30", "\31", "\26", "\28"
local FM, VM, SVM = M.FM, M.VM, M.SVM
M.MV_BAD_CONVERSION = 19

local sub, find, byte, char, rep, format = string.sub, string.find, string.byte, string.char, string.rep, string.format
local concat, floor = table.concat, math.floor

-- ------------------------------------------------------------------ parts

local function split(s, d)
    local t, i = {}, 1
    while true do
        local j = find(s, d, i, true)
        if not j then
            t[#t + 1] = sub(s, i)
            return t
        end
        t[#t + 1] = sub(s, i, j - 1)
        i = j + #d
    end
end
M.split = split

--- The parts of rec between marks, as a list ({} for "").
function M.fields(rec, mark)
    if rec == "" then return {} end
    return split(rec, mark or FM)
end

--- The opposite of fields: join({ "Ann", "Paris" }) is "Ann" FM "Paris".
function M.join(parts, mark)
    local t = {}
    for i = 1, #parts do t[i] = tostring(parts[i]) end
    return concat(t, mark or FM)
end

--- Part n (from 1) of s split on mark; "" when there is none.
local function part(s, mark, n)
    if n < 1 then return "" end
    return split(s, mark)[n] or ""
end
M.part = part

--- How many parts text has when split on mark: 0 for "".
local function dcount(text, mark)
    if text == "" then return 0 end
    local n, i = 1, 1
    while true do
        local j = find(text, mark, i, true)
        if not j then return n end
        n, i = n + 1, j + #mark
    end
end
M.dcount = dcount

local function replace_part(s, d, n, new)
    if n == -1 then
        if s == "" then return new end
        return s .. d .. new
    end
    if n < 1 then return s end
    local p = split(s, d)
    if n <= #p then
        p[n] = new
        return concat(p, d)
    end
    return s .. rep(d, n - #p) .. new
end

local function insert_part(s, d, n, new)
    if n == -1 then return replace_part(s, d, -1, new) end
    if n < 1 then return s end
    if s == "" then return replace_part(s, d, n, new) end
    local p = split(s, d)
    if n <= #p then
        table.insert(p, n, new)
        return concat(p, d)
    end
    return s .. rep(d, n - #p) .. new
end

local function remove_part(s, d, n)
    if n < 1 then return s end
    local p = split(s, d)
    if n > #p then return s end
    table.remove(p, n)
    return concat(p, d)
end

--- Field f, value v, subvalue s (0: the whole).  A part past the end is "".
function M.extract(rec, f, v, s)
    v, s = v or 0, s or 0
    if f < 1 then return rec end
    local fld = part(rec, FM, f)
    if v < 1 then return fld end
    local vl = part(fld, VM, v)
    if s < 1 then return vl end
    return part(vl, SVM, s)
end
local extract = M.extract

--- rec with that part set to text; missing parts are added empty, -1 appends.
function M.replace(rec, f, v, s, text)
    if f == 0 then return text end
    if v == 0 then return replace_part(rec, FM, f, text) end
    local fld, nf = part(rec, FM, f)
    if s == 0 then
        nf = replace_part(fld, VM, v, text)
    else
        nf = replace_part(fld, VM, v, replace_part(part(fld, VM, v), SVM, s, text))
    end
    return replace_part(rec, FM, f, nf)
end
local replace = M.replace

--- rec with text inserted before that part (-1 or past the end: appended).
function M.insert(rec, f, v, s, text)
    if f == 0 then return rec end
    if v == 0 then return insert_part(rec, FM, f, text) end
    local fld, nf = part(rec, FM, f)
    if s == 0 then
        nf = insert_part(fld, VM, v, text)
    else
        nf = replace_part(fld, VM, v, insert_part(part(fld, VM, v), SVM, s, text))
    end
    return replace_part(rec, FM, f, nf)
end

--- rec with that part and its mark taken out.
function M.remove(rec, f, v, s)
    v, s = v or 0, s or 0
    if f < 1 then return rec end
    if v < 1 then return remove_part(rec, FM, f) end
    if f > #split(rec, FM) then return rec end
    local fld, nf = part(rec, FM, f)
    if s < 1 then
        nf = remove_part(fld, VM, v)
    else
        if v > #split(fld, VM) then return rec end
        nf = replace_part(fld, VM, v, remove_part(part(fld, VM, v), SVM, s))
    end
    return replace_part(rec, FM, f, nf)
end
local remove = M.remove

--- found, pos: needle among the fields (f = 0), the values of field f (v = 0), or the
--- subvalues of value v.  pos is its place, or where a new one would be appended.
function M.locate(needle, rec, f, v)
    f, v = f or 0, v or 0
    local area, d
    if f < 1 then area, d = rec, FM
    elseif v < 1 then area, d = part(rec, FM, f), VM
    else area, d = extract(rec, f, v), SVM end
    local items = area ~= "" and split(area, d) or {}
    for i = 1, #items do
        if items[i] == needle then return true, i end
    end
    return false, #items + 1
end
local locate = M.locate

local SHOW = { ["\29"] = "^", ["\30"] = "]", ["\31"] = "\\", ["\26"] = "{", ["\28"] = "_" }
--- text with its marks made visible: FM ^  VM ]  SVM \  TM {  IM _
function M.show_marks(text)
    return (string.gsub(text, "[\26\28\29\30\31]", SHOW))
end

-- characters (UTF-8), not bytes, as the server counts them
local function ulen(s)
    local _, n = string.gsub(s, "[^\128-\191]", "")
    return n
end
local function usub(s, first, n)          -- n characters from character first
    local i, c, len = 1, 0, #s
    local from, to = len + 1, len
    while i <= len do
        local b = byte(s, i)
        if b < 128 or b >= 192 then
            c = c + 1
            if c == first then from = i end
            if c == first + n then to = i - 1; break end
        end
        i = i + 1
    end
    if from > len then return "" end
    return sub(s, from, to)
end
M.ulen, M.usub = ulen, usub

--- text cut or padded with spaces to exactly cols characters.
local function pad_text(text, cols)
    if cols <= 0 then return "" end
    local cut = usub(text, 1, cols)
    return cut .. rep(" ", cols - ulen(cut))
end
M.pad_text = pad_text

local function rtrim(s) return (string.gsub(s, " +$", "")) end
local function trim(s) return (string.gsub(string.gsub(s, "^ +", ""), " +$", "")) end

--- One line of a table: cells (a list, or FM between them) padded or cut to widths (a list,
--- or "20,-5,8"); a negative width aligns that column right.
function M.columns(cells, widths, gap)
    if type(cells) == "string" then cells = split(cells, FM) end
    if type(widths) == "string" then
        local w = {}
        for _, x in ipairs(split(widths, ",")) do w[#w + 1] = tonumber(x) end
        widths = w
    end
    local out = {}
    for i, w in ipairs(widths) do
        local c = cells[i] or ""
        if w < 0 then
            c = rtrim(pad_text(c, -w))
            out[i] = rep(" ", -w - ulen(c)) .. c
        else
            out[i] = pad_text(c, w)
        end
    end
    return concat(out, gap or " ")
end

-- associated fields: value n of each field of the group belongs together ("6,7" or {6, 7})
local function group(fields)
    if type(fields) == "string" then
        local t = {}
        for _, x in ipairs(split(fields, ",")) do t[#t + 1] = tonumber(x) end
        return t
    end
    return fields
end
function M.assoc_count(rec, fields)
    local n = 0
    for _, f in ipairs(group(fields)) do
        local c = dcount(extract(rec, f), VM)
        if c > n then n = c end
    end
    return n
end
function M.assoc_append(rec, fields, values)
    local at = M.assoc_count(rec, fields) + 1
    for i, f in ipairs(group(fields)) do rec = replace(rec, f, at, 0, values[i] or "") end
    return rec
end
function M.assoc_get(rec, fields, n)
    local t = {}
    for i, f in ipairs(group(fields)) do t[i] = extract(rec, f, n) end
    return t
end
function M.assoc_set(rec, fields, n, values)
    for i, f in ipairs(group(fields)) do rec = replace(rec, f, n, 0, values[i] or "") end
    return rec
end
function M.assoc_remove(rec, fields, n)
    for _, f in ipairs(group(fields)) do
        if n <= dcount(extract(rec, f), VM) then rec = remove(rec, f, n) end
    end
    return rec
end
function M.assoc_find(rec, key_field, value)
    local found, p = locate(value, rec, key_field, 0)
    return found and p or 0
end

--- The order of ids (the server's id order, select_all's order): numbers by value, before other ids;
--- other ids byte by byte.
function M.id_less(a, b)
    local na, nb = find(a, "^%d+$") ~= nil, find(b, "^%d+$") ~= nil
    if na and nb then
        local sa, sb = string.gsub(a, "^0+(%d)", "%1"), string.gsub(b, "^0+(%d)", "%1")
        if #sa ~= #sb then return #sa < #sb end
        if sa ~= sb then return sa < sb end
        return a < b
    end
    if na ~= nb then return na end
    return a < b
end

--- A file or field name: 1-64 characters, a letter, then letters, digits, _ . -
function M.is_valid_name(name)
    return #name >= 1 and #name <= 64 and find(name, "^[A-Za-z][A-Za-z0-9_.-]*$") ~= nil
end

-- ------------------------------------------------------------------ conversions

local function upper(s) return (string.gsub(s, "[a-z]", function(c) return char(byte(c) - 32) end)) end
local function lower(s) return (string.gsub(s, "[A-Z]", function(c) return char(byte(c) + 32) end)) end
M.upper, M.lower = upper, lower          -- ASCII letters only, as the server's ucase / lcase

local MONTHS = "JANFEBMARAPRMAYJUNJULAUGSEPOCTNOVDEC"

local function days_from_civil(y, m, d)
    if m <= 2 then y = y - 1 end
    local era = floor((y >= 0 and y or y - 399) / 400)
    local yoe = y - era * 400
    local mm = m > 2 and m - 3 or m + 9
    local doy = floor((153 * mm + 2) / 5) + d - 1
    local doe = yoe * 365 + floor(yoe / 4) - floor(yoe / 100) + doy
    return era * 146097 + doe - 719468
end

local function civil_from_days(z)
    z = z + 719468
    local era = floor((z >= 0 and z or z - 146096) / 146097)
    local doe = z - era * 146097
    local yoe = floor((doe - floor(doe / 1460) + floor(doe / 36524) - floor(doe / 146096)) / 365)
    local y = yoe + era * 400
    local doy = doe - (365 * yoe + floor(yoe / 4) - floor(yoe / 100))
    local mp = floor((5 * doy + 2) / 153)
    local d = doy - floor((153 * mp + 2) / 5) + 1
    local m = mp < 10 and mp + 3 or mp - 9
    if m <= 2 then y = y + 1 end
    return y, m, d
end

local EPOCH = days_from_civil(1967, 12, 31)

local function digits(s) return s ~= "" and find(s, "^%d+$") ~= nil end
local function fits(s, n) return digits(s) and #s <= n end
local function integer(s)
    if sub(s, 1, 1) == "-" then return digits(sub(s, 2)) end
    return digits(s)
end
local function int(n) return format("%d", n) end

local function valid_date(y, m, d)
    if y < 1 or y > 9999 or m < 1 or m > 12 or d < 1 then return false end
    local y2, m2, d2 = civil_from_days(days_from_civil(y, m, d))
    return y2 == y and m2 == m and d2 == d
end

local function year(s)
    local y = tonumber(s)
    if #s <= 2 then y = y + (y < 68 and 2000 or 1900) end
    return y
end

-- a digit string mod 86400, exactly (it may be longer than a double holds)
local function mod_day(s)
    local r = 0
    for i = 1, #s do r = (r * 10 + byte(s, i) - 48) % 86400 end
    return r
end

-- a digit string plus 1
local function incr(s)
    local i = #s
    while i >= 1 and sub(s, i, i) == "9" do i = i - 1 end
    if i == 0 then return "1" .. rep("0", #s) end
    return sub(s, 1, i - 1) .. char(byte(s, i) + 1) .. rep("0", #s - i)
end

local function utf8_valid(s)
    local i, n = 1, #s
    while i <= n do
        local c = byte(s, i)
        if c < 0x80 then i = i + 1
        else
            local len, min
            if c >= 0xC2 and c <= 0xDF then len, min = 2, 0x80
            elseif c >= 0xE0 and c <= 0xEF then len, min = 3, 0x800
            elseif c >= 0xF0 and c <= 0xF4 then len, min = 4, 0x10000
            else return false end
            if i + len - 1 > n then return false end
            local cp = c % (2 ^ (7 - len))
            for k = 1, len - 1 do
                local b = byte(s, i + k)
                if b < 0x80 or b > 0xBF then return false end
                cp = cp * 64 + (b - 0x80)
            end
            if cp < min or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF) then return false end
            i = i + len
        end
    end
    return true
end
M.utf8_valid = utf8_valid

-- one part converted, or nil
local function conv_one(s, code, outward)
    if s == "" then return "" end
    local c = upper(code)
    if c == "MCU" then return upper(s) end
    if c == "MCL" then return lower(s) end
    if c == "MCT" then
        local out, start = {}, true
        local t = lower(s)
        for i = 1, #t do
            local ch = sub(t, i, i)
            if start and ch >= "a" and ch <= "z" then ch = char(byte(ch) - 32) end
            out[i] = ch
            start = (ch == " " or ch == "-")
        end
        return concat(out)
    end
    if sub(c, 1, 2) == "MT" then
        local secs = (c == "MTS")
        if c ~= "MT" and not secs then return nil end
        if outward then
            if not fits(s, 18) then return nil end
            local t = mod_day(s)
            local r = format("%02d:%02d", floor(t / 3600), floor((t % 3600) / 60))
            if secs then r = r .. format(":%02d", t % 60) end
            return r
        end
        local hh, mi, ss = part(s, ":", 1), part(s, ":", 2), part(s, ":", 3)
        if ss == "" then ss = "0" end
        if not (fits(hh, 9) and fits(mi, 9) and fits(ss, 9)) then return nil end
        if tonumber(hh) > 23 or tonumber(mi) > 59 or tonumber(ss) > 59 then return nil end
        return int(tonumber(hh) * 3600 + tonumber(mi) * 60 + tonumber(ss))
    end
    if c == "MX" then
        if outward then
            return (string.gsub(s, ".", function(ch) return format("%02X", byte(ch)) end))
        end
        if #s % 2 == 1 or find(s, "[^0-9A-Fa-f]") then return nil end
        local r = string.gsub(s, "..", function(h) return char(tonumber(h, 16)) end)
        if not utf8_valid(r) then return nil end
        return r
    end
    local c1 = sub(c, 1, 1)
    if (c1 == "L" or c1 == "R") and digits(sub(c, 2)) then
        if not fits(sub(c, 2), 4) then return nil end
        local w = tonumber(sub(c, 2))
        if w < 1 then return nil end
        if not outward then return trim(s) end
        local cut = pad_text(s, w)
        if c1 == "L" then return cut end
        local t = rtrim(cut)
        return rep(" ", w - ulen(t)) .. t
    end
    if c1 == "G" then
        local i = 2
        while i <= #code and find(sub(code, i, i), "^%d$") do i = i + 1 end
        if i > #code or i - 2 > 9 then return nil end
        local skip = tonumber(sub(code, 2, i - 1)) or 0
        local d, cnt = sub(code, i, i), sub(code, i + 1)
        if not fits(cnt, 9) then return nil end
        if not outward then return s end
        local n, have, out = tonumber(cnt), dcount(s, d), {}
        for k = skip + 1, skip + n do
            if k <= have then out[#out + 1] = part(s, d, k) end
        end
        return concat(out, d)
    end
    if c1 == "T" then
        local body = sub(c, 2)
        local a, b = part(body, ",", 1), part(body, ",", 2)
        local first, n = 1
        if dcount(body, ",") == 2 then
            if not (fits(a, 9) and fits(b, 9)) then return nil end
            first, n = tonumber(a), tonumber(b)
        else
            if not fits(a, 9) then return nil end
            n = tonumber(a)
        end
        if first < 1 then return nil end
        if not outward then return s end
        return usub(s, first, n)
    end
    local c2 = sub(c, 1, 2)
    if c2 == "MD" or c2 == "MR" then
        local rest = sub(c, 3)
        local dollar = find(rest, "$", 1, true) ~= nil
        if dollar then
            local k = find(rest, "$", 1, true)
            rest = sub(rest, 1, k - 1) .. sub(rest, k + 1)
        end
        local commas = sub(rest, -1) == ","
        if commas then rest = sub(rest, 1, -2) end
        if rest == "" then rest = "0" end
        if not fits(rest, 1) then return nil end
        local n = tonumber(rest)
        if outward then
            if not integer(s) then return nil end
            local neg = sub(s, 1, 1) == "-"
            local dg = string.gsub(neg and sub(s, 2) or s, "^0+", "")
            if dg == "" then dg = "0" end
            if #dg < n + 1 then dg = rep("0", n + 1 - #dg) .. dg end
            local ip, fp = sub(dg, 1, #dg - n), sub(dg, #dg - n + 1)
            if commas then
                local g = ""
                while #ip > 3 do
                    g = "," .. sub(ip, -3) .. g
                    ip = sub(ip, 1, -4)
                end
                ip = ip .. g
            end
            return (neg and "-" or "") .. (dollar and "$" or "") .. ip .. (n > 0 and ("." .. fp) or "")
        end
        local t = s
        local neg = sub(t, 1, 1) == "-"
        if neg then t = sub(t, 2) end
        if sub(t, 1, 1) == "$" then t = sub(t, 2) end
        if dcount(t, ".") > 2 then return nil end
        local ip2, fp2 = part(t, ".", 1), part(t, ".", 2)
        local clean = string.gsub(ip2, ",", "")
        if clean == "" then clean = "0" end
        if not digits(clean) or (fp2 ~= "" and not digits(fp2)) then return nil end
        if #clean + n > 18 then return nil end
        local frac = sub(fp2, 1, n)
        local v = clean .. frac .. rep("0", n - #frac)
        if #fp2 > n and sub(fp2, n + 1, n + 1) >= "5" then v = incr(v) end
        v = string.gsub(v, "^0+", "")
        if v == "" then v = "0" end
        return ((neg and v ~= "0") and "-" or "") .. v
    end
    if c1 == "D" then
        local sep, yd, euro, iso, plain = "/", 4, false, false, false
        if c == "D" then plain = true
        elseif c == "DISO" then iso = true
        else
            local body = sub(c, 2)
            if sub(body, -1) == "E" then euro, body = true, sub(body, 1, -2) end
            if #body ~= 2 or not find("24", sub(body, 1, 1), 1, true) or not find("/-.", sub(body, 2, 2), 1, true) then
                return nil
            end
            yd, sep = tonumber(sub(body, 1, 1)), sub(body, 2, 2)
        end
        if outward then
            if not integer(s) or #s > (sub(s, 1, 1) == "-" and 10 or 9) then return nil end
            local y, m, d = civil_from_days(tonumber(s) + EPOCH)
            if y < 1 or y > 9999 then return nil end
            local ys = yd == 2 and format("%02d", y % 100) or sub("000" .. int(y), -4)
            if plain then return format("%02d %s %s", d, sub(MONTHS, (m - 1) * 3 + 1, m * 3), ys) end
            if iso then return format("%s-%02d-%02d", ys, m, d) end
            if euro then return format("%02d%s%02d%s%s", d, sep, m, sep, ys) end
            return format("%02d%s%02d%s%s", m, sep, d, sep, ys)
        end
        local t = upper(trim(s))
        local y, m, d
        if #t == 10 and sub(t, 5, 5) == "-" and sub(t, 8, 8) == "-" then
            if not digits(sub(t, 1, 4) .. sub(t, 6, 7) .. sub(t, 9, 10)) then return nil end
            y, m, d = tonumber(sub(t, 1, 4)), tonumber(sub(t, 6, 7)), tonumber(sub(t, 9, 10))
        elseif dcount(t, " ") == 3 then
            local mon = part(t, " ", 2)
            local mp = find(MONTHS, mon, 1, true)
            if #mon ~= 3 or not mp or (mp - 1) % 3 ~= 0 then return nil end
            if not (fits(part(t, " ", 1), 2) and fits(part(t, " ", 3), 4)) then return nil end
            d, m, y = tonumber(part(t, " ", 1)), (mp - 1) / 3 + 1, year(part(t, " ", 3))
        else
            local u = string.gsub(t, "[-.]", "/")
            if dcount(u, "/") ~= 3 then return nil end
            local a, b, cc = part(u, "/", 1), part(u, "/", 2), part(u, "/", 3)
            if not (fits(a, 2) and fits(b, 2) and fits(cc, 4)) then return nil end
            if euro then d, m = tonumber(a), tonumber(b) else d, m = tonumber(b), tonumber(a) end
            y = year(cc)
        end
        if not valid_date(y, m, d) then return nil end
        return int(days_from_civil(y, m, d) - EPOCH)
    end
    return nil
end

local function conv_all(s, code, outward)
    s = tostring(s)
    if code == nil or code == "" then return s end
    local out, i = {}, 1
    while true do
        local j = find(s, "[\26\28\29\30\31]", i)
        local piece = sub(s, i, j and j - 1 or #s)
        local r = conv_one(piece, code, outward)
        if r == nil then
            return nil, format("'%s' does not convert with %s", piece, code), M.MV_BAD_CONVERSION
        end
        out[#out + 1] = r
        if not j then break end
        out[#out + 1] = sub(s, j, j)
        i = j + 1
    end
    return concat(out)
end

--- internal -> what a person reads.  nil, message, 19 when it cannot be converted.
function M.oconv(internal, code) return conv_all(internal, code, true) end
--- what a person typed -> internal.
function M.iconv(external, code) return conv_all(external, code, false) end

--- true when code is a conversion MV Mini knows ("" included).
function M.is_valid_conversion(code)
    if code == nil or code == "" then return true end
    local c = upper(code)
    local probe = "0"
    if sub(c, 1, 1) == "D" then probe = "2000-01-01"
    elseif sub(c, 1, 2) == "MT" then probe = "00:00"
    elseif c == "MX" then probe = "30" end
    return conv_one("0", code, true) ~= nil and conv_one(probe, code, false) ~= nil
end

--- today as an internal date (days since 31 Dec 1967).
function M.today()
    local t = os.date("*t")
    return days_from_civil(t.year, t.month, t.day) - EPOCH
end

-- ------------------------------------------------------------------ CSV and JSON

--- CSV text (RFC 4180; a UTF-8 BOM skipped) as a list of rows, each a list of cells.
--- nil and a message when a quoted cell is never closed.
function M.parse_csv(text)
    local rows, row, cell = {}, {}, {}
    local in_q, any = false, false
    local i, n = 1, #text
    if sub(text, 1, 3) == "\239\187\191" then i = 4 end
    while i <= n do
        local ch = sub(text, i, i)
        if in_q then
            if ch == '"' then
                if sub(text, i + 1, i + 1) == '"' then
                    cell[#cell + 1] = '"'
                    i = i + 1
                else
                    in_q = false
                end
            else
                cell[#cell + 1] = ch
            end
        elseif ch == '"' then in_q, any = true, true
        elseif ch == "," then
            row[#row + 1] = concat(cell)
            cell, any = {}, true
        elseif ch == "\r" then
        elseif ch == "\n" then
            if any or #cell > 0 then
                row[#row + 1] = concat(cell)
                rows[#rows + 1] = row
            end
            row, cell, any = {}, {}, false
        else
            cell[#cell + 1] = ch
            any = true
        end
        i = i + 1
    end
    if in_q then return nil, "a quoted cell is never closed" end
    if any or #cell > 0 then
        row[#row + 1] = concat(cell)
        rows[#rows + 1] = row
    end
    return rows
end

--- s as one CSV cell: quoted when it holds a comma, a quote or a line break.
function M.csv_cell(s)
    if not find(s, '[,"\r\n]') then return s end
    return '"' .. string.gsub(s, '"', '""') .. '"'
end

--- One CSV line from cells (a list, or FM between them).
function M.csv_line(cells)
    if type(cells) == "string" then cells = M.fields(cells) end
    local t = {}
    for i, c in ipairs(cells) do t[i] = M.csv_cell(c) end
    return concat(t, ",")
end

local JESC = { ['"'] = '\\"', ["\\"] = "\\\\", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }
--- s as a JSON string, as JsonString in mvmini/mvmini.pas writes it.
function M.json_string(s)
    return '"' .. string.gsub(s, '[%c"\\]', function(ch)
        return JESC[ch] or (byte(ch) < 32 and format("\\u00%02x", byte(ch))) or ch
    end) .. '"'
end
local json_string = M.json_string

--- A field as JSON: a string, an array of values, or arrays of subvalues inside it.
function M.json_field(f)
    if not find(f, "[\30\31]") then return json_string(f) end
    local vals = {}
    for _, vl in ipairs(split(f, VM)) do
        if find(vl, SVM, 1, true) then
            local t = {}
            for k, x in ipairs(split(vl, SVM)) do t[k] = json_string(x) end
            vals[#vals + 1] = "[" .. concat(t, ",") .. "]"
        else
            vals[#vals + 1] = json_string(vl)
        end
    end
    return "[" .. concat(vals, ",") .. "]"
end

--- A record as a JSON object: "_id", then each non-empty field by its name (names: a list or
--- FM between them; a missing name is the field's number).
function M.record_to_json(id, rec, names)
    if type(names) == "string" then names = M.fields(names) end
    names = names or {}
    local out = { '{"_id":' .. json_string(id) }
    for f, v in ipairs(M.fields(rec)) do
        if v ~= "" then
            local nm = names[f]
            if nm == nil or nm == "" then nm = tostring(f) end
            out[#out + 1] = json_string(nm) .. ":" .. M.json_field(v)
        end
    end
    return concat(out, ",") .. "}"
end

-- JSON in: tables for objects and arrays, strings for strings, NUMBERS AS THEIR TEXT (MV keeps
-- every value as text, and so no digit is lost to a double), true/false, and null as nil in an
-- object (the key is left out) or "" in an array.

local function utf8_char(cp)
    if cp < 0x80 then return char(cp) end
    if cp < 0x800 then return char(0xC0 + floor(cp / 64), 0x80 + cp % 64) end
    if cp < 0x10000 then
        return char(0xE0 + floor(cp / 4096), 0x80 + floor(cp / 64) % 64, 0x80 + cp % 64)
    end
    return char(0xF0 + floor(cp / 262144), 0x80 + floor(cp / 4096) % 64, 0x80 + floor(cp / 64) % 64, 0x80 + cp % 64)
end

local JUNESC = { ['"'] = '"', ["\\"] = "\\", ["/"] = "/", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }

--- A JSON text as Lua values (see above); nil and a message when it is not JSON.
function M.json_decode(text)
    local pos, depth = 1, 0
    local function err(what) error({ msg = format("JSON: %s at byte %d", what, pos) }, 0) end
    local function ws() pos = find(text, "[^ \t\r\n]", pos) or #text + 1 end
    local value
    local function str()
        pos = pos + 1
        local out = {}
        while true do
            local s, e = find(text, '["\\%c]', pos)
            if not s then err("a string is not closed") end
            out[#out + 1] = sub(text, pos, s - 1)
            local c = sub(text, s, s)
            if c == '"' then pos = s + 1; return concat(out) end
            if c ~= "\\" then pos = s; err("a control character in a string") end
            local x = sub(text, s + 1, s + 1)
            if x == "u" then
                local h = sub(text, s + 2, s + 5)
                if not find(h, "^%x%x%x%x$") then pos = s; err("a bad \\u escape") end
                local cp = tonumber(h, 16)
                pos = s + 6
                if cp >= 0xD800 and cp <= 0xDBFF and sub(text, pos, pos + 1) == "\\u" then
                    local lo = tonumber(sub(text, pos + 2, pos + 5), 16)
                    if lo and lo >= 0xDC00 and lo <= 0xDFFF then
                        cp = 0x10000 + (cp - 0xD800) * 1024 + (lo - 0xDC00)
                        pos = pos + 6
                    end
                end
                if cp >= 0xD800 and cp <= 0xDFFF then cp = 0xFFFD end
                out[#out + 1] = utf8_char(cp)
            elseif JUNESC[x] then
                out[#out + 1] = JUNESC[x]
                pos = s + 2
            else
                pos = s; err("a bad escape")
            end
        end
    end
    function value()
        ws()
        local c = sub(text, pos, pos)
        if c == "{" or c == "[" then
            depth = depth + 1
            if depth > 200 then err("nested too deeply") end
            local t, close = {}, c == "{" and "}" or "]"
            pos = pos + 1
            ws()
            if sub(text, pos, pos) == close then pos = pos + 1; depth = depth - 1; return t end
            while true do
                if c == "{" then
                    ws()
                    if sub(text, pos, pos) ~= '"' then err("a key must be a string") end
                    local k = str()
                    ws()
                    if sub(text, pos, pos) ~= ":" then err("':' expected") end
                    pos = pos + 1
                    local v = value()
                    if v ~= nil then t[k] = v end
                else
                    local v = value()
                    if v == nil then v = "" end
                    t[#t + 1] = v
                end
                ws()
                local d = sub(text, pos, pos)
                pos = pos + 1
                if d == close then depth = depth - 1; return t end
                if d ~= "," then pos = pos - 1; err("',' or '" .. close .. "' expected") end
            end
        elseif c == '"' then return str()
        elseif find(text, "^-?%d", pos) then
            local s, e = find(text, "^-?%d+%.?%d*[eE]?[-+]?%d*", pos)
            local num = sub(text, s, e)
            pos = e + 1
            if not tonumber(num) then err("a bad number") end
            return num
        elseif sub(text, pos, pos + 3) == "true" then pos = pos + 4; return true
        elseif sub(text, pos, pos + 4) == "false" then pos = pos + 5; return false
        elseif sub(text, pos, pos + 3) == "null" then pos = pos + 4; return nil
        end
        err(c == "" and "the text ends early" or "unexpected '" .. c .. "'")
    end
    local ok, r = pcall(function()
        local v = value()
        ws()
        if pos <= #text then err("text after the value") end
        return v
    end)
    if not ok then
        if type(r) == "table" then return nil, r.msg end
        error(r, 0)
    end
    return r
end

--- A JSON value as a field: a string as it is, an array's values with VM between (an array
--- inside them: subvalues, SVM between), true / false as "1" / "0".
function M.json_to_field(v)
    if v == true then return "1" end
    if v == false then return "0" end
    if type(v) ~= "table" then return tostring(v) end
    local vals = {}
    for i, x in ipairs(v) do
        if type(x) == "table" then
            local t = {}
            for k, y in ipairs(x) do t[k] = M.json_to_field(y) end
            vals[i] = concat(t, SVM)
        else
            vals[i] = M.json_to_field(x)
        end
    end
    return concat(vals, VM)
end

--- A list of strings as a JSON array.
function M.json_array(list)
    local t = {}
    for i, s in ipairs(list) do t[i] = M.json_string(s) end
    return "[" .. concat(t, ",") .. "]"
end

return M
