-- Combat Text Icons: who owns a grouped hit. The Combat Log's own-action lines (lines) and the meter's events (events)
-- are paired by their stamps (Owner.Match, a pure function). A grouped hit waits here (Owner.Hit) until a line owns it
-- or its stamp is too old, then goes to HitRoute (Owner.Flush).
-- Run 2, replayed offline by a matcher script kept in the session handoff data (not in this repo): 36 lines paired
-- cleanly on one stamp, 1 needed the ranking and 1 needed the 0.05 s window. Both passes pair only settled stamps
-- (older than the flush's `now`), so a stamp's own hit or line arriving later in the frame keeps its claim.
-- The lines of our own filter (LogFilter.lua, a line with a kind) pair more strictly, so no stranger's hit passes for
-- yours: on their own stamp only, and by arrival order, never on a guess (Settle). On all 44 stamps with a line and a hit
-- in the group run of 2026-11-12, each line arrived right before or right after its own hit or heal. Which of the two is
-- learned per colour (OwnerSides.lua); a line whose side is known takes the hit there, or the one it has to itself.

local _, ns = ...

local Owner = {}
ns.Owner = Owner

local SAME = 0.0005 -- two stamps this close are one stamp
local LATE = 0.05 -- a line and a hit this far apart still pair when nothing shares their stamp
local SLACK = 1e-9 -- float stamps like 10.05 - 10.0 must still count as 0.05

local HEAL_SCORE, OWN_SCORE, TARGET_SCORE, BOTH_SCORE = 3, 4, 2, 1
-- For a line of our own filter: a hit or heal right beside the line, then a physical hit on a swing's line
local BESIDE_RANK, SWING_RANK = 2, 1
local PHYSICAL = 1

-- A heal scores 3. A hit scores 4 for an own school (every school when own is nil), 2 for the target, and 1 more for
-- both.
local function Score(event, own)
    if event.kind == "heal" then return HEAL_SCORE end
    local isOwn = own == nil or own[event.school]
    local score = isOwn and OWN_SCORE or 0
    if event.isTarget then score = score + TARGET_SCORE end
    if isOwn and event.isTarget then score = score + BOTH_SCORE end

    return score
end

local function IsSame(a, b)
    return math.abs(a - b) < SAME
end

local function CountSame(items, now)
    local count = 0
    for _, item in ipairs(items) do
        if IsSame(item.now, now) then count = count + 1 end
    end

    return count
end

local HEAL_KINDS = { heal = true, hot = true }
local MITIGATED = { ABSORB = true, BLOCK = true, RESIST = true }

-- Whether the line can be the event's, by the line's kind (LogFilter.Kind; nil under another filter: any event). A
-- heal's line goes with a heal, any other with a hit, and a miss with a hit that was absorbed, blocked or resisted,
-- unless a dodge, parry or miss came on its stamp (`dodged`): the line may be that one's, and the hit a stranger's.
local function CanPair(line, event)
    if line.kind == nil then return true end
    if HEAL_KINDS[line.kind] then return event.kind == "heal" end

    return event.kind == "hit" and (not line.missed or not line.dodged and MITIGATED[event.flagText] == true)
end

local function IsBeside(line, event)
    return math.abs(event.seq - line.seq) == 1
end

-- How well the event fits the line. For a line of our own filter neither the target nor a school of yours counts: a
-- stranger hits your target too, and the schools are only those learned so far, so the stranger's may be the known one.
local function Rank(line, event, own)
    if line.kind == nil then return Score(event, own) end
    local rank = IsBeside(line, event) and BESIDE_RANK or 0
    if line.kind == "melee" and event.school == PHYSICAL then rank = rank + SWING_RANK end

    return rank
end

-- The untaken events on the line's stamp that share the best rank, as { index, event }, in arrival order, and how many
-- events there the line could take at all.
local function BestSame(line, events, own, taken)
    local ties, bestRank, count = {}, -1, 0
    for index, event in ipairs(events) do
        if not taken[index] and IsSame(event.now, line.now) and CanPair(line, event) then
            local rank = Rank(line, event, own)
            count = count + 1
            if rank > bestRank then ties, bestRank = {}, rank end
            if rank == bestRank then ties[#ties + 1] = { index = index, event = event } end
        end
    end

    return ties, count
end

-- How far the event is from the line on the line's known side, or nil when it is on the other side or on another stamp.
local function Distance(line, item)
    local distance = (item.seq - line.seq) * line.side

    return distance > 0 and IsSame(item.now, line.now) and distance or nil
end

-- The index of the event a line with a known side takes: the nearest one there it can pair with, if untaken and no line
-- stands between that may want it too, or a miss's. Your drain's own heal and that heal's line may stand between its hit and
-- its line. An event the line has to itself (OwnerSides.Mark) is its own on either side: one spell of a colour may come the
-- other way round.
local function TakeSide(line, lines, events, taken)
    local nearest, best = math.huge, nil
    for index, event in ipairs(events) do
        if event == line.sole then return index end
        local distance = CanPair(line, event) and Distance(line, event)
        if distance and distance < nearest then nearest, best = distance, index end
    end
    if not best then return nil end
    for _, other in ipairs(lines) do
        local isRival = other.missed or CanPair(other, events[best])
        if isRival and (Distance(line, other) or math.huge) < nearest then return nil end
    end

    return not taken[best] and best or nil
end

-- The index of the event a line takes from `ties`, or nil. `count`: how many events it could take; `left`: how many lines
-- on the stamp, this one included, still wait for one. With more events than lines some are a stranger's: a line of our
-- own filter then takes only the one best event right beside it, and a swing's line only a physical one. A miss's line
-- always asks for that: your dodged swing has a line but no hit. Where lines and hits came in batches, beside says nothing.
local function Settle(line, ties, count, left)
    local best = ties[1]
    if not best or line.kind == nil then return best and best.index end
    if count <= left and not line.missed then return best.index end
    if #ties > 1 or line.isBatched or not IsBeside(line, best.event) then return nil end
    if line.kind == "melee" and best.event.school ~= PHYSICAL then return nil end

    return best.index
end

-- How many unpaired lines of a hit, no miss's, share the `at`th line's stamp and may take `event`. A line with a known side
-- has chosen by then (PassOne).
local function CountLeft(lines, at, event, paired)
    local count = 0
    for index, line in ipairs(lines) do
        local isOpen = not (paired[index] or line.missed or line.side) and IsSame(line.now, lines[at].now)
        if isOpen and CanPair(line, event) then count = count + 1 end
    end

    return count
end

-- Each line takes the best event on its own stamp. A line of our own filter that could not tell asks again once another
-- took its event: a swing's line takes the physical hit, which leaves one beside the spell's line. A line is clean when
-- it took one and no other event shares the stamp beyond the lines that do (only for the checks, and not told of a line
-- with a known side). The lines with a known side choose first.
local function PassOne(lines, events, own, taken, clean)
    local paired, isMoving = {}, true
    for lineIndex, line in ipairs(lines) do
        local eventIndex = line.side and TakeSide(line, lines, events, taken)
        if eventIndex then taken[eventIndex], paired[lineIndex] = lineIndex, true end
    end
    while isMoving do
        isMoving = false
        for lineIndex, line in ipairs(lines) do
            local ties, count = {}, 0
            if not (paired[lineIndex] or line.side) then ties, count = BestSame(line, events, own, taken) end
            local left = ties[1] and CountLeft(lines, lineIndex, ties[1].event, paired) or 0
            local eventIndex = Settle(line, ties, count, left)
            if eventIndex then
                taken[eventIndex], paired[lineIndex] = lineIndex, true
                isMoving = isMoving or line.kind ~= nil
                clean[lineIndex] = CountSame(events, line.now) <= CountSame(lines, line.now) or nil
            end
        end
    end
end

-- Whether a beats b by score, then by distance to the line, then by stamp. Equal keys keep the earlier arrival.
local function IsCloser(a, b, lineNow)
    if a.score ~= b.score then return a.score > b.score end
    local distA, distB = math.abs(a.event.now - lineNow), math.abs(b.event.now - lineNow)
    if distA ~= distB then return distA < distB end

    return a.event.now < b.event.now
end

local function BestLate(line, events, own, taken)
    local best
    for index, event in ipairs(events) do
        local gap = event.now - line.now
        local isInWindow = math.abs(gap) <= LATE + SLACK
        local candidate = { index = index, event = event, score = Score(event, own) }
        local isCandidate = not taken[index] and event.kind == "hit" and isInWindow
        if isCandidate and (best == nil or IsCloser(candidate, best, line.now)) then best = candidate end
    end

    return best and best.index
end

-- A line that took nothing takes the best untaken hit within 0.05 s of its stamp. Heals never pair here, nor does a line
-- of our own filter: its hit may have no event (a mob with no nameplate), and a stranger's would pass for it.
local function PassTwo(lines, events, own, taken)
    local paired = {}
    for _, lineIndex in pairs(taken) do paired[lineIndex] = true end
    for lineIndex, line in ipairs(lines) do
        local isOpen = not paired[lineIndex] and line.kind == nil
        local eventIndex = isOpen and BestLate(line, events, own, taken)
        if eventIndex then taken[eventIndex] = lineIndex end
    end
end

-- Owner.Match(lines, events, own): taken[eventIndex] = lineIndex, clean[lineIndex] = true.
-- lines = { { now, kind, missed, seq }, ... }; events = { { kind = "hit" | "heal", now, school, isTarget, flagText, seq },
-- ... }; seq = the arrival number lines and events share; a line may have side, sole and isBatched too (OwnerSides.Mark);
-- own = a set of schools, or nil for every school.
function Owner.Match(lines, events, own)
    local taken, clean = {}, {}
    PassOne(lines, events, own, taken, clean)
    PassTwo(lines, events, own, taken)

    return taken, clean
end

local issecretvalue = issecretvalue or function() return false end
local function Plain(value) return not issecretvalue(value) and value ~= nil end

-- the Combat Log's own-action lines, { now, kind, missed, shade, seq }, in arrival order; PassOneSettled adds the rest
local lines = {}
local hits = {} -- grouped hits held until their stamp settles, in arrival order
local heals = {} -- heals not yet decided: { kind = "heal", now, school, onYou, index }
local decided = {} -- decided[at][index] = whether a line owned the index-th heal on you at `at`
local stops = {} -- channel stops held behind a hit on their stamp: { now, castGUID }, oldest first
local flushing = false
local arrivals = 0 -- lines, hits and heals so far: the last one's `seq`
local missAt -- the stamp of the last dodge, parry or miss on an enemy, anyone's

local function NextSeq()
    arrivals = arrivals + 1

    return arrivals
end

-- The own schools for the matcher: every school counts as own when none is locked yet.
local function Own()
    local schools = ns.Locked.Schools()
    if next(schools) == nil then return nil end

    return schools
end

local function Select(items, isKept)
    local kept = {}
    for _, item in ipairs(items) do
        if isKept(item) then kept[#kept + 1] = item end
    end

    return kept
end

local function IsTarget(unit)
    local ok, isTarget = pcall(UnitIsUnit, unit, "target")

    return ok and Plain(isTarget) and isTarget == true
end

-- A Combat Log line of yours. Only order 0 (this frame's) counts; a backlog line pairs nothing. On our own filter its
-- colour (r, g, b) tells its kind, and a colour that is not the filter's pairs nothing. The flush is queued so a line that
-- comes before any hit still gets its frame-end release.
function Owner.Line(order, now, r, g, b)
    ns.Ledger.CountLine("arrived")
    if not Plain(order) or not Plain(now) or order ~= 0 then return end
    local kind, missed, shade
    if ns.LogFilter.IsLive() then
        kind, missed, shade = ns.LogFilter.Kind(r, g, b)
        if not kind then return end
        ns.Ledger.CountLine("ours")
        -- until enough lines came with a hit Owner is off: the hits go their own way, and a line only proves (OwnerActive)
        if not Owner.IsActive() then return Owner.OnLine(not (HEAL_KINDS[kind] or missed) and now or nil) end
    end
    lines[#lines + 1] = { now = now, kind = kind, missed = missed, shade = shade, seq = NextSeq() }
    ns.PlayerHits.QueueFlush()
    Owner.OnLine()
end

-- A grouped hit, held until its stamp settles. Its HIT line is written now, as HitRoute would have written it.
function Owner.Hit(plate, unit, flagText, amount, school, now)
    local hit = { kind = "hit", plate = plate, unit = unit, flagText = flagText, amount = amount, school = school,
        now = now, isTarget = IsTarget(unit), seq = NextSeq() }
    hits[#hits + 1] = hit
    ns.HitRoute.LogHit(unit, school, amount, flagText)
    ns.PlayerHits.QueueFlush()
end

-- A dodge, parry or miss on an enemy at `now`: the lines of a miss on that stamp own no hit (CanPair).
function Owner.NoteMiss(now)
    missAt = now
end

-- How many heals on you already sit on the stamp, held or decided.
local function CountOnYou(now)
    local held = Select(heals, function(heal) return heal.onYou and heal.now == now end)

    return #held + #(decided[now] or {})
end

-- A heal on `unit`. Only a heal on you takes an index (1-based per stamp); the others still compete for a line.
function Owner.Heal(unit, now)
    local onYou = unit == "player"
    local index = onYou and 1 + CountOnYou(now) or nil
    heals[#heals + 1] = { kind = "heal", now = now, school = 1, onYou = onYou, index = index, seq = NextSeq() }
end

local function Decide(heal)
    if not heal.onYou then return end
    decided[heal.now] = decided[heal.now] or {}
    decided[heal.now][heal.index] = heal.owned == true
end

-- The kinds a hit owned by `line` may be, as a set: those of every line of a hit on the line's stamp, since two lines
-- there don't tell which hit is whose. Nil when the line carries no kind; one from before our filter was picked adds none.
local function Kinds(line, all)
    if line.kind == nil then return nil end
    local kinds = {}
    for _, other in ipairs(all) do
        local isHit = other.kind and not HEAL_KINDS[other.kind]
        if isHit and IsSame(other.now, line.now) then kinds[other.kind] = true end
    end

    return kinds
end

-- Whether an event is left on the line's stamp that may be its own: it saw its hit, but could not tell which one it is.
local function IsTied(line, events, taken)
    if line.side then return false end
    for index, event in ipairs(events) do
        if not taken[index] and IsSame(event.now, line.now) and CanPair(line, event) then return true end
    end

    return false
end

-- Tells OwnerActive for each hit line of our own filter whether it found its hit, saw none (alone) or was tied.
local function CountPairs(settledLines, events, taken)
    local paired = {}
    for _, lineIndex in pairs(taken) do paired[lineIndex] = true end
    for lineIndex, line in ipairs(settledLines) do
        if line.kind and not HEAL_KINDS[line.kind] and not line.missed then
            local isTied = not paired[lineIndex] and IsTied(line, events, taken)
            Owner.OnPair(paired[lineIndex] and "paired" or isTied and "tied" or "alone")
        end
    end
end

-- Pass 1 over the settled stamps (before `cut`): lines pair with the hits and heals on their own stamp. Every settled
-- heal is decided and leaves; a taken line is spent.
local function PassOneSettled(cut)
    local settledLines = Select(lines, function(line) return line.now < cut end)
    local settledHeals = Select(heals, function(heal) return heal.now < cut end)
    local events = Select(hits, function(hit) return not hit.owned and hit.now < cut end)
    for _, heal in ipairs(settledHeals) do events[#events + 1] = heal end
    for _, line in ipairs(settledLines) do line.dodged = missAt ~= nil and IsSame(line.now, missAt) end
    local taken, isOurs = {}, ns.LogFilter.IsLive()
    if isOurs then ns.OwnerSides.Mark(settledLines, events, CanPair) end
    PassOne(settledLines, events, Own(), taken, {})
    if isOurs then ns.OwnerSides.Learn(settledLines, events) end
    CountPairs(settledLines, events, taken)
    local spent = {}
    for eventIndex, lineIndex in pairs(taken) do
        events[eventIndex].owned = true
        events[eventIndex].kinds = Kinds(settledLines[lineIndex], settledLines)
        spent[settledLines[lineIndex]] = true
    end
    for _, heal in ipairs(settledHeals) do Decide(heal) end
    heals = Select(heals, function(heal) return heal.now >= cut end)
    lines = Select(lines, function(line) return not spent[line] and (line.kind == nil or line.now >= cut) end)
end

-- Pass 2 over the settled lines and hits left (before `cut`): a stamp still open may get its own hit or line later this
-- frame, which pass 1 must see first. Then the lines still unpaired and too old to pair are dropped.
local function PassTwoLeft(cut)
    local settledLines = Select(lines, function(line) return line.now < cut end)
    local open = Select(hits, function(hit) return not hit.owned and hit.now < cut end)
    local taken = {}
    PassTwo(settledLines, open, Own(), taken)
    local spent = {}
    for eventIndex, lineIndex in pairs(taken) do
        open[eventIndex].owned = true
        spent[settledLines[lineIndex]] = true
    end
    lines = Select(lines, function(line) return not spent[line] and cut - line.now <= LATE + SLACK end)
end

local function OldestStamp()
    local oldest = hits[1].now
    for _, hit in ipairs(hits) do
        if hit.now < oldest then oldest = hit.now end
    end

    return oldest
end

local function IsOwned(hit) return hit.owned == true end

-- Whether the oldest stamp may leave: it is before `cut`, and forced, final, fully owned or too old to wait.
local function CanRelease(stamp, cut, now, force)
    if stamp >= cut then return false end
    local atStamp = Select(hits, function(hit) return hit.now == stamp end)
    local isOwned = #Select(atStamp, IsOwned) == #atStamp
    local isLate = cut - stamp > LATE + SLACK

    return force or now == nil or isOwned or isLate
end

-- A hit is judged at the time it happened (the route clock); a route that throws is logged and the release goes on.
local function Route(hit, stamp)
    ns.SetRouteClock(stamp)
    local ok, err = pcall(ns.HitRoute.Route, hit)
    ns.SetRouteClock(nil)
    if ok then return end
    ns.Ledger.CountLine("errors")
    if ns.Debug then ns.Debug("ROUTE error %s", tostring(err)) end
end

local function ReleaseStamp(stamp)
    local atStamp = Select(hits, function(hit) return hit.now == stamp end)
    hits = Select(hits, function(hit) return hit.now ~= stamp end)
    for _, hit in ipairs(atStamp) do
        if hit.owned then
            if not hit.gone then Route(hit, stamp) end
        else
            ns.Ledger.CountLine("hidden")
            if ns.Debug then ns.Debug("  -> HIDDEN (not yours)") end
        end
    end
end

-- Oldest stamp first; the first one that cannot leave holds the younger ones back. Each released stamp lets the waiting
-- heals draw (FlushHeals keeps a heal on a stamp not yet over).
local function Release(cut, now, force)
    while #hits > 0 do
        local stamp = OldestStamp()
        if not CanRelease(stamp, cut, now, force) then return end
        ReleaseStamp(stamp)
        ns.PlayerHits.FlushHeals(now)
    end
end

local DECIDED_KEEP = 2 -- seconds a decided heal stays readable

local function Prune(now)
    if not now then return end
    for at in pairs(decided) do
        if now - at > DECIDED_KEEP then decided[at] = nil end
    end
end

-- Lands the channel stops no hit waits behind any more (Owner.Pending), oldest first.
local function ApplyStops()
    local kept = {}
    for _, stop in ipairs(stops) do
        local waits = Owner.Pending(stop.now)
        if waits then kept[#kept + 1] = stop else ns.Tracker.OnChannelStop(stop.now, stop.castGUID) end
    end
    stops = kept
end

local function Run(now, force)
    local cut = now or math.huge
    PassOneSettled(cut)
    PassTwoLeft(cut)
    Release(cut, now, force)
    ApplyStops()
    Prune(now)
end

-- A channel's stop at `now`. The channel's last tick may still be held here and routes only while the Tracker still has
-- the channel, so the stop lands once no hit on its stamp waits: at once, or at the release that frees it.
function Owner.ChannelStop(now, castGUID)
    stops[#stops + 1] = { now = now, castGUID = castGUID }
    ApplyStops()
    if #stops > 0 then ns.PlayerHits.QueueFlush() end
end

-- The frame's end (`now`), a forced release, or the fight's end (`now` nil: everything settles). A call from inside a
-- release returns at once; a throw still frees the guard. The fight's end also resets the cast count (OwnerActive.lua).
-- Lines that lost their proof in it give Blizzard's numbers back now, not at the next hit, which nobody would show.
function Owner.Flush(now, force)
    if flushing then return end
    if now == nil then Owner.OnFlushAll() end
    flushing = true
    local ok, err = pcall(Run, now, force)
    flushing = false
    if Owner.IsActive() then Owner.Active() end
    if not ok then error(err, 0) end
end

-- Whether a line of our own filter, a hit or a heal waits on the stamp `now`: the rest of that stamp may still come in
-- this frame, and settled before it a line would take a stranger's hit.
function Owner.IsOpen(now)
    if not ns.LogFilter.IsLive() then return false end
    local function IsHere(item) return item.now == now end

    return #Select(lines, IsHere) + #Select(hits, IsHere) + #Select(heals, IsHere) > 0
end

-- Whether a flush is releasing hits: those are yours even when it runs because Owner just went off (OwnerActive.lua).
function Owner.IsReleasing()
    return flushing
end

-- Whether a hit held on a stamp up to `at` still waits.
function Owner.Pending(at)
    return #Select(hits, function(hit) return hit.now <= at end) > 0
end

function Owner.HealOwned(at, index)
    return decided[at] ~= nil and decided[at][index] == true
end

function Owner.Waiting()
    return #hits > 0 or #lines > 0 or #heals > 0 or #stops > 0
end

-- A hit on a removed plate draws nothing, but stays to take its line: a killing blow's would else take a stranger's hit.
function Owner.PlateGone(plate)
    for _, hit in ipairs(hits) do
        if hit.plate == plate then hit.gone = true end
    end
end

function Owner.Drop()
    lines, hits, heals, decided = {}, {}, {}, {}
    ApplyStops()
end
