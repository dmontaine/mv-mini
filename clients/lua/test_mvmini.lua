-- Tests for the Lua client, against the real mvmini-server (bin/mvmini-server, built with
-- ./build.sh).  Run with each Lua you use:
--     lua5.4 clients/lua/test_mvmini.lua        luajit clients/lua/test_mvmini.lua
-- The TLS tests need openssl to make a throwaway certificate, and are skipped without it.

local HERE = (arg and arg[0] or ""):match("^(.*)/[^/]*$") or "."
package.path = HERE .. "/?.lua;" .. package.path
local mvmini = require "mvmini"
local socket = require "socket"
local FM, VM, SVM = mvmini.FM, mvmini.VM, mvmini.SVM

local SERVER = os.getenv("MVMINI_SERVER") or (HERE .. "/../../bin/mvmini-server")
local TOKEN = "lua-test-token-0123456789"
local passed, failed = 0, 0

local function check(cond, what)
    if cond then passed = passed + 1 else
        failed = failed + 1
        print("FAIL: " .. what .. "  (" .. debug.traceback("", 2):match("\n%s*([^\n]*)") .. ")")
    end
end
local function eq(a, b, what)
    check(a == b, string.format("%s: got %s, want %s", what, tostring(a), tostring(b)))
end
local function sh(cmd) local ok = os.execute(cmd); return ok == true or ok == 0 end

local tmp = os.tmpname()
os.remove(tmp)
assert(sh("mkdir -p " .. tmp))

local function free_port()
    local s = socket.bind("127.0.0.1", 0)
    local _, port = s:getsockname()
    s:close()
    return tonumber(port)
end

local servers = {}
local function start(name, extra, unix)
    local tok = tmp .. "/" .. name .. ".token"
    local f = io.open(tok, "w"); f:write(TOKEN); f:close()
    sh("chmod 600 " .. tok)
    local where, args
    if unix then
        where = "unix:" .. tmp .. "/" .. name .. ".sock"
        args = "--host " .. where
    else
        local port = free_port()
        where = "127.0.0.1:" .. port
        args = "--port " .. port .. " --token-file " .. tok
    end
    local pidf = tmp .. "/" .. name .. ".pid"
    assert(sh(string.format("%s %s/%s %s %s > %s/%s.log 2>&1 & echo $! > %s",
        SERVER, tmp, name, args, extra or "", tmp, name, pidf)))
    for _ = 1, 100 do
        local c
        if unix then
            local u = require "socket.unix"
            c = (u.stream and u.stream() or u())
            if c:connect(where:sub(6)) then c:close(); break end
        else
            c = socket.tcp()
            c:settimeout(0.2)
            if c:connect("127.0.0.1", tonumber(where:match(":(%d+)$"))) then c:close(); break end
        end
        socket.sleep(0.05)
    end
    servers[#servers + 1] = pidf
    return where
end
local function stop_all()
    for _, pidf in ipairs(servers) do sh("kill $(cat " .. pidf .. ") 2>/dev/null") end
    socket.sleep(0.3)
    sh("rm -rf " .. tmp)
end

local ok_main, err_main = pcall(function()
    -- ---------------------------------------------------------------- no server needed
    eq(mvmini.show_marks(mvmini.replace("a", 2, -1, 0, "x")), "a^x", "replace -1")
    eq(mvmini.oconv("21530", "D4/"), "12/11/2026", "oconv D4/")
    eq(mvmini.iconv("1,234.567", "MD2"), "123457", "iconv MD2")
    eq(mvmini.oconv("1234567", "MD2,$"), "$12,345.67", "oconv MD2,$")
    eq(mvmini.iconv("999999999999999999", "MD0"), "999999999999999999", "18 digits kept exactly")
    eq(mvmini.oconv("99999999999999999", "MTS"), "09:46:39", "a long time mod 86400, exactly")
    local r, msg, st = mvmini.oconv("9999999999999999999", "D")
    check(r == nil and st == mvmini.MV_BAD_CONVERSION and msg:find("does not convert"), "a 19-digit day is refused")
    eq(mvmini.oconv("Zürich", "MCU"), "ZüRICH", "MCU on ASCII only")
    eq(mvmini.pad_text("日本語", 2), "日本", "pad_text counts characters")
    eq(mvmini.columns({ "ab", "7" }, "4,-3"), "ab     7", "columns")
    local rows = mvmini.parse_csv('\239\187\191a,"b,""c"""\r\n"x\ny",\n')
    eq(#rows, 2, "csv rows"); eq(rows[1][2], 'b,"c"', "csv quotes"); eq(rows[2][1], "x\ny", "csv line break")
    eq(rows[2][2], "", "csv empty last cell")
    eq(mvmini.csv_line { "a", 'b,"c"' }, 'a,"b,""c"""', "csv_line")
    eq(mvmini.json_field("1" .. VM .. "2" .. SVM .. "3"), '["1",["2","3"]]', "json_field")
    eq(mvmini.record_to_json("7", "Ann" .. FM .. "" .. FM .. "Paris", { "NAME" }), '{"_id":"7","NAME":"Ann","3":"Paris"}', "record_to_json")
    local rec = mvmini.assoc_append("x", "2,3", { "A", "B" })
    rec = mvmini.assoc_append(rec, "2,3", { "C", "D" })
    eq(mvmini.show_marks(rec), "x^A]C^B]D", "assoc_append")
    eq(mvmini.assoc_find(rec, 2, "C"), 2, "assoc_find")
    eq(mvmini.show_marks(mvmini.assoc_remove(rec, "2,3", 1)), "x^C^D", "assoc_remove")
    eq(mvmini.status_name(mvmini.MV_LOCKED), "MV_LOCKED", "status_name")

    -- ---------------------------------------------------------------- TCP
    local where = start("db")
    local db = assert(mvmini.connect(where, { token = TOKEN }))
    eq(db.server_protocol, 2, "the server's protocol")
    check(db:create_file("C"), "create_file")
    r, msg, st = db:create_file("C")
    check(r == nil and st == mvmini.MV_FILE_EXISTS, "create_file twice: MV_FILE_EXISTS")
    check(db:write("C", "1", "Ann Lee" .. FM .. "Paris" .. VM .. "Lyon"), "write")
    eq(db:read("C", "1"), "Ann Lee" .. FM .. "Paris" .. VM .. "Lyon", "read")
    r, msg, st = db:read("C", "nope")
    check(r == nil and st == mvmini.MV_NOT_FOUND and msg:find("no record"), "read a missing record")
    eq(db:exists("C", "1"), true, "exists"); eq(db:exists("C", "2"), false, "exists not")
    eq(db:read_v("C", "1", 2), "Paris" .. VM .. "Lyon", "read_v")
    check(db:write_v("C", "1", 3, "x"), "write_v")
    check(db:write("C", "u", "Zoë 日本"), "write UTF-8")
    eq(db:read("C", "u"), "Zoë 日本", "read UTF-8")
    local big = string.rep("0123456789", 200000)
    check(db:write("C", "big", big), "write 2 MB"); eq(db:read("C", "big"), big, "read 2 MB")
    local many = {}
    for i = 1, 1200 do many[i] = { "M" .. i, "rec " .. i } end
    check(db:write_many("C", many), "write_many")
    local got = db:read_many("C", { "M1", "missing", "M1200" })
    check(got[1] == "rec 1" and got[2] == false and got[3] == "rec 1200", "read_many, false for a missing one")
    eq(db:count("C"), 1203, "count")
    eq(#db:select_all("C"), 1203, "select_all")
    local n = 0
    for _ in db:iter_ids("C", 500) do n = n + 1 end
    eq(n, 1203, "iter_ids, a page at a time")
    local id1, id2 = db:next_id("C"), db:next_id("C")
    eq(tonumber(id2), tonumber(id1) + 1, "next_id")
    check(db:delete("C", "big"), "delete")

    -- locks between sessions
    local db2 = assert(mvmini.connect(where, { token = TOKEN }))
    eq(db:read_u("C", "1"), db:read("C", "1"), "read_u")
    r, msg, st = db2:read_u("C", "1", 200)
    eq(st, mvmini.MV_LOCKED, "read_u waits, then MV_LOCKED")
    check(db:write("C", "1", "new"), "write releases the lock")
    eq(db2:read_u("C", "1", 1000), "new", "read_u after the release")
    check(db2:unlock("C", "1"), "unlock")
    r, msg, st = db:read_u("C", "fresh")
    check(r == nil and st == mvmini.MV_NOT_FOUND, "read_u of a new record: MV_NOT_FOUND, locked")
    r, msg, st = db2:read_u("C", "fresh", 50)
    eq(st, mvmini.MV_LOCKED, "and it is locked")
    check(db:write("C", "fresh", "made"), "write it")

    -- stamps
    local rec1, stamp = db:read_stamp("C", "1")
    check(db2:write("C", "1", "changed"), "another session writes")
    r, msg, st = db:write_if("C", "1", rec1 .. "!", stamp)
    eq(st, mvmini.MV_CHANGED, "write_if after a change")

    -- transactions
    local res = db:transaction(function(d)
        assert(d:write("C", "T1", "a"))
        assert(d:write("C", "T2", "b"))
        return "done"
    end)
    eq(res, "done", "transaction returns fn's result")
    eq(db:read("C", "T2"), "b", "committed")
    r, msg = db:transaction(function(d)
        assert(d:write("C", "T3", "c"))
        error("stop here")
    end)
    check(r == nil and msg:find("stop here"), "an error rolls back")
    eq(db:exists("C", "T3"), false, "rolled back")
    eq(db:in_transaction(), false, "no transaction left open")

    -- indexes and the dictionary
    check(db:create_file("P"), "create_file P")
    for i = 1, 30 do assert(db:write("P", tostring(i), "Name " .. i .. FM .. "City" .. (i % 3) .. FM .. tostring(18000 + i))) end
    check(db:create_index("P", 2), "create_index")
    check(db:create_index("P", 3, "N"), "create_index N")
    eq(#db:find("P", 2, "City1"), 10, "find")
    r, msg, st = db:find("P", 2, "Nowhere")
    eq(st, mvmini.MV_NOT_FOUND, "find nothing: MV_NOT_FOUND")
    eq(#db:find_range("P", 3, "18005", "18009"), 5, "find_range")
    eq(#db:find_prefix("P", 2, "City"), 30, "find_prefix")
    eq(db:count_find("P", 2, "City1"), 10, "count_find")
    eq(db:count_range("P", 3, "18005", "18009"), 5, "count_range")
    eq(db:count_prefix("P", 2, "City"), 30, "count_prefix")
    eq(db:count_find("P", 2, "Nowhere"), 0, "count_find of nothing")
    eq(db:list_indexes("P")[2].conv, "N", "list_indexes")
    check(db:define_field("P", "NAME", 1, "", "", "the name"), "define_field")
    check(db:define_field("P", "BORN", 3, "D4/", "D4/"), "define_field BORN")
    eq(db:read_named("P", "5", "BORN"), "04/17/2017", "read_named through the conversion")
    check(db:write_named("P", "5", "BORN", "12/11/2026"), "write_named")
    eq(db:read_v("P", "5", 3), "21530", "stored converted")
    eq(db:get_field("P", "NAME").description, "the name", "get_field")
    local d = db:get_dictionary("P")
    eq(#d, 2, "get_dictionary")
    local text = db:export_dictionary("P")
    check(db:create_file("P2") and db:import_dictionary("P2", text), "import_dictionary")
    eq(db:export_dictionary("P2"), text, "the copy is the same")
    r, msg = db:import_dictionary("P2", "OK\t1\nbad!\t2\n")
    check(r == nil and msg:find("line 2"), "import_dictionary names the bad line")
    for _, bad in ipairs { "2\t\t\tcaf\233", "2\t\t\ta" .. VM .. "b", "2abc", "4294967297", "0" } do
        r, msg = db:import_dictionary("P2", "X\t1\nY\t" .. bad, true)
        check(r == nil and msg:find("line 2"), "import_dictionary refuses " .. bad)
    end
    eq(#db:list_fields("P2"), 2, "and changes nothing")
    check(db:rename_field("P2", "NAME", "FULLNAME"), "rename_field")
    eq(db:field_no("P2", "FULLNAME"), 1, "renamed")
    eq(#db:check_record("P", "x" .. FM .. "" .. FM .. "bad" .. VM .. "21530"), 1, "check_record")

    -- watching
    check(db2:watch("C"), "watch")
    check(db:write("C", "W", "w"), "a write to watch")
    local ch = db2:wait_change(2000)
    check(ch and ch[1] and ch[1][2] == "W" and ch[1][3] == "W", "wait_change")
    eq(#db2:wait_change(100), 0, "nothing more")

    eq(db:call("NO.SUCH", "x"), nil, "call an unknown extension")
    check(db:stats():find(FM), "stats")

    -- reconnect, a wrong token, closed
    check(db:reconnect(), "reconnect")
    eq(db:read("C", "T1"), "a", "after reconnect")
    r, msg, st = mvmini.connect(where, { token = "wrong" })
    eq(st, mvmini.MV_DENIED, "a wrong token")
    db:close()
    r, msg, st = db:read("C", "1")
    eq(st, mvmini.MV_NOT_OPEN, "closed")
    r, msg, st = mvmini.connect("127.0.0.1:1", { token = TOKEN })
    eq(st, mvmini.MV_NETWORK, "nothing listening")
    r, msg, st = mvmini.connect("nonsense", {})
    eq(st, mvmini.MV_BAD_ARGUMENT, "a bad WHERE")
    db2:close()

    -- ---------------------------------------------------------------- a Unix socket
    local uw = start("udb", nil, true)
    local ud = mvmini.connect(uw)
    check(ud, "connect over a Unix socket, no token")
    if ud then
        check(ud:create_file("U") and ud:write("U", "1", "u") and ud:read("U", "1") == "u", "unix: write and read")
        ud:close()
    end

    -- ---------------------------------------------------------------- TLS
    if sh("command -v openssl >/dev/null 2>&1") and pcall(require, "ssl") then
        local crt, key = tmp .. "/srv.crt", tmp .. "/srv.key"
        assert(sh(string.format("openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout %s -out %s "
            .. "-days 2 -subj /CN=lua-test -addext subjectAltName=IP:127.0.0.1,DNS:localhost >/dev/null 2>&1 && chmod 600 %s",
            key, crt, key)))
        local tw = start("tdb", "--tls-cert " .. crt .. " --tls-key " .. key)
        local td = mvmini.connect("tls:" .. tw, { token = TOKEN, ca_file = crt })
        check(td, "connect with TLS")
        if td then
            check(td:create_file("T") and td:write("T", "1", "secret") and td:read("T", "1") == "secret", "TLS: write and read")
            check(td:reconnect() and td:read("T", "1") == "secret", "TLS: reconnect")
            td:close()
        end
        local port = tw:match(":(%d+)$")
        td = mvmini.connect("tls:localhost:" .. port, { token = TOKEN, ca_file = crt })
        check(td and td:ping(), "TLS by the name localhost")
        if td then td:close() end
        r, msg, st = mvmini.connect("tls:" .. tw, { token = TOKEN })
        eq(st, mvmini.MV_NETWORK, "TLS: an untrusted certificate is refused")
        r, msg, st = mvmini.connect("tls:" .. tw, { token = TOKEN, ca_file = crt, server_name = "db.example.com" })
        check(st == mvmini.MV_NETWORK and msg:find("does not name"), "TLS: the wrong name is refused")
        r, msg, st = mvmini.connect(tw, { token = TOKEN, timeout = 3 })
        check(r == nil, "no TLS to a TLS server: refused")
    else
        print("(TLS tests skipped: no openssl or no LuaSec)")
    end

    -- ---------------------------------------------------------------- JSON in
    local j = mvmini.json_decode('{"a":"x\\u00e9","n":12345678901234567890,"v":[1,["p","q"],null,true],"z":null}')
    check(j and j.a == "x\195\169" and j.n == "12345678901234567890" and j.z == nil, "json_decode: strings, numbers as text, null")
    eq(mvmini.show_marks(mvmini.json_to_field(j.v)), "1]p\\q]]1", "json_to_field: values and subvalues")
    r, msg = mvmini.json_decode("[1,")
    check(r == nil and msg:find("ends early"), "json_decode: a broken text")
    eq(mvmini.json_decode(mvmini.json_string("t\tq\"\1")), "t\tq\"\1", "json_string and back")
    check(mvmini.id_less("9", "10") and mvmini.id_less("10", "A") and not mvmini.id_less("b", "B"), "id_less")

    -- ---------------------------------------------------------------- a saved token (Windows; made believe here)
    eq(mvmini.saved_token("127.0.0.1:7171"), nil, "saved_token: none on Linux")
    local config, getenv = package.config, os.getenv
    package.config = "\\" .. config:sub(2)
    os.getenv = function(n) if n == "APPDATA" then return tmp .. "/appdata" end return getenv(n) end
    local tf = io.open(tmp .. "/appdata\\MV Mini\\tokens", "w")
    tf:write("# mine\r\n127.0.0.1:7171 one\r\ntls:dbhost:7171 two words\r\n"); tf:close()
    eq(mvmini.saved_token("LOCALHOST:7171"), "one", "saved_token: localhost is 127.0.0.1")
    eq(mvmini.saved_token("[::1]:7171"), "one", "saved_token: and so is [::1]")
    eq(mvmini.saved_token("tls:dbhost:7171"), "two words", "saved_token: the TLS address")
    eq(mvmini.saved_token("dbhost:7171"), nil, "saved_token: not the same address without TLS")
    package.config, os.getenv = config, getenv

    -- ---------------------------------------------------------------- Lua commands on the server
    local lw = start("luasrv", "--lua-dir " .. HERE .. "/../../extensions/lua --lua-path " .. HERE)
    local ld = mvmini.connect(lw, { token = TOKEN })
    check(ld, "a server with --lua-dir")
    if ld then
        local names = ld:list_extensions()
        check(names and names[1] == "accounts.transfer", "its Lua command is listed")
        ld:create_file("ACCOUNTS"); ld:create_file("LEDGER")
        ld:write("ACCOUNTS", "1", "1000"); ld:write("ACCOUNTS", "2", "0")
        eq(ld:call("ACCOUNTS.TRANSFER", mvmini.join { "1", "2", "250", "rent" }), "1", "a transfer in Lua")
        eq(mvmini.extract(ld:read("ACCOUNTS", "2"), 1), "250", "the money moved")
        r, msg, st = ld:call("ACCOUNTS.TRANSFER", mvmini.join { "1", "2", "5000", "too much" })
        check(r == nil and st == mvmini.MV_USER + 1 and msg:find("holds 750"), "the script's own status")
        r, msg, st = ld:call("ACCOUNTS.TRANSFER", mvmini.join { "1", "9", "5", "" })
        eq(st, mvmini.MV_NOT_FOUND, "an unknown account")
        check(ld:lock("ACCOUNTS", "1"), "and the script left no lock behind")
        ld:close()
    end
end)
stop_all()
if not ok_main then print("ERROR: " .. tostring(err_main)); failed = failed + 1 end
print(string.format("%s: %d passed, %d failed", _VERSION .. (jit and (" / " .. jit.version) or ""), passed, failed))
os.exit(failed == 0 and 0 or 1)
