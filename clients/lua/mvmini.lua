-- mvmini -- a Lua client for mvmini-server (Lua 5.1 / LuaJIT to 5.4).
--
--   local mvmini = require "mvmini"
--   local db = assert(mvmini.connect("127.0.0.1:7171", { token = "..." }))
--   assert(db:create_file("CUSTOMERS"))           -- or check: ok, msg, status
--   assert(db:write("CUSTOMERS", "1", mvmini.join{ "Ann Lee", "Paris" }))
--   local rec = assert(db:read("CUSTOMERS", "1"))
--   print(mvmini.extract(rec, 2))                 --> Paris
--   db:close()
--
-- WHERE is "HOST:PORT", "tls:HOST:PORT" or "unix:/PATH", as the MV Mini tools take it.
--
-- Every call returns its result (true when it has none) or, when it fails, nil, a message and
-- the MV_ status number -- the Lua way (wrap a call in assert() to raise instead):
--
--   local rec, msg, st = db:read("CUSTOMERS", "9")
--   if not rec and st == mvmini.MV_NOT_FOUND then ... end
--
-- It speaks the wire protocol of book appendix A.  Where it runs:
--   * plain Lua: LuaSocket, and LuaSec for tls: (Debian: lua-socket, lua-sec)
--   * nginx (lua-nginx-module / OpenResty): ngx.socket.tcp, found by itself; db:keepalive()
--     returns the connection to nginx's pool instead of closing it
--   * inside mvmini-server, as a Lua script: mvmini.session() is the calling session, with no
--     network between (see the book, chapter 13)
-- The record functions (extract, replace, oconv ...) are mvrec's, and are here too.

local R = require "mvrec"

local M = {}
for k, v in pairs(R) do M[k] = v end
M.CLIENT_VERSION = "0.3.2"     -- the MV Mini release it follows
M.PROTOCOL = 2                 -- the wire protocol it speaks
M.MIN_PROTOCOL = 1             -- the oldest server protocol it works with
M.MAX_FRAME = 300 * 1024 * 1024

local FM, VM = R.FM, R.VM
local sub, byte, char, format, concat, floor = string.sub, string.byte, string.char, string.format, table.concat, math.floor

-- ------------------------------------------------------------------ statuses

local STATUS_NAMES = {
    "MV_OK", "MV_NOT_FOUND", "MV_LOCKED", "MV_NOT_LOCKED", "MV_NO_FILE", "MV_FILE_EXISTS",
    "MV_BAD_NAME", "MV_BAD_UTF8", "MV_NO_INDEX", "MV_INDEX_EXISTS", "MV_NOT_OPEN",
    "MV_ALREADY_OPEN", "MV_IN_USE", "MV_IO", "MV_CORRUPT", "MV_PROTOCOL", "MV_NETWORK",
    "MV_DENIED", "MV_BAD_ARGUMENT", "MV_BAD_CONVERSION", "MV_NO_EXTENSION",
    "MV_EXTENSION_FAILED", "MV_CHANGED", "MV_TOO_LARGE", "MV_FULL", "MV_NO_TRANSACTION",
    "MV_IN_TRANSACTION", "MV_REFUSED", "MV_VERSION",
}
for i, name in ipairs(STATUS_NAMES) do M[name] = i - 1 end
M.MV_USER = 1000                -- an extension's own statuses start here
M.MV_SYNC_DEFAULT, M.MV_SYNC_ON, M.MV_SYNC_OFF = 0, 1, 2

local STATUS_TEXT = {
    [0] = "ok", "not found", "locked by another session", "not locked by this session",
    "no such file", "file already exists", "name not allowed", "not valid UTF-8",
    "no index on that field", "index already exists", "database not open",
    "database already open", "database in use by another program", "input/output error",
    "data file damaged", "protocol error", "network error", "access denied", "bad argument",
    "bad conversion", "no such extension command", "extension command failed",
    "record changed since it was read", "too large", "file full", "no transaction",
    "in a transaction", "refused by a hook", "version mismatch",
}

--- A status number in words.
function M.status_text(st)
    if STATUS_TEXT[st] then return STATUS_TEXT[st] end
    if st >= M.MV_USER then return "extension status " .. st end
    return "unknown status " .. st
end

--- The MV_ name of a status number ("MV_NOT_FOUND"), or "" for an extension's own.
function M.status_name(st) return STATUS_NAMES[st + 1] or "" end

-- the command numbers, in the server's order (the CMD_ constants in mvmini/mvmini.pas)
local CMD = {}
for i, name in ipairs {
    "HELLO", "CREATEFILE", "DELETEFILE", "LISTFILES", "COMPACT", "READ", "READU", "WRITE", "WRITEU",
    "DELETE", "EXISTS", "READV", "WRITEV", "SELECT", "COUNT", "NEXTID", "LOCK", "UNLOCK", "UNLOCKALL",
    "CREATEINDEX", "DELETEINDEX", "LISTINDEXES", "FIND", "DEFINEFIELD", "REMOVEFIELD", "GETFIELD",
    "LISTFIELDS", "CALL", "LISTEXT", "PING", "READMANY", "WRITEMANY", "READSTAMP", "WRITEIF",
    "SELECTPAGE", "FINDRANGE", "FINDPREFIX", "BEGIN", "COMMIT", "ROLLBACK", "INTXN", "LOCKSHARED",
    "LOCKFILE", "UNLOCKFILE", "WATCH", "UNWATCH", "WAITCHANGE", "STATS", "SETFILESYNC", "SETLIMITS",
    "FILEINFO", "NEXTSEQ", "SETSEQ", "GETDICT", "BACKUP", "SETAUDIT", "GETAUDIT", "FINDCOUNT",
} do CMD[name] = i end
M.CMD = CMD

-- ------------------------------------------------------------------ frames

local function u32(n)          -- little-endian, without string.pack (LuaJIT has none)
    return char(n % 256, floor(n / 256) % 256, floor(n / 65536) % 256, floor(n / 16777216) % 256)
end
local function rd32(s, p)      -- the number at byte p (signed)
    local a, b, c, d = byte(s, p, p + 3)
    local n = a + b * 256 + c * 65536 + d * 16777216
    if n >= 2147483648 then n = n - 4294967296 end
    return n
end

local function pack_list(items)
    local t = {}
    for i = 1, #items do
        local s = tostring(items[i])
        t[#t + 1] = u32(#s)
        t[#t + 1] = s
    end
    return concat(t)
end
M.pack_list = pack_list

local function unpack_list(s)
    local items, p = {}, 1
    while p <= #s do
        if p + 3 > #s then return nil end
        local n = rd32(s, p)
        p = p + 4
        if n < 0 or p + n - 1 > #s then return nil end
        items[#items + 1] = sub(s, p, p + n - 1)
        p = p + n
    end
    return items
end
M.unpack_list = unpack_list

local function encode_frame(parts)
    local t = { u32(#parts) }
    for i = 1, #parts do
        t[#t + 1] = u32(#parts[i])
        t[#t + 1] = parts[i]
    end
    local body = concat(t)
    return u32(#body) .. body
end

local function decode_body(body)
    if #body < 4 then return nil end
    local count, out, p = rd32(body, 1), {}, 5
    for _ = 1, count do
        if p + 3 > #body then return nil end
        local n = rd32(body, p)
        p = p + 4
        if n < 0 or p + n - 1 > #body then return nil end
        out[#out + 1] = sub(body, p, p + n - 1)
        p = p + n
    end
    return out
end

local function arg(a)
    if a == true then return "1" end
    if a == false then return "0" end
    if type(a) == "number" then return format("%d", a) end
    return tostring(a)
end

-- ------------------------------------------------------------------ transports
--
-- A transport has connect(host, port | path), send(s), receive(n), timeout(ms or nil), close(),
-- and maybe tls(server_name, ca_file) and keepalive(ms, size).

local function ngx_transport()
    local sock = ngx.socket.tcp()
    local t = {}
    function t.connect(host, port, opts)
        sock:settimeout(floor((opts.timeout or 5) * 1000))
        if port then return sock:connect(host, port, { pool = opts.pool }) end
        return sock:connect("unix:" .. host, { pool = opts.pool })   -- ngx wants the unix: prefix
    end
    function t.reused() return (sock:getreusedtimes() or 0) > 0 end
    function t.tls(name)
        -- trusted roots: nginx's lua_ssl_trusted_certificate (ca_file cannot be given per call)
        local ok, err = sock:sslhandshake(nil, name, true)
        if not ok then return nil, err end
        return true
    end
    function t.send(s) return sock:send(s) end
    function t.receive(n) return sock:receive(n) end
    function t.timeout(ms) sock:settimeout(ms or 86400000) end
    function t.close() sock:close() end
    function t.keepalive(ms, size) return sock:setkeepalive(ms, size) end
    return t
end

-- does the certificate name host?  (LuaSec checks the chain, not the name)
local function cert_names(cert, host)
    local function match(pat, h)
        pat, h = R.lower(pat), R.lower(h)
        if pat == h then return true end
        if sub(pat, 1, 2) == "*." then       -- one label, the leftmost
            local dot = string.find(h, ".", 1, true)
            return dot ~= nil and dot > 1 and sub(h, dot + 1) == sub(pat, 3)
        end
        return false
    end
    local ext = cert:extensions()
    local san = ext and ext["2.5.29.17"]
    if san then
        for _, n in ipairs(san.dNSName or {}) do if match(n, host) then return true end end
        for _, ip in ipairs(san.iPAddress or {}) do if ip == host then return true end end
        return false
    end
    for _, e in ipairs(cert:subject()) do
        if e.short_name == "CN" and match(e.value, host) then return true end
    end
    return false
end

local function luasocket_transport()
    local socket = require "socket"
    local sock
    local t = {}
    function t.connect(host, port, opts)
        if port then
            sock = socket.tcp()
            sock:settimeout(opts.timeout or 5)
            local ok, err = sock:connect(host, port)
            if not ok then return nil, err end
            sock:setoption("tcp-nodelay", true)
            sock:setoption("keepalive", true)
        else
            local unix = require "socket.unix"
            sock = unix.stream and unix.stream() or unix()
            sock:settimeout(opts.timeout or 5)
            local ok, err = sock:connect(host)
            if not ok then return nil, err end
        end
        return true
    end
    function t.reused() return false end
    function t.tls(name, ca_file)
        local ok, ssl = pcall(require, "ssl")
        if not ok then return nil, "TLS needs LuaSec (Debian: lua-sec)" end
        local params = { mode = "client", protocol = "any", options = { "all", "no_sslv3", "no_tlsv1", "no_tlsv1_1" },
                         verify = "peer", capath = "/etc/ssl/certs", cafile = ca_file }
        local conn, err = ssl.wrap(sock, params)
        if not conn then return nil, err end
        conn:sni(name)
        local done, herr = conn:dohandshake()
        if not done then return nil, herr end
        if not cert_names(conn:getpeercertificate(), name) then
            conn:close()
            return nil, "the server's certificate does not name " .. name
        end
        sock = conn
        return true
    end
    function t.send(s)
        local i = 1
        while i <= #s do
            local n, err, last = sock:send(s, i)
            if not n then
                if err ~= "timeout" or not last then return nil, err end
                n = last
            end
            i = n + 1
        end
        return #s
    end
    function t.receive(n) return sock:receive(n) end
    function t.timeout(ms) sock:settimeout(ms and ms / 1000 or nil) end
    function t.close() if sock then sock:close() end end
    return t
end

-- ------------------------------------------------------------------ Database

local Database = {}
Database.__index = Database
M.Database = Database

local function fail(st, msg) return nil, msg ~= "" and msg or M.status_text(st), st end

--- A command, whatever it answers: status, message, results (a list of strings).
function Database:_call(cmd, ...)
    local n = select("#", ...)
    local parts = { tostring(cmd) }
    for i = 1, n do parts[i + 1] = arg((select(i, ...))) end
    if self._direct then return self._direct(cmd, parts) end
    local t = self._t
    if not t then return M.MV_NOT_OPEN, "not connected", {} end
    local frame = encode_frame(parts)
    if #frame - 4 > M.MAX_FRAME then
        return M.MV_TOO_LARGE, "the request is larger than the service takes at once (300 MB): send less at a time", {}
    end
    local ok, err = t.send(frame)
    local head = ok and t.receive(4)
    local total = head and rd32(head, 1)
    local body = total and total >= 4 and total <= M.MAX_FRAME and t.receive(total)
    local reply = body and decode_body(body)
    if not reply then
        self:_drop()
        return M.MV_NETWORK, "the connection to mvmini-server was lost" .. (err and (": " .. err) or ""), {}
    end
    if #reply < 2 then return M.MV_PROTOCOL, "short reply from mvmini-server", {} end
    local res = {}
    for i = 3, #reply do res[#res + 1] = reply[i] end
    return tonumber(reply[1]) or M.MV_PROTOCOL, reply[2], res
end

-- a command that must answer MV_OK: true or its first result; nil, message, status otherwise
function Database:_run(cmd, ...)
    local st, msg, res = self:_call(cmd, ...)
    if st ~= M.MV_OK then return fail(st, msg) end
    return res
end
function Database:_ok(cmd, ...)
    local st, msg = self:_call(cmd, ...)
    if st ~= M.MV_OK then return fail(st, msg) end
    return true
end
function Database:_first(cmd, ...)
    local st, msg, res = self:_call(cmd, ...)
    if st ~= M.MV_OK then return fail(st, msg) end
    return res[1] or ""
end
local function ids(s) return R.fields(s) end
function Database:_ids(cmd, ...)
    local s, msg, st = self:_first(cmd, ...)
    if not s then return nil, msg, st end
    return ids(s)
end

function Database:_drop()
    if self._t then pcall(self._t.close) end
    self._t = nil
end

-- a call that waits on the server: the socket must wait as long
function Database:_waiting(ms, cmd, ...)
    if self._t and self._ngx then self._t.timeout(floor((self._opts.timeout or 5) * 1000) + (tonumber(ms) or 0)) end
    local st, msg, res = self:_call(cmd, ...)
    if self._t and self._ngx then self._t.timeout(floor((self._opts.timeout or 5) * 1000)) end
    return st, msg, res
end

-- ---- connecting

local function parse_where(where)
    if R.lower(sub(where, 1, 5)) == "unix:" then return "unix", sub(where, 6) end
    local tls = R.lower(sub(where, 1, 4)) == "tls:"
    local hp = tls and sub(where, 5) or where
    local host, port = string.match(hp, "^(.*):(%d+)$")
    if not host or host == "" then return nil end
    host = string.match(host, "^%[(.*)%]$") or host
    return tls and "tls" or "tcp", host, tonumber(port)
end

--- A connected Database, or nil, message, status.
---   where   "HOST:PORT", "tls:HOST:PORT" or "unix:/PATH"
---   opts    token, ca_file (TLS: extra trusted roots, PEM), server_name (TLS: the name the
---           certificate must have; default the host), timeout (seconds, default 5),
---           transport ("luasocket" or "ngx"; default ngx inside nginx), pool (nginx)
function M.connect(where, opts)
    opts = opts or {}
    local kind, host, port = parse_where(where)
    if not kind then
        return fail(M.MV_BAD_ARGUMENT, "expected HOST:PORT, tls:HOST:PORT or unix:PATH, not " .. tostring(where))
    end
    if port and (port < 1 or port > 65535) then return fail(M.MV_BAD_ARGUMENT, "bad port " .. port) end
    local use_ngx = opts.transport == "ngx" or (opts.transport == nil and type(ngx) == "table" and ngx.socket ~= nil)
    local db = setmetatable({ _opts = opts, _where = where, _ngx = use_ngx, _watched = {} }, Database)
    local t = use_ngx and ngx_transport() or luasocket_transport()
    if use_ngx and not opts.pool then
        -- one pool per server and token: a pooled session is already signed in as this token
        opts.pool = "mvmini:" .. where .. ":" .. (ngx.md5 and ngx.md5(opts.token or "") or "")
    end
    local ok, err = t.connect(host, kind ~= "unix" and port or nil, opts)
    if not ok then return fail(M.MV_NETWORK, "cannot reach mvmini-server at " .. where .. ": " .. tostring(err)) end
    db._t = t
    if t.reused() then return db end                 -- nginx's pool: HELLO was done before
    if kind == "tls" then
        ok, err = t.tls(opts.server_name or host, opts.ca_file)
        if not ok then
            db:_drop()
            return fail(M.MV_NETWORK, "TLS: " .. tostring(err))
        end
    end
    if not use_ngx then t.timeout(nil) end           -- waits (read_u, wait_change) take as long as asked
    local res, msg, st = db:_run(CMD.HELLO, opts.token or "", format("p%d %s", M.PROTOCOL, M.CLIENT_VERSION))
    if not res then
        db:_drop()
        return nil, msg, st
    end
    db.server_version = res[1] or "0.2.0"
    db.server_protocol = tonumber(res[2] or "1") or 1
    if db.server_protocol < M.MIN_PROTOCOL then
        db:_drop()
        return fail(M.MV_VERSION, format("mvmini-server %s speaks protocol %d; this client needs %d or later",
            db.server_version, db.server_protocol, M.MIN_PROTOCOL))
    end
    return db
end

--- On Windows, the token saved for the server at where in %APPDATA%\MV Mini\tokens (by a server
--- started on this computer, or by mvtoken.exe); nil when there is none, and on Linux.
function M.saved_token(where)
    local dir = os.getenv("APPDATA")
    if package.config:sub(1, 1) ~= "\\" or not dir then return nil end
    local function key(w)
        w = w:lower()
        local tls, host, port = "", w:match("^(.*)(:[^:]*)$")
        if not host then return w end
        if host:sub(1, 4) == "tls:" then tls, host = "tls:", host:sub(5) end
        if host == "localhost" or host == "[::1]" or host == "::1" then host = "127.0.0.1" end
        return tls .. host .. port
    end
    local f = io.open(dir .. "\\MV Mini\\tokens", "r")
    if not f then return nil end
    local found
    for line in f:lines() do
        local at, token = line:match("^([^#%s]%S*) +(.-)%s*$")
        if at and token ~= "" and key(at) == key(where) then found = token break end
    end
    f:close()
    return found
end

--- connect, the way the MV Mini tools do: where, else $MVMINI_WHERE, else 127.0.0.1:7171;
--- the token from $MVMINI_TOKEN (on Windows, else saved_token); TLS roots from $MVMINI_TLS_CA.
function M.connect_env(where, opts)
    opts = opts or {}
    where = where or os.getenv("MVMINI_WHERE") or "127.0.0.1:7171"
    if where == "" then where = "127.0.0.1:7171" end
    opts.token = opts.token or os.getenv("MVMINI_TOKEN") or M.saved_token(where) or ""
    local ca = os.getenv("MVMINI_TLS_CA")
    if opts.ca_file == nil and ca and ca ~= "" then opts.ca_file = ca end
    return M.connect(where, opts)
end

--- A Database whose commands go to call(cmd, parts) -> status, message, results, with no
--- network between: how mvmini-server gives a Lua script its session (mvmini.session()).
function M.direct(call)
    return setmetatable({ _direct = call, _watched = {} }, Database)
end

--- Connect again, as connect was given (after a server restart, say): a new session, so the
--- old one's locks and transaction are gone.
function Database:reconnect()
    if not self._where then return fail(M.MV_NOT_OPEN, "reconnect needs an earlier connect") end
    self:_drop()
    local db, msg, st = M.connect(self._where, self._opts)
    if not db then return nil, msg, st end
    self._t, self.server_version, self.server_protocol = db._t, db.server_version, db.server_protocol
    self._dirty, self._in_txn, self._watched = false, false, {}
    return true
end

--- Ends the session: the server releases its locks and rolls back its transaction.
function Database:close()
    self:_drop()
    return true
end

function Database:is_open() return self._t ~= nil or self._direct ~= nil end

--- nginx: put the connection back in nginx's pool for the next request, after undoing what
--- this request left -- its locks, transaction and watches -- so the next one starts clean.
--- Outside nginx it closes.
function Database:keepalive(idle_ms, pool_size)
    local t = self._t
    if not t then return nil, "not connected", M.MV_NOT_OPEN end
    if not t.keepalive then return self:close() end
    if self._dirty then
        if self._in_txn then self:rollback() end
        for f in pairs(self._watched) do self:unwatch(f) end
        local ok = self:unlock_all()
        if not ok or not self._t then return self:close() end
    end
    self._t = nil
    return t.keepalive(idle_ms or 60000, pool_size or 32)
end

-- ---- files

function Database:ping() return self:_ok(CMD.PING) end
function Database:create_file(file) return self:_ok(CMD.CREATEFILE, file) end
function Database:delete_file(file) return self:_ok(CMD.DELETEFILE, file) end      -- admin
function Database:list_files() return self:_ids(CMD.LISTFILES) end
function Database:compact(file) return self:_ok(CMD.COMPACT, file) end
function Database:set_file_sync(file, mode) return self:_ok(CMD.SETFILESYNC, file, mode) end
function Database:set_limits(file, max_bytes, max_records) return self:_ok(CMD.SETLIMITS, file, max_bytes, max_records) end
--- 1 records  2 bytes on disk  3 live bytes  4 sync mode  5 6 limits  7 indexed fields  8 their conversions
function Database:file_info(file) return self:_first(CMD.FILEINFO, file) end

-- ---- records

--- The record; nil, message, MV_NOT_FOUND when there is none.
function Database:read(file, id) return self:_first(CMD.READ, file, id) end

--- Read and lock for update.  MV_NOT_FOUND leaves the record locked (as the server does): write it
--- or unlock it.  Waits up to wait_ms for another session's lock, then MV_LOCKED.
function Database:read_u(file, id, wait_ms)
    self._dirty = true
    local st, msg, res = self:_waiting(wait_ms, CMD.READU, file, id, wait_ms or 0)
    if st ~= M.MV_OK then return fail(st, msg) end
    return res[1] or ""
end

--- Write the record, and release this session's lock on it.
function Database:write(file, id, rec) return self:_ok(CMD.WRITE, file, id, rec) end
--- Write and keep the lock.
function Database:write_u(file, id, rec)
    self._dirty = true
    return self:_ok(CMD.WRITEU, file, id, rec)
end
function Database:delete(file, id) return self:_ok(CMD.DELETE, file, id) end

--- true or false (nil, message, status on an error).
function Database:exists(file, id)
    local st, msg = self:_call(CMD.EXISTS, file, id)
    if st == M.MV_OK then return true end
    if st == M.MV_NOT_FOUND then return false end
    return fail(st, msg)
end

function Database:read_v(file, id, field) return self:_first(CMD.READV, file, id, field) end
function Database:write_v(file, id, field, value) return self:_ok(CMD.WRITEV, file, id, field, value) end

--- The records of ids (a list), in order: false for each one that is not there.
function Database:read_many(file, idlist)
    local st, msg, res = self:_call(CMD.READMANY, file, pack_list(idlist))
    if st ~= M.MV_OK and st ~= M.MV_NOT_FOUND then return fail(st, msg) end
    if #res ~= 2 then return fail(M.MV_PROTOCOL, "ReadMany answered " .. #res .. " parts") end
    local recs, found = unpack_list(res[1]), res[2]
    if not recs then return fail(M.MV_PROTOCOL, "a packed list is cut short") end
    local out = {}
    for i = 1, #idlist do
        out[i] = sub(found, i, i) == "1" and recs[i] or false
    end
    return out
end

--- Write many records, all or none: items is { id = rec, ... } or { { id, rec }, ... }.
function Database:write_many(file, items)
    local idl, recs = {}, {}
    if items[1] ~= nil then
        for i, p in ipairs(items) do idl[i], recs[i] = p[1], p[2] end
    else
        for id, rec in pairs(items) do idl[#idl + 1], recs[#recs + 1] = id, rec end
    end
    return self:_ok(CMD.WRITEMANY, file, pack_list(idl), pack_list(recs))
end

--- record, stamp -- the stamp for write_if.
function Database:read_stamp(file, id)
    local res, msg, st = self:_run(CMD.READSTAMP, file, id)
    if not res then return nil, msg, st end
    return res[1] or "", res[2] or "0"
end
--- Write only if the record is as read_stamp found it; MV_CHANGED otherwise.
function Database:write_if(file, id, rec, stamp) return self:_ok(CMD.WRITEIF, file, id, rec, stamp) end

--- Every id in the file (a list), in id order.
function Database:select_all(file) return self:_ids(CMD.SELECT, file) end
--- Up to n ids after the id after ("" from the start).
function Database:select_page(file, after, n) return self:_ids(CMD.SELECTPAGE, file, after or "", n or 500) end

--- for id in db:iter_ids(file) do ... end -- a page at a time (an error ends it quietly;
--- check db:count() first if that matters).
function Database:iter_ids(file, page)
    page = page or 500
    local buf, i, after, done = {}, 0, "", false
    return function()
        i = i + 1
        if buf[i] == nil and not done then
            buf = self:select_page(file, after, page) or {}
            i = 1
            if #buf < page then done = true end
            if #buf > 0 then after = buf[#buf] end
        end
        return buf[i]
    end
end

function Database:count(file)
    local s, msg, st = self:_first(CMD.COUNT, file)
    if not s then return nil, msg, st end
    return tonumber(s) or 0
end
function Database:next_id(file) return self:_first(CMD.NEXTID, file) end
function Database:next_seq(name) return self:_first(CMD.NEXTSEQ, name) end
function Database:set_seq(name, value) return self:_ok(CMD.SETSEQ, name, value) end

-- ---- locks

function Database:lock(file, id, wait_ms)
    self._dirty = true
    local st, msg = self:_waiting(wait_ms, CMD.LOCK, file, id, wait_ms or 0)
    if st ~= M.MV_OK then return fail(st, msg) end
    return true
end
function Database:lock_shared(file, id, wait_ms)
    self._dirty = true
    local st, msg = self:_waiting(wait_ms, CMD.LOCKSHARED, file, id, wait_ms or 0)
    if st ~= M.MV_OK then return fail(st, msg) end
    return true
end
function Database:unlock(file, id) return self:_ok(CMD.UNLOCK, file, id) end
function Database:lock_file(file, wait_ms)
    self._dirty = true
    local st, msg = self:_waiting(wait_ms, CMD.LOCKFILE, file, wait_ms or 0)
    if st ~= M.MV_OK then return fail(st, msg) end
    return true
end
function Database:unlock_file(file) return self:_ok(CMD.UNLOCKFILE, file) end
function Database:unlock_all() return self:_ok(CMD.UNLOCKALL) end

-- ---- transactions

function Database:begin_transaction()
    self._dirty, self._in_txn = true, true
    return self:_ok(CMD.BEGIN)
end
function Database:commit()
    self._in_txn = false
    return self:_ok(CMD.COMMIT)
end
function Database:rollback()
    self._in_txn = false
    return self:_ok(CMD.ROLLBACK)
end
function Database:in_transaction()
    local st, _, res = self:_call(CMD.INTXN)
    return st == M.MV_OK and res[1] == "1"
end

--- db:transaction(function(db) ... end): commits when fn returns, rolls back when it raises
--- an error or returns nil, message (as a failed call does).  Returns what fn returned, or
--- nil, message, status.
function Database:transaction(fn)
    local ok, msg, st = self:begin_transaction()
    if not ok then return nil, msg, st end
    local res = { pcall(fn, self) }
    if not res[1] then
        self:rollback()
        return fail(M.MV_EXTENSION_FAILED, tostring(res[2]))
    end
    if res[2] == nil and res[3] ~= nil then
        self:rollback()
        return nil, res[3], res[4] or M.MV_BAD_ARGUMENT
    end
    ok, msg, st = self:commit()
    if not ok then return nil, msg, st end
    if res[2] == nil then return true end
    return select(2, (table.unpack or unpack)(res))
end

-- ---- indexes

function Database:create_index(file, field, conv) return self:_ok(CMD.CREATEINDEX, file, field, conv or "") end
function Database:delete_index(file, field) return self:_ok(CMD.DELETEINDEX, file, field) end
--- { { field = 2, conv = "" }, ... }
function Database:list_indexes(file)
    local res, msg, st = self:_run(CMD.LISTINDEXES, file)
    if not res then return nil, msg, st end
    local flds = ids(res[1] or "")
    local convs = R.split(res[2] or "", FM)
    local out = {}
    for i, f in ipairs(flds) do out[i] = { field = tonumber(f), conv = convs[i] or "" } end
    return out
end
--- The ids whose field holds value; nil, message, MV_NOT_FOUND when none do.
function Database:find(file, field, value) return self:_ids(CMD.FIND, file, field, value) end
function Database:find_range(file, field, lo, hi) return self:_ids(CMD.FINDRANGE, file, field, lo, hi) end
function Database:find_prefix(file, field, prefix) return self:_ids(CMD.FINDPREFIX, file, field, prefix) end
--- How many records find, find_range or find_prefix would list (0 when none), without listing them.
function Database:_count(kind, file, field, a, b)
    local s, msg, st = self:_first(CMD.FINDCOUNT, file, field, kind, a, b)
    if not s then return nil, msg, st end
    return tonumber(s) or 0
end
function Database:count_find(file, field, value) return self:_count("V", file, field, value, "") end
function Database:count_range(file, field, lo, hi) return self:_count("R", file, field, lo, hi) end
function Database:count_prefix(file, field, prefix) return self:_count("P", file, field, prefix, "") end

-- ---- the dictionary

function Database:define_field(file, name, field, oconv, iconv, description)
    return self:_ok(CMD.DEFINEFIELD, file, name, field, oconv or "", iconv or "", description or "")
end
function Database:remove_field(file, name) return self:_ok(CMD.REMOVEFIELD, file, name) end
function Database:list_fields(file) return self:_ids(CMD.LISTFIELDS, file) end
--- { field =, oconv =, iconv =, description = }
function Database:get_field(file, name)
    local info, msg, st = self:_first(CMD.GETFIELD, file, name)
    if not info then return nil, msg, st end
    local e = R.extract
    return { name = name, field = tonumber(e(info, 1)) or 0, oconv = e(info, 2), iconv = e(info, 3), description = e(info, 4) }
end
--- Every defined field, in the dictionary's order: { { name =, field =, oconv =, iconv =, description = }, ... }
function Database:get_dictionary(file)
    local res, msg, st = self:_run(CMD.GETDICT, file)
    if not res then return nil, msg, st end
    if #res ~= 5 then return {} end
    local names = R.fields(res[1])
    local cols = {}
    for c = 2, 5 do cols[c - 1] = R.split(res[c], FM) end
    local out = {}
    for i, n in ipairs(names) do
        out[i] = { name = n, field = tonumber(cols[1][i] or "") or 0, oconv = cols[2][i] or "",
                   iconv = cols[3][i] or "", description = cols[4][i] or "" }
    end
    return out
end

-- ---- changes, extensions, operations

function Database:watch(file)
    self._dirty, self._watched[file] = true, true
    return self:_ok(CMD.WATCH, file)
end
function Database:unwatch(file)
    self._watched[file] = nil
    return self:_ok(CMD.UNWATCH, file)
end
--- What other sessions wrote to watched files since the last call: { { file, id, "W" or "D" }, ... }
function Database:wait_change(wait_ms)
    local st, msg, res = self:_waiting(wait_ms, CMD.WAITCHANGE, wait_ms or 0)
    if st ~= M.MV_OK then return fail(st, msg) end
    local out = {}
    for _, c in ipairs(R.fields(res[1] or "")) do
        local p = R.split(c, VM)
        out[#out + 1] = { p[1], p[2] or "", p[3] or "" }
    end
    return out
end
--- An extension command the server has (a compiled-in one, or a Lua script): its result.
function Database:call(command, args) return self:_first(CMD.CALL, command, args or "") end
function Database:list_extensions() return self:_ids(CMD.LISTEXT) end
--- 1 version  2 sessions  3 commands run  4 records locked ... (a dynamic array)
function Database:stats() return self:_first(CMD.STATS) end
function Database:backup(folder) return self:_ok(CMD.BACKUP, folder) end            -- admin
function Database:set_audit(file) return self:_ok(CMD.SETAUDIT, file) end           -- admin
function Database:get_audit() return self:_first(CMD.GETAUDIT) end

-- ---- the dictionary, client side (as TMvDatabase does it, in mvmini/mvmini.pas)

function Database:field_no(file, name)
    local f = self:get_field(file, name)
    return f and f.field or 0
end
--- A field by its dictionary name, through its output conversion (raw = true: as stored).
function Database:read_named(file, id, name, raw)
    local f, msg, st = self:get_field(file, name)
    if not f then return nil, msg, st end
    local v
    v, msg, st = self:read_v(file, id, f.field)
    if not v or raw then return v, msg, st end
    return R.oconv(v, f.oconv)
end
--- Set a field by its dictionary name, through its input conversion.
function Database:write_named(file, id, name, value, raw)
    local f, msg, st = self:get_field(file, name)
    if not f then return nil, msg, st end
    if not raw then
        value, msg, st = R.iconv(value, f.iconv)
        if not value then return nil, msg, st end
    end
    return self:write_v(file, id, f.field, value)
end
function Database:find_named(file, name, value, raw)
    local f, msg, st = self:get_field(file, name)
    if not f then return nil, msg, st end
    if not raw then
        value, msg, st = R.iconv(value, f.iconv)
        if not value then return nil, msg, st end
    end
    return self:find(file, f.field, value)
end
function Database:rename_field(file, old, new)
    local f, msg, st = self:get_field(file, old)
    if not f then return nil, msg, st end
    local same = R.upper(old) == R.upper(new)
    if not same and self:field_no(file, new) ~= 0 then
        return fail(M.MV_BAD_ARGUMENT, format("the dictionary of %s has a field %s already", file, new))
    end
    local ok
    ok, msg, st = self:define_field(file, new, f.field, f.oconv, f.iconv, f.description)
    if not ok or same then return ok, msg, st end
    return self:remove_field(file, old)
end
function Database:set_field_conversions(file, name, oconv, iconv)
    local f, msg, st = self:get_field(file, name)
    if not f then return nil, msg, st end
    return self:define_field(file, name, f.field, oconv, iconv, f.description)
end
function Database:set_field_description(file, name, description)
    local f, msg, st = self:get_field(file, name)
    if not f then return nil, msg, st end
    return self:define_field(file, name, f.field, f.oconv, f.iconv, description)
end
--- Removes every field name of file.  The records are not touched.
function Database:clear_dictionary(file)
    local names, msg, st = self:list_fields(file)
    if not names then return nil, msg, st end
    for _, n in ipairs(names) do
        local ok
        ok, msg, st = self:remove_field(file, n)
        if not ok then return nil, msg, st end
    end
    return true
end
--- The dictionary as text: a line per field, tabs between name, field, oconv, iconv, description.
function Database:export_dictionary(file)
    local d, msg, st = self:get_dictionary(file)
    if not d then return nil, msg, st end
    local t = {}
    for i, e in ipairs(d) do t[i] = format("%s\t%d\t%s\t%s\t%s\n", e.name, e.field, e.oconv, e.iconv, e.description) end
    return concat(t)
end
--- Defines every field the text lists.  Every line is checked first, so a mistake changes
--- nothing; the message names the line.
function Database:import_dictionary(file, text, replace_all)
    local lines = R.split(text, "\n")
    if sub(text, -1) == "\n" then lines[#lines] = nil end
    local ok, msg, st = self:list_fields(file)          -- the file must exist
    if not ok then return nil, msg, st end
    local todo = {}
    for k, ln in ipairs(lines) do
        if sub(ln, -1) == "\r" then ln = sub(ln, 1, -2) end
        local trimmed = string.gsub(ln, "^ +", "")
        if trimmed ~= "" and sub(trimmed, 1, 1) ~= "#" then
            local nm, num = R.part(ln, "\t", 1), R.part(ln, "\t", 2)
            if not R.is_valid_name(nm) then return fail(M.MV_BAD_NAME, format("line %d: bad field name '%s'", k, nm)) end
            -- digits only, 1 to 2147483647: the same in every client
            if not string.find(num, "^%d+$") or tonumber(num) < 1 or tonumber(num) > 2147483647 then
                return fail(M.MV_BAD_ARGUMENT, format("line %d: bad field number '%s'", k, num))
            end
            for _, c in ipairs { R.part(ln, "\t", 3), R.part(ln, "\t", 4) } do
                if not R.is_valid_conversion(c) then
                    return fail(M.MV_BAD_CONVERSION, format("line %d: unknown conversion %s", k, c))
                end
            end
            -- as the engine asks: a line it refused below would leave the dictionary half changed
            local desc = R.part(ln, "\t", 5)
            if not R.utf8_valid(desc) or string.find(desc, R.FM, 1, true) or string.find(desc, R.VM, 1, true) then
                return fail(M.MV_BAD_ARGUMENT,
                    format("line %d: a description is UTF-8 text with no field or value marks", k))
            end
            todo[#todo + 1] = { k, ln }
        end
    end
    if replace_all then
        ok, msg, st = self:clear_dictionary(file)
        if not ok then return nil, msg, st end
    end
    for _, kl in ipairs(todo) do
        local ln = kl[2]
        ok, msg, st = self:define_field(file, R.part(ln, "\t", 1), tonumber(R.part(ln, "\t", 2)),
            R.part(ln, "\t", 3), R.part(ln, "\t", 4), R.part(ln, "\t", 5))
        if not ok then return nil, format("line %d: %s", kl[1], msg), st end
    end
    return true
end
function Database:copy_dictionary(from_file, to_file, replace_all)
    local text, msg, st = self:export_dictionary(from_file)
    if not text then return nil, msg, st end
    return self:import_dictionary(to_file, text, replace_all)
end
--- Every value of a named field with an output conversion that does not convert:
--- { { name, value number, value }, ... }; {} when the record fits the dictionary.
function Database:check_record(file, rec)
    local d, msg, st = self:get_dictionary(file)
    if not d then return nil, msg, st end
    local problems = {}
    for _, e in ipairs(d) do
        if e.oconv ~= "" then
            for v, val in ipairs(R.fields(R.extract(rec, e.field), VM)) do
                for _, one in ipairs(R.split(val, R.SVM)) do
                    if one ~= "" and not R.oconv(one, e.oconv) then problems[#problems + 1] = { e.name, v, one } end
                end
            end
        end
    end
    return problems
end

return M
