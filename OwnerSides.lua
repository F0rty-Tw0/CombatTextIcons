-- Combat Text Icons: on which side of its line a hit of yours comes. In one priest's group run (2026-11-12) lines stood
-- right beside their own hit, and by hand-named hits the side went by kind: Shadow Word: Pain's ticks came before their
-- line, all else after it. Once the side of a line's colour is known, two hits beside the line are no tie. It is learned
-- live, from the lines with a hit to themselves (Sole), and never saved. A client that sends all hits of a frame, then
-- all lines, has no sides (IsBatched).

local _, ns = ...

local Sides = {}
ns.OwnerSides = Sides

local MIN_SAMPLES = 8
local AGREE = 0.95 -- the part of the samples that must be on one side
local MIN_BATCHES = 5

local sides = {} -- [shade] = { [-1] = hits right before their line, [1] = right after it }
local batches = { yes = 0, no = 0 } -- stamps with two lines and two hits or more: sent apart, or mixed

-- The stamps of `lines`: [now] = { lines, events, missed }. A miss's line only sets `missed`: it may have no hit. A line
-- without a shade came under another filter, before the player picked ours.
local function ByStamp(lines, events)
    local stamps = {}
    for _, line in ipairs(lines) do
        local stamp = stamps[line.now] or { lines = {}, events = {} }
        stamps[line.now] = stamp
        if line.missed then stamp.missed = true
        elseif line.shade then stamp.lines[#stamp.lines + 1] = line end
    end
    for _, event in ipairs(events) do
        local stamp = stamps[event.now]
        if stamp then stamp.events[#stamp.events + 1] = event end
    end

    return stamps
end

local function Span(items)
    local first, last = math.huge, -math.huge
    for _, item in ipairs(items) do first, last = math.min(first, item.seq), math.max(last, item.seq) end

    return first, last
end

local function IsCrowd(stamp) return #stamp.lines > 1 and #stamp.events > 1 end

-- Whether the hits and the lines of a stamp with two or more of each came one sort after the other.
local function IsBatch(stamp)
    if not IsCrowd(stamp) then return false end
    local firstLine, lastLine = Span(stamp.lines)
    local firstEvent, lastEvent = Span(stamp.events)

    return lastLine < firstEvent or lastEvent < firstLine
end

function Sides.IsBatched()
    return batches.yes >= MIN_BATCHES and batches.yes > batches.no
end

-- -1 when this shade's hit comes right before its line, 1 when right after it, nil while that isn't known.
function Sides.Of(shade)
    local seen = sides[shade]
    if not seen then return nil end
    local total = seen[-1] + seen[1]
    if total < MIN_SAMPLES then return nil end
    if seen[-1] >= AGREE * total then return -1 end
    if seen[1] >= AGREE * total then return 1 end
end

-- The one item that fits, or nil.
local function Only(items, fits)
    local only
    for _, item in ipairs(items) do
        if fits(item) then
            if only then return nil end
            only = item
        end
    end

    return only
end

-- The event a line has to itself: the only one on its stamp it can pair with, and no other line there can. Your drain's
-- heal and that heal's line leave its hit to the drain's line.
local function Sole(line, stamp, canPair)
    if stamp.missed then return nil end
    local event = Only(stamp.events, function(item) return canPair(line, item) end)
    local owner = event and Only(stamp.lines, function(other) return canPair(other, event) end)

    return owner and event
end

-- Before the lines of settled stamps pair: gives each its `side` and its `sole` event, or `isBatched` when its neighbours
-- tell nothing. canPair(line, event): whether the event can be the line's.
function Sides.Mark(lines, events, canPair)
    local isBatched = Sides.IsBatched()
    for _, stamp in pairs(ByStamp(lines, events)) do
        local isBatch = isBatched or IsBatch(stamp)
        for _, line in ipairs(stamp.lines) do
            line.isBatched = isBatch
            line.side = not isBatch and Sides.Of(line.shade) or nil
            line.sole = not isBatch and Sole(line, stamp, canPair) or nil
        end
    end
end

local function AddSample(line)
    local side = line.sole.seq < line.seq and -1 or 1
    sides[line.shade] = sides[line.shade] or { [-1] = 0, [1] = 0 }
    sides[line.shade][side] = sides[line.shade][side] + 1
end

-- After they paired: what these stamps tell about the sides.
function Sides.Learn(lines, events)
    for _, stamp in pairs(ByStamp(lines, events)) do
        if IsCrowd(stamp) then
            local answer = IsBatch(stamp) and "yes" or "no"
            batches[answer] = batches[answer] + 1
        end
        for _, line in ipairs(stamp.lines) do
            if line.sole then AddSample(line) end
        end
    end
end

-- The lines lost their proof: their sides may be why. Whether the client batches stays known.
function Sides.Forget()
    sides = {}
end

-- For the fight's record: "batched", or each shade with a known side, "+" for a line before its hit.
function Sides.State()
    if Sides.IsBatched() then return "batched" end
    local known = {}
    for shade in pairs(sides) do
        local side = Sides.Of(shade)
        if side then known[#known + 1] = shade .. (side == 1 and "+" or "-") end
    end
    table.sort(known)

    return #known > 0 and table.concat(known, ",") or "?"
end
