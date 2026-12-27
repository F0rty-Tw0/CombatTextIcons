-- Combat Text Icons: teacher. The addon draws hits from casts and learned data alone
-- and never touches the meter while you fight. This module keeps the per-fight tally
-- of what was drawn, one second after combat reads the meter's finished session (plain
-- per-spell rows), and judges each spell: the drawn total agrees with the meter,
-- overshoots it, or falls short. Agree and overshoot go to Fingerprints (two overshoots
-- in a row delete an entry); a short tally or an unpaired row changes nothing. The meter
-- may list a spell under another ID (Shoot 5019 is row Auto Shot 75): a saved
-- alias or a one-tally-one-row agreement pairs them. A cast is tallied and learned under
-- its base spell (Casts.Base): the meter files an override (Void Blast 450983) under its
-- base's row (Mind Blast 8092). The '?' hits one unlearned cast can explain are summed per
-- school; when a sum agrees with exactly one unpaired row (never one Procs tracks), those
-- hits become fingerprint samples. A hit whose frame also holds another cast has no sole cast, so
-- each cast's largest hit among those naming it a candidate is also summed against its own row.
-- Then the steady pass (Steady.lua) learns from '?' hits at a steady delay and size that no
-- sum explained, for unlearned bases and for the hits a learned base missed, bounded by the
-- meter row. A read that meets a
-- secret value or an error is skipped whole. The verdicts also unlearn DoTs, channels and
-- procs whose drawn total overshoots the meter or never pairs with a row, and go to the
-- Ledger, which attaches them and the read's outcome to the saved fight. A solo fight is also a crowd check: when
-- the wounds seen that may be yours (Teacher.Seen) fit the meter's rows the area is "clear" and learning runs (the
-- leftover '?' hits and still-open rows then go to Procs.Read, then to Ground.Castless), else it is "crowded"; seen
-- below half the rows' total is "short"; a fight in a group is "group". A crowded read learns only by two paths
-- (CrowdRead): narrow Learn on your target's hits when the target's wounds fit the meter, else the strict passes of
-- CrowdLearn (StrictWay). Otherwise, and for a short or group read, it is frozen: it judges for the Ledger and
-- changes no learned state (no agree, strike, drop, alias or vote), so what was learned keeps drawing and learning
-- goes on at the next clear read. Each map keeps the verdict last decided on it, which comes back on entering the
-- world there (EnterWorld); a map with none starts "unknown" (learned procs draw, '?' stays hidden: AreaClear and
-- NotCrowded) until its first solo read decides. Mid-fight, one plate's seen wounds far past the best pace
-- a clear read measured make that fight crowded at once (Teacher.Seen), before its read. With /cti debug each
-- outcome logs TEACH lines.
-- Each fight's outcome, a read or a skip, ends with one Teacher.OnRead(Teacher.last) call
-- (Progress shows what the fight taught). A fight whose read meets the next fight is carried
-- into it (Carry) and has no outcome of its own. A fight whose newest session is the one read
-- last is judged on that session's growth since (Growth).

local _, ns = ...
local Meter, Fingerprints, Procs, Ledger, Streams = ns.Meter, ns.Fingerprints, ns.Procs, ns.Ledger, ns.Streams
local Steady, Ground, Chain, Stack, Heals = ns.Steady, ns.Ground, ns.Chain, ns.Stack, ns.Heals

local Teacher = {}
ns.Teacher = Teacher

local READ_DELAY = 1 -- seconds after combat the session is read
-- The live crowd check: one plate's seen wounds past CROWD_PACE times the best pace a clear read measured (meter total
-- per second of fight) make the fight crowded at once, after its first CROWD_WAIT seconds (an opener burst is no
-- crowd). lock3 F3: the area was clear, then a world boss had strangers' wounds at 30x the best pace (clear fights
-- peak below 2.1x), and a learned proc drew 234195 against its row's 15682 before the read could turn the area
-- crowded. Per plate, not the fight's sum: your own AoE on five dummies passed 4x summed (priest4 F2 at 7.9 s,
-- paladin2 F2), though their reads were clear; strangers pile onto the one plate they fight.
local CROWD_PACE, CROWD_WAIT = 4, 5
-- The DoT pass's slack: a stream records no tick before its birth, so a row may run past its school's stream ticks by
-- this share of the row, and past its '?' hits by the fight's unseen damage, at most this share too. lock3 F1:
-- Wither's streams held 91 % of its row; lock4 F1: 94 %, with 4087 of the fight unseen.
local DOT_FIT = 0.1
-- A way pairs with a row of another ID only when its hits' delays after their casts span at most this (Ground's and
-- Chain's first-hit window). shaman6 F2: Earthquake's cand summed three castless 12-school hits at 0.10, 0.79 and
-- 1.29 s to row 157348 (20438 of 20408); its alias then drew 12 castless bursts as Earthquake in F3. The other
-- aliases of the fresh logs span at most 0.11 s, but hunter's 1264359 (hits 0.00 or 1.00 s after a cast) spans
-- 1.005 s in F1 and so learns each delay alone (F9, F11).
local ALIAS_SPREAD = 0.3
-- A cast's `all` way (CandidateGroups) pairs only in a short kill, at most this many of its casts this fight: there
-- the steady pass reads no rhythm (with 3 casts it needs all 3 in one 0.1 s delay window; shamanresto F1's Lava
-- Bursts 51505 landed 0.20-0.35 s after theirs and summed to the row exactly), so every hit the casts explain is the
-- only evidence. From 4 casts on the steady pass reads the rhythm and refuses like-sized co-hits and second clusters;
-- a sum over many cast windows takes in other spells' hits (Surging Totem's ticks among Lightning Bolts, run
-- 20261025T192458Z).
local SHORT_CASTS = 3
-- A cand that covers every cast of a short kill (Covers): this many casts, its sum within this share of the row, its
-- hits' sizes within this ratio (Steady's FILL_TOL and SIZE_SPREAD).
local COVER_CASTS, COVER_TOL, COVER_SPREAD = 2, 0.001, 1.5

local issecretvalue = issecretvalue or function() return false end
local function Plain(value) return not issecretvalue(value) and value ~= nil end
local function IsNumber(value) return Plain(value) and type(value) == "number" end

-- the open fight: { at, tally = { [spellID] = sum }, unknown = { entry, ... }, ticks = { tick, ... },
--   casts = { { spellID, base, at, plate }, ... }, streams = { [stream] = record }, seen = sum, plates = { [plate] =
--   this fight's own seen on it (no carried fight's) }, live = the busiest plate's, crowded = the live crowd check
--   fired, carried = seconds of fights carried in,
--   duration = seconds in combat and ended = the stamp combat ended (both set at Finish), group, heals = { { size,
--   amount, at }, ... } on you, helps = { { spellID, at }, ... } your helpful casts and drawn = { { spellID, amount,
--   at, school }, ... } the hits drawn with an icon (for Heals.Learn) }
Teacher.fight = nil
Teacher.last = nil  -- latest read: { skip = reason } or { session, rows = { {...}, ... }, learned = { [castID] = hits }, area = "clear" | "crowded" | "group" | "short" }
-- the crowd check's state: "clear" or "crowded", which a read saves with its map (SaveArea), or "unknown" on a map no
-- read decided yet
Teacher.area = "unknown"
Teacher.OnRead = nil -- function(last), called once per fight when its outcome is final; Progress sets it

-- the spec's store; its `areas` = { [map ID] = "clear" | "crowded" } is each map's last read verdict, its `schools`
-- = { [school] = true } the schools clear reads saw (Teacher.OwnSchool), its `pace` the best meter total per second
-- of a clear read (the live crowd check's yardstick)
local store = nil
local lastSession = nil -- ID of the session processed last
local lastRows = {}     -- that session's rows at its last read, by spell ID: { total, overkill }
local epoch = 0         -- counts Init calls: a read queued under an older one is dropped (a spec swap)
local jobs = {}         -- judgings waiting their turn, oldest first (sliced reads, below)
local judging = nil     -- the coroutine of the judging under way

local AREAS = { clear = true, crowded = true } -- a saved verdict's states

local function IsMap(map) return IsNumber(map) and map > 0 and map % 1 == 0 end
local function IsArea(state) return Plain(state) and AREAS[state] == true end

-- The map the player stands on as a plain positive integer, or nil.
local function CurrentMap()
    local ok, map = pcall(C_Map.GetBestMapForUnit, "player")
    if ok and IsMap(map) then return map end
end

-- Saved data is checked, never trusted: keeps each charDB.areas entry of a map ID and "clear" or "crowded", drops
-- the rest; an older save's single charDB.area = { state, map } joins them unless its map has its own; keeps each
-- charDB.schools entry of an integer school 1-127 marked true; keeps charDB.pace when it is a positive finite
-- number; drops charDB.paused (an older save's hidden spells: a group or crowded read no longer hides any). The
-- state itself waits for Teacher.EnterWorld
-- (a spec swap keeps it: the place did not change). charDB is a spec's store (Core's UseSpec): a swap drops the
-- judgings under way or waiting and the reads not fired yet, as a /reload does, so the spec before teaches nothing
-- into this one. The meter's last session (Growth) stays: it is the meter's, not the spec's.
function Teacher.Init(charDB)
    store, epoch, jobs, judging, Teacher.last = charDB, epoch + 1, {}, nil, nil
    local areas = {}
    if type(charDB.areas) == "table" then
        for map, state in pairs(charDB.areas) do
            if IsMap(map) and IsArea(state) then areas[map] = state end
        end
    end
    local old = charDB.area
    if type(old) == "table" and IsMap(old.map) and IsArea(old.state) and areas[old.map] == nil then
        areas[old.map] = old.state
    end
    charDB.area, charDB.areas = nil, next(areas) and areas or nil
    local schools = {}
    if type(charDB.schools) == "table" then
        for school, own in pairs(charDB.schools) do
            if IsNumber(school) and school >= 1 and school <= 127 and school % 1 == 0 and own == true then
                schools[school] = true
            end
        end
    end
    charDB.schools, charDB.paused = next(schools) and schools or nil, nil
    local pace = charDB.pace
    if not (IsNumber(pace) and pace > 0 and pace < math.huge) then charDB.pace = nil end
end

-- The player entered the world (login, reload, a loading screen): the map's own saved verdict, else "unknown".
-- An unknown map draws learned procs but no '?' (NotCrowded, AreaClear). Every first fight on a new map started
-- "crowded" before, and hid the procs: with the start saves, lock2/shaman3/shaman4 right +1.0 to +1.3 and shaman3
-- wrong 0.3 -> 0.0 (tests/score.lua). A stranger hitting each of your plates once a second in that first fight drew
-- 4 of 182 hits as a learned proc (0.2 % of the fight's meter); '?' would have drawn 2281 of 4956, so it stays hidden.
function Teacher.EnterWorld()
    local map = CurrentMap()
    Teacher.area = map and store and store.areas and store.areas[map] or "unknown"
end

-- A read decided `area`: it is kept for the current map; with no map nothing is kept.
-- grug: no cap on maps; an entry is a few bytes and the game has a few thousand maps at most.
local function SaveArea(area)
    local map = CurrentMap()
    if not (store and map) then return end
    store.areas = store.areas or {}
    store.areas[map] = area
end

-- "agree" when the drawn total fits the meter's (overkill is damage the meter holds but the
-- number on screen may or may not show), "over" above it, "under" below it.
local function Judge(tally, total, overkill)
    local tol = math.max(1, total / 100)
    if tally < total - tol then return "under" end
    if tally > total + overkill + tol then return "over" end

    return "agree"
end

-- The newest session's ID from the sessions list, or nil and a skip reason.
local function NewestSession()
    local ok, sessions = pcall(C_DamageMeter.GetAvailableCombatSessions)
    if not ok then
        Meter.Disable(sessions) -- the error text

        return nil, "read failed"
    end
    if issecretvalue(sessions) then return nil, "secret" end
    if type(sessions) ~= "table" or #sessions == 0 then return nil, "no sessions" end

    local newest
    for _, session in ipairs(sessions) do
        if not (Plain(session) and type(session) == "table" and IsNumber(session.sessionID)) then
            return nil, "secret"
        end
        if not newest or session.sessionID > newest then newest = session.sessionID end
    end

    return newest
end

-- The player's rows of a session for `meterType` (damage done unless given) as
-- { { spellID, total, overkill }, ... }, one per spell, or nil and a skip reason. The meter may
-- list a spell in several rows: they are merged (total and overkill summed) at the first one's
-- place. Only a damage read that errors turns the meter off.
local function ReadRows(sessionID, meterType)
    meterType = meterType or Meter.DAMAGE_DONE
    local okGuid, guid = pcall(UnitGUID, "player")
    if not (okGuid and Plain(guid) and type(guid) == "string") then return nil, "read failed" end

    local ok, source = pcall(C_DamageMeter.GetCombatSessionSourceFromID, sessionID, meterType, guid)
    if not ok then
        if meterType == Meter.DAMAGE_DONE then Meter.Disable(source) end -- the error text

        return nil, "read failed"
    end
    if issecretvalue(source) then return nil, "secret" end
    if type(source) ~= "table" then return nil, "read failed" end

    local spells = source.combatSpells
    if issecretvalue(spells) then return nil, "secret" end
    if type(spells) ~= "table" then return nil, "read failed" end

    local rows, bySpell = {}, {}
    for _, row in ipairs(spells) do
        if not (Plain(row) and type(row) == "table") then return nil, "secret" end
        local overkill = row.overkillAmount
        if not issecretvalue(overkill) and overkill == nil then overkill = 0 end
        if not (IsNumber(row.spellID) and IsNumber(row.totalAmount) and IsNumber(overkill)) then
            return nil, "secret"
        end
        local merged = bySpell[row.spellID]
        if merged then
            merged.total, merged.overkill = merged.total + row.totalAmount, merged.overkill + overkill
        else
            merged = { spellID = row.spellID, total = row.totalAmount, overkill = overkill }
            bySpell[row.spellID] = merged
            rows[#rows + 1] = merged
        end
    end

    return rows
end

-- grug: Forever probe (2026-11-05): the newest session's rows as they read right now, each value "secret" when it is, or
-- "err" and why. One line per hit whose amount is unreadable shows which of a row's fields read plainly in combat and
-- how soon a row appears. It never turns the meter off, as ReadRows does on an error. Remove once the Forever fix is
-- chosen.
function Teacher.ProbeMeter()
    local function Show(value) return issecretvalue(value) and "secret" or tostring(value) end
    local ok, text = pcall(function()
        local newest
        for _, session in ipairs(C_DamageMeter.GetAvailableCombatSessions()) do
            if not newest or session.sessionID > newest then newest = session.sessionID end
        end
        if not newest then return "no-sessions" end
        local source = C_DamageMeter.GetCombatSessionSourceFromID(newest, Meter.DAMAGE_DONE, UnitGUID("player"))
        local parts = { "session:" .. newest }
        for _, row in ipairs(source.combatSpells) do
            parts[#parts + 1] = Show(row.spellID) .. ":" .. Show(row.totalAmount)
        end

        return table.concat(parts, ",")
    end)

    return ok and text or "err " .. tostring(text)
end

-- A re-pull within a few seconds continues the meter session read last (probe6: fights 3 and 4
-- share session 4). The rows' growth since that read is this fight's: rows that grew, by how much.
local function Growth(rows)
    local grown = {}
    for _, row in ipairs(rows) do
        local before = lastRows[row.spellID]
        local total = row.total - (before and before.total or 0)
        if total > 0 then
            grown[#grown + 1] = { spellID = row.spellID, total = total,
                overkill = math.max(0, row.overkill - (before and before.overkill or 0)) }
        end
    end

    return grown
end

-- Judges one paired spell and tells Fingerprints: agree counts a fight, over is a strike. A `frozen` read (group,
-- crowded or short: strangers' hits or damage it never saw may be in the totals) only judges.
local function Apply(entry, castID, row, frozen)
    entry.verdict = Judge(entry.tally, row.total, row.overkill)
    if frozen then return end
    if entry.verdict == "agree" then
        Fingerprints.Agree(castID)
    elseif entry.verdict == "over" then
        Fingerprints.Over(castID)
    end
end

-- Whether `spellID` is a spell you cast: cast this fight (`fight.cast`), or known to the DoT store (learned, or voting).
local function YourCast(spellID, fight)
    return fight.cast[spellID] or ns.Learn.Get(spellID) ~= nil or ns.Learn.Votes(spellID) ~= nil
end

-- The place in `open` of the one row the learned DoT `castID`'s tally may be filed under (Verdicts), else nil. The
-- tally does not overshoot it, and no other drawn spell with no row (`missing`) fits it too. It is no row Procs tracks,
-- of a spell you cast (YourCast) or aliased already. Its school can fill it: the row is at most the tally plus the '?'
-- hits of the DoT's school plus the fight's unseen damage, capped at DOT_FIT of the row (the DoT pass's bound), so a
-- pet's melee row is no home for a Shadow DoT's ticks. `fight` = { cast, unknown = { [school] = '?' sum }, unseen }.
local function TickRow(castID, tally, missing, open, fight)
    local school, found = ns.Learn.Get(castID).school, nil
    for position, item in ipairs(open) do
        local row = item.row
        local tol = math.max(1, row.total / 100)
        local room = tally[castID] + (fight.unknown[school] or 0) + math.min(fight.unseen, DOT_FIT * row.total) + tol
        local fits = 0
        for _, spellID in ipairs(missing) do
            if Judge(tally[spellID], row.total, row.overkill) ~= "over" then fits = fits + 1 end
        end
        if fits == 1 and Judge(tally[castID], row.total, row.overkill) ~= "over" and row.total <= room
            and not Procs.Has(row.spellID) and not Fingerprints.Alias(row.spellID) and not YourCast(row.spellID, fight) then
            if found then return nil end
            found = position
        end
    end

    return found
end

-- Pairs the tally with the meter rows and applies the verdicts. Order: same spell ID; a saved
-- alias (meter row ID -> cast spell); a new alias when exactly one tally and exactly one
-- agreeing row are left; a learned DoT's tally with the one row its ticks may be filed under (TickRow). Rows with
-- no tally stay "unpaired" and are returned in `open`, with their place in `results`, for the learning pass. A
-- `frozen` read (see Apply) pairs a new alias for its own verdicts but saves none. `fight` is what TickRow reads.
local function Verdicts(tally, rows, frozen, fight)
    local results, open, paired = {}, {}, {}
    for _, row in ipairs(rows) do
        local drawn = tally[row.spellID]
        local entry = { spellID = row.spellID, meterID = row.spellID, tally = drawn or 0, meter = row.total }
        results[#results + 1] = entry
        if drawn then
            paired[row.spellID] = true
            Apply(entry, row.spellID, row, frozen)
        else
            entry.verdict = "unpaired"
            open[#open + 1] = { row = row, index = #results }
        end
    end

    -- A saved alias names the cast spell a meter row belongs to. A learned proc owns its row, even
    -- against an alias saved before it was learned. A cast with several aliased rows open pairs first
    -- with one that agrees: shaman6 F2 aliased Voltaic Blaze 470057 to rows 157331 and 1259101, and F3's
    -- tally 546080 met 1259101 exactly yet was judged against 157331 (32944), striking a right fingerprint.
    for _, agreeing in ipairs({ true, false }) do
        for position = #open, 1, -1 do
            local row, index = open[position].row, open[position].index
            local castID = Fingerprints.Alias(row.spellID)
            if castID and tally[castID] and not paired[castID] and not Procs.Get(row.spellID)
                and (not agreeing or Judge(tally[castID], row.total, row.overkill) == "agree") then
                paired[castID] = true
                local entry = { spellID = castID, meterID = row.spellID, tally = tally[castID], meter = row.total }
                results[index] = entry
                Apply(entry, castID, row, frozen)
                table.remove(open, position)
            end
        end
    end

    -- Drawn but absent from the meter: never counts for or against the fingerprint.
    local missing = {}
    for spellID in pairs(tally) do
        if not paired[spellID] then missing[#missing + 1] = spellID end
    end
    table.sort(missing)

    -- One spell left and one row that agrees with it: the meter lists that spell under its own ID.
    -- A learned spell is never given an alias: its trigger draws a DoT's ticks, so a
    -- row that agrees is the DoT's own, and the safety net strikes the trigger instead.
    -- A proc is its own row's ID, so it always pairs directly and never needs an alias. A row Procs
    -- tracks (a learned proc, or a candidate with a streak) is a proc's own, so it is no match.
    if #missing == 1 and not ns.Learn.Get(missing[1]) and not Procs.Get(missing[1]) then
        local castID = missing[1]
        local match, matches = nil, 0
        for position, item in ipairs(open) do
            if not Procs.Has(item.row.spellID) and Judge(tally[castID], item.row.total, item.row.overkill) == "agree" then
                match, matches = position, matches + 1
            end
        end
        if matches == 1 then
            local row, index = open[match].row, open[match].index
            if not frozen then Fingerprints.SetAlias(row.spellID, castID) end
            local entry = { spellID = castID, meterID = row.spellID, tally = tally[castID], meter = row.total }
            results[index] = entry
            Apply(entry, castID, row, frozen)
            table.remove(open, match)
            missing = {}
        end
    end

    -- A learned DoT drawn with no row of its own: its ticks are filed under another ID when exactly one open row can
    -- hold them (TickRow). Run mage F2: Arcane Missiles 5143 (learned as a DoT by votes) drew 48508 of its ticks, and
    -- row 7268 held 161687 with 7268 never cast; with no row, two unpaired reads dropped it and its 73393 drawn was
    -- wrong. A trigger that drew the ticks of a DoT you cast (Tentacle Slam 1227280 drawing Vampiric Touch 34914)
    -- still gets no alias: that row is the DoT's own.
    local claims = {}
    for _, spellID in ipairs(missing) do
        if ns.Learn.Get(spellID) and not Procs.Get(spellID) and tally[spellID] > 0 then
            local position = TickRow(spellID, tally, missing, open, fight)
            if position then claims[position] = spellID end
        end
    end
    local taken = {}
    for position = #open, 1, -1 do
        local castID = claims[position]
        if castID then
            local row, index = open[position].row, open[position].index
            if not frozen then Fingerprints.SetAlias(row.spellID, castID) end
            local entry = { spellID = castID, meterID = row.spellID, tally = tally[castID], meter = row.total }
            results[index] = entry
            Apply(entry, castID, row, frozen)
            table.remove(open, position)
            taken[castID] = true
        end
    end
    for position = #missing, 1, -1 do
        if taken[missing[position]] then table.remove(missing, position) end
    end

    for _, spellID in ipairs(missing) do
        results[#results + 1] = { spellID = spellID, meterID = spellID, tally = tally[spellID], meter = 0,
            verdict = "unpaired" }
    end

    return results, open
end

-- Groups the '?' hits that one unlearned cast can explain by school and base spell, in a
-- fixed order. A group { castID, school, sum, hits } also keeps `top`, the same for only each
-- cast's largest hit: the meter row holds one direct hit per cast, while a cast's window may
-- also take untracked DoT ticks on its target. A group is learned when one way's sum agrees with
-- exactly one still-unpaired row and that row agrees with no other group. A group also counts the
-- casts it covers (`covered`, distinct cast times) of all its cast's casts this fight (`casts`, over
-- every '?' hit of that cast, any school), for Pairs. A group whose normal-scale sizes span more than a
-- crit is `mixed`: other hits share its cast windows (Surging Totem's ~11K ticks among ~55K Lightning
-- Bolts summed within 1 % of the bolt's row, run 20261025T192458Z), so only its `top` may pair.
-- `Burst(hit, castID)` (BurstRow) names a hit of another row's burst, which is no cast's largest.
local function Groups(unknown, Burst)
    local byKey, list, castTimes = {}, {}, {}
    for _, hit in ipairs(unknown) do
        if hit.castID then
            castTimes[hit.castID] = castTimes[hit.castID] or {}
            castTimes[hit.castID][hit.castAt] = true
            local key = hit.castID .. ":" .. hit.school
            local group = byKey[key]
            if not group then
                group = { castID = hit.castID, school = hit.school, sum = 0, hits = {}, topOf = {} }
                byKey[key] = group
                list[#list + 1] = group
            end
            group.sum = group.sum + hit.amount
            group.hits[#group.hits + 1] = hit
            local top = group.topOf[hit.castAt]
            local largest = not top or hit.amount > top.amount
            if largest and not Burst(hit, hit.castID) then group.topOf[hit.castAt] = hit end
        end
    end
    for _, group in ipairs(list) do
        group.covered, group.casts = 0, 0
        for _ in pairs(group.topOf) do group.covered = group.covered + 1 end
        for _ in pairs(castTimes[group.castID]) do group.casts = group.casts + 1 end
        local low, high
        for _, hit in ipairs(group.hits) do
            if hit.size then low, high = math.min(low or hit.size, hit.size), math.max(high or hit.size, hit.size) end
        end
        group.mixed = low ~= nil and high > low * Streams.CRIT_LO
        group.top = { castID = group.castID, sum = 0, hits = {} }
        for _, hit in ipairs(group.hits) do
            if group.topOf[hit.castAt] == hit then
                group.top.sum = group.top.sum + hit.amount
                group.top.hits[#group.top.hits + 1] = hit
            end
        end
    end
    table.sort(list, function(a, b)
        if a.castID ~= b.castID then return a.castID < b.castID end

        return a.school < b.school
    end)

    return list
end

-- Whether `hit` alone is the whole of an open row (total, up to its overkill) that is neither `castID`'s nor aliased
-- to it (`castID` false: any open row): a one-hit row's hit, not the cast's. Run shaman5 F9: 40935 (row 157348) and
-- 25142 (row 1310088) landed in Lightning Bolt 188196's windows, and every hit there summed 291200 against its row's
-- 225123, the rest exactly.
local function LoneRow(open)
    return function(hit, castID)
        for _, item in ipairs(open) do
            local row = item.row
            if row.spellID ~= castID and Fingerprints.Alias(row.spellID) ~= castID
                and hit.amount >= row.total and hit.amount <= row.total + row.overkill then
                return true
            end
        end

        return false
    end
end

-- Whether the '?' hits of `hit`'s school in its frame, two or more, sum to the whole of an open row that is neither
-- `castID`'s nor aliased to it (LoneRow): another spell's burst on the plates around, not the cast's hit. Run mage F1:
-- Arcane Blast 30451 was cast on the stamp of a 10640 on its target and 6143s on 2 other plates, 22926 = row 210833
-- exactly; as that cast's largest hit the 10640 taught Arcane Blast (~5K) a band up to it, and in F5 its padded band
-- drew a 15812 of the same burst (row over by 9853) while its own 5056 0.05 s later went by as '?'.
local function BurstRow(open, unknown)
    local frames = {}
    for _, hit in ipairs(unknown) do
        local key = hit.at .. ":" .. hit.school
        local frame = frames[key] or { sum = 0, count = 0 }
        frames[key], frame.sum, frame.count = frame, frame.sum + hit.amount, frame.count + 1
    end
    local Lone = LoneRow(open)

    return function(hit, castID)
        local frame = frames[hit.at .. ":" .. hit.school]

        return frame.count >= 2 and Lone({ amount = frame.sum }, castID)
    end
end

-- The '?' hits, frame mates and strangers (Teacher.Stranger) of a read by "school:second" of their stamp.
local function PoolOf(lists)
    local pool = {}
    for _, hits in ipairs(lists) do
        for _, hit in ipairs(hits) do
            local key = hit.school .. ":" .. math.floor(hit.at)
            pool[key] = pool[key] or {}
            table.insert(pool[key], hit)
        end
    end

    return pool
end

-- The hits of `pool` (PoolOf) of `school` in one other frame than `top`'s within Casts.SPLASH of it and after the
-- cast's stamp `castAt`: the frame of the largest such hit on a plate not in `plates`, and the hits there like it
-- (Streams.SIZE_GUARD), one per such plate. Hits in `spent` or `taken` are skipped. No splash lands before its cast
-- does: run druid2 F1, Ravage's hits on the plates around came on Ferocious Bite 22568's cast stamps and met Bite's
-- row, but F2's meter filed them under 441591, and Bite's area drew 293575 against its row's 202485.
local function Beyond(top, castAt, school, pool, plates, spent, taken)
    local near = {}
    for second = math.floor(top.at - ns.Casts.SPLASH), math.floor(top.at + ns.Casts.SPLASH) do
        for _, hit in ipairs(pool[school .. ":" .. second] or {}) do near[#near + 1] = hit end
    end
    local function Free(hit)
        return hit.size and not plates[hit.plate] and not spent[hit] and not taken[hit]
    end
    local best
    for _, hit in ipairs(near) do
        if hit.at ~= top.at and hit.at > castAt and math.abs(hit.at - top.at) <= ns.Casts.SPLASH and Free(hit)
            and (not best or hit.amount > best.amount) then
            best = hit
        end
    end
    local found, hitPlates = {}, {}
    for _, hit in ipairs(best and near or {}) do
        if hit.at == best.at and Free(hit) and not hitPlates[hit.plate]
            and math.abs(hit.size - best.size) <= Streams.SIZE_GUARD * math.max(hit.size, best.size) then
            hitPlates[hit.plate] = true
            found[#found + 1] = hit
        end
    end

    return found
end

-- A group's `fan` = { castID, sum, hits, castOf, mates, area, covered, casts, fan }: per cast, every '?' hit of its
-- school on its largest hit's plate in that hit's frame (an AoE's primary and its own splash there), plus the '?' hits
-- and frame mates (Teacher.Mate, `mates`) of that school in that frame on other plates within Streams.SIZE_GUARD of one
-- of those sizes: the splash on the plates around. `area` when every counted cast had such a hit. The cand takes mates
-- like its largest hit only: run hunter F1, 392060's two casts each put a 58K crit and a 14357 splash on the target and
-- 14357s (a 28713 crit) on 4 other plates 0.52 s later, 288046 = row 392058 exactly; its cand (largest + mates like it)
-- summed 115763, and that row (10-14 % of both hunter logs) stayed '?' in every fight.
-- With `pool` (Beyond), each cast's way also takes one other frame within Casts.SPLASH of its largest hit (Beyond) as
-- mates: an AoE whose target hit and splash on the plates around land in two frames, either first. That way is the
-- group's `across`, which pairs only when it meets the row exactly over COVER_CASTS casts or more (FanCovers). Run
-- paladin F2: Hammer of Light 427453's first cast put 47635 on its target 0.30 s after it and two crits and two
-- normal hits (26-27K normal size) on 4 other plates 0.30 s later, its second a 94782 crit and 4 plates 0.16 s later:
-- 509668, its row exactly. Learned at F3's read instead, it left that fight's 294718 '?'.
local function Fan(group, frames, mates, spent, pool)
    local cand = group.cand
    local fan = { castID = group.castID, sum = 0, hits = {}, castOf = {}, mates = {}, area = true, fan = true,
        covered = 0, casts = cand.casts }
    local mateFrames = {}
    for _, mate in ipairs(mates or {}) do
        if mate.school == group.school then
            mateFrames[mate.at] = mateFrames[mate.at] or {}
            table.insert(mateFrames[mate.at], mate)
        end
    end
    local function Take(hit, candidate)
        fan.sum = fan.sum + hit.amount
        fan.hits[#fan.hits + 1] = hit
        fan.castOf[hit] = candidate
    end
    for _, top in ipairs(cand.hits) do
        if not cand.mates[top] then
            local candidate = group.castOf[top]
            fan.covered = fan.covered + 1
            local sizes = {}
            for _, hit in ipairs(group.all.hits) do
                local of = group.all.castOf[hit]
                if hit.at == top.at and hit.plate == top.plate and of.castAt == candidate.castAt then
                    Take(hit, of)
                    sizes[#sizes + 1] = hit.size
                end
            end
            local mated, plates = false, { [top.plate] = true }
            for _, others in ipairs({ frames[top.at .. ":" .. group.school] or {}, mateFrames[top.at] or {} }) do
                for _, hit in ipairs(others) do
                    local like = false
                    for _, size in ipairs(sizes) do
                        like = like or hit.size and size
                            and math.abs(hit.size - size) <= Streams.SIZE_GUARD * math.max(hit.size, size)
                    end
                    if like and hit.plate ~= top.plate and not spent[hit] and not fan.castOf[hit] then
                        fan.mates[hit], mated, plates[hit.plate] = true, true, true
                        Take(hit, candidate)
                    end
                end
            end
            local beyond = pool and Beyond(top, candidate.castAt, group.school, pool, plates, spent, fan.castOf)
            for _, hit in ipairs(beyond or {}) do
                fan.mates[hit], mated = true, true
                Take(hit, candidate)
            end
            fan.area = fan.area and mated
        end
    end

    return fan
end

-- Groups each base's '?' hits by school through their candidates (Casts.Candidates), not the sole
-- cast: a hit whose frame also holds another spell's cast has no sole cast, so its own cast's group misses it
-- (run lock F1: both Haunt 48181 hits shared a frame with Darkglare or Unstable Affliction, and the two summed
-- to its row exactly). A learned base takes only hits of its school in its padded band (Casts.InBand), the hits
-- it missed: run shaman5 learned Lava Burst 51505 on an AoE pack (~42K at 0.20-0.28 s), then a lone dummy's 69K
-- hit at 0.12 s met its row and was never learned. A hit goes to the newest candidate cast of each base; each
-- cast keeps its largest hit, plus its frame mates: the '?' hits of its school in its frame on other plates within
-- Streams.SIZE_GUARD of its size. Casts are logged on the target's plate only, so an AoE cast's other plates name no
-- cast: run shaman5 F1, rowless Voltaic Blaze 470057 hit 5 plates in its cast frame 3 times, and the 15 hits summed
-- to row 1259101 (789844 of 789850); the 1.4K hits of another spell in one of those frames are no mates.
-- A group { castID, school, cand = { castID, sum, hits, castOf, mates, area, covered, casts } } pairs only with the
-- cast's own row unless `area` (every counted cast had a mate; Pairs); `castOf[hit]` is the candidate that hit is
-- learned under, `mates[hit]` marks a mate (learned as a chain hop, or as the cast's area when the way met the cast's
-- own row: Pass). Hits in `spent` are skipped.
-- `all` = { castID, sum, hits, castOf } is every hit of the group, not only each cast's largest: Elemental Overload
-- lands on the bolt's plate ~0.45x its size, and Lightning Bolt 188196's row holds both (ele log F3: 63230 + 28817 +
-- 64483 + 26106 + 25821 = row 208457), so its cand stays under the row. It pairs only in short fights (SHORT_CASTS).
-- `all` leaves out each hit `Lone(hit, castID)` names the whole of another row.
local function CandidateGroups(unknown, spent, Lone, mates, strangers)
    local byKey, list = {}, {}
    for index, hit in ipairs(unknown) do
        if index % 1024 == 0 then Teacher.Yield() end
        local newest = {}
        for _, candidate in ipairs(not spent[hit] and hit.candidates or {}) do
            local castID = candidate.castID
            local older = newest[castID]
            local fp = Fingerprints.IsLearned(castID) and Fingerprints.Get(castID)
            local fits = not fp or hit.school == fp.school and ns.Casts.InBand(castID, candidate.castSpell, hit.size)
            if fits and (not older or candidate.castAt > older.castAt) then
                newest[castID] = candidate
            end
        end
        for castID, candidate in pairs(newest) do
            local key = castID .. ":" .. hit.school
            local group = byKey[key]
            if not group then
                group = { castID = castID, school = hit.school, topOf = {}, castOf = {},
                    all = { castID = castID, sum = 0, hits = {}, castOf = {} } }
                byKey[key] = group
                list[#list + 1] = group
            end
            if not Lone(hit, castID) then
                group.all.sum = group.all.sum + hit.amount
                group.all.hits[#group.all.hits + 1] = hit
                group.all.castOf[hit] = candidate
            end
            local top = group.topOf[candidate.castAt]
            if not top or hit.amount > top.amount then
                group.topOf[candidate.castAt] = hit
                group.castOf[hit] = candidate
            end
        end
    end
    Teacher.Yield()
    local frames = {} -- "at:school" -> the '?' hits of that school in that frame
    for _, hit in ipairs(unknown) do
        local key = hit.at .. ":" .. hit.school
        frames[key] = frames[key] or {}
        table.insert(frames[key], hit)
    end
    Teacher.Yield()
    for _, group in ipairs(list) do
        Teacher.Yield()
        local cand = { castID = group.castID, sum = 0, hits = {}, castOf = group.castOf, mates = {}, area = true,
            covered = 0, casts = 0 }
        group.cand = cand
        local function Take(hit)
            cand.sum = cand.sum + hit.amount
            cand.hits[#cand.hits + 1] = hit
        end
        for _, hit in ipairs(unknown) do
            local candidate = group.castOf[hit]
            if candidate and group.topOf[candidate.castAt] == hit then
                Take(hit)
                cand.covered = cand.covered + 1
                local mated = false
                for _, mate in ipairs(frames[hit.at .. ":" .. hit.school]) do
                    local like = mate.size and hit.size
                        and math.abs(mate.size - hit.size) <= Streams.SIZE_GUARD * math.max(mate.size, hit.size)
                    if like and mate.plate ~= hit.plate and not spent[mate] and not group.castOf[mate] then
                        group.castOf[mate], cand.mates[mate], mated = candidate, true, true
                        Take(mate)
                    end
                end
                cand.area = cand.area and mated
            end
        end
    end
    local castsOf = {}
    for _, hit in ipairs(unknown) do
        for _, candidate in ipairs(hit.candidates or {}) do
            castsOf[candidate.castID] = castsOf[candidate.castID] or {}
            castsOf[candidate.castID][candidate.castAt] = true
        end
    end
    Teacher.Yield()
    local pool = PoolOf({ unknown, mates or {}, strangers or {} })
    for _, group in ipairs(list) do
        Teacher.Yield()
        group.stamps = castsOf[group.castID] or {}
        for _ in pairs(group.stamps) do group.cand.casts = group.cand.casts + 1 end
        group.fan = Fan(group, frames, mates, spent)
        group.across = Fan(group, frames, mates, spent, pool)
    end
    table.sort(list, function(a, b)
        if a.castID ~= b.castID then return a.castID < b.castID end

        return a.school < b.school
    end)

    return list
end

-- Whether the cast pass may pair `way` (a group, its `top`, or a `cand`) with a row: the sum agrees, and a
-- row of another ID belongs to no one else. It is not a row Procs tracks (a castless proc's own;
-- spec 3.1 Rev 4), the cast has no row of its own this session, and the row is not the own row
-- of another cast this fight (`owners.rows`, `owners.casts`; Rev 5). A cast's own row still pairs.
-- A `top`, a `cand` or an `all` pairs only with the cast's own row: one largest hit often equals some other spell's
-- one-hit row by chance. An `area` cand (each cast's largest with its frame mates) is a whole sum and may, and so is
-- a cand that covers a short kill's casts (Covers).
-- An `all` pairs only with at most SHORT_CASTS casts, and may mix sizes: overloads are the cast's own.
-- A row of another ID also needs the way in at least half the cast's casts:
-- a castless proc's lone hit in one of many cast frames is no hit of the cast (run 153349Z: one holy
-- 2364 after 1 of 6 Void Volley casts equalled the proc's row 1260076). Its delays span at most ALIAS_SPREAD.
-- A row a filled sum aliased to the cast (Steady's OtherRow: the cast learned nothing then, and learns under that row
-- later) is the cast's own, unless Procs tracks it. Run hunter2: a filled sum aliased Auto Shot 75 to 467718 in F2;
-- its later hits landed 0.0-0.6 s after their casts (no steady delay), F4's 5 summed by each cast's largest to row 75
-- exactly, and as another ID's row it stayed '?' (971K of 998K). A plain alias keeps the rules above: its cast learned
-- samples where it was set, and a stale one (lock2's saved 446285 -> 205180) took a proc's hit and its learning.
local function DelaySpan(way)
    local low, high = math.huge, -math.huge
    for _, hit in ipairs(way.hits) do
        local cast = way.castOf and way.castOf[hit] or hit
        local delay = hit.at - cast.castAt
        low, high = math.min(low, delay), math.max(high, delay)
    end

    return high - low
end

-- Whether `way` is a cand of exactly COVER_CASTS casts with no frame mates, one hit from each, like-sized (within
-- COVER_SPREAD), that meets `row` to COVER_TOL while no cast holds that row as an alias: a whole sum of a short kill,
-- which may pair a row of another ID and teaches at once (Pass). One cast is luck (one largest hit often equals another
-- spell's one-hit row); from 3 casts on the steady pass reads the rhythm and fills or refuses odd sizes (Steady.lua).
-- Run warrior F1: two Execute casts left one hit each 1.01 s later, 1608442 + 1840536 = row 5308's 3448978, and with
-- the cand held to the cast's own row its 11.4M row of F2 (32 % of that fight) went by as '?'.
local function Covers(group, way, row)
    if way ~= group.cand or way.casts ~= COVER_CASTS or way.covered ~= COVER_CASTS or #way.hits ~= COVER_CASTS
        or next(way.mates) ~= nil or Fingerprints.Alias(row.spellID) ~= nil then
        return false
    end
    local low, high = math.huge, 0
    for _, hit in ipairs(way.hits) do
        if not hit.size then return false end
        low, high = math.min(low, hit.size), math.max(high, hit.size)
    end
    local tol = math.max(1, row.total * COVER_TOL)

    return high <= COVER_SPREAD * low and way.sum >= row.total - tol and way.sum <= row.total + row.overkill + tol
end

-- Whether `way` is an area fan (Fan) of COVER_CASTS casts or more that meets `row` to COVER_TOL: every cast put its hit
-- and like-sized splash on the plates around, and the whole sum is the row's. It teaches at once (Pass), as Covers.
-- Run hunter F1: 392060's two casts each put a 58K crit and a 14357 splash on the target and 14357s on 4 other plates,
-- 288046 = row 392058 exactly; learned from 3 casts only, its 279136 of F2 went by as '?'.
local function FanCovers(way, row)
    if not (way.fan and way.area and way.covered >= COVER_CASTS) then return false end
    local tol = math.max(1, row.total * COVER_TOL)

    return way.sum >= row.total - tol and way.sum <= row.total + row.overkill + tol
end

local function Pairs(group, way, row, owners)
    if way == group and group.mixed or way == group.all and group.cand.casts > SHORT_CASTS
        or way == group.fan and not way.area or way == group.across and not FanCovers(way, row) then
        return false
    end
    local whole = way == group or way.area or Covers(group, way, row)
    local own = row.spellID == group.castID or Fingerprints.Alias(row.spellID) == group.castID
        and Fingerprints.Filled(group.castID) and not Procs.Has(row.spellID)
    if not own
        and (not whole or Procs.Has(row.spellID) or owners.rows[group.castID] or owners.casts[row.spellID]
            or 2 * way.covered < way.casts or DelaySpan(way) > ALIAS_SPREAD) then
        return false
    end

    return Judge(way.sum, row.total, row.overkill) == "agree"
end

-- The IDs that own a meter row this session and the cast IDs of this fight's groups (the candidate passes add theirs).
local function Owners(groups, rows)
    local owners = { rows = {}, casts = {} }
    for _, row in ipairs(rows) do owners.rows[row.spellID] = true end
    for _, group in ipairs(groups) do owners.casts[group.castID] = true end

    return owners
end

-- The most hits of `way` one cast left on its own plate (a frame mate is another plate's).
local function OwnHitsPerCast(way)
    local counts, most = {}, 0
    for _, hit in ipairs(way.hits) do
        if not (way.mates and way.mates[hit]) then
            local castAt = (way.castOf and way.castOf[hit] or hit).castAt
            counts[castAt] = (counts[castAt] or 0) + 1
            most = math.max(most, counts[castAt])
        end
    end

    return most
end

-- Whether two stamp sets hold the same cast times, at least COVER_CASTS of them.
local function SameStamps(a, b)
    local count = 0
    for at in pairs(a) do
        if not b[at] then return false end
        count = count + 1
    end
    for at in pairs(b) do
        if not a[at] then return false end
    end

    return count >= COVER_CASTS
end

-- Whether `sum` meets `row` exactly: from its total up to its overkill.
local function Meets(sum, row) return sum >= row.total and sum <= row.total + row.overkill end

-- The way the cand pass tries for `group` against `row`: its `cand`, unless that agrees with the cast's own row only
-- inside the tolerance (Judge) while exactly one size window of its casts' own-plate hits (`all`, sorted by size, the
-- largest within COVER_SPREAD of the smallest) meets the row exactly and holds a hit of each cast the cand covers,
-- COVER_CASTS casts or more. That window is the way. Run paladin2 F1: a castless proc (row 383921) hit 0.13-0.15 s after
-- 2 of Judgment 20271's 3 casts, 8012 and 8265, and as those casts' largest hits they summed with the first cast's 5574
-- to 21851 against Judgment's row 21917; its hits were 5574 + 5429 + 5395 + 5519, the row exactly. Learned on the 8K
-- hits, its band drew F4's 8628 of the proc as Judgment. The way's `cap` is the smallest of the casts' largest hits it
-- left out past its own sizes: no hit of the spell (Fingerprints.SetCap), so its padded band stops below it, and F4's
-- 8628 and 16914 crit of the proc (25542, row 383921 exactly) stay '?'. With no `row` (Twins) it is the cand.
local function ExactWay(group, row)
    local cand = group.cand
    if not row or row.spellID ~= group.castID or Meets(cand.sum, row)
        or Judge(cand.sum, row.total, row.overkill) ~= "agree" then
        return cand
    end
    local covered, plateOf = {}, {}
    for _, hit in ipairs(cand.hits) do
        if not cand.mates[hit] then
            local castAt = cand.castOf[hit].castAt
            covered[castAt], plateOf[castAt] = true, hit.plate
        end
    end
    local all, hits = group.all, {}
    for _, hit in ipairs(all.hits) do
        if hit.size and plateOf[all.castOf[hit].castAt] == hit.plate then hits[#hits + 1] = hit end
    end
    table.sort(hits, function(a, b)
        if a.size ~= b.size then return a.size < b.size end

        return a.at < b.at
    end)
    local found
    for first = 1, #hits do
        local sum, stamps = 0, {}
        for last = first, #hits do
            if hits[last].size > COVER_SPREAD * hits[first].size then break end
            sum = sum + hits[last].amount
            stamps[all.castOf[hits[last]].castAt] = true
            if Meets(sum, row) and SameStamps(stamps, covered) then
                if found then return cand end
                found = { first = first, last = last, sum = sum }
            end
        end
    end
    if not found then return cand end
    local way = { castID = group.castID, sum = found.sum, hits = {}, castOf = all.castOf, mates = {},
        covered = cand.covered, casts = cand.casts }
    for index = found.first, found.last do way.hits[#way.hits + 1] = hits[index] end
    for _, hit in ipairs(cand.hits) do
        if not cand.mates[hit] and hit.size and hit.size > hits[found.last].size then
            way.cap = math.min(way.cap or hit.size, hit.size)
        end
    end

    return way
end

-- The groups that are twins of an earlier one, by index: two cast IDs with no meter row of their own that the game
-- logs on the same stamps every time (COVER_CASTS or more), whose ways hold the same hits in one school. The earlier
-- (lower ID) stands for both, or the row both agree with pairs with neither. Run warrior F1: Execute logs casts of
-- 163201 and 260798 on one stamp, the meter files the hits under 5308, and both cands summed to that row (3448978)
-- exactly. One shared stamp is no twin: shaman6 F1 cast Ascendance 114050 on Meteor 117588's only stamp, and Meteor's
-- own row then paired with neither.
local function Twins(groups, WayOf, owners)
    local twin = {}
    for index, group in ipairs(groups) do
        local way = WayOf(group)
        for earlier = 1, index - 1 do
            local other, otherWay = groups[earlier], WayOf(groups[earlier])
            local same = group.stamps and other.stamps and other.school == group.school
                and not owners.rows[group.castID] and not owners.rows[other.castID]
                and #otherWay.hits == #way.hits and SameStamps(group.stamps, other.stamps)
            for position, hit in ipairs(same and way.hits or {}) do
                if otherWay.hits[position] ~= hit then same = false end
            end
            if same and not twin[earlier] then
                twin[index] = true
                break
            end
        end
    end

    return twin
end

local function Agrees(group, way, row, owners, gate)
    return Pairs(group, way, row, owners) and (not gate or gate(group, way, row))
end

-- One pairing pass over the rows and groups `seen` does not hold yet: `WayOf(group, row)` is the
-- group's sum to try against that row. A row and a group that agree only with each other are learned; every row
-- and group that agreed with anything goes into `seen`, so a later pass never revisits them. A `gate(group, way, row)`
-- refuses a pairing before it counts (StrictWay): a refused way leaves its row and group unseen for the next pass.
local function Pass(groups, open, owners, WayOf, seen, results, learned, rewritten, gate)
    local groupsOf, rowsOf, twin = {}, {}, Twins(groups, WayOf, owners)
    for position, item in ipairs(open) do
        for groupIndex, group in ipairs(groups) do
            local isFree = not seen.rows[position] and not seen.groups[groupIndex] and not twin[groupIndex]
            local way = isFree and WayOf(group, item.row)
            if way and Agrees(group, way, item.row, owners, gate) then
                groupsOf[position] = (groupsOf[position] or 0) + 1
                rowsOf[groupIndex] = (rowsOf[groupIndex] or 0) + 1
            end
        end
    end

    for position, item in ipairs(open) do
        for groupIndex, group in ipairs(groups) do
            local row = item.row
            local way = WayOf(group, row)
            if groupsOf[position] == 1 and rowsOf[groupIndex] == 1 and Agrees(group, way, row, owners, gate) then
                -- A sum that met the cast's own row is exact and teaches from one cast (Fingerprints EXACT_CASTS);
                -- an alias row's keeps LEARN_CASTS, and so does an `all` sum, which mixes sizes: in run shamanele
                -- its one-cast pairs cost Lightning Bolt 188196 1.9 pt, in run druid2 it drew Ravage past its row.
                -- Run dk with every pair at one cast: Outbreak 77575's one-cast alias of row 317792 made that row
                -- owned (Procs.lua Owned), so its proc never learned (-0.65 pt late). A cand that Covers a short kill's
                -- two casts is exact too: no later read of that kill would add a third. So is an area fan that
                -- meets the row (FanCovers).
                local exact = row.spellID == group.castID and way ~= group.all or Covers(group, way, row)
                    or FanCovers(way, row)
                -- An exact way's frame mates are its cast's area (Fingerprints.SetArea), no chain hops: a chain draws
                -- from its own plate's hit on, and run shaman6 F2's Meteor 117588 hit its 4 mates before its target in
                -- one frame, so as a chain it drew 61504 of 371725. A fan's mates (Fan) are its area too, and so are
                -- the mates of a cast a fan marked area before: run priest4, 1227280's cand met its alias row in F7 (a
                -- mate as a hop), its fan taught area in F10, its cand met the row again in F11, and with those mates
                -- as chain hops its record took a second frame on the plates it had hit (F12 drew 31914 against 20644).
                -- A fan's mates share its own hits' frames, so the area it teaches is those frames' (areaFrame).
                local before = Fingerprints.Get(group.castID)
                local area = (exact or way.fan or before ~= nil and before.area == true) and way.mates ~= nil
                    and next(way.mates) ~= nil
                for _, hit in ipairs(way.hits) do
                    local cast = way.castOf and way.castOf[hit] or { castAt = hit.castAt, castSpell = hit.castSpell }
                    local hops = way.mates and way.mates[hit] and not area and 2 or 1
                    Fingerprints.Add(group.castID, { school = hit.school, delay = hit.at - cast.castAt,
                        castAt = cast.castAt, hops = hops, spell = cast.castSpell, size = hit.size, exact = exact })
                end
                -- A saved alias stays as it was: a filled one keeps the cast's crits near its sizes (Casts.Claim). Run
                -- hunter2 F7: set plainly, 467718 drew a 25918 crit (12959 halved, another spell's size) on its stamp.
                if row.spellID ~= group.castID and Fingerprints.Alias(row.spellID) ~= group.castID then
                    Fingerprints.SetAlias(row.spellID, group.castID)
                end
                Fingerprints.SetPerCast(group.castID, OwnHitsPerCast(way))
                if way.cap then Fingerprints.SetCap(group.castID, way.cap) end
                if area then Fingerprints.SetArea(group.castID, nil, way.fan == true) end
                learned[#learned + 1] = way
                rewritten[position] = true
                results[item.index] = { spellID = group.castID, meterID = row.spellID, tally = way.sum,
                    meter = row.total, verdict = "agree" }
            end
        end
    end
    for position in pairs(groupsOf) do seen.rows[position] = true end
    for groupIndex in pairs(rowsOf) do seen.groups[groupIndex] = true end
end

-- The DoT pass: a spell cast this fight whose own row stayed open, and one school with tick streams that row
-- bounds both ways: the school's '?' hits no learned way took sum to at most the row, and the row to at most those
-- hits plus the fight's unseen damage (meter total - seen) and to at most its stream ticks (no rhythm proc's) plus the
-- ticks before their births, each capped at DOT_FIT of the row. A '?' hit that alone is the whole of an open row is
-- that row's (LoneRow), not a tick, and a school whose '?' sum meets any open row exactly is left to the remainder pass
-- (Procs.lua Remainders), which learns it at once and draws every tick in its band. Each must be the only one of the
-- other among every open row, free or not, and the row must be free. The spell is learned as that school's DoT at the
-- rhythm most of the stream ticks keep (Procs.PeriodNear), its votes set aside, and a second series in those streams
-- as the row's rhythm proc (SecondSeries), with the steady fall its streams share, if any (SeriesFall).
-- Run lock2 F4 read first (bench shuffle): school 36's '?' (220613) met Wither 445468's row exactly, but Wither was
-- not cast there; the one free row in bounds was Unstable Affliction 1259790's (222218), and learned as a school-36
-- DoT it kept UA's own stack ticks from learning (up to 514186 a seed).
-- Run lock4 F1: Malevolence 442726's one 24486 hit (row 446285; Wither's ticks in its cast's window kept the cast pass
-- off it) sat among Wither's '?' hits, 284497 against its row 263686; without it 260011, streams 248321 (94 %), 4087
-- unseen. Learned there, Wither drew 1.69M more by F18 (F2 1311996 of its 1492771 row, spread by Seed of Corruption).
-- Run lock F1: Wither's '?' sum met its row (192991) exactly; as a DoT it drew 63921 of F2's 180239, as the remainder
-- all of it.
-- Run lock3 F1: Wither 445468 was cast once, Seed of Corruption spread it to 5 plates and no birth window held the
-- cast, so it had no vote; it voted only in F5, after 1.4M of its 2.2M had gone by as '?'. Its row (772071) held
-- every school-36 '?' hit (740626, 96 %) and its streams (704829, 91 %): 144 ticks at 1.32-1.51 s, 57 at ~1.0 s under
-- Malevolence 442726. Either sum alone fits rows by chance. Streams: paladin F2 holy 136937 against Judgment 20271's
-- 139520, holy '?' in the millions; shaman2 F1 fire 572431 against Flame Shock 188389 with 16473 of fire left '?'
-- (learned at 4.96 s it cost shaman2 3.3 pt). '?' hits: hunter F10 physical 95314 against 466930, streams 23451.
local function DotPeriod(records)
    table.sort(records, function(a, b) return a.period < b.period end)
    local best, most = nil, 0
    for _, anchor in ipairs(records) do
        local ticks, weighted = 0, 0
        for _, rec in ipairs(records) do
            if Procs.PeriodNear(anchor.period, rec.period) then
                ticks, weighted = ticks + rec.n, weighted + rec.n * rec.period
            end
        end
        if ticks > most then best, most = weighted / ticks, ticks end
    end

    return best
end

-- A second series' steady fall: the mean of its streams' falls (Streams' Fall) when two or more fell and each sits
-- within Streams.FALL_SPREAD of that mean, else nil. Run lock4 F1: Wither's collapse streams fell x0.982 a tick.
local function SeriesFall(series)
    local sum, count = 0, 0
    for _, fall in ipairs(series.falls) do sum, count = sum + fall, count + 1 end
    if count < 2 then return nil end
    local mean = sum / count
    for _, fall in ipairs(series.falls) do
        if math.abs(fall - mean) > Streams.FALL_SPREAD then return nil end
    end

    return mean
end

-- The DoT pass's second series: the same bounds that make a school's streams one row's make every series in them
-- that row's. Run lock3 F1: Wither 445468's 57 ticks at ~1.0 s (4060-5637, its stacks collapsing after Malevolence
-- 442726) beside its own 1445-2171 ticks at 1.32-1.51 s; in F2 such ticks went by as '?' (319424 of its 666459 row).
-- Returns the period, lo and hi of the records the DoT's `period` does not keep (Procs.PeriodNear), clustered as
-- DotPeriod clusters them, with the most ticks, when that cluster spans two streams or more and its normal sizes
-- miss the DoT's band (else it is the DoT's own ticks, a stream that skipped some); else nil. Fourth, the series'
-- steady fall (SeriesFall), nil for none.
local function SecondSeries(records, period)
    local ownLo, ownHi, others = math.huge, 0, {}
    for _, rec in ipairs(records) do
        if Procs.PeriodNear(period, rec.period) then
            ownLo, ownHi = math.min(ownLo, rec.lo or ownLo), math.max(ownHi, rec.hi or ownHi)
        elseif rec.lo then
            others[#others + 1] = rec
        end
    end
    local best, most = nil, 0
    for _, anchor in ipairs(others) do
        local series = { ticks = 0, weighted = 0, streams = 0, lo = anchor.lo, hi = anchor.hi, falls = {} }
        for _, rec in ipairs(others) do
            if Procs.PeriodNear(anchor.period, rec.period) then
                series.ticks, series.weighted = series.ticks + rec.n, series.weighted + rec.n * rec.period
                series.streams = series.streams + 1
                series.lo, series.hi = math.min(series.lo, rec.lo), math.max(series.hi, rec.hi)
                if rec.fall then series.falls[#series.falls + 1] = rec.fall end
            end
        end
        if series.ticks > most then best, most = series, series.ticks end
    end
    if not best or best.streams < 2 or (best.lo <= ownHi and best.hi >= ownLo) then return nil end

    return best.weighted / best.ticks, best.lo, best.hi, SeriesFall(best)
end

local function DotPass(run, rows, open, rewritten, results, learned)
    local schools, order = {}, {}
    local function School(id)
        local school = schools[id]
        if not school then
            school = { sum = 0, unknown = 0, records = {} }
            schools[id], order[#order + 1] = school, id
        end

        return school
    end
    for stream, rec in pairs(run.streams or {}) do
        if not stream.procID and rec.n > 0 then
            local school = School(rec.school)
            school.sum = school.sum + rec.sum
            school.records[#school.records + 1] = { period = stream.period, n = rec.n, lo = rec.lo, hi = rec.hi,
                fall = rec.fall }
        end
    end
    local spent = {}
    for _, way in ipairs(learned) do
        for _, hit in ipairs(way.hits) do spent[hit] = true end
    end
    local Lone = LoneRow(open)
    for _, hit in ipairs(run.unknown) do
        if not spent[hit] and schools[hit.school] and not Lone(hit, false) then
            schools[hit.school].unknown = schools[hit.school].unknown + hit.amount
        end
    end
    table.sort(order)
    local cast, total = {}, 0
    for _, item in ipairs(run.casts or {}) do cast[item.spellID], cast[item.base] = true, true end
    for _, row in ipairs(rows) do total = total + row.total end
    local unseen = math.max(0, total - run.seen)
    local function Fits(row, school)
        local tol = math.max(1, row.total / 100)

        return school.unknown <= row.total + row.overkill + tol
            and row.total <= school.unknown + math.min(unseen, DOT_FIT * row.total) + tol
            and row.total <= school.sum + DOT_FIT * row.total + tol
    end
    local function Free(position)
        local id = open[position].row.spellID

        return not rewritten[position] and cast[id] and not ns.Learn.Get(id) and not Procs.Has(id)
            and not Fingerprints.IsLearned(id) and not Fingerprints.IsAliasTarget(id)
    end
    local schoolsOf, rowsOf, exact = {}, {}, {}
    for position, item in ipairs(open) do
        local row = item.row
        for _, id in ipairs(order) do
            local school = schools[id]
            if row.total <= school.unknown and school.unknown <= row.total + row.overkill then exact[id] = true end
            if Fits(row, school) then
                schoolsOf[position] = (schoolsOf[position] or 0) + 1
                rowsOf[id] = (rowsOf[id] or 0) + 1
            end
        end
    end
    for position, item in ipairs(open) do
        for _, id in ipairs(order) do
            local school, row = schools[id], item.row
            if schoolsOf[position] == 1 and rowsOf[id] == 1 and not exact[id] and Fits(row, school)
                and Free(position) then
                local raw = DotPeriod(school.records)
                local period = raw * (1 + (ns.Learn.Haste() or 0) / 100)
                if ns.Learn.Teach(row.spellID, id, period) then
                    rewritten[position] = true
                    results[item.index] = { spellID = row.spellID, meterID = row.spellID, tally = school.sum,
                        meter = row.total, verdict = "under" }
                    -- its second series draws as a rhythm proc of the row (Procs.NameStream)
                    local rate, lo, hi, fall = SecondSeries(school.records, raw)
                    if rate then Procs.Teach(row.spellID, id, lo, hi, rate, run.at, fall) end
                    if rate and ns.Debug then
                        ns.Debug("TEACH dot series %d school=%d p=%.2f band=%d-%d fall=%s", row.spellID, id, rate, lo,
                            hi, fall and string.format("%.4f", fall) or "-")
                    end
                end
                if ns.Debug then
                    ns.Debug("TEACH dot %d school=%d streams=%.0f unknown=%.0f period=%.3f -> %s", row.spellID, id,
                        school.sum, school.unknown, period, rewritten[position] and "learned" or "refused")
                end
            end
        end
    end
end

-- A clear read runs all these passes; a crowded read's target view none.
local function WidePasses(run, rows, open, rewritten, results, learned)
    for _, way in ipairs(Ground.Learn(run, rows, open, rewritten, results, learned)) do learned[#learned + 1] = way end
    Teacher.Yield()
    for _, way in ipairs(Chain.Learn(run, open, rewritten, results, learned)) do learned[#learned + 1] = way end
    Teacher.Yield()
    DotPass(run, rows, open, rewritten, results, learned)
    Teacher.Yield()
    for _, way in ipairs(Stack.Learn(run, open, rewritten, results, learned)) do learned[#learned + 1] = way end
    for _, way in ipairs(ns.Ramp.Learn(run, open, rewritten, results, learned)) do learned[#learned + 1] = way end
    for _, way in ipairs(ns.Flat.Learn(run, rows, learned)) do learned[#learned + 1] = way end
    for _, way in ipairs(ns.Train.Learn(run, rows, learned)) do learned[#learned + 1] = way end
    for _, way in ipairs(ns.Volley.Learn(run, rows, open, rewritten, results, learned)) do learned[#learned + 1] = way end
    for _, way in ipairs(ns.Area.Learn(run, rows, learned)) do learned[#learned + 1] = way end
    for _, way in ipairs(ns.Area.Twins(run, rows, learned)) do learned[#learned + 1] = way end
    for _, way in ipairs(ns.Area.Echoes(run, rows, learned)) do learned[#learned + 1] = way end
    for _, way in ipairs(ns.Link.Learn(run, rows, open, rewritten, results, learned)) do learned[#learned + 1] = way end
end

-- The pairing both Learn and CrowdLearn run: the group and top passes, then one cand pass per `candWays` accessor, each
-- way held to `gate` when given. Returns the learned ways and the set of `open` positions rewritten.
local function Pairing(run, results, open, rows, candWays, gate)
    local groups = Groups(run.unknown, BurstRow(open, run.unknown))
    Teacher.Yield()
    local owners = Owners(groups, rows)
    local seen, learned, rewritten = { rows = {}, groups = {} }, {}, {}
    Pass(groups, open, owners, function(group) return group end, seen, results, learned, rewritten, gate)
    Pass(groups, open, owners, function(group) return group.top end, seen, results, learned, rewritten, gate)
    Teacher.Yield()
    local spent = {}
    for _, way in ipairs(learned) do
        for _, hit in ipairs(way.hits) do spent[hit] = true end
    end
    local candGroups = CandidateGroups(run.unknown, spent, LoneRow(open), run.mates, run.strangers)
    Teacher.Yield()
    local candSeen = { rows = seen.rows, groups = {} }
    -- A cast a '?' hit names as a candidate is cast this fight too, so its row is its own (Owners): run shaman6 F1,
    -- Meteor 117588's cand (its 112583 crit on the target and 4 mates of 56-58K) met its row 341245 exactly, and so
    -- did Ascendance 114050's cand of the same hits as an alias, so neither paired (shaman5 F3 alike).
    for _, group in ipairs(candGroups) do owners.casts[group.castID] = true end
    for _, WayOf in ipairs(candWays) do
        Pass(candGroups, open, owners, WayOf, candSeen, results, learned, rewritten, gate)
    end

    return learned, rewritten
end

-- Learning from '?' hits (spec 6.5): rewrites the learned rows of `results` against the
-- session's meter `rows`. Whole sums pair first; a row and a group that no whole sum agreed
-- with then try `top`; then each cast's largest hit by candidates (CandidateGroups) tries the cast's
-- own row, then in a short kill every hit by candidates (`all`); then the steady pass (Steady.lua) learns from
-- steady hits no sum explained; then the ground pass (Ground.lua) learns a rowless cast's ticks on many plates,
-- bounded by one open row; then the chain pass (Chain.lua) learns a cast's hops from plate to plate under its own
-- open row, before the DoT pass: a proven chain is direct hits, so they leave the school's '?' sum the DoT pass
-- bounds; then the DoT pass learns a cast's DoT from its school's streams, bounded by its own open row; then the
-- stack pass (Stack.lua) learns a stacking DoT's ticks on its cast's plate under its own open row, and the flat pass
-- (Flat.lua) a learned cast hit's same-size DoT ticks on its plate under its row's room; then the area
-- pass (Area.lua) marks a spell learned before this read, or by the steady pass alone at it, whose row's residual its
-- hits on other plates explain; last, the link pass (Link.lua) gathers a cast's evidence for a row of another ID that
-- its hits on the plates around its target meet exactly.
-- A way the meter proved also teaches how many hits one cast landed on its plate (Fingerprints.SetPerCast), and an
-- exact way with frame mates that its casts hit the plates around their target (Fingerprints.SetArea).
-- A fingerprint learned under a learned DoT of another school drops the DoT: the cast's own hits own its row, so
-- the DoT's draws were other spells' (a stale save's Nature DoT under Lava Burst 51505 drew Surging Totem's ticks).
-- Returns the learned ways ({ castID, sum, hits }) and the set of `open` positions rewritten.
-- `narrow` (a crowded read's target view, CrowdRead) runs only the Pass calls, the steady pass and the DoT drop: the
-- passes after the steady pass (WidePasses) trust a read whose wounds are all yours, and a crowd's are not (run
-- druid: the ramp pass taught 441591 from a crowd at 5-20K, and it drew 279857 against a row of 180908 in F12).
local function Learn(run, results, open, rows, narrow)
    local learned, rewritten = Pairing(run, results, open, rows, {
        ExactWay,
        function(group) return group.all end,
        function(group) return group.fan end,
        function(group) return group.across end,
    })
    Teacher.Yield()
    for _, way in ipairs(Steady.Learn(run, rows, learned)) do learned[#learned + 1] = way end
    Teacher.Yield()
    if not narrow then WidePasses(run, rows, open, rewritten, results, learned) end
    for _, way in ipairs(learned) do
        local dot, fp = ns.Learn.Get(way.castID), Fingerprints.Get(way.castID)
        if dot and fp and fp.learned and fp.school ~= dot.school then ns.Learn.Drop(way.castID) end
    end

    return learned, rewritten
end

-- Whether `way` is proof enough in a crowd: the cast's own row, met exactly (not inside Judge's tolerance) by hits of
-- COVER_CASTS distinct casts at least, with no frame mate in the sum. A crowd's strangers add hits to a sum, so only
-- an exact sum says the hits are the cast's. Only a cand way takes mates: a like-sized hit on another plate is no part
-- of a group or top sum, so it refuses neither.
-- In the replays this path learned Mind Blast 8092 on shadow-dots (3.5 -> 11.3 % right).
local function StrictWay(group, way, row)
    local isOwnRow = row.spellID == group.castID
    local meets = Meets(way.sum, row)
    local hasMates = next(way.mates or {}) ~= nil
    if not isOwnRow or not meets or hasMates then return false end
    local casts = {}
    for _, hit in ipairs(way.hits) do
        local cast = way.castOf and way.castOf[hit] or hit
        casts[cast.castAt] = true
    end
    local count = 0
    for _ in pairs(casts) do count = count + 1 end

    return count >= COVER_CASTS
end

-- What a crowded read learns when your target's wounds do not fit the meter (CrowdRead): the group, top and cand
-- passes of Learn on the whole run, each way held to StrictWay, and no steady pass. Returns the learned ways.
local function CrowdLearn(run, results, open, rows)
    local learned = Pairing(run, results, open, rows, { function(group) return group.cand end }, StrictWay)

    return learned
end

-- The entries of `hits` that landed on your target: their (stamp, plate) pair is in run.targetHits (Teacher.Seen).
local function OnTarget(run, hits)
    local kept = {}
    for _, hit in ipairs(hits) do
        local plates = run.targetHits[hit.at]
        if plates and plates[hit.plate] then kept[#kept + 1] = hit end
    end

    return kept
end

-- A crowded read as if only your target's wounds were in it: the run's own fields, but its '?' hits, frame mates,
-- strangers, splash and learned casts' own hits are those on the target, and `seen` is the target's wounds.
local function TargetView(run)
    local view = { unknown = OnTarget(run, run.unknown), mates = OnTarget(run, run.mates),
        strangers = OnTarget(run, run.strangers), spreads = OnTarget(run, run.spreads),
        owns = OnTarget(run, run.owns), seen = run.targetSeen }

    return setmetatable(view, { __index = run })
end

-- The meter's rows' total, and the most wounds they account for: that total, their overkill and the judge's tolerance.
local function MeterRoom(rows)
    local total, overkill = 0, 0
    for _, row in ipairs(rows) do
        total, overkill = total + row.total, overkill + row.overkill
    end

    return total, total + overkill + math.max(1, total / 100)
end

-- What a crowded read learns: when the wounds on your target fit the meter (MeterRoom, as CrowdCheck weighs a clear
-- read), the narrow passes on the target view. Else the strict path (CrowdLearn) on the whole run, each way held to
-- StrictWay. Returns the learned ways.
local function CrowdRead(run, results, open, rows)
    local _, room = MeterRoom(rows)
    local fits = run.targetSeen > 0 and run.targetSeen <= room
    if not fits then return CrowdLearn(run, results, open, rows) end

    local learned = Learn(TargetView(run), results, open, rows, true)

    return learned
end

-- The '?' hits no learned way took (a `top` leaves its group's other hits). Groups are keyed
-- castID:school, so a cast's other-school group stays (spec 3.1).
local function Leftover(unknown, learnedGroups)
    local spent = {}
    for _, group in ipairs(learnedGroups) do
        for _, hit in ipairs(group.hits) do spent[hit] = true end
    end

    local hits = {}
    for _, hit in ipairs(unknown) do
        if not spent[hit] then hits[#hits + 1] = hit end
    end

    return hits
end

-- The open rows the cast pass did not rewrite.
local function StillOpen(open, rewritten)
    local rows = {}
    for position, item in ipairs(open) do
        if not rewritten[position] then rows[#rows + 1] = item end
    end

    return rows
end

-- One TEACH debug line per outcome: the skip reason, or each spell's tally, meter and verdict,
-- plus `row=<meter ID>` when the spell was paired with a row of another ID (an alias).
local function Report(last)
    if not ns.Debug then return end
    if last.skip then
        ns.Debug("TEACH skip %s", last.skip)
        return
    end
    for _, row in ipairs(last.rows) do
        local alias = row.meterID ~= row.spellID and (" row=" .. row.meterID) or ""
        ns.Debug("TEACH %s tally=%s meter=%s verdict=%s%s", row.spellID, row.tally, row.meter, row.verdict, alias)
    end
end

-- grug: temporary probe for '?' heals (gap 3): /cti debug logs the session's healing-done rows (`rows`, else the
-- skip `reason`) after the damage rows, to set against the fight's HEAL lines (does a heal's amount include
-- overheal?). tests/heals.lua reads these lines as its logs' heal rows.
local function ReportHeals(rows, reason)
    if not ns.Debug then return end
    if not rows then
        ns.Debug("TEACH heal skip %s", reason)
        return
    end
    for _, row in ipairs(rows) do ns.Debug("TEACH heal %s meter=%s over=%s", row.spellID, row.total, row.overkill) end
end

-- The fight's outcome `last` is final: it becomes Teacher.last, is reported and goes to Teacher.OnRead.
local function Done(last)
    Teacher.last = last
    Report(last)
    if Teacher.OnRead then Teacher.OnRead(last) end
end

-- The fight started at `at` is not read for `reason`: the Ledger keeps it as skipped.
local function Skipped(at, reason)
    Ledger.SetOutcome(at, "skipped")
    Done({ skip = reason })
end

-- The crowd check: "group" (the state is kept) for a fight that started grouped or saw a wound while
-- grouped; the group state at read time does not count (priest3: joining the dungeon group 2 s after a
-- solo dummy fight lost that fight's whole read); "short" (the state is kept)
-- when the meter's total is 0, or the wounds seen are below half of it, so the session holds damage this fight
-- never saw (run 102226Z: 20306 seen against 4211377); else "clear" when the wounds
-- seen fit the meter's rows (their total plus overkill, within the judge's tolerance), else
-- "crowded". Also returns the rows' total.
local function CrowdCheck(run, rows)
    local total, room = MeterRoom(rows)
    if run.group then return "group", total end
    -- an empty read tells nothing about the area (shamanally2: a 3 s blip after a crowded read saved "clear")
    if total <= 0 or run.seen < total / 2 then return "short", total end

    local fits = run.seen <= room

    return fits and "clear" or "crowded", total
end

-- The schools each spell drew with this fight, from Teacher.Drawn's records: { [spellID] = { [school] = true } }.
local function DrawnSchools(drawn)
    local schools = {}
    for _, hit in ipairs(drawn or {}) do
        if hit.school then
            schools[hit.spellID] = schools[hit.spellID] or {}
            schools[hit.spellID][hit.school] = true
        end
    end

    return schools
end

-- Whether the over `entry` traded hits with another of your drawn rows: a row drawn under its meter, with a school
-- both drew, whose tally and the over one's together agree with the two rows' meter. Neither drew damage that is not
-- yours; the meter only split it the other way. lock4 F12: Agony 980 drew 19385 of 14907, a crit of 1259790's in
-- the tick it missed, and 1259790 drew 17636 of 22114: 37021 drawn against 37021.
local function Traded(entry, results, schools)
    local own = schools[entry.spellID]
    if not own then return false end
    for _, other in ipairs(results) do
        local theirs = schools[other.spellID]
        if other ~= entry and other.verdict == "under" and other.tally > 0 and theirs
            and Judge(entry.tally + other.tally, entry.meter + other.meter, 0) == "agree" then
            for school in pairs(own) do
                if theirs[school] then return true end
            end
        end
    end

    return false
end

-- Safety net (spec 3.3): learned spells and procs face the meter on every clear read. A drawn
-- total (tally > 0) that overshoots drops the spell, unless it traded hits with another of your rows (Traded): that
-- is a strike, as an unpaired read is. Two strikes in a row drop it,
-- a paired read (agree or under) resets the count. Undrawn spells change nothing here (a learned
-- one cast this fight with no row is struck by Learn.RowsRead). An ID both stores know is judged by both. A frozen
-- read never runs it. `drawn` is the fight's drawn hits (Teacher.Drawn).
local function SafetyNet(results, drawn)
    local schools = DrawnSchools(drawn)
    for _, entry in ipairs(results) do
        for _, store in ipairs({ ns.Learn, Procs }) do
            if entry.tally > 0 and store.Get(entry.spellID) then
                if entry.verdict == "over" and Traded(entry, results, schools) then
                    store.Unpaired(entry.spellID)
                elseif entry.verdict == "over" then
                    store.Drop(entry.spellID)
                elseif entry.verdict == "unpaired" then
                    store.Unpaired(entry.spellID)
                else
                    store.Paired(entry.spellID)
                end
            end
        end
    end
end

-- A quick re-pull: the read met the next fight (in combat the meter answers secret), and the
-- game extends one meter session over both (run 102226Z: the next read held this fight's rows).
-- This fight's tally, seen, target wounds (total and stamp/plate pairs), '?' hits, ticks and stream records join the
-- open one, oldest first, and are judged at its read; this fight gets no outcome of its own.
local function Carry(run, into)
    for spellID, amount in pairs(run.tally) do into.tally[spellID] = (into.tally[spellID] or 0) + amount end
    for index, hit in ipairs(run.unknown) do table.insert(into.unknown, index, hit) end
    for index, hit in ipairs(run.mates or {}) do table.insert(into.mates, index, hit) end
    into.spreads = into.spreads or {}
    for index, hit in ipairs(run.spreads or {}) do table.insert(into.spreads, index, hit) end
    into.strangers = into.strangers or {}
    for index, hit in ipairs(run.strangers or {}) do table.insert(into.strangers, index, hit) end
    into.owns = into.owns or {}
    for index, hit in ipairs(run.owns or {}) do table.insert(into.owns, index, hit) end
    for index, tick in ipairs(run.ticks or {}) do table.insert(into.ticks, index, tick) end
    for index, cast in ipairs(run.casts or {}) do table.insert(into.casts, index, cast) end
    for index, heal in ipairs(run.heals or {}) do table.insert(into.heals, index, heal) end
    for index, help in ipairs(run.helps or {}) do table.insert(into.helps, index, help) end
    for index, hit in ipairs(run.drawn or {}) do table.insert(into.drawn, index, hit) end
    into.seen = into.seen + run.seen
    into.targetSeen = into.targetSeen + run.targetSeen
    for stamp, plates in pairs(run.targetHits) do
        into.targetHits[stamp] = into.targetHits[stamp] or {}
        for plate in pairs(plates) do into.targetHits[stamp][plate] = true end
    end
    for school, sum in pairs(run.schools or {}) do into.schools[school] = (into.schools[school] or 0) + sum end
    into.carried = (into.carried or 0) + (run.duration or 0)
    into.streams = Streams.JoinFight(into.streams or {}, run.streams or {})
    into.group = into.group or run.group
    if ns.Debug then ns.Debug("TEACH carry %d hits seen=%d", #run.unknown, math.floor(run.seen)) end
end

-- grug: session probe (2026-10-25): the read session's listed duration ("again" when only its
-- growth is judged), to confirm in game that a quick re-pull's session spans both fights. Remove
-- once confirmed.
local function ReportSession(sessionID, again)
    local ok, sessions = pcall(C_DamageMeter.GetAvailableCombatSessions)
    if not (ok and Plain(sessions) and type(sessions) == "table") then return end
    for _, session in ipairs(sessions) do
        if Plain(session) and type(session) == "table" and session.sessionID == sessionID then
            local duration = session.durationSeconds
            ns.Debug("TEACH session %d dur=%s%s", sessionID, issecretvalue(duration) and "secret" or tostring(duration),
                again and " again" or "")
        end
    end
end

-- A clear read's meter `total` over `duration` seconds of combat raises the saved pace when it beats it.
local function SavePace(total, duration)
    if not (store and IsNumber(duration) and duration > 0) then return end
    local pace = total / duration
    if not store.pace or pace > store.pace then store.pace = pace end
end

-- A clear read's seen `schools` ({ [school] = sum }) are yours: each past 1 % of the meter's `total` is recorded
-- (a clear read lets strangers' wounds reach that tolerance, no more).
local function SaveSchools(schools, total)
    if not store then return end
    for school, sum in pairs(schools or {}) do
        if sum > total / 100 then
            store.schools = store.schools or {}
            store.schools[school] = true
        end
    end
end

-- Sliced reads. BugSack 2026-10-28: "script ran too long" twice after a fight, in Stack.lua's Stacks and
-- Stack.Multiple under one read's Stack.Learn (7 casts on one plate, life 27 of 2-30): the read ran every pass in one
-- C_Timer callback, and WoW stops a script that runs past its time limit; the replays' slowest read took 5.9 s of Lua
-- (druid fight 11). So a fight's judging runs in a coroutine that yields at its hot loops (Teacher.Yield) once
-- SLICE_MS of the frame are spent, and resumes on the next frame. One judging runs at a time, in the order the
-- fights' reads fired. A judging that has yielded waits while a fight is open (Teacher.fight) and goes on when it
-- ends (Teacher.Finish), so what is learned never changes mid-fight. The meter is still read when the read fires: a
-- read that meets the next fight still carries into it, and one judged late keeps its own session's rows. A /reload
-- or a spec swap (Teacher.Init) drops a judging under way: what its finished passes taught stays, the rest of that
-- fight teaches nothing and it has no outcome.
local SLICE_MS = 10
local sliceEnd = nil   -- the debugprofilestop() time past which the running slice yields
local resuming = false -- a slice waits on C_Timer.After(0)

-- Yields the judging under way once its slice is spent; else does nothing (outside a judging, or with no
-- debugprofilestop, as in the test harness unless a check sets one).
function Teacher.Yield()
    local clock = debugprofilestop
    if clock and judging and coroutine.running() == judging and clock() >= sliceEnd then coroutine.yield() end
end

local Slice

-- Queues a slice on the next frame while a judging is under way or waiting.
local function Later()
    if resuming or not (judging or jobs[1]) then return end
    resuming = pcall(C_Timer.After, 0, function()
        resuming = false
        Slice()
    end)
end

-- Runs one slice: the judging under way goes on unless a fight is open, else the oldest waiting one starts (with
-- `now`, even mid-fight, as a read did before). An error ends that judging and goes on to the caller.
function Slice(now)
    if not judging then
        if not jobs[1] or (Teacher.fight and not now) then return end
        judging = coroutine.create(table.remove(jobs, 1))
    elseif Teacher.fight then
        return
    end
    local clock = debugprofilestop
    sliceEnd = clock and clock() + SLICE_MS
    local thread = judging
    local ok, problem = coroutine.resume(thread)
    if coroutine.status(thread) == "dead" then judging = nil end
    Later()
    local trace = debug and debug.traceback -- the judging's own stack, for BugSack
    if not ok then error(trace and trace(thread, tostring(problem)) or problem, 0) end
end

-- Queues a judging; with none under way or waiting it starts at once.
local function Judge(job)
    jobs[#jobs + 1] = job
    if not judging and #jobs == 1 then Slice(true) end
end

-- One fight's judging of the session read for it: `sessionID` and its `rows`, else the skip `reason`.
local function Judging(run, sessionID, rows, reason)
    if not rows then
        Skipped(run.at, reason)
        return
    end

    local full, again = rows, sessionID == lastSession
    if again then rows = Growth(full) end
    if #rows == 0 and again then
        -- leftover ticks re-entered combat for a moment and dealt nothing the meter counts
        Ledger.Drop(run.at)
        Done({ skip = "duplicate session" })
        return
    end
    ns.Locked.Report(rows)
    lastSession, lastRows = sessionID, {}
    for _, row in ipairs(full) do lastRows[row.spellID] = { total = row.total, overkill = row.overkill } end
    ns.Casts.NoteRows(full) -- the next fight's casts key by the meter's own rows
    ns.Casts.Rekey(run.unknown, full) -- and so do this fight's unexplained hits
    local area, total = CrowdCheck(run, rows)
    -- a group, crowded or short read is frozen: it judges for the Ledger and changes no learned state, except that a
    -- crowded read may learn by the target path or the strict path (CrowdRead, CrowdLearn)
    local frozen = area ~= "clear"
    -- this fight's casts with no row: no dot votes (the rows are yours alone, so a frozen read bans too); learned and
    -- read clear, a strike
    ns.Learn.RowsRead(full, run.at, run.tally, frozen)
    if ns.Debug then
        ReportSession(sessionID, again)
        -- grug: override probe (2026-10-25): what each meter row's spell turns into right now.
        for _, row in ipairs(rows) do
            local get = C_Spell.GetOverrideSpell
            local ok, override = false, nil
            if get then ok, override = pcall(get, row.spellID) end
            ns.Debug("TEACH row %d total=%d overkill=%d override=%s", row.spellID, math.floor(row.total), math.floor(row.overkill),
                not get and "none" or not ok and "err" or issecretvalue(override) and "secret" or tostring(override))
        end
    end
    -- the healing-done rows, only a list of your heals' IDs (Heals.lua): for a clear read's Heals.Learn, every Forever
    -- read's LockedHeals.Learn and the probe
    local healRows, healReason
    local readsHeals = area == "clear" or ns.IsForever or ns.Debug
    if readsHeals then healRows, healReason = ReadRows(sessionID, Meter.HEALING_DONE) end
    local fight = { cast = {}, unknown = {}, unseen = math.max(0, total - run.seen) }
    for _, item in ipairs(run.casts or {}) do fight.cast[item.spellID], fight.cast[item.base] = true, true end
    -- `full`, not the Growth rows: a proc row must be a damage row of the read, and an again read's Growth can omit it
    if ns.IsForever then ns.LockedHeals.Learn(healRows, run, fight.cast, full) end
    for _, hit in ipairs(run.unknown) do fight.unknown[hit.school] = (fight.unknown[hit.school] or 0) + hit.amount end
    local results, open = Verdicts(run.tally, rows, frozen, fight)
    if not frozen then SafetyNet(results, run.drawn) end
    -- a fight that ends while this judging waits clears Teacher.last: this one keeps its own until Done
    local last = { session = sessionID, rows = results, learned = {} }
    Teacher.last = last

    if area ~= "group" and area ~= "short" then
        Teacher.area = area
        SaveArea(area)
    end
    last.area = area
    Ledger.SetOutcome(run.at, area, total)
    if ns.Debug then
        ns.Debug("TEACH clean seen=%d meter=%d -> %s", math.floor(run.seen), math.floor(total), area)
    end
    if area == "clear" then
        SavePace(total, run.duration)
        SaveSchools(run.schools, total)
        local learnedGroups, rewritten = Learn(run, results, open, rows)
        for _, group in ipairs(learnedGroups) do last.learned[group.castID] = #group.hits end
        local hits, openRows = Leftover(run.unknown, learnedGroups), StillOpen(open, rewritten)
        Teacher.Yield()
        Procs.Read(hits, openRows, results, rows, run.at, run.ticks, run.streams, run.casts)
        Teacher.Yield()
        local named = Ground.Castless(run, hits, openRows, rows, results)
        if healRows then
            Heals.Learn(run.heals, run.helps, healRows, run.duration, run.drawn,
                { rows = rows, cast = fight.cast, hits = run.unknown, named = named }, run.ended)
        end
    elseif area == "crowded" then
        -- still frozen: no strike, safety net or Verdicts alias; what it learns comes from CrowdRead.
        for _, way in ipairs(CrowdRead(run, results, open, rows)) do last.learned[way.castID] = #way.hits end
    end
    Ledger.SetVerdicts(last.rows, run.at)
    Done(last)
    ReportHeals(healRows, healReason)
end

-- The timer callback of one fight: read the newest session now, then judge it (Judge).
local function Read(run)
    local sessionID, reason = NewestSession()
    local rows
    if sessionID then rows, reason = ReadRows(sessionID) end
    if not rows and reason == "secret" and Teacher.fight then
        Carry(run, Teacher.fight)
        ns.Locked.Carry() -- and the locked pass's draw counts, so the merged read reports both fights

        return
    end
    Judge(function() Judging(run, sessionID, rows, reason) end)
end

-- Combat began: open a fight (an unfinished one is replaced).
function Teacher.Start(now, group)
    local streams = Streams.NewFight()
    Teacher.fight = { at = now, tally = {}, unknown = {}, mates = {}, strangers = {}, ticks = {}, casts = {}, seen = 0,
        plates = {}, live = 0, schools = {}, group = group, streams = streams, heals = {}, helps = {}, drawn = {},
        spreads = {}, owns = {}, targetSeen = 0, targetHits = {} }
end

-- A wound landed while the player was grouped: the fight's read will not learn.
function Teacher.Grouped()
    if Teacher.fight then Teacher.fight.group = true end
end

-- A wound of this size and `school` that may be yours was seen on `plate` at `now`, drawn or not (HitRoute's Wound
-- decides which count; a wound without a plate counts on one shared key). Past the live crowd check's bound
-- (CROWD_PACE) on one plate the fight is crowded until it ends. A wound on your target (`isTarget`) also counts in
-- targetSeen, and its (stamp, plate) pair joins targetHits when it has both: a crowded read can later learn from what
-- hit your target.
function Teacher.Seen(amount, now, school, plate, isTarget)
    local fight = Teacher.fight
    if not (fight and IsNumber(amount)) then return end
    if isTarget then
        fight.targetSeen = fight.targetSeen + amount
        if IsNumber(now) and plate ~= nil then
            fight.targetHits[now] = fight.targetHits[now] or {}
            fight.targetHits[now][plate] = true
        end
    end
    local key = plate or fight.plates
    local onPlate = (fight.plates[key] or 0) + amount
    fight.seen, fight.plates[key], fight.live = fight.seen + amount, onPlate, math.max(fight.live, onPlate)
    if IsNumber(school) then fight.schools[school] = (fight.schools[school] or 0) + amount end
    local pace = store and store.pace
    if fight.crowded or not (pace and IsNumber(now)) then return end
    if fight.live > CROWD_PACE * pace * math.max(now - fight.at, CROWD_WAIT) then
        fight.crowded = true
        if ns.Debug then ns.Debug("TEACH crowd live seen=%d pace=%d", math.floor(fight.live), math.floor(pace)) end
    end
end

-- A clear read saw wounds of `school`, or none has recorded any school yet (nothing to tell yours from others').
function Teacher.OwnSchool(school)
    local schools = store and store.schools
    if not schools then return true end

    return IsNumber(school) and schools[school] == true
end

-- No read found this map crowded (it is "clear", or "unknown": none decided it yet), the meter is readable, and the
-- open fight is not crowded: a learned proc may draw.
function Teacher.NotCrowded()
    local fight = Teacher.fight
    return Teacher.area ~= "crowded" and Meter.Available() and not (fight and fight.crowded)
end

-- The last solo fight's wounds fit the meter and NotCrowded holds: '?' may draw.
function Teacher.AreaClear()
    return Teacher.area == "clear" and Teacher.NotCrowded()
end

-- A harmful cast of the player or the pet (`base` is Casts.Base of `spellID`), for the ground pass; `plate` (the
-- cast's, nil when none) for the stack pass; `pet` when the pet cast it (the flat pass, Flat.lua, skips it).
function Teacher.Cast(spellID, base, now, plate, pet)
    local fight = Teacher.fight
    if not (fight and IsNumber(spellID) and IsNumber(base) and IsNumber(now)) then return end
    fight.casts[#fight.casts + 1] = { spellID = spellID, base = base, at = now, plate = plate,
        pet = pet == true or nil }
end

-- A heal of `amount` (`flagText` its crit flag) landed on you, drawn or not: Heals.Learn takes the largest per stamp
-- and sums the amounts of each size.
function Teacher.Healed(amount, flagText, now)
    local fight = Teacher.fight
    local size = Streams.NormalAmount(amount, flagText)
    if not (fight and size and IsNumber(now)) then return end
    fight.heals[#fight.heals + 1] = { size = size, amount = amount, at = now }
end

-- A helpful cast of yours, for Heals.Learn.
function Teacher.Helped(spellID, now)
    local fight = Teacher.fight
    if not (fight and IsNumber(spellID) and IsNumber(now)) then return end
    fight.helps[#fight.helps + 1] = { spellID = spellID, at = now }
end

-- A hit of `school` (nil: unknown) was drawn with this spell's icon at `now` (nil: unknown); Heals.Learn pairs it
-- with the heals on its stamp.
function Teacher.Drawn(spellID, amount, now, school)
    local fight = Teacher.fight
    if not (fight and IsNumber(spellID) and IsNumber(amount)) then return end
    fight.tally[spellID] = (fight.tally[spellID] or 0) + amount
    if IsNumber(now) then
        fight.drawn[#fight.drawn + 1] = { spellID = spellID, amount = amount, at = now,
            school = IsNumber(school) and school or nil }
    end
end

-- A hit a learned DoT drew: its votes named it, not the meter, so Procs.Read also sums it with its school's '?' hits.
-- `spellID`, `now` and `plate` (optional) place it for the twin pass (Area.Twins), with its normal-scale `size`.
function Teacher.Ticked(school, amount, flagText, spellID, now, plate)
    local fight = Teacher.fight
    if not (fight and IsNumber(school) and IsNumber(amount)) then return end
    fight.ticks[#fight.ticks + 1] = { school = school, amount = amount, crit = Procs.Crit(flagText),
        spellID = IsNumber(spellID) and spellID or nil, at = IsNumber(now) and now or nil, plate = plate,
        size = Streams.NormalAmount(amount, flagText) }
end

-- A solo unexplained hit on a mob fighting you (drawn '?', or hidden while the meter is off or
-- the area is crowded). `cast` is Casts.SoleCast at the hit's time. `castID` (the cast's base
-- spell) / `castAt` name it when it is unlearned, for the teacher to learn from after the
-- fight. `crit` (from the hit's flag text, as Streams.Size) feeds Procs: true, false, or nil
-- when the flag is unknown. `size` is the hit's normal-scale size for the cast's band. `candidates`
-- (Casts.Candidates) are every cast that may have made the hit, for the steady pass.
function Teacher.Unknown(plate, school, amount, now, cast, flagText, candidates)
    local fight = Teacher.fight
    if not (fight and plate ~= nil and IsNumber(school) and IsNumber(amount) and IsNumber(now)) then return end
    -- a 0 hit teaches nothing: paladin logs one at each cast's stamp, and Steady learned size 0 from 29 of them, then
    -- drew the 0 and left the real hit 0.23 s later '?'
    if amount <= 0 then return end

    local entry = { school = school, amount = amount, at = now, plate = plate, crit = Procs.Crit(flagText),
        size = Streams.NormalAmount(amount, flagText), candidates = candidates }
    if cast and not Fingerprints.IsLearned(cast.base) then
        entry.castID, entry.castAt, entry.castSpell = cast.base, cast.at, cast.spellID
    end
    fight.unknown[#fight.unknown + 1] = entry
end

-- A solo hit's frame mate (Core.FlushMates): a hit of its school on a creature with no threat list that does not
-- fight you. Only the area pass weighs it (Area.Learn), as the other plates' hits of a learned cast.
function Teacher.Mate(plate, school, amount, now, flagText)
    local fight = Teacher.fight
    if not (fight and plate ~= nil and IsNumber(school) and IsNumber(amount) and IsNumber(now)) or amount <= 0 then
        return
    end
    fight.mates[#fight.mates + 1] = { school = school, amount = amount, at = now, plate = plate,
        crit = Procs.Crit(flagText), size = Streams.NormalAmount(amount, flagText) }
end

-- A hit drawn as the even splash of the learned cast `castID` before its area was marked (HitRoute's DrawSpread): drawn
-- under its row, but the area pass weighs it as the '?' hit it would have been (Area.Learn), so the meter still
-- decides whether the cast is area.
function Teacher.Spread(plate, school, amount, now, flagText, castID)
    local fight = Teacher.fight
    if not (fight and plate ~= nil and IsNumber(school) and IsNumber(amount) and IsNumber(now)) or amount <= 0 then
        return
    end
    fight.spreads[#fight.spreads + 1] = { school = school, amount = amount, at = now, plate = plate,
        crit = Procs.Crit(flagText), size = Streams.NormalAmount(amount, flagText), castID = castID }
end

-- A learned cast's first own hit on its plate (Casts.Accept), drawn as `spellID` under its base `base`: the echo pass
-- (Area.Echoes) pairs the '?' hits after it on that plate with its normal-scale size.
function Teacher.Own(base, spellID, plate, school, amount, now, flagText)
    local fight = Teacher.fight
    if not (fight and plate ~= nil and IsNumber(base) and IsNumber(school) and IsNumber(amount) and IsNumber(now))
        or amount <= 0 then
        return
    end
    fight.owns[#fight.owns + 1] = { base = base, spellID = spellID, school = school, amount = amount, at = now,
        plate = plate, size = Streams.NormalAmount(amount, flagText) }
end

-- A held hit with no solo hit of its school in its frame (Core.FlushMates): a stranger's, or an AoE's splash a frame
-- apart from its target hit. Only a cast's `across` way weighs it (Fan), where the meter must prove it exactly.
function Teacher.Stranger(plate, school, amount, now, flagText)
    local fight = Teacher.fight
    if not (fight and plate ~= nil and IsNumber(school) and IsNumber(amount) and IsNumber(now)) or amount <= 0 then
        return
    end
    fight.strangers[#fight.strangers + 1] = { school = school, amount = amount, at = now, plate = plate,
        crit = Procs.Crit(flagText), size = Streams.NormalAmount(amount, flagText) }
end

-- Combat ended: close the fight and queue its read.
function Teacher.Finish(now)
    local fight = Teacher.fight
    Teacher.fight = nil
    Teacher.last = nil
    Later() -- a judging that waited for this fight goes on
    if not fight then
        Judge(function() Done({ skip = "no fight" }) end)
        return
    end
    if IsNumber(now) then fight.duration, fight.ended = now - fight.at + (fight.carried or 0), now end
    if not Meter.Available() then
        Judge(function() Skipped(fight.at, "meter off") end)
        return
    end

    local queued = epoch
    if not pcall(C_Timer.After, READ_DELAY, function() if queued == epoch then Read(fight) end end) then
        Judge(function() Skipped(fight.at, "read failed") end)
    end
end
