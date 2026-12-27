-- Learn: the per-spec store of tick rhythms the addon learned itself.
--
-- A DoT or channel that Spells.lua does not know (it ships empty: every spell) is learned from Streams:
-- each stream birth (a ground patch's wide one aside) gives every spell cast just before it, or whose drawn direct hit
-- landed just before it, a vote (`votes`), plus an expected count of the votes luck alone would give it. A spell is
-- learned when its votes beat that luck (PoissonTail); a physical one also over all its physical births
-- (`physical`, see OnBirth). Sig and learned periods
-- are haste-free bases. Learned spells are served to the Tracker like table
-- rows, with their biggest tick seen (Learn.Sized). Two consecutive casts without a tick drop a spell again, as do the
-- teacher's clear meter reads (two unpaired reads in a row, or at once when over). A group or crowded fight
-- (Frozen) drops nothing and votes only inside your own channel, except that a crowded fight can drop a DoT through
-- the DoT-drop loop when a crowded read learns (CrowdRead, Teacher.lua). Saved data is
-- checked on load and never trusted: an old save's HoT is dropped (a HoT's ticks are a Heals.lua train's; the saves
-- tests/score/shaman4.start and lock2.start learned Ghost Wolf 2645 and Burning Rush 111400 as HoTs).

local _, ns = ...

local Learn = {}
ns.Learn = Learn

-- Forever reuses retail spell IDs for vanilla spells (172 Corruption, 980 Curse
-- of Agony) whose ticks differ from retail's, so any Spells.lua rows are dropped
-- there (the shipped table is empty everywhere). This runs before the icon index
-- below; files loading after this one see ns.IsForever.
local interface = select(4, GetBuildInfo())
ns.IsForever = type(interface) == "number" and interface >= 16000 and interface <= 19999
if ns.IsForever then ns.Spells = {} end

-- Whether hit amounts are secret on this client: always on Forever and, since 12.1.5 build 70783 (2026-11-04), on
-- retail (Blizzard's API docs mark UNIT_COMBAT's amount SecretValue). Retail starts from its interface version and
-- follows the amounts UNIT_COMBAT brings (ns.NoteAmount), so a build that shows them again goes back to the plain routes.
local secretAmounts = type(interface) == "number" and interface >= 120107
function ns.SecretAmounts() return ns.IsForever or secretAmounts end

-- An amount UNIT_COMBAT brought; returns true when it changed ns.SecretAmounts' answer.
function ns.NoteAmount(isSecret)
    if ns.IsForever or secretAmounts == isSecret then return false end
    secretAmounts = isSecret

    return true
end

local PERIOD_MIN, PERIOD_MAX = 0.5, 10 -- seconds; anything outside is not a tick rhythm
local HALF_MIN = PERIOD_MIN / 2        -- a halved birth's ticks (Streams' HalfTicks) may come this fast
local MAX_MISSES = 2                   -- consecutive tickless casts that drop a learned spell
local UNPAIRED_MAX = 2                  -- consecutive clear reads without the spell's ticks that drop it
local MODES = { dot = "target", channel = "channel" } -- kind -> Tracker mode
local SIG_AGREE = 0.25                 -- a vote sig and a new base period may differ by this share
local RATE_WINDOW = 12                 -- seconds of cast log counted towards luck
local ALPHA = 0.01                     -- learned when luck alone gives these votes less often than this
local VOTES_MIN, VOTES_MIN_PHYSICAL = 2, 3 -- votes needed; school 1 (physical) needs more
local SIGS_MAX = 4                     -- rhythms kept per spell
local VOTE_SPELLS = 128                -- spells kept in the vote store
local BASE_EMA = 0.1                   -- weight of one tick sample in a learned base period
local CHANCE_RATE = 0.7                -- chance one cast in the rate window matches a stream: 0.7 P / RATE_WINDOW
local TWIN_MAX = 1                     -- a twin strikes the plates around for at most its tick's own size

local issecretvalue = issecretvalue or function() return false end
local function Plain(value) return not issecretvalue(value) and value ~= nil end

Learn.PERIOD_MIN, Learn.PERIOD_MAX = PERIOD_MIN, PERIOD_MAX -- Streams pairs hits only inside these
Learn.VOTES_MIN, Learn.VOTES_MIN_PHYSICAL = VOTES_MIN, VOTES_MIN_PHYSICAL -- the panel and Progress show "n of need"

-- Whether two base periods agree: they differ by at most SIG_AGREE of the larger.
function Learn.PeriodsAgree(a, b) return math.abs(a - b) <= SIG_AGREE * math.max(a, b) end

-- The in-memory tables are the saved ones once Init ran.
local learned, votes = {}, {}
local castAt = {} -- [learned spell id] = its last cast (Learn.OnCast), for RowsRead; this session's clock, never saved
local icons = {} -- [spell id or icon] = true, every id the Spells.lua table knows

for spellID, row in pairs(ns.Spells) do
    icons[spellID] = true
    if row.icon then icons[row.icon] = true end
    for _, spread in ipairs(row.spreads or {}) do
        if spread.icon then icons[spread.icon] = true end
    end
end

local function IsId(value) return Plain(value) and type(value) == "number" end

local function ValidEntry(entry)
    if type(entry) ~= "table" then return false end
    local school, period = entry.school, entry.period
    if type(school) ~= "number" or school <= 0 or school % 1 ~= 0 then return false end
    if type(period) ~= "number" or period < HALF_MIN or period > PERIOD_MAX then return false end

    return MODES[entry.kind] ~= nil
end

local function ValidSig(sig)
    if not ValidEntry(sig) then return false end

    return type(sig.votes) == "number" and sig.votes >= 0 and type(sig.expected) == "number" and sig.expected >= 0
end

local function ValidTally(tally)
    if type(tally) ~= "table" then return false end

    return type(tally.votes) == "number" and tally.votes >= 0 and type(tally.expected) == "number"
        and tally.expected >= 0
end

-- Rebuilds `entry.sigs` from its valid sigs, the SIGS_MAX with the most votes. An invalid or missing `physical`
-- tally (a save from before it) starts from the kept physical sigs. False when the entry is invalid.
local function PruneVoteEntry(entry)
    if type(entry) ~= "table" or type(entry.sigs) ~= "table" then return false end
    if type(entry.casts) ~= "number" or not (entry.casts >= 0) then return false end
    entry.lastCast = nil -- a cast time is this session's clock; it is not kept across a load
    local kept = {}
    for _, sig in ipairs(entry.sigs) do
        if ValidSig(sig) then
            sig.landed = sig.landed == true or nil -- a landed mark shields the sig in FindSig: only true counts
            kept[#kept + 1] = sig
        end
    end
    table.sort(kept, function(a, b) return a.votes > b.votes end)
    while #kept > SIGS_MAX do kept[#kept] = nil end
    entry.sigs = kept
    if ValidTally(entry.physical) then
        entry.physical = { votes = entry.physical.votes, expected = entry.physical.expected }
    else
        entry.physical = { votes = 0, expected = 0 }
        for _, sig in ipairs(kept) do
            if sig.school == 1 then
                entry.physical.votes = entry.physical.votes + sig.votes
                entry.physical.expected = entry.physical.expected + sig.expected
            end
        end
    end

    return true
end

-- Drops every invalid vote entry of `tbl` in place, then the spells with the fewest casts beyond VOTE_SPELLS.
local function PruneVotes(tbl)
    local ids = {}
    for key, entry in pairs(tbl) do
        if type(key) == "number" and PruneVoteEntry(entry) then ids[#ids + 1] = key else tbl[key] = nil end
    end
    if #ids <= VOTE_SPELLS then return end
    table.sort(ids, function(a, b) return tbl[a].casts > tbl[b].casts or tbl[a].casts == tbl[b].casts and a < b end)
    for position = VOTE_SPELLS + 1, #ids do tbl[ids[position]] = nil end
end

-- Drops every invalid key and entry of `tbl` in place.
local function Prune(tbl)
    for key, entry in pairs(tbl) do
        if type(key) ~= "number" or not ValidEntry(entry) then tbl[key] = nil end
    end
end

-- Learn.Init(db): adopts a spec's store (Core's UseSpec) and forgets the casts seen under the spec before.
function Learn.Init(db)
    if type(db.learned) ~= "table" then db.learned = {} end
    if type(db.votes) ~= "table" then db.votes = {} end
    learned, votes, castAt = db.learned, db.votes, {}
    Prune(learned)
    PruneVotes(votes)
    for _, entry in pairs(learned) do
        entry.misses = 0
        local unpaired = entry.unpaired
        if type(unpaired) ~= "number" or unpaired < 0 or unpaired % 1 ~= 0 then entry.unpaired = 0 end
        if type(entry.size) ~= "number" or not (entry.size > 0) then entry.size = nil end
        if type(entry.twin) ~= "number" or not (entry.twin > 0 and entry.twin <= TWIN_MAX) then entry.twin = nil end
    end
end

-- The share of each tick a learned spell's twin strikes the plates around its target for (Tracker.Twin), or nil.
function Learn.Twin(spellID)
    local entry = IsId(spellID) and learned[spellID]

    return entry and entry.twin or nil
end

-- The twin pass (Area.Twins) found the spell's ticks matched on other plates at `share` of each tick, and the meter
-- row held them. False when the spell is not learned or the share is out of bounds.
function Learn.SetTwin(spellID, share)
    local entry = IsId(spellID) and learned[spellID]
    if not (entry and IsId(share) and share > 0 and share <= TWIN_MAX) then return false end
    entry.twin = share

    return true
end

function Learn.Get(spellID)
    if not IsId(spellID) then return nil end
    local entry = learned[spellID]
    if not entry then return nil end

    return { icon = spellID, school = entry.school, period = entry.period, hasted = true, mode = MODES[entry.kind],
        size = entry.size }
end

-- A learned spell's instance ticked for `size` (normal scale): the spell keeps its biggest tick, which bounds the first
-- tick of its next instance (Tracker's Oversized).
function Learn.Sized(spellID, size)
    if not IsId(spellID) or not IsId(size) or size <= 0 then return end
    local entry = learned[spellID]
    if entry then entry.size = math.max(entry.size or 0, size) end
end

-- Whether the open fight is frozen: you are in a group, or the live crowd check found it crowded (Teacher.Seen). Its
-- ticks may be strangers', so it votes (OnBirth) only inside your own channel and drops nothing (Missed); learned
-- spells still draw.
local function Frozen()
    local fight = ns.Teacher and ns.Teacher.fight
    return fight ~= nil and (fight.group == true or fight.crowded == true)
end

-- A learned spell's cast showed no tick: the MAX_MISSES-th in a row drops it, never in a frozen fight (Frozen).
function Learn.Missed(spellID)
    if not IsId(spellID) or Frozen() then return end
    local entry = learned[spellID]
    if not entry then return end
    entry.misses = entry.misses + 1
    if entry.misses >= MAX_MISSES then Learn.Drop(spellID) end
end

function Learn.Hit(spellID)
    if not IsId(spellID) then return end
    local entry = learned[spellID]
    if entry then entry.misses = 0 end
end

-- Forgets a learned spell and its votes at once.
function Learn.Drop(spellID)
    if not IsId(spellID) then return end
    learned[spellID] = nil
    votes[spellID] = nil
end

-- A clear meter read found no ticks for the spell's trigger: the second strike in a row drops it.
function Learn.Unpaired(spellID)
    if not IsId(spellID) then return end
    local entry = learned[spellID]
    if not entry then return end
    entry.unpaired = (entry.unpaired or 0) + 1
    if entry.unpaired >= UNPAIRED_MAX then Learn.Drop(spellID) end
end

-- A meter read matched the spell's ticks: the strikes start over.
function Learn.Paired(spellID)
    if not IsId(spellID) then return end
    local entry = learned[spellID]
    if entry then entry.unpaired = 0 end
end

-- Whether the learned spell ramps (the ramp pass, Ramp.lua, taught it): its ticks step within Streams.RAMP_STEP.
function Learn.Ramp(spellID)
    local entry = IsId(spellID) and learned[spellID]

    return entry and entry.ramp == true or false
end

-- Whether the learned spell ticks for one fixed size (the flat pass, Flat.lua, taught it).
function Learn.Flat(spellID)
    local entry = IsId(spellID) and learned[spellID]

    return entry and entry.flat == true or false
end

-- The flat pass (Flat.lua) taught the learned spell: its ticks keep one size. False when it is not learned.
function Learn.SetFlat(spellID)
    local entry = IsId(spellID) and learned[spellID]
    if not entry then return false end
    entry.flat = true

    return true
end

-- The teacher's DoT pass (Teacher.lua) learned `spellID` from its meter row: a DoT of `school` at base period `base`;
-- `ramp` when the ramp pass (Ramp.lua) taught it. Its votes give way. False when an argument is not a plain number or
-- the period is no tick rhythm.
function Learn.Teach(spellID, school, base, ramp)
    if not (IsId(spellID) and IsId(school) and IsId(base)) then return false end
    if base < PERIOD_MIN or base > PERIOD_MAX then return false end
    learned[spellID] = { school = school, period = base, kind = "dot", misses = 0, unpaired = 0, ramp = ramp == true or nil }
    votes[spellID] = nil

    return true
end

function Learn.Forget()
    for spellID in pairs(learned) do learned[spellID] = nil end
    for spellID in pairs(votes) do votes[spellID] = nil end
end

-- Learned spells, sorted by spell id; `misses` and `unpaired` are the strikes towards a drop (the panel's warnings).
function Learn.List()
    local list = {}
    for spellID, entry in pairs(learned) do
        list[#list + 1] = { spellID = spellID, school = entry.school, period = entry.period, kind = entry.kind,
            misses = entry.misses, unpaired = entry.unpaired or 0 }
    end
    table.sort(list, function(a, b) return a.spellID < b.spellID end)

    return list
end

-- Whether `spellID` is a spell or tick icon the addon already serves.
function Learn.IsKnownIcon(spellID)
    if not IsId(spellID) then return false end

    return icons[spellID] == true or learned[spellID] ~= nil
end

-- Haste -----------------------------------------------------------------------------------

-- The player's spell haste in percent; nil when the API errors or answers a secret value (not the same as 0).
function Learn.Haste()
    local ok, haste = pcall(UnitSpellHaste, "player")
    if ok and IsId(haste) then return haste end

    return nil
end

-- Luck test -------------------------------------------------------------------------------

-- P(Poisson(lambda) >= count): how often luck alone gives that many votes.
function Learn.PoissonTail(lambda, count)
    local term, below = math.exp(-lambda), 0
    for k = 0, count - 1 do
        below = below + term
        term = term * lambda / (k + 1)
    end

    return math.max(0, 1 - below)
end

-- P(Binomial(trials, chance) >= count): how often luck alone wins that many of `trials` tries that each win with
-- `chance`. Poisson(trials * chance) stands for it only while the chance is small: it lets the wins run past the
-- tries.
function Learn.BinomialTail(trials, chance, count)
    if count <= 0 then return 1 end
    if count > trials then return 0 end
    if chance >= 1 then return 1 end
    if chance <= 0 then return 0 end
    -- the first term, C(trials, count) chance^count (1 - chance)^(trials - count), in logs
    local log = count * math.log(chance) + (trials - count) * math.log(1 - chance)
    for k = 1, count do log = log + math.log(trials - count + k) - math.log(k) end
    local term, sum = math.exp(log), 0
    for k = count, trials do
        sum = sum + term
        term = term * (trials - k) / (k + 1) * chance / (1 - chance)
    end

    return math.min(1, sum)
end

-- Vote store ------------------------------------------------------------------------------

function Learn.Votes(spellID)
    if not IsId(spellID) then return nil end

    return votes[spellID]
end

-- The vote store as a list sorted by spell id: each spell's best sig (most votes, then lowest expected, then
-- lowest period) with its luck p. Read-only copies; a spell with no sig is left out.
function Learn.VoteList()
    local list = {}
    for spellID, entry in pairs(votes) do
        local best
        for _, sig in ipairs(entry.sigs) do
            local ahead = not best or sig.votes > best.votes
                or sig.votes == best.votes and (sig.expected < best.expected
                or sig.expected == best.expected and sig.period < best.period)
            if ahead then best = sig end
        end
        if best then
            list[#list + 1] = { spellID = spellID, kind = best.kind, school = best.school, period = best.period,
                votes = best.votes, expected = best.expected, p = Learn.PoissonTail(best.expected, best.votes) }
        end
    end
    table.sort(list, function(a, b) return a.spellID < b.spellID end)

    return list
end

-- A cast some meter row aliases to never votes: a DoT learned under it is judged against that row, so it can only score over.
local function CanVote(spellID)
    return IsId(spellID) and not Learn.IsKnownIcon(spellID) and not ns.Fingerprints.IsAliasTarget(spellID)
end

-- Drops the spell with the fewest casts (lowest id on ties) that is not in `keep`.
local function EvictVoteSpell(keep)
    local worst
    for spellID, entry in pairs(votes) do
        local fewer = worst and (entry.casts < votes[worst].casts or entry.casts == votes[worst].casts and spellID < worst)
        if not keep[spellID] and (not worst or fewer) then worst = spellID end
    end
    if worst then votes[worst] = nil end
end

-- The spell's entry, created on demand; a full store first drops a spell outside `keep`.
local function VoteEntry(spellID, keep)
    local entry = votes[spellID]
    if entry then return entry end
    local count = 0
    for _ in pairs(votes) do count = count + 1 end
    if count >= VOTE_SPELLS then EvictVoteSpell(keep) end
    entry = { casts = 0, sigs = {}, physical = { votes = 0, expected = 0 } }
    votes[spellID] = entry

    return entry
end

function Learn.OnCast(castID, now)
    if IsId(castID) and learned[castID] then castAt[castID] = now end
    if not CanVote(castID) then return end
    local entry = VoteEntry(castID, { [castID] = true })
    entry.casts = entry.casts + 1
    entry.lastCast = now
end

-- A DoT learned under a cast with no meter row of its own is always struck by the net later, so a read drops the sigs
-- of every spell cast since `since` that the meter has no row for and stops its votes, in this fight too, until a read
-- lists its row.
-- A learned dot or channel cast since `since` that drew nothing (`tally`, the fight's drawn totals) and has no row is
-- struck as unpaired too: the net only judges drawn spells, and twins cast in one frame tie on every tick, so neither
-- draws (Flame Shock 188389 and its rowless twin 470411 kept Flame Shock '?' for all 4 fights of run shaman4).
-- A `frozen` read (group, crowded or short) strikes nothing, but bans as any read does: the meter's rows are your
-- spells alone, strangers or not, and a cast with no row that kept voting in crowded fights was learned there and
-- drew other DoTs' ticks (synthetic group lock, Malevolence 442726: 6.7 % of the meter wrong).
function Learn.RowsRead(rows, since, tally, frozen)
    if type(since) ~= "number" then return end
    local listed = {}
    for _, row in ipairs(rows) do
        listed[row.spellID] = true
        if votes[row.spellID] then votes[row.spellID].rowless = nil end
    end
    for spellID, entry in pairs(learned) do
        local cast, drawn = castAt[spellID], tally and tally[spellID]
        if not frozen and type(cast) == "number" and cast >= since and not listed[spellID]
            and not drawn then
            Learn.Unpaired(spellID)
        end
    end
    for spellID, entry in pairs(votes) do
        local cast = entry.lastCast
        if type(cast) == "number" and cast >= since and not listed[spellID] and not learned[spellID] then
            entry.sigs = {}
            entry.rowless = true
        end
    end
end

-- Whether a read found `spellID` cast with no meter row of its own (RowsRead) and no read has listed it since.
function Learn.Rowless(spellID)
    local entry = IsId(spellID) and votes[spellID]

    return type(entry) == "table" and entry.rowless == true
end

-- The sig of `entry` closest to (kind, school, base) within SIG_AGREE, else a new one; nil when the entry is full and
-- holds nothing the new one may drop. A full entry first drops its fewest-votes sig, lowest expected on ties, but a sig
-- with a vote from its cast's own landed hit (`landed`, OnBirth) goes only for a new one born of a landing too:
-- run hunter2 F2, Black Arrow 466930's 1.0 s DoT sig (1 landed vote, 0.09 expected) went twice for pet-melee sigs of
-- 1 vote against 0.31-0.47, and the DoT learned in F9.
local function FindSig(entry, kind, school, base, landing)
    local best, bestGap
    for _, sig in ipairs(entry.sigs) do
        local gap = math.abs(sig.period - base)
        local agrees = sig.kind == kind and sig.school == school and Learn.PeriodsAgree(sig.period, base)
        if agrees and (not best or gap < bestGap) then best, bestGap = sig, gap end
    end
    if best then return best, true end

    if #entry.sigs >= SIGS_MAX then
        local worst
        for index, sig in ipairs(entry.sigs) do
            local other = worst and entry.sigs[worst]
            local weaker = not other or sig.votes < other.votes
                or sig.votes == other.votes and sig.expected < other.expected
            if (landing or not sig.landed) and weaker then worst = index end
        end
        if not worst then return nil end
        table.remove(entry.sigs, worst)
    end
    local sig = { kind = kind, school = school, period = base, votes = 0, expected = 0 }
    entry.sigs[#entry.sigs + 1] = sig

    return sig, false
end

-- The votable spells cast in the key's rate window up to the birth: { [id] = { n, kind } }, and their cast order.
local function WindowCasts(key, stream)
    local rows, order = {}, {}
    for _, cast in ipairs(ns.Streams.CastLog(key)) do
        local inside = cast.at >= stream.birth - RATE_WINDOW and cast.at <= stream.birth
        local rowless = votes[cast.castID] and votes[cast.castID].rowless -- RowsRead
        if inside and not rowless and CanVote(cast.castID) then
            local row = rows[cast.castID]
            if not row then
                row = { n = 0 }
                rows[cast.castID] = row
                order[#order + 1] = cast.castID
            end
            row.n = row.n + 1
            -- A landing widens the moments luck can put in a birth window (OnBirth's `landed` votes) by its delay, up to
            -- one more window: without it, run shaman4 start learned Lightning Bolt 188196 as a DoT from its landings,
            -- wrong 0.1 -> 1.4 %. A same-frame landing adds none: one whole extra chance cost priest's leave-one-out 3.5.
            if cast.landAt and cast.landAt <= stream.birth then
                row.n = row.n + math.min(1, (cast.landAt - cast.at) / (CHANCE_RATE * stream.period))
            end
            row.kind = stream.ownerKind[cast.castID] or cast.kind
        end
    end

    return rows, order
end

-- A wide stream (Streams.Feed: its frames hit many plates at once) is a ground patch's, never a target DoT's: the
-- Tracker would draw it under the cast, whose row is another ID's, until two unpaired reads drop it (synthetic Blood
-- DK: Death and Decay ticks on all 4 plates each second, learned as a DoT in fight 1). Ground.lua learns those.
-- Melee noise gives physical births all fight long (run druid F6: hits of 4263, 3914, 4292 on the GCD's beat), so a
-- physical cast tries many rhythms and one can win by luck: run druid F11, Ravage 441591 (a direct hit) won a physical
-- 1.30 s sig with 4 votes against 0.82 expected (births of 1.0 to 1.6 s in F6, F7, F9, F11), while its casts owned 9
-- physical births against 8.1 expected over all its sigs. It then drew 16 melee hits (89K) under its icon in F11-F12
-- and its row stayed under the meter, so no read struck it. So a physical sig also needs the cast's physical tally
-- (all its physical births, kept across sigs) to beat luck. A frozen fight (Frozen) votes only for a birth inside
-- your own channel (Streams' ChannelOwners: its sole owner is that channel).
-- The owners of `stream` cast on one stamp with another owner, on Forever: its ticks can't tell them apart, and with its
-- amounts secret no meter read ever strikes the wrong one. Bone-Apetit opens with Smite 591 and SW:P 589 on one stamp, so
-- Smite, a direct Holy hit, was learned as a 2.94 s Shadow DoT and drew SW:P's ticks. A cast alone on its stamp still votes.
local function SharedStamp(stream)
    local shared, first = {}, {}
    if not ns.IsForever then return shared end
    for _, spellID in ipairs(stream.owners) do
        local at = stream.ownerAt and stream.ownerAt[spellID]
        if at and first[at] then shared[spellID], shared[first[at]] = true, true end
        if at then first[at] = first[at] or spellID end
    end

    return shared
end

function Learn.OnBirth(key, stream, now)
    -- retail with secret amounts: no read ever strikes a wrong rhythm (the tallies are 0), so none is learned
    if stream.wide or (ns.SecretAmounts() and not ns.IsForever) then return end
    local owners = stream.owners
    local ownChannel = #owners == 1 and stream.ownerKind and stream.ownerKind[owners[1]] == "channel"
    if Frozen() and not ownChannel then return end
    if ns.Tracker.ExplainsHits(key, stream.school, stream.hits, stream.period) then return end
    -- A learned rhythm proc's stream is the proc's ticks: run lock4 F18, Haunt 48181 (a direct hit) won the 0.96 s
    -- stream of rhythm proc 1262710 (1.0 s) and drew 269K of strangers' and DoT ticks over its row in the F19 dungeon.
    if ns.Procs.NameStream(stream) then return end
    local base = stream.period * (1 + (Learn.Haste() or 0) / 100)
    local paired = stream.halved and 2 * base or base -- a halved birth was paired at twice its ticks' period
    if paired < PERIOD_MIN or base > PERIOD_MAX then return end -- not a tick rhythm; Init would drop the sig

    local physical = stream.school == 1
    local rows, order = WindowCasts(key, stream)
    local landing = {}
    for _, spellID in ipairs(stream.landed or {}) do landing[spellID] = true end
    local sigs, entries, keep = {}, {}, {}
    for _, spellID in ipairs(order) do
        local row = rows[spellID]
        local chance = math.min(1, row.n * CHANCE_RATE * stream.period / RATE_WINDOW)
        keep[spellID] = true
        local entry = VoteEntry(spellID, keep)
        local sig, existed = FindSig(entry, row.kind, stream.school, base, landing[spellID])
        if existed then
            local weight = sig.votes + sig.expected
            sig.period = (weight * sig.period + chance * base) / (weight + chance)
        end
        if sig then
            sig.expected = sig.expected + chance
            if physical then entry.physical.expected = entry.physical.expected + chance end
        end
        sigs[spellID], entries[spellID] = sig, entry
    end

    local voted, shared = {}, SharedStamp(stream)
    -- The owners vote, and so do the casts whose direct hit landed in the birth window (Streams' Owners: `landed`).
    for _, voters in ipairs({ stream.owners, stream.landed or {} }) do
        for _, spellID in ipairs(voters) do
            local sig = not shared[spellID] and sigs[spellID]
            -- One cast votes once per sig: dense noise puts it in several births' owner windows.
            local castAt = stream.ownerAt and stream.ownerAt[spellID]
            if sig and not voted[spellID] and (castAt == nil or sig.lastCast ~= castAt) then
                sig.votes = sig.votes + 1
                sig.lastCast = castAt
                sig.landed = sig.landed or landing[spellID]
                voted[spellID] = sig
                if physical then entries[spellID].physical.votes = entries[spellID].physical.votes + 1 end
            end
        end
    end

    local need = physical and VOTES_MIN_PHYSICAL or VOTES_MIN
    local won = {}
    for spellID, sig in pairs(voted) do
        local tally = entries[spellID].physical
        local lucky = Learn.PoissonTail(sig.expected, sig.votes) > ALPHA
            or physical and Learn.PoissonTail(tally.expected, tally.votes) > ALPHA
        if sig.votes >= need and not lucky then won[#won + 1] = spellID end
    end
    table.sort(won)
    for _, spellID in ipairs(won) do
        local sig = voted[spellID]
        learned[spellID] = { school = sig.school, period = sig.period, kind = sig.kind, misses = 0 }
        votes[spellID] = nil
    end
    for _, spellID in ipairs(won) do ns.Tracker.OnLearned(spellID, now) end
end

-- One tick's base-period sample moves a learned base; a sample far from the base is ignored. A frozen fight (Frozen)
-- nudges too: the samples come from ticks a learned DoT already drew (lock3's group fights: freezing them cost right).
function Learn.Nudge(spellID, sample)
    if not IsId(spellID) or not IsId(sample) then return end
    local entry = learned[spellID]
    if not entry then return end
    if not Learn.PeriodsAgree(sample, entry.period) then return end
    entry.period = (1 - BASE_EMA) * entry.period + BASE_EMA * sample
end
