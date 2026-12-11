-- accounts -- the ACCOUNTS.TRANSFER extension (extensions/accounts.pas), as a Lua script for
-- mvmini-server --lua-dir: no new server build.  `mvbank --server-side` runs its transfers
-- through it, as through the compiled-in one.
--
--     args     from account  FM  to account  FM  amount (whole cents)  FM  note
--     result   the new LEDGER entry's id
--     status   MV_OK; INSUFFICIENT (MV_USER + 1) when the from account has too little;
--              MV_NOT_FOUND for an unknown account; MV_LOCKED when another session holds
--              an account for more than two seconds
--
-- Files: ACCOUNTS (1 balance in cents, 2 transfers in, 3 transfers out) and LEDGER (1 from,
-- 2 to, 3 amount, 4 note, 5 date, 6 time).  Both accounts are locked, the lower id first, and
-- the ledger entry and both balances are written in one transaction: the caller's, when it
-- has one (the caller then commits or rolls back), else its own.  A failed transfer -- an
-- error in the script included -- undoes only its own work: its own transaction, or the
-- writes it made in the caller's (written back as they were), and the two account locks; the
-- caller's transaction and other locks are left as they were.

local mvmini = require "mvmini"
local extract, replace, FM = mvmini.extract, mvmini.replace, mvmini.FM

local INSUFFICIENT = mvmini.MV_USER + 1
local M = {}

-- undoes what transfer did (ts says what), and passes the failure on
local function fail(db, ts, msg, st)
    if ts.own then
        if db:in_transaction() then db:rollback() end
    else
        if ts.wrote_b then db:write("ACCOUNTS", ts.b, ts.old_b) end
        if ts.wrote_a then db:write("ACCOUNTS", ts.a, ts.old_a) end
    end
    db:unlock("ACCOUNTS", ts.a)
    db:unlock("ACCOUNTS", ts.b)
    return nil, msg, st
end

-- the transfer once both accounts are locked: the entry's id, or nil, message, status
local function locked(db, ts, amount, note)
    local a, b = ts.a, ts.b
    local ra, rb, msg, st
    ra, msg, st = db:read("ACCOUNTS", a)
    if ra then rb, msg, st = db:read("ACCOUNTS", b) end
    if not (ra and rb) then return nil, msg, st end
    ts.old_a, ts.old_b = ra, rb
    local balance = tonumber(extract(ra, 1)) or 0
    if balance < amount then
        return nil, string.format("account %s holds %d, not %d", a, balance, amount), INSUFFICIENT
    end
    local entry
    entry, msg, st = db:next_id("LEDGER")
    if not entry then return nil, msg, st end
    ra = replace(ra, 1, 0, 0, string.format("%d", balance - amount))
    ra = replace(ra, 3, 0, 0, string.format("%d", (tonumber(extract(ra, 3)) or 0) + 1))
    rb = replace(rb, 1, 0, 0, string.format("%d", (tonumber(extract(rb, 1)) or 0) + amount))
    rb = replace(rb, 2, 0, 0, string.format("%d", (tonumber(extract(rb, 2)) or 0) + 1))
    local today = mvmini.today()
    local now = mvmini.iconv(os.date("%H:%M"), "MT")
    -- three writes, one transaction
    local ok = true
    if ts.own then ok, msg, st = db:begin_transaction() end
    if ok then
        ok, msg, st = db:write("ACCOUNTS", a, ra)
        ts.wrote_a = ok and true or false
    end
    if ok then
        ok, msg, st = db:write("ACCOUNTS", b, rb)
        ts.wrote_b = ok and true or false
    end
    if ok then ok, msg, st = db:write("LEDGER", entry, mvmini.join { a, b, string.format("%d", amount), note, today, now }) end
    if ok and ts.own then ok, msg, st = db:commit() end
    if not ok then return nil, msg, st end
    return entry
end

function M.transfer(db, args)
    local a, b = extract(args, 1), extract(args, 2)
    local amount, note = tonumber(extract(args, 3)) or 0, extract(args, 4)
    if a == "" or b == "" or a == b or amount < 1 or amount % 1 ~= 0 then
        return nil, "ACCOUNTS.TRANSFER takes two different accounts and an amount of at least 1", mvmini.MV_BAD_ARGUMENT
    end
    -- inside the caller's transaction, when it has one
    local ts = { own = not db:in_transaction(), a = a, b = b }
    -- lock both, the lower id first
    local first, second = a, b
    if mvmini.id_less(b, a) then first, second = b, a end
    local ok, msg, st = db:lock("ACCOUNTS", first, 2000)
    if ok then ok, msg, st = db:lock("ACCOUNTS", second, 2000) end
    if not ok then return fail(db, ts, msg, st) end
    -- from here every way out, an error() too (a balance that is not a whole number cannot be
    -- formatted with %d), goes through fail
    local done, entry
    done, entry, msg, st = pcall(locked, db, ts, amount, note)
    if not done then return fail(db, ts, tostring(entry), mvmini.MV_EXTENSION_FAILED) end
    if not entry then return fail(db, ts, msg, st) end
    return entry
end

return M
