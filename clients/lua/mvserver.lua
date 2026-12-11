-- mvserver -- how mvmini-server runs Lua commands.  the server (mvmini/mvlua.pas) loads it into each
-- session's Lua state; scripts do not use it themselves.
--
-- A script is a file NAME.lua in the server's --lua-dir.  It returns a table of functions,
-- and each becomes a command NAME.FUNCTION that clients call like any extension:
--
--     -- orders.lua
--     local mvmini = require "mvmini"
--     local M = {}
--     function M.post(db, args)                    -- ORDERS.POST
--         local cust, item = mvmini.extract(args, 1), mvmini.extract(args, 2)
--         ...
--         return "done"                            -- the client's result
--     end
--     return M
--
-- db is the CALLING session (its locks, its transaction, its rights), with the Lua client's
-- calls: db:read, db:read_u, db:write, db:transaction(fn) ...  A command returns its result
-- (a string, a number, or true for ""), or nil, a message and a status -- what a failed db
-- call returns, so `return db:write(...)` passes a failure on.  An error() fails the command
-- with MV_EXTENSION_FAILED and the error's text.
--
-- The sandbox: no io, no os but os.time / os.date / os.clock / os.difftime, no debug, no
-- dofile / loadfile, load() of text only, require() of Lua files only (the scripts folder
-- first, then the MV Mini modules -- package.path is not looked at), no C modules, no __gc
-- finalizers (setmetatable refuses them).  Each call may run a limited number of
-- Lua instructions, and each session's Lua a limited amount of memory (mvmini-server's
-- --lua-max-steps and --lua-max-mb).  Files whose names start with _ are not commands:
-- they are for require.

local M = {}

local MV_NO_EXTENSION, MV_EXTENSION_FAILED = 20, 21

function M.start(files, dir, native)
    local real_loadfile, real_load = loadfile, load
    local mvrec = require "mvrec"
    local mvmini = require "mvmini"

    -- the session: every call goes to native(cmd, args...) -> status, message, results...
    local pack = table.pack or function(...) return { n = select("#", ...), ... } end
    local unpack = table.unpack or unpack
    local db = mvmini.direct(function(_, parts)
        local r = pack(native(unpack(parts)))
        local res = {}
        for i = 3, r.n do res[#res + 1] = r[i] end
        return r[1], r[2], res
    end)
    function mvmini.session() return db end

    -- the sandbox
    io, debug, dofile, loadfile = nil, nil, nil, nil
    local o = os
    os = { time = o.time, date = o.date, clock = o.clock, difftime = o.difftime }
    package.loaded.io, package.loaded.debug, package.loaded.os = nil, nil, os
    package.cpath, package.loadlib = "", nil
    -- require: Lua files from the folders of the path the server gave (the scripts folder,
    -- then the MV Mini modules), whatever a script does to package.path; a module name is
    -- names with dots between, so it cannot climb out of those folders
    local fixed_path, searchpath = package.path, package.searchpath
    local find = string.find
    local function lua_searcher(name)
        if type(name) ~= "string" or not find(name, "^[%w_%-]+$") and
           not find(name, "^[%w_%-][%w_%-%.]*[%w_%-]$") or find(name, "%.%.") then
            return "no module '" .. tostring(name) .. "': a module name is letters, digits, _ and -, dots between"
        end
        local path, err = searchpath(name, fixed_path)
        if not path then return err end
        local chunk, lerr = real_loadfile(path, "t")
        if not chunk then
            error("error loading module '" .. name .. "' from file '" .. path .. "':\n\t" .. lerr, 0)
        end
        return chunk, path
    end
    if package.searchers then
        package.searchers[2] = lua_searcher                       -- Lua files
        package.searchers[3], package.searchers[4] = nil, nil     -- the C searchers
    end
    package.searchpath = nil
    load = function(chunk, name, _, env) return real_load(chunk, name, "t", env) end
    string.dump = nil
    -- no finalizers: Lua runs a __gc with its instruction count off, so one could run for
    -- ever (and at the session's end, too)
    local real_setmetatable, rawget = setmetatable, rawget
    setmetatable = function(t, mt)
        if type(mt) == "table" and rawget(mt, "__gc") ~= nil then
            error("a Lua command may not give a table a __gc finalizer", 2)
        end
        return real_setmetatable(t, mt)
    end

    -- the scripts: NAME.lua returns { function = ... } -> commands NAME.FUNCTION
    local cmds, names = {}, {}
    for _, name in ipairs(mvrec.fields(files)) do
        local path = dir .. "/" .. name .. ".lua"
        local chunk, err = real_loadfile(path, "t")
        if not chunk then error(err, 0) end
        local ok, t = pcall(chunk)
        if not ok then error(name .. ".lua: " .. tostring(t), 0) end
        if type(t) ~= "table" then error(name .. ".lua: a script returns a table of functions", 0) end
        for k, fn in pairs(t) do
            if type(k) == "string" and type(fn) == "function" then
                local cmd = name .. "." .. k
                if not mvrec.is_valid_name(cmd) then
                    error(name .. ".lua: " .. cmd .. " is not a command name (1-64 letters, digits, _ . -)", 0)
                end
                cmds[mvrec.upper(cmd)] = fn
                names[#names + 1] = cmd
            end
        end
    end
    table.sort(names)

    -- one command: status, result, message
    local function run(name, args)
        local fn = cmds[name]
        if not fn then return MV_NO_EXTENSION, "", "no Lua command " .. name end
        local ok, r, msg, st = pcall(fn, db, args)
        if not ok then return MV_EXTENSION_FAILED, "", tostring(r) end
        if r == nil or r == false then
            st = tonumber(st)
            if not st or st == 0 then st = MV_EXTENSION_FAILED end
            return st, "", msg ~= nil and tostring(msg) or ("the Lua command " .. name .. " failed")
        end
        if r == true then r = "" end
        return 0, tostring(r), ""
    end
    return run, mvrec.join(names)
end

return M
