-- Combat Text Icons: whether the Owner path is live: hit amounts are secret, the Combat Log's own-action lines are on and
-- still arriving, and they come from our own filter (LogFilter.lua; solo, party or raid, once lines have come with hits in
-- this zone) or, in a Forever party, from Blizzard's "My actions". Owner.lua calls OnLine and OnFlushAll (set here) when a
-- live line arrives and when the fight's end settles everything.

local _, ns = ...

local Owner = ns.Owner

local CAST_LIMIT = 3 -- casts with no line in between that mean the lines have stopped
local CHECK_DELAY = 2 -- seconds after the third cast before a missing line counts as dead
local PROOF_PAIRS = 5 -- line stamps in a row with an enemy hit on them that prove the lines come with the hits
local LONE_COST = 2 -- what a hit line without a hit adds to `lone`; one with a hit takes 1 off
local LONE_LIMIT = 10 -- `lone` here ends the proof: five in a row, or in the long run more than one line in three

local issecretvalue = issecretvalue or function() return false end
local function Plain(value) return not issecretvalue(value) and value ~= nil end

local active = false
local switchedOn -- Owner switched the lines on, so Owner switches them off again
local lastState -- KeepLinesOn's last answer: on / switched / err / none
local count = 0 -- casts since the last live line
local dead = false -- the lines stopped while casts went on
-- Our filter's lines come with their hits in this zone: until then Blizzard's numbers stay in a group (BlizzardText)
local proven = false
local proofs, provedAt = 0, nil -- the stamps that count towards the proof, and the last of them
local hitAt, lineAt -- the stamps of the last enemy hit and hit line while Owner was off
local lone = 0 -- how far the hit lines that found no hit outweigh those that did (LONE_COST); never below 0
local checkQueued = false

local function DropProof()
    proven, proofs, lone = false, 0, 0
    provedAt, hitAt, lineAt = nil, nil, nil
end

local function AreLinesOn()
    local log = C_CombatLog
    if not (log and log.AreFilteredEventsEnabled) then return false end
    local ok, on = pcall(log.AreFilteredEventsEnabled)

    return ok and Plain(on) and on == true
end

-- The lines' state, switching them on when off: on / switched / err / none (no C_CombatLog call).
local function SwitchOn()
    local log = C_CombatLog
    if not (log and log.SetFilteredEventsEnabled and log.AreFilteredEventsEnabled) then return "none" end
    if AreLinesOn() then return "on" end
    if not pcall(log.SetFilteredEventsEnabled, true) then return "err" end
    switchedOn = true

    return "switched"
end

function Owner.KeepLinesOn()
    ns.LogFilter.Recheck()
    lastState = SwitchOn()

    return lastState
end

local function IsLogShown()
    local ok, showing = pcall(function() return _G.COMBATLOG:IsShown() end)

    return ok and Plain(showing) and showing == true
end

-- The addon goes off: switches the lines back off when Owner switched them on and the Combat Log tab is hidden. Owner is
-- off with them, or its next question would switch them on again.
function Owner.LinesOff()
    if switchedOn and not IsLogShown() then pcall(C_CombatLog.SetFilteredEventsEnabled, false) end
    switchedOn, lastState, active = nil, nil, false
    DropProof()
end

local function IsParty()
    if not (ns.HitRoute.InGroup() and IsInRaid) then return false end
    local ok, raid = pcall(IsInRaid)

    return ok and Plain(raid) and raid == false
end

-- Whether Blizzard's "My actions" filter is picked, by its name in the game's language.
local function IsMyActions()
    local all = _G.Blizzard_CombatLog_Filters
    local filters = type(all) == "table" and all.filters
    local filter = type(filters) == "table" and filters[all.currentFilter]

    return type(filter) == "table" and filter.name == (QUICKBUTTON_NAME_MY_ACTIONS or "My actions")
end

local function Conditions()
    local linesOn = lastState == "on" or lastState == "switched"

    if not (ns.SecretAmounts() and linesOn) then return false end
    if ns.LogFilter.IsLive() then return proven end

    return ns.IsForever and IsParty() and IsMyActions()
end

local function Compute()
    return Conditions() and not dead
end

-- Recomputes and caches the answer. A flip to false releases everything held, then Blizzard's text is synced; the cache
-- is stored first so a route that asks again inside the release gets the new answer. Asked at each hit: the Combat Log tab
-- switches the lines off as it hides, and the hits since then have none, so they are nobody's until a line comes again.
function Owner.Active()
    if active and not AreLinesOn() then
        Owner.KeepLinesOn()
        DropProof()
    end
    local value = Compute()
    if value == active then return active end
    active = value
    if not value then Owner.Flush(nil) end
    ns.Core.SyncBlizzard()

    return active
end

function Owner.IsActive()
    return active
end

local function Check()
    checkQueued = false
    if count >= CAST_LIMIT and Conditions() then
        dead = true
        DropProof()
        Owner.Active()
    end
end

-- A cast of yours. It switches the lines back on when the Combat Log tab, hiding, switched them off. The third one with
-- no line since asks again 2 s later whether a line came.
function Owner.Cast()
    Owner.KeepLinesOn()
    count = count + 1
    if count == CAST_LIMIT and not checkQueued then
        checkQueued = true
        C_Timer.After(CHECK_DELAY, Check)
    end
end

-- The end of the frame that completed the proof, unless it was dropped since.
local function Trust()
    if proofs < PROOF_PAIRS then return end

    proven, lone = true, 0
    Owner.Active()
end

-- Counts the last hit and the last hit line towards the proof when they share a stamp not counted yet. The last one turns
-- Owner on only at the frame's end: hits of its stamp already went their own way, and their lines, still to come, would
-- take a stranger's.
local function Prove()
    if proven or hitAt == nil or hitAt ~= lineAt or hitAt == provedAt then return end

    proofs, provedAt = proofs + 1, hitAt
    if proofs == PROOF_PAIRS then C_Timer.After(0, Trust) end
end

-- A live line. `at`: its stamp, for a hit line of our own filter while Owner is off. A line stamp that got no hit starts the
-- proof over: if lines came a frame late, strangers' hits would land on some of their stamps.
function Owner.OnLine(at)
    count = 0
    if dead then
        dead = false
        Owner.Active()
    end
    if not at then return end

    if lineAt and at ~= lineAt and lineAt ~= provedAt then proofs = 0 end
    lineAt = at
    Prove()
end

-- An enemy hit that went its own way at `at`, Owner being off.
function Owner.NoteHit(at)
    hitAt = at
    Prove()
end

-- Whether a hit line of our own filter found its hit. Lines that mostly don't would hide your hits: Owner.Flush then asks
-- Active, and Owner is off until they prove themselves again.
function Owner.OnPair(isPaired)
    ns.Ledger.CountLine(isPaired and "paired" or "alone")
    lone = isPaired and math.max(lone - 1, 0) or lone + LONE_COST
    if lone >= LONE_LIMIT then DropProof() end
end

-- A new zone, or the addon switched on: the lines prove themselves again.
function Owner.EnterWorld()
    DropProof()
    Owner.Active()
end

-- For the fight's record: the lines' switch, whether our own filter is live, whether Owner is.
function Owner.State()
    return string.format("lines=%s filter=%s active=%s", tostring(lastState), tostring(ns.LogFilter.IsLive()),
        tostring(active))
end

-- The fight's end. On our own filter the casts add up over fights: a few short ones without a line are dead lines too.
function Owner.OnFlushAll()
    if not ns.LogFilter.IsLive() then count = 0 end
end
