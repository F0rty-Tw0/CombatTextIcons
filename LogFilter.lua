-- Combat Text Icons: the addon's own Combat Log filter. While it is picked, the Combat Log prints one line for each hit
-- and heal of yours and your pet's, in one colour per kind of event. A line's words are secret but its colour is plain, so
-- the colour tells a DoT tick from a cast, a swing or a shot (LogFilter.Kind; Owner.lua pairs the lines with the hits).
-- The filter is written into Blizzard_CombatLog_Filters at PLAYER_LOGOUT only (LogFilter.Save): Blizzard's own code reads it
-- from the saved file at the next load. A filter an addon applies during a session taints the secure code that builds the
-- lines, so the first use needs one /reload.

local _, ns = ...

local LogFilter = {}
ns.LogFilter = LogFilter

local NAME = "Combat Text Icons"
local BY_EVENT = 3    -- lineColorPriority: the event's colour, not a unit's
local SHADE_TOL = 0.02 -- a colour comes back from the game as a rounded number

-- [shade] = { hit colour, miss colour }: r, g, b. No two are alike, and none is Blizzard's white or grey.
local SHADES = {
    direct = { { 1, 0.9, 0.4 }, { 0.5, 0.6, 0.9 } },
    tick = { { 0.75, 0.5, 1 }, { 0.5, 0.4, 0.7 } },
    melee = { { 0.95, 0.85, 0.75 }, { 0.5, 0.5, 0.4 } },
    ranged = { { 0.9, 0.6, 0.3 }, { 0.6, 0.4, 0.2 } },
    shield = { { 1, 0.45, 0.6 }, { 0.6, 0.3, 0.4 } },
    heal = { { 0.3, 1, 0.3 } },
    hot = { { 0.6, 1, 0.6 } },
    leech = { { 1, 0.7, 0.9 } },
    leechtick = { { 0.6, 0.8, 1 } },
}
-- A health drain's shades and their kinds: its hit can come on the other side of the line (OwnerSides.lua) than the other
-- hits of its kind. Every other shade is named after its kind.
local LEECHES = { leech = "direct", leechtick = "tick" }

-- [event] = its shade. Only events with a hit or heal number of their own: a line of any other (a killing blow, a power
-- drain) would claim somebody else's hit. A leech's line is a health drain's, whose hit would else pass for a stranger's.
local HITS = { SPELL_DAMAGE = "direct", SPELL_BUILDING_DAMAGE = "direct", SPELL_PERIODIC_DAMAGE = "tick",
    SPELL_LEECH = "leech", SPELL_PERIODIC_LEECH = "leechtick", SWING_DAMAGE = "melee", RANGE_DAMAGE = "ranged",
    DAMAGE_SHIELD = "shield", SPELL_HEAL = "heal", SPELL_BUILDING_HEAL = "heal", SPELL_PERIODIC_HEAL = "hot" }
local MISSES = { SPELL_MISSED = "direct", SPELL_PERIODIC_MISSED = "tick", SWING_MISSED = "melee",
    RANGE_MISSED = "ranged", DAMAGE_SHIELD_MISSED = "shield" }
local MISS_TYPES = { "ABSORB", "BLOCK", "DEFLECT", "DODGE", "EVADE", "IMMUNE", "MISS", "PARRY", "REFLECT", "RESIST" }

-- [event name as the line is coloured] = its colour. A spell's miss is coloured under its miss type (SPELL_MISSED_PARRY),
-- the others only in the full text mode, so both names are here.
local eventShades = {}
for event, name in pairs(HITS) do eventShades[event] = SHADES[name][1] end
for event, name in pairs(MISSES) do
    eventShades[event] = SHADES[name][2]
    for _, missType in ipairs(MISS_TYPES) do eventShades[event .. "_" .. missType] = SHADES[name][2] end
end

-- The leeches' colours in a filter saved by a version before 2026-12-27. It stays live, with a leech as any hit of its kind,
-- and Save writes the new colours at the next logout: nobody has to /reload once more.
local OLD_SHADES = { SPELL_LEECH = SHADES.direct[1], SPELL_PERIODIC_LEECH = SHADES.tick[1] }

local issecretvalue = issecretvalue or function() return false end
local function IsNumber(value) return not issecretvalue(value) and type(value) == "number" end
local function IsTable(value) return not issecretvalue(value) and type(value) == "table" end

local function IsShade(shade, r, g, b)
    return math.abs(r - shade[1]) < SHADE_TOL and math.abs(g - shade[2]) < SHADE_TOL
        and math.abs(b - shade[3]) < SHADE_TOL
end

-- The kind of a line of that colour (direct, tick, melee, ranged, shield, heal, hot), whether it is a miss, and its shade;
-- nil for a colour that is not the filter's.
function LogFilter.Kind(r, g, b)
    if not (IsNumber(r) and IsNumber(g) and IsNumber(b)) then return nil end
    for name, shades in pairs(SHADES) do
        local missed = shades[2] ~= nil and IsShade(shades[2], r, g, b)
        if missed or IsShade(shades[1], r, g, b) then return LEECHES[name] or name, missed, name end
    end
end

-- Blizzard's saved filters, or nil before Blizzard_CombatLog loads.
local function Saved()
    local saved = _G.Blizzard_CombatLog_Filters
    if IsTable(saved) and IsTable(saved.filters) then return saved end
end

local function IsOurs(filter) return IsTable(filter) and filter.name == NAME end

local function HasEvents(list)
    if not IsTable(list) then return false end
    for event in pairs(HITS) do
        if list[event] ~= true then return false end
    end
    for event in pairs(MISSES) do
        if list[event] ~= true then return false end
    end
    for event, on in pairs(list) do
        if on == true and not (HITS[event] or MISSES[event]) then return false end
    end

    return true
end

-- Whether the sources are you and your pet, nobody else.
local function HasSources(flags)
    local mine, pet = COMBATLOG_FILTER_MINE, COMBATLOG_FILTER_MY_PET
    if not (IsTable(flags) and mine and pet and flags[mine] and flags[pet]) then return false end
    for flag, on in pairs(flags) do
        if on and flag ~= mine and flag ~= pet then return false end
    end

    return true
end

-- Whether every event has its colour. `isLive`: the old colours will do.
local function HasShades(colors, isLive)
    local coloring = IsTable(colors) and colors.eventColoring
    if not IsTable(coloring) then return false end
    for event, shade in pairs(eventShades) do
        local color = coloring[event]
        local isColor = IsTable(color) and IsNumber(color.r) and IsNumber(color.g) and IsNumber(color.b)
        if not isColor then return false end
        local old = isLive and OLD_SHADES[event]
        local isOld = old and IsShade(old, color.r, color.g, color.b)
        if not (isOld or IsShade(shade, color.r, color.g, color.b)) then return false end
    end

    return true
end

-- Whether `filter` is ours as Save writes it: the player can change it in the Combat Log's menus. `isLive`: as this or the
-- version before wrote it (OLD_SHADES).
local function IsComplete(filter, isLive)
    if not IsOurs(filter) or not IsTable(filter.settings) or not IsTable(filter.filters) then return false end
    local settings, part = filter.settings, filter.filters[1]
    local isColored = settings.lineColoring == true and settings.lineColorPriority == BY_EVENT
        and not settings.lineHighlighting

    return isColored and IsTable(part) and part.destFlags == nil and HasEvents(part.eventList)
        and HasSources(part.sourceFlags) and HasShades(filter.colors, isLive)
end

local checked, isComplete -- the picked filter last checked, and the answer

-- The next IsLive checks the picked filter again (Owner.KeepLinesOn).
function LogFilter.Recheck()
    checked = nil
end

-- Whether the Combat Log runs on our filter. Asked at each hit, so a filter is checked once until Recheck. A unit's menu in
-- the Combat Log applies a changed copy of the picked filter (other sources, our colours): only the current one counts.
function LogFilter.IsLive()
    local saved = Saved()
    local picked = saved and saved.filters[saved.currentFilter]
    if not picked or _G.Blizzard_CombatLog_CurrentSettings ~= picked then return false end
    if picked ~= checked then checked, isComplete = picked, IsComplete(picked, true) end

    return isComplete
end

-- A new filter, on a copy of Blizzard's template: its line code reads colours and settings we don't set.
local function Build()
    local template = DEFAULT_COMBATLOG_FILTER_TEMPLATE
    local mine, pet = COMBATLOG_FILTER_MINE, COMBATLOG_FILTER_MY_PET
    local isUsable = IsTable(template) and IsTable(template.settings) and IsTable(template.colors)
    if not (isUsable and mine and pet) then return end

    local filter = CopyTable(template)
    filter.name, filter.quickButtonName, filter.tooltip = NAME, NAME, NAME
    filter.settings.lineColoring, filter.settings.lineColorPriority = true, BY_EVENT
    filter.settings.lineHighlighting = false
    filter.settings.showHistory = false -- picking it must not print the old lines again
    local coloring, events = {}, {}
    for event, shade in pairs(eventShades) do coloring[event] = { r = shade[1], g = shade[2], b = shade[3], a = 1 } end
    for event in pairs(HITS) do events[event] = true end
    for event in pairs(MISSES) do events[event] = true end
    filter.colors.eventColoring = coloring
    -- Blizzard's menus expect a second part; with no target flag on it matches nothing
    filter.filters = { { eventList = events, sourceFlags = { [mine] = true, [pet] = true } }, { destFlags = {} } }

    return filter
end

-- The place of the first filter `test` accepts, or nil.
local function Find(filters, test)
    for index, filter in ipairs(filters) do
        if test(filter) then return index end
    end
end

-- Puts our filter in (a changed one is replaced) and picks it; the pick it takes over is kept in db.logFilter.
local function Install(saved, db)
    local filters, picked = saved.filters, saved.filters[saved.currentFilter]
    local index = Find(filters, IsOurs)
    if not (index and IsComplete(filters[index])) then
        local filter = Build()
        if not filter then return end
        index = index or #filters + 1
        filters[index] = filter
    end
    if IsTable(picked) and not IsOurs(picked) then
        db.logFilter = { name = picked.name, index = saved.currentFilter }
    end
    saved.currentFilter = index
end

-- Takes our filter out. When it was the pick, the pick from before comes back: by name, else by place, else the first.
local function Remove(saved, db)
    local filters, before = saved.filters, IsTable(db.logFilter) and db.logFilter or {}
    local index = Find(filters, IsOurs)
    db.logFilter = nil
    if not index then return end

    local picked = filters[saved.currentFilter]
    if IsOurs(picked) then
        local named = Find(filters, function(filter) return IsTable(filter) and filter.name == before.name end)
        picked = named and filters[named] or filters[before.index]
    end
    table.remove(filters, index)
    saved.currentFilter = Find(filters, function(filter) return filter == picked end) or 1
end

-- PLAYER_LOGOUT: our filter goes in and is picked while the addon is on and needs it, and comes out otherwise.
function LogFilter.Save(db)
    local saved = Saved()
    if not saved then return end
    if db.enabled and ns.SecretAmounts() then Install(saved, db) else Remove(saved, db) end
end
