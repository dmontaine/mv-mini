-- mvmini_http -- an HTTP/JSON gateway to mvmini-server, inside nginx (lua-nginx-module,
-- Debian: libnginx-mod-http-lua; or OpenResty).  clients/lua/nginx/mvmini.conf shows the
-- nginx side.
--
--     location /mv/ {
--         content_by_lua_block {
--             require("mvmini_http").handle { where = "127.0.0.1:7171", token_file = "/etc/mvmini/token",
--                                             prefix = "/mv" }
--         }
--     }
--
-- THE REQUESTS (ids and file names percent-encoded in the path; answers are JSON):
--
--   GET    /mv/                          {"files":[...]}
--   GET    /mv/FILE?after=ID&limit=N     {"ids":[...],"next":"ID" or null}     a page of ids
--   GET    /mv/FILE?field=F&value=V      {"ids":[...]}    by an index; F a dictionary name or a number
--   GET    /mv/FILE/ID                   {"_id":"ID","NAME":"value","PHONES":["v1","v2"],...}
--   PUT    /mv/FILE/ID     {"NAME":...}  the whole record, from the fields given
--   PATCH  /mv/FILE/ID     {"NAME":...}  only the fields given (under the record's lock)
--   DELETE /mv/FILE/ID
--   POST   /mv/_call/CMD   ["a","b"]     an extension command (compiled in or Lua); args FM between,
--                                        or a JSON string, or the body as text: {"result":"..."}
--
-- Fields are named by the file's dictionary (a field with no name is its number, "3"); values
-- go through the dictionary's conversions (D4/ dates as 12/11/2026 ...) unless ?raw=1.  A
-- multivalued field is a JSON array, subvalues an array inside it.  Errors: {"error":"...",
-- "status":"MV_NOT_FOUND"} with the HTTP status that fits (404, 423 locked, 409, 400, 403, 502).
--
-- THE TOKEN.  The gateway signs in to mvmini-server with one token for every HTTP client, so
-- whoever can reach the location can do what that token may.  Put nginx's own access control
-- in front of it (auth_basic, client certificates, allow/deny, a VPN) and give the gateway
-- the narrowest token that will do, or read_only = true.  Each request takes a pooled
-- connection and gives it back clean: no lock or transaction outlives a request.
--
-- OPTIONS: where, token or token_file (read once per worker; a relative path is under nginx's
-- prefix, nginx -p), prefix ("/mv"), read_only (GET only), call (false:
-- no /_call), raw (no conversions, ever), timeout (seconds, 5), pool_size (32),
-- idle_ms (60000), dict_ttl (seconds a dictionary is cached, 5), max_limit (ids a page, 5000).

local mvmini = require "mvmini"
local M = {}

local json_string, extract, FM, VM, SVM = mvmini.json_string, mvmini.extract, mvmini.FM, mvmini.VM, mvmini.SVM

local HTTP = {
    [mvmini.MV_NOT_FOUND] = 404, [mvmini.MV_NO_FILE] = 404, [mvmini.MV_NO_EXTENSION] = 404, [mvmini.MV_NO_INDEX] = 404,
    [mvmini.MV_LOCKED] = 423, [mvmini.MV_DENIED] = 403, [mvmini.MV_CHANGED] = 409, [mvmini.MV_FILE_EXISTS] = 409,
    [mvmini.MV_BAD_NAME] = 400, [mvmini.MV_BAD_ARGUMENT] = 400, [mvmini.MV_BAD_CONVERSION] = 400,
    [mvmini.MV_BAD_UTF8] = 400, [mvmini.MV_TOO_LARGE] = 413, [mvmini.MV_REFUSED] = 422,
    [mvmini.MV_NETWORK] = 502, [mvmini.MV_NOT_OPEN] = 502,
}

local tokens, dicts = {}, {}

local function token_of(conf)
    if conf.token then return conf.token end
    local t = tokens[conf.token_file]
    if t then return t end
    local path = conf.token_file or ""
    if path ~= "" and path:sub(1, 1) ~= "/" then       -- relative: under nginx's prefix (-p)
        path = ngx.config.prefix():gsub("/*$", "/") .. path
    end
    local f, err = io.open(path, "rb")
    if not f then return nil, "cannot read the token file: " .. tostring(err) end
    t = (f:read("*l") or ""):gsub("[%s]+$", "")
    f:close()
    tokens[conf.token_file] = t
    return t
end

local function send(status, body)
    ngx.status = status
    ngx.header["Content-Type"] = "application/json; charset=utf-8"
    ngx.header["Cache-Control"] = "no-store"
    ngx.print(body, "\n")
end

local function fail(msg, st)
    st = st or mvmini.MV_BAD_ARGUMENT
    local name = st >= mvmini.MV_USER and tostring(st) or mvmini.status_name(st)
    send(HTTP[st] or (st >= mvmini.MV_USER and 422) or 500,
        '{"error":' .. json_string(msg or mvmini.status_text(st)) .. ',"status":' .. json_string(name) .. "}")
end

-- the dictionary: names <-> field numbers and conversions (cached a few seconds per worker)
local function dictionary(db, conf, file)
    local key = conf.where .. "\0" .. file
    local c = dicts[key]
    local now = ngx.now()
    if c and c.until_ > now then return c end
    local d, msg, st = db:get_dictionary(file)
    if not d then return nil, msg, st end
    c = { by_field = {}, by_name = {}, until_ = now + (conf.dict_ttl or 5) }
    for _, e in ipairs(d) do
        if not c.by_field[e.field] then c.by_field[e.field] = e end
        c.by_name[mvmini.upper(e.name)] = e
    end
    dicts[key] = c
    return c
end

local function field_json(v)
    -- like mvrec.json_field, but a value that is a single string stays a string
    return mvmini.json_field(v)
end

local function record_json(id, rec, dict, raw)
    local out = { '{"_id":' .. json_string(id) }
    for f, v in ipairs(mvmini.fields(rec)) do
        if v ~= "" then
            local e = dict.by_field[f]
            if e and not raw and e.oconv ~= "" then v = mvmini.oconv(v, e.oconv) or v end
            out[#out + 1] = json_string(e and e.name or tostring(f)) .. ":" .. field_json(v)
        end
    end
    return table.concat(out, ",") .. "}"
end

-- {"NAME": value, "3": value} -> { [field] = text }, or nil, message, status
local function fields_from(obj, dict, raw)
    if type(obj) ~= "table" or obj[1] ~= nil then return nil, "the body is a JSON object of fields" end
    local out = {}
    for k, v in pairs(obj) do
        if k ~= "_id" then
            local f, e = tonumber(k), dict.by_name[mvmini.upper(k)]
            if e then f = e.field end
            if not f or f < 1 or f % 1 ~= 0 then return nil, "no field " .. k .. " in the dictionary" end
            local text = mvmini.json_to_field(v)
            if e and not raw and e.iconv ~= "" then
                local conv, msg = mvmini.iconv(text, e.iconv)
                if not conv then return nil, k .. ": " .. msg, mvmini.MV_BAD_CONVERSION end
                text = conv
            end
            out[f] = text
        end
    end
    return out
end

local function body_text()
    ngx.req.read_body()
    local b = ngx.req.get_body_data()
    if not b then
        local path = ngx.req.get_body_file()
        if path then
            local f = io.open(path, "rb")
            if f then b = f:read("*a"); f:close() end
        end
    end
    return b or ""
end

local function path_parts(prefix)
    local uri = ngx.var.request_uri:gsub("%?.*$", "")
    if uri:sub(1, #prefix) ~= prefix then return nil end
    local parts = {}
    for seg in uri:sub(#prefix + 1):gmatch("[^/]+") do parts[#parts + 1] = ngx.unescape_uri(seg) end
    return parts
end

local function run(db, conf)
    local method = ngx.req.get_method()
    local parts = path_parts(conf.prefix or "/mv")
    if not parts then return fail("not under " .. tostring(conf.prefix), mvmini.MV_NOT_FOUND) end
    local args = ngx.req.get_uri_args()
    local raw = conf.raw or args.raw == "1"
    if conf.read_only and method ~= "GET" and method ~= "HEAD" then
        return fail("this gateway is read-only", mvmini.MV_DENIED)
    end
    local file, id = parts[1], parts[2]
    if #parts > 2 then return fail("the path is /FILE or /FILE/ID", mvmini.MV_NOT_FOUND) end

    if file == "_call" then
        if conf.call == false then return fail("extension calls are off", mvmini.MV_DENIED) end
        if method ~= "POST" or not id then return fail("POST /_call/COMMAND", mvmini.MV_BAD_ARGUMENT) end
        local text = body_text()
        local a = text
        local first = text:match("^%s*(.)")
        if first == "[" or first == '"' then
            local v, msg = mvmini.json_decode(text)
            if v == nil then return fail(msg) end
            if type(v) == "table" then
                local t = {}
                for i, x in ipairs(v) do t[i] = mvmini.json_to_field(x) end
                a = table.concat(t, FM)
            else
                a = tostring(v)
            end
        end
        local r, msg, st = db:call(id, a)
        if not r then return fail(msg, st) end
        return send(200, '{"result":' .. field_json(r) .. "}")
    end

    if not file then
        if method ~= "GET" then return fail("GET / lists the files", mvmini.MV_BAD_ARGUMENT) end
        local files, msg, st = db:list_files()
        if not files then return fail(msg, st) end
        return send(200, '{"files":' .. mvmini.json_array(files) .. "}")
    end

    local dict, dmsg, dst = dictionary(db, conf, file)
    if not dict then return fail(dmsg, dst) end

    if not id then
        if method ~= "GET" then return fail("GET /FILE lists its ids; a record is /FILE/ID", mvmini.MV_BAD_ARGUMENT) end
        if args.field then
            local f = tonumber(args.field)
            local e = dict.by_name[mvmini.upper(args.field)]
            local value = args.value or ""
            if e then
                f = e.field
                if not raw and e.iconv ~= "" then
                    local conv, msg = mvmini.iconv(value, e.iconv)
                    if not conv then return fail(msg, mvmini.MV_BAD_CONVERSION) end
                    value = conv
                end
            end
            if not f then return fail("no field " .. args.field .. " in the dictionary", mvmini.MV_BAD_ARGUMENT) end
            local ids, msg, st = db:find(file, f, value)
            if not ids then
                if st == mvmini.MV_NOT_FOUND then ids = {} else return fail(msg, st) end
            end
            return send(200, '{"ids":' .. mvmini.json_array(ids) .. "}")
        end
        local limit = math.min(tonumber(args.limit) or 500, conf.max_limit or 5000)
        if limit < 1 then limit = 1 end
        local ids, msg, st = db:select_page(file, args.after or "", limit)
        if not ids then return fail(msg, st) end
        local nxt = #ids == limit and json_string(ids[#ids]) or "null"
        return send(200, '{"ids":' .. mvmini.json_array(ids) .. ',"next":' .. nxt .. "}")
    end

    if method == "GET" or method == "HEAD" then
        local rec, msg, st = db:read(file, id)
        if not rec then return fail(msg, st) end
        return send(200, record_json(id, rec, dict, raw))
    elseif method == "DELETE" then
        local ok, msg, st = db:delete(file, id)
        if not ok then return fail(msg, st) end
        return send(200, '{"deleted":' .. json_string(id) .. "}")
    elseif method == "PUT" or method == "PATCH" then
        local obj, jmsg = mvmini.json_decode(body_text())
        if obj == nil then return fail(jmsg or "an empty body") end
        local flds, fmsg, fst = fields_from(obj, dict, raw)
        if not flds then return fail(fmsg, fst) end
        local rec = ""
        if method == "PATCH" then
            local cur, msg, st = db:read_u(file, id, 2000)
            if not cur then
                if st ~= mvmini.MV_NOT_FOUND then return fail(msg, st) end
                cur = ""
            end
            rec = cur
        end
        for f, text in pairs(flds) do rec = mvmini.replace(rec, f, 0, 0, text) end
        rec = rec:gsub(FM .. "+$", "")
        local ok, msg, st = db:write(file, id, rec)
        if not ok then return fail(msg, st) end
        return send(200, record_json(id, rec, dict, raw))
    end
    return fail("method " .. method .. " is not used here", mvmini.MV_BAD_ARGUMENT)
end

--- Answers one request (see the top of this file).
function M.handle(conf)
    local token, terr = token_of(conf)
    if not token then return fail(terr, mvmini.MV_DENIED) end
    local db, msg, st = mvmini.connect(conf.where or "127.0.0.1:7171",
        { token = token, timeout = conf.timeout or 5, transport = "ngx" })
    if not db then return fail(msg, st) end
    local ok, err = pcall(run, db, conf)
    if not ok then
        ngx.log(ngx.ERR, "mvmini_http: ", err)
        db:close()
        return fail("the gateway failed: " .. tostring(err), mvmini.MV_EXTENSION_FAILED)
    end
    db:keepalive(conf.idle_ms or 60000, conf.pool_size or 32)
end

return M
