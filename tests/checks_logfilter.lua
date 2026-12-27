-- Checks of the addon's own Combat Log filter (LogFilter.lua). Called by tests/checks.lua with the same T table.

return function(T)
    local Check = T.Check
    local MINE, PET = 17681, 12561 -- the source flags of you and your pet, as the saved files hold them
    local GLOBALS = { "COMBATLOG_FILTER_MINE", "COMBATLOG_FILTER_MY_PET", "DEFAULT_COMBATLOG_FILTER_TEMPLATE", "CopyTable",
        "Blizzard_CombatLog_CurrentSettings" }

    local function Copy(value)
        if type(value) ~= "table" then return value end
        local copy = {}
        for key, field in pairs(value) do copy[key] = Copy(field) end

        return copy
    end

    -- Boots with Blizzard's two filters, `picked` the current one, and the globals its Combat Log addons set.
    local function Rig(picked)
        local ns = T.Boot(function(S) S.interface = 120107 end)
        COMBATLOG_FILTER_MINE, COMBATLOG_FILTER_MY_PET, CopyTable = MINE, PET, Copy
        DEFAULT_COMBATLOG_FILTER_TEMPLATE = {
            hasQuickButton = true, quickButtonDisplay = { solo = true, party = true, raid = true },
            settings = { lineColoring = true, lineColorPriority = 1, showHistory = true, unitIcons = true },
            colors = { unitColoring = { [MINE] = { r = 0.7, g = 0.7, b = 0.7, a = 1 } }, eventColoring = {},
                highlightedEvents = { PARTY_KILL = true } },
            filters = { { eventList = { PARTY_KILL = true } }, {} },
        }
        Blizzard_CombatLog_Filters = { currentFilter = picked or 2,
            filters = { { name = "My actions" }, { name = "What happened to me?" } } }

        return ns.LogFilter, Blizzard_CombatLog_Filters, { enabled = true }, ns
    end

    -- Save, then the next load: Blizzard's code runs the picked filter.
    local function Save(LogFilter, db)
        LogFilter.Save(db)
        local saved = Blizzard_CombatLog_Filters
        Blizzard_CombatLog_CurrentSettings = saved.filters[saved.currentFilter]
    end

    do
        local LogFilter, saved, db = Rig(2)
        Check("logfilter: not live on Blizzard's filter", LogFilter.IsLive() == false)
        Save(LogFilter, db)
        local ours = saved.filters[3]
        Check("logfilter: Save adds one filter, picks it and keeps the old pick",
            #saved.filters == 3 and saved.currentFilter == 3 and db.logFilter.name == "What happened to me?"
            and db.logFilter.index == 2 and saved.filters[1].name == "My actions")
        Check("logfilter: live once it is the pick", LogFilter.IsLive() == true)
        Blizzard_CombatLog_CurrentSettings = { settings = ours.settings, colors = ours.colors, filters = {}, isTemp = true }
        Check("logfilter: not live while a unit's menu runs a changed copy of it", LogFilter.IsLive() == false)
        Blizzard_CombatLog_CurrentSettings = ours
        Check("logfilter: lines are coloured by event, without highlight or history",
            ours.settings.lineColorPriority == 3 and ours.settings.lineHighlighting == false
            and ours.settings.showHistory == false and ours.settings.unitIcons == true)
        Check("logfilter: the source is you and your pet, the target anyone, a killing blow prints no line",
            ours.filters[1].sourceFlags[MINE] and ours.filters[1].sourceFlags[PET] and ours.filters[1].destFlags == nil
            and next(ours.filters[2].destFlags) == nil and ours.filters[1].eventList.PARTY_KILL == nil)
        Check("logfilter: Blizzard's template is left as it was",
            DEFAULT_COMBATLOG_FILTER_TEMPLATE.settings.lineColorPriority == 1
            and next(DEFAULT_COMBATLOG_FILTER_TEMPLATE.colors.eventColoring) == nil)

        Save(LogFilter, db)
        Check("logfilter: a second Save changes nothing",
            #saved.filters == 3 and saved.filters[3] == ours and db.logFilter.index == 2)

        -- every coloured event reads back as its kind, also when the game rounds the shade
        local want = { SPELL_DAMAGE = "direct", SPELL_PERIODIC_DAMAGE = "tick", SWING_DAMAGE = "melee",
            RANGE_DAMAGE = "ranged", DAMAGE_SHIELD = "shield", SPELL_HEAL = "heal", SPELL_PERIODIC_HEAL = "hot",
            SPELL_MISSED_ABSORB = "direct", SPELL_PERIODIC_MISSED_ABSORB = "tick", SWING_MISSED = "melee",
            RANGE_MISSED = "ranged", SPELL_LEECH = "direct", SPELL_PERIODIC_LEECH = "tick" }
        local wrong = {}
        for event, kind in pairs(want) do
            local color = ours.colors.eventColoring[event]
            local got, missed = LogFilter.Kind(color.r + 0.004, color.g - 0.004, color.b)
            if got ~= kind or missed ~= (event:find("MISSED") ~= nil) then wrong[#wrong + 1] = event end
        end
        Check("logfilter: each event's colour reads back as its kind (" .. table.concat(wrong, ",") .. ")", #wrong == 0)
        local function Shade(event)
            local color = ours.colors.eventColoring[event]

            return select(3, LogFilter.Kind(color.r, color.g, color.b))
        end
        Check("logfilter: a drain has a shade of its own, every other hit its kind's",
            Shade("SPELL_LEECH") == "leech" and Shade("SPELL_PERIODIC_LEECH") == "leechtick"
            and Shade("SPELL_DAMAGE") == "direct" and Shade("SPELL_PERIODIC_DAMAGE") == "tick")
        Check("logfilter: white, Blizzard's grey and a secret shade have no kind",
            LogFilter.Kind(1, 1, 1) == nil and LogFilter.Kind(0.7, 0.7, 0.7) == nil
            and LogFilter.Kind(T.Secret(1), 0.9, 0.4) == nil and LogFilter.Kind(nil, nil, nil) == nil)

        -- the shades are far enough apart that a rounded one can't pass for another
        local shades, near = {}, false
        for _, color in pairs(ours.colors.eventColoring) do shades[color.r .. "/" .. color.g .. "/" .. color.b] = color end
        for keyA, a in pairs(shades) do
            for keyB, b in pairs(shades) do
                local gap = math.max(math.abs(a.r - b.r), math.abs(a.g - b.g), math.abs(a.b - b.b))
                if keyA ~= keyB and gap < 0.05 then near = true end
            end
        end
        Check("logfilter: no two shades are close", not near)
    end

    do
        local LogFilter, saved, db = Rig(2)
        Save(LogFilter, db)
        LogFilter.IsLive()
        saved.filters[3].filters[1].eventList.SPELL_AURA_APPLIED = true
        LogFilter.Recheck()
        Check("logfilter: a filter the player changed is not live", LogFilter.IsLive() == false)
        Save(LogFilter, db)
        Check("logfilter: Save repairs it in its place and keeps the older pick",
            #saved.filters == 3 and LogFilter.IsLive() == true and db.logFilter.index == 2)
        saved.currentFilter = 1
        Check("logfilter: not live while the player picked another", LogFilter.IsLive() == false)
        Save(LogFilter, db)
        Check("logfilter: Save picks ours again and keeps the newer pick",
            saved.currentFilter == 3 and db.logFilter.name == "My actions")
    end

    do
        -- a filter saved before the drains had their own colours
        local LogFilter, saved, db = Rig(2)
        Save(LogFilter, db)
        local coloring = saved.filters[3].colors.eventColoring
        local new = coloring.SPELL_LEECH
        coloring.SPELL_LEECH, coloring.SPELL_PERIODIC_LEECH = Copy(coloring.SPELL_DAMAGE), Copy(coloring.SPELL_PERIODIC_DAMAGE)
        LogFilter.Recheck()
        Check("logfilter: the version before's filter stays live, without a /reload", LogFilter.IsLive() == true)
        Save(LogFilter, db)
        local color = saved.filters[3].colors.eventColoring.SPELL_LEECH
        Check("logfilter: and Save gives it the new colours", LogFilter.IsLive() == true and #saved.filters == 3
            and color.r == new.r and color.g == new.g and color.b == new.b)
        saved.filters[3].colors.eventColoring.SPELL_LEECH = Copy(coloring.SPELL_PERIODIC_DAMAGE)
        LogFilter.Recheck()
        Check("logfilter: any other colour for a drain is a change by the player", LogFilter.IsLive() == false)
    end

    do
        local LogFilter, saved, db = Rig(2)
        Save(LogFilter, db)
        saved.filters[4] = { name = "Mine too" }
        db.enabled = false
        Save(LogFilter, db)
        Check("logfilter: off takes ours out and restores the old pick",
            #saved.filters == 3 and saved.filters[3].name == "Mine too" and saved.currentFilter == 2
            and db.logFilter == nil)
        Save(LogFilter, db)
        Check("logfilter: off again changes nothing", #saved.filters == 3 and saved.currentFilter == 2)

        LogFilter, saved, db = Rig(2)
        Save(LogFilter, db)
        table.insert(saved.filters, { name = "Later" })
        saved.currentFilter, db.enabled = 4, false
        Save(LogFilter, db)
        Check("logfilter: off keeps a pick the player made since, at its new place",
            saved.currentFilter == 3 and saved.filters[3].name == "Later")

        local ns
        LogFilter, saved, db, ns = Rig(2)
        Save(LogFilter, db)
        ns.NoteAmount(false)
        Save(LogFilter, db)
        Check("logfilter: a client that shows amounts gets the old pick back", #saved.filters == 2 and saved.currentFilter == 2)
    end

    do
        local LogFilter, saved, db = Rig(2)
        DEFAULT_COMBATLOG_FILTER_TEMPLATE = nil
        Save(LogFilter, db)
        Check("logfilter: without Blizzard's template nothing is written",
            #saved.filters == 2 and saved.currentFilter == 2 and db.logFilter == nil)
        Blizzard_CombatLog_Filters = nil
        Check("logfilter: no Combat Log addon, no error", pcall(LogFilter.Save, db) and LogFilter.IsLive() == false)
    end

    for _, name in ipairs(GLOBALS) do _G[name] = nil end
    T.CombatLogClear()
end
