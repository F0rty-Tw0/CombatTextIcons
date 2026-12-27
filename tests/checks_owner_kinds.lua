-- Checks that Owner pairs the lines of our own Combat Log filter with the hits by the kind their colour tells (Owner.lua,
-- LogFilter.lua). Called by tests/checks.lua with the same T table.

return function(T)
    local Check = T.Check
    local Rig, SWP, P = dofile(T.Root .. "/tests/owner_rig.lua")(T)

    -- A grouped Rig with the real Owner. rig.routed lists the hits Owner released as yours; rig.Line(t, kind, missed) is a
    -- line of that kind (opts.other: another filter is picked, so a line has no kind); rig.Settle(t) ends the frame.
    local function Kinds(opts)
        opts = opts or {}
        local rig = Rig({ realOwner = true })
        local ns = rig.ns
        rig.routed = {}
        ns.LogFilter.IsLive = function() return not opts.other end
        ns.LogFilter.Kind = function(kind, missed) return kind, missed, kind end
        ns.HitRoute.Route = function(hit) rig.routed[#rig.routed + 1] = hit end

        function rig.Line(t, kind, missed)
            rig.S.now = t
            ns.Owner.Line(0, t, kind, missed)
        end

        function rig.Settle(t)
            rig.S.now = t
            ns.Owner.Flush(t)
        end

        return rig
    end

    -- The kinds of a released hit, sorted and joined by "+", or "none".
    local function Show(hit)
        if not hit or not hit.kinds then return "none" end
        local names = {}
        for kind in pairs(hit.kinds) do names[#names + 1] = kind end
        table.sort(names)

        return table.concat(names, "+")
    end

    local SECRET = T.Secret(31)

    do
        local rig = Kinds()
        rig.Hit(100, "nameplate1", SECRET)
        rig.Line(100, "tick", false)
        rig.Settle(100.1)
        Check("kinds: a hit carries the kind of the line that owns it", #rig.routed == 1 and Show(rig.routed[1]) == "tick")

        rig = Kinds()
        rig.Hit(100, "nameplate1", SECRET)
        rig.Line(100, "heal", false)
        rig.Settle(100.1)
        Check("kinds: a heal's line owns no hit", #rig.routed == 0)

        rig = Kinds({ other = true })
        rig.Hit(100, "nameplate1", SECRET)
        rig.Line(100, "tick", false)
        rig.Settle(100.1)
        Check("kinds: under another filter a line owns the hit, with no kind",
            #rig.routed == 1 and rig.routed[1].kinds == nil)

        rig = Kinds()
        rig.Hit(100, "nameplate1", SECRET)
        rig.Line(100, nil, nil)
        rig.Settle(100.1)
        Check("kinds: a colour that is not our filter's owns nothing", #rig.routed == 0)
    end

    do
        local rig = Kinds()
        rig.Hit(100, "nameplate1", SECRET)
        rig.Line(100, "melee", true)
        rig.Settle(100.1)
        Check("kinds: a miss's line does not own a full hit", #rig.routed == 0)

        rig = Kinds()
        rig.Hit(100, "nameplate1", SECRET)
        rig.Hit(100, "nameplate2", SECRET, 32, "ABSORB")
        rig.Line(100, "direct", true)
        rig.Settle(100.1)
        Check("kinds: a miss's line owns the absorbed hit beside it",
            #rig.routed == 1 and rig.routed[1].unit == "nameplate2" and Show(rig.routed[1]) == "direct")
    end

    do
        local rig = Kinds()
        rig.Hit(100, "nameplate1", SECRET)
        rig.Hit(100, "nameplate1", SECRET)
        rig.Line(100, "tick", false)
        rig.Line(100, "direct", false)
        rig.Settle(100.1)
        Check("kinds: two lines on one stamp leave both hits both kinds",
            #rig.routed == 2 and Show(rig.routed[1]) == "direct+tick" and Show(rig.routed[2]) == "direct+tick")

        rig = Kinds()
        rig.Hit(100, "nameplate1", SECRET)
        rig.Line(100, "heal", false)
        rig.Line(100, "tick", false)
        rig.Settle(100.1)
        Check("kinds: a heal's line on the stamp adds no kind", #rig.routed == 1 and Show(rig.routed[1]) == "tick")

        rig = Kinds()
        rig.Hit(100, "nameplate1", SECRET)
        rig.Settle(100.02)
        rig.Line(100.03, "ranged", false)
        rig.Settle(100.1)
        Check("kinds: a line a frame late takes no hit: it could be a stranger's", #rig.routed == 0)
    end

    -- Releases one stamp: `events` in arrival order, "L" a direct line, "M" a swing's, "D" a dodged swing's, "h" a heal on
    -- a mate, "m" a dodge event on an enemy, else a hit { unit, school, target, flag }. Returns the units of the hits Owner released as yours, joined by " ".
    local function Release(events, own)
        local rig = Kinds()
        rig.ns.Locked.Schools = function() return own or {} end
        for _, event in ipairs(events) do
            if event == "L" then rig.Line(100, "direct", false)
            elseif event == "M" then rig.Line(100, "melee", false)
            elseif event == "D" then rig.Line(100, "melee", true)
            elseif event == "h" then rig.ns.Owner.Heal("party1", 100)
            elseif event == "m" then
                rig.S.now = 100
                rig.ns.Core.UNIT_COMBAT("nameplate4", "DODGE", "", 0, 1)
            else
                rig.S.target = event[3] and event[1] or nil
                rig.Hit(100, event[1], SECRET, event[2], event[4])
            end
        end
        rig.Settle(100.1)
        local units = {}
        for _, hit in ipairs(rig.routed) do units[#units + 1] = hit.unit:match("%d") end

        return table.concat(units, " ")
    end

    do
        local A, B, C = { "nameplate1", 32 }, { "nameplate2", 32 }, { "nameplate3", 32 }
        Check("owner ties: the hit right after the line is yours", Release({ "L", A, B }) == "1")
        Check("owner ties: the hit right before the line is yours", Release({ A, B, "L" }) == "2")
        Check("owner ties: a line between two like hits takes neither", Release({ A, "L", B }) == "")
        Check("owner ties: a heal between them counts as an arrival", Release({ A, "h", "L", B }) == "2")
        Check("owner ties: as many lines as hits own them all", Release({ A, "L", B, "L" }) == "1 2")
        Check("owner ties: two lines between three like hits take none", Release({ A, "L", B, "L", C }) == "")
        Check("owner ties: a school of yours doesn't settle it between two beside the line: yours may not be learned yet",
            Release({ A, "L", { "nameplate2", 2 } }, { [32] = true }) == "")
        Check("owner ties: a swing's line takes the physical hit beside it, not the one on your target",
            Release({ { "nameplate1", 32, true }, "M", { "nameplate2", 1 } }) == "2")
        Check("owner ties: a hit on your target is a stranger's when yours is beside the line",
            Release({ { "nameplate1", 32, true }, B, "L" }) == "2")
        Check("owner ties: a hit of a school of yours too",
            Release({ A, { "nameplate2", 4 }, "L" }, { [32] = true }) == "2")
        Check("owner ties: a swing's line takes the swing first, which leaves one hit beside the spell's line",
            Release({ A, B, "L", { "nameplate3", 1 }, "M" }) == "2 3")
        Check("owner ties: a swing's line takes no fire hit when a physical one is there",
            Release({ "M", { "nameplate1", 4 }, { "nameplate2", 1 } }) == "")
        local absorbed = { "nameplate1", 1, nil, "ABSORB" }
        Check("owner ties: a dodged swing's line doesn't make a stranger's absorbed hit yours",
            Release({ absorbed, "L", B, "D" }) == "" and Release({ absorbed, "h", "D" }) == "")
        Check("owner ties: an absorbed hit of yours is, with its line beside it", Release({ B, "L", absorbed, "D" }) == "2 1")
        Check("owner ties: of more hits than lines, none beside the line is yours", Release({ A, B, "h", "L" }) == "")
        for _, flag in ipairs({ "ABSORB", "BLOCK", "RESIST" }) do
            local hit = { "nameplate1", 1, nil, flag }
            Check("owner ties: a miss's line owns the hit beside it, but none in the frame of a dodge: " .. flag,
                Release({ hit, "D" }) == "1" and Release({ hit, "D", "m" }) == "" and Release({ "m", "D", hit }) == "")
        end
        Check("owner ties: a dodge takes nothing from a hit's line", Release({ A, "L", "m" }) == "1")
    end

    do
        -- a killing blow: its plate goes before the frame's end, and its line takes no stranger's hit
        local rig = Kinds()
        rig.Hit(100, "nameplate1", SECRET)
        rig.ns.Owner.PlateGone(rig.Plate("nameplate1"))
        rig.Line(100, "direct", false)
        rig.Hit(100, "nameplate2", SECRET)
        rig.Settle(100.1)
        Check("kinds: a killing blow's line stays with it, and it draws nothing", #rig.routed == 0)
    end

    -- What a released secret hit draws: `kinds` lists its line's kinds (nil: no kind), `class` is the player's. SW:P was
    -- cast at 100 and the hit lands `after` seconds later (default: on its first tick). Returns the texture and the rig.
    local function Draw(kinds, class, after, school)
        local rig = Rig()
        UnitClass = function() return "Name", class or "PRIEST" end
        rig.Cast(100, "nameplate1")
        local hit = rig.Snap(100 + (after or P), "nameplate1", SECRET, school or 32, true)
        if kinds then
            hit.kinds = {}
            for _, kind in ipairs(kinds) do hit.kinds[kind] = true end
        end
        rig.S.now = hit.now

        return rig.Route(hit), rig
    end

    do
        local swp = "tex:" .. SWP
        local unknown = Rig().ns.Meter.UNKNOWN_ICON
        Check("kinds: a tick's line on SW:P's tick draws SW:P", Draw({ "tick" }) == swp)
        Check("kinds: a hit with no kind there draws SW:P, as before", Draw(nil) == swp)
        Check("kinds: a direct hit on SW:P's tick is not SW:P's: '?'", Draw({ "direct" }) == unknown)
        Check("kinds: two kinds on the stamp leave the tick to SW:P", Draw({ "direct", "tick" }) == swp)

        local _, rig = Draw({ "direct" })
        rig.S.now = 100 + P + 0.02
        local late = rig.Snap(100 + P + 0.02, "nameplate1", SECRET, 32, true)
        late.kinds = { tick = true }
        Check("kinds: the direct hit left SW:P's slot to the tick after it", rig.Route(late) == swp)

        local texture, melee = Draw({ "melee" }, "WARRIOR", 1, 1)
        Check("kinds: a swing draws Auto Attack", texture == "tex:6603" and melee.LastRoute() == "  -> line 6603")
        Check("kinds: a wand class's shot draws Shoot, on SW:P's tick too", Draw({ "ranged" }) == "tex:5019")
        Check("kinds: a hunter's ranged hit is not named by its kind", Draw({ "ranged" }, "HUNTER", 1) == unknown)
        Check("kinds: a swing beside a direct hit is not named by its kind",
            Draw({ "melee", "direct" }, "WARRIOR", 1, 1) == unknown)
        UnitClass = nil
    end

    do
        -- a tick's line teaches no cast lock: two shots' worth of ticks at one delay after a cast leave no lock
        local rig = Rig()
        local ns, plate = rig.ns, rig.Plate("nameplate1")
        for index = 0, 1 do
            ns.Locked.NoteCast(585, 200 + 10 * index, plate)
            ns.Locked.Observe(plate, 2, 200.5 + 10 * index, { tick = true })
        end
        ns.Locked.NoteCast(585, 220, plate)
        Check("kinds: ticks teach no cast lock", ns.Locked.Observe(plate, 2, 220.5, { direct = true }) == nil)
        for index = 0, 1 do
            ns.Locked.NoteCast(585, 300 + 10 * index, plate)
            ns.Locked.Observe(plate, 2, 300.5 + 10 * index, { direct = true })
        end
        ns.Locked.NoteCast(585, 320, plate)
        Check("kinds: direct hits do, and a tick's line never fits it",
            ns.Locked.Observe(plate, 2, 320.5, { tick = true }) == nil
            and ns.Locked.Observe(plate, 2, 320.5, { direct = true }) == 585)
    end

    do
        -- SW:P cast 1.5 s before each Smite: Smite's hits fit both cast locks and must not count as SW:P's
        for name, interface in pairs({ retail = 120107, Forever = 16001 }) do
            local rig = Rig({ interface = interface })
            UnitClass = function() return "Name", "PRIEST" end
            local function Hit(t, school, kind)
                rig.S.now = t
                local hit = rig.Snap(t, "nameplate1", SECRET, school, true)
                hit.kinds = { [kind] = true }

                return rig.Route(hit)
            end
            local texture
            for index = 1, 8 do
                local at = 100 + 20 * index
                rig.Cast(at, "nameplate1", SWP)
                rig.Cast(at + 1.5, "nameplate1", 585)
                Hit(at + 1.52, 2, "direct")
                texture = Hit(at + P, 32, "tick")
            end
            Check("own school: SW:P keeps its ticks in a steady rotation with Smite: " .. name,
                texture == "tex:" .. SWP and rig.ns.Learn.Get(SWP) ~= nil)
            UnitClass = nil
        end
    end

    do
        -- a proc of another school that lands a fixed time after some Lightning Bolts is not the bolt's
        local BOLT, NATURE, PROC = 188196, 8, 106
        local rig = Rig({ interface = 120107, solo = true, off = true })
        local Locked, plate = rig.ns.Locked, rig.Plate("nameplate1")
        -- nine bolts that hit 0.5 s after the cast, the last two with the proc 0.1 s later
        for index = 1, 9 do
            local at = 400 + 10 * index
            Locked.NoteCast(BOLT, at, plate)
            Locked.Observe(plate, NATURE, at + 0.5)
            if index >= 8 then Locked.Observe(plate, PROC, at + 0.6) end
        end
        Locked.NoteCast(BOLT, 500, plate)
        Check("own school: a proc timed like Lightning Bolt's hits doesn't take its name",
            Locked.Observe(plate, PROC, 500.6) == nil)
        Check("own school: and the bolt keeps it", Locked.Observe(plate, NATURE, 500.62) == BOLT)
    end

    do
        -- our filter turns Owner on wherever amounts are secret, once five stamps with a line and a hit prove it works
        local DAMAGE = "floatingCombatTextCombatDamage_v2"
        local function Live(interface, group, raid)
            local ns = T.Boot(function(S) S.interface, S.group, S.cvars = interface, group, { [DAMAGE] = "1" } end)
            local log = T.CombatLogLive()
            IsInRaid = function() return raid == true end
            ns.LogFilter.IsLive = function() return true end
            ns.LogFilter.Kind = function(kind, missed) return kind, missed, kind end
            ns.Core.GROUP_ROSTER_UPDATE()

            return ns, T.State(), log
        end
        local function Line(ns, S, t)
            S.now = t
            ns.Core.COMBAT_LOG_MESSAGE("x", "direct", false, nil, 0)
        end
        local function Hit(ns, S, t, unit)
            S.now = t
            ns.Core.UNIT_COMBAT(unit or "nameplate1", "WOUND", "", SECRET, 1)
        end
        -- The frame's end: the timers queued for it run.
        local function EndFrame(S)
            local timers = S.timers
            S.timers = {}
            for _, timer in ipairs(timers) do
                if timer.delay == 0 then timer.fn() else S.timers[#S.timers + 1] = timer end
            end
        end
        local function Settle(ns, S, t)
            EndFrame(S)
            S.now = t
            ns.Owner.Flush(t)
            ns.Core.FlushMates(t)
        end
        -- Five stamps from `t` with a line and a hit, in both orders.
        local function Prove(ns, S, t)
            for index = 0, 4 do
                if index % 2 == 0 then Line(ns, S, t + index) Hit(ns, S, t + index)
                else Hit(ns, S, t + index) Line(ns, S, t + index) end
            end
            Settle(ns, S, t + 4.5)
        end

        local ns, S, log = Live(120107, true)
        Check("kinds: retail grouped, no line yet: Owner is off and Blizzard's numbers are on",
            ns.Owner.Active() == false and S.cvars[DAMAGE] == "1")
        for index = 1, 20 do Hit(ns, S, index) Line(ns, S, index + 0.2) end
        Check("kinds: lines that never share a stamp with a hit prove nothing",
            ns.Owner.IsActive() == false and S.cvars[DAMAGE] == "1")
        for index = 1, 4 do Hit(ns, S, 21 + index) Line(ns, S, 21 + index) Line(ns, S, 21 + index) end
        Check("kinds: four stamps with both are not enough", ns.Owner.IsActive() == false)
        Line(ns, S, 26) Hit(ns, S, 27) Line(ns, S, 27)
        Check("kinds: a line's stamp without a hit starts the proof over", ns.Owner.IsActive() == false)
        for index = 1, 3 do Hit(ns, S, 27 + index) Line(ns, S, 27 + index) end
        Check("kinds: four in a row since then are not enough either", ns.Owner.IsActive() == false)
        Hit(ns, S, 32) Line(ns, S, 32)
        Check("kinds: the fifth waits for its frame's end", ns.Owner.IsActive() == false)
        EndFrame(S)
        Check("kinds: the fifth turns Owner on and Blizzard's damage off",
            ns.Owner.IsActive() == true and S.cvars[DAMAGE] == "0")
        Check("kinds: that line waits for no hit", ns.Owner.Waiting() == false)
        ns.Core.PLAYER_ENTERING_WORLD()
        Check("kinds: a new zone starts unproven, with Blizzard's numbers back",
            ns.Owner.IsActive() == false and S.cvars[DAMAGE] == "1")

        Prove(ns, S, 40)
        log.on = false -- the Combat Log tab hid
        for index = 1, 3 do
            S.now = 50 + index
            ns.Core.UNIT_SPELLCAST_SUCCEEDED("player", "c", 585)
        end
        Check("kinds: a cast switches the lines back on", log.on == true)
        S.timers[#S.timers].fn() -- 2 s after the third cast without a line
        Check("kinds: lines that stop give the group Blizzard's numbers back",
            ns.Owner.IsActive() == false and S.cvars[DAMAGE] == "1")
        Prove(ns, S, 60)
        Check("kinds: and the next ones that prove it turn Owner on again",
            ns.Owner.IsActive() == true and S.cvars[DAMAGE] == "0")

        Settle(ns, S, 70)
        SlashCmdList.COMBATTEXTICONS("off")
        ns.Core.PLAYER_ENTERING_WORLD()
        Check("kinds: with the addon off a new zone leaves the lines off", log.on == false and S.cvars[DAMAGE] == "1")
        ns.Core.GROUP_ROSTER_UPDATE()
        Check("kinds: nor does a change of the group switch them on", log.on == false and S.cvars[DAMAGE] == "1")
        SlashCmdList.COMBATTEXTICONS("on")
        Prove(ns, S, 80)
        Hit(ns, S, 90)
        SlashCmdList.COMBATTEXTICONS("off")
        EndFrame(S)
        Check("kinds: nor does the end of the frame /cti off was typed in", log.on == false and S.cvars[DAMAGE] == "1")
        SlashCmdList.COMBATTEXTICONS("on")
        for name, Undo in pairs({ ["a new zone"] = function() ns.Core.PLAYER_ENTERING_WORLD() end,
            ["/cti off"] = function() SlashCmdList.COMBATTEXTICONS("off") end }) do
            ns, S = Live(120107, true)
            for index = 1, 5 do Hit(ns, S, 10 + index) Line(ns, S, 10 + index) end
            Undo()
            EndFrame(S)
            Check("kinds: in the frame of the fifth stamp it stops the proof: " .. name,
                ns.Owner.IsActive() == false and S.cvars[DAMAGE] == "1")
        end

        for name, grouped in pairs({ group = true, solo = false }) do
            local function Fresh()
                ns, S, log = Live(120107, grouped)
                local drawn = {}
                ns.Display.Plate = function(plate) drawn[#drawn + 1] = plate end
                Prove(ns, S, 10)
                for index = #drawn, 1, -1 do drawn[index] = nil end

                return drawn
            end
            -- a hit is shown when the addon drew it or Blizzard's numbers are on
            local function IsShown(drawn) return #drawn > 0 or S.cvars[DAMAGE] == "1" end

            local drawn = Fresh()
            UnitClass = function() return "Name", "PRIEST" end
            Hit(ns, S, 20) Line(ns, S, 20)
            Settle(ns, S, 20.2)
            Check("kinds: a hit with its line is drawn once: " .. name, #drawn == 1 and ns.Owner.IsActive() == true)
            UnitClass = nil

            drawn = Fresh()
            log.on = false
            Hit(ns, S, 20)
            Settle(ns, S, 20.2)
            Check("kinds: a hit after the Combat Log tab switched the lines off is shown: " .. name,
                ns.Owner.IsActive() == false and log.on == true and IsShown(drawn))

            drawn = Fresh()
            for index = 1, 5 do Line(ns, S, 20 + index) Hit(ns, S, 20.2 + index) Settle(ns, S, 20.4 + index) end
            for index = #drawn, 1, -1 do drawn[index] = nil end
            Hit(ns, S, 30)
            Settle(ns, S, 30.2)
            Check("kinds: five lines without a hit end the proof: " .. name, ns.Owner.IsActive() == false and IsShown(drawn))

            Fresh()
            for index = 1, 5 do Line(ns, S, 20 + index) Settle(ns, S, 20.4 + index) end
            Check("kinds: and Blizzard's numbers don't wait for the next hit to come back: " .. name,
                ns.Owner.IsActive() == false and (S.cvars[DAMAGE] == "1") == grouped)

            Fresh()
            for index = 1, 15 do
                Line(ns, S, 20 + index)
                if index % 3 == 0 then Hit(ns, S, 20 + index) end
                Settle(ns, S, 20.4 + index)
            end
            Check("kinds: a hit on every third line's stamp doesn't save the proof: " .. name, ns.Owner.IsActive() == false)

            Fresh()
            for index = 1, 60 do
                Line(ns, S, 20 + index)
                if index % 2 == 0 then Hit(ns, S, 20 + index) end
                Settle(ns, S, 20.4 + index)
            end
            Check("kinds: a hit on every second line's stamp doesn't either: " .. name, ns.Owner.IsActive() == false)

            Fresh()
            for index = 1, 200 do
                Line(ns, S, 20 + index)
                if index % 4 ~= 0 then Hit(ns, S, 20 + index) end
                Settle(ns, S, 20.4 + index)
            end
            Check("kinds: one line in four without a hit keeps it: " .. name, ns.Owner.IsActive() == true)

            Fresh()
            for index = 1, 210 do
                Line(ns, S, 20 + index)
                if index % 7 ~= 0 and index % 7 ~= 3 then Hit(ns, S, 20 + index) end
                Settle(ns, S, 20.4 + index)
            end
            Check("kinds: so do two in seven: " .. name, ns.Owner.IsActive() == true)

            -- a line between two like hits can't tell which is its own: that says nothing against the lines
            local function Tie(t)
                Hit(ns, S, t) Line(ns, S, t) Hit(ns, S, t, "nameplate2")
                Settle(ns, S, t + 0.4)
            end
            Fresh()
            for index = 1, 19 do Tie(20 + index) end
            Check("kinds: 19 tied lines keep the proof: " .. name, ns.Owner.IsActive() == true)
            for index = 1, 60 do
                local t = 40 + 2 * index
                if index % 2 == 0 then Hit(ns, S, t) Line(ns, S, t) else Line(ns, S, t) Hit(ns, S, t) end -- no known side
                Settle(ns, S, t + 0.4)
                Tie(t + 1)
            end
            Check("kinds: so do as many tied lines as paired ones: " .. name, ns.Owner.IsActive() == true)
            Tie(170)
            Check("kinds: twenty more than those end it: " .. name, ns.Owner.IsActive() == false)
            for index = 1, 10 do Prove(ns, S, 170 + 10 * index) end
            Check("kinds: for the rest of the fight: " .. name, ns.Owner.IsActive() == false)
            ns.Core.PLAYER_REGEN_DISABLED()
            Prove(ns, S, 300)
            Check("kinds: the next fight may prove it again: " .. name, ns.Owner.IsActive() == true)

            Fresh()
            for index = 1, 60 do
                local t = 20 + index
                if index % 2 == 0 then Hit(ns, S, t) Line(ns, S, t) else Line(ns, S, t) Hit(ns, S, t) end
                Settle(ns, S, t + 0.4)
            end
            for index = 1, 20 do Tie(90 + index) end
            Check("kinds: paired lines save nothing up for later tied ones: " .. name, ns.Owner.IsActive() == false)

            Fresh()
            for _ = 1, 40 do Hit(ns, S, 20) end
            for _ = 1, 30 do Line(ns, S, 20) end
            Settle(ns, S, 20.4)
            local ended = ns.Owner.IsActive() == false
            ns.Core.PLAYER_REGEN_DISABLED()
            Prove(ns, S, 30)
            for index = 1, 15 do Tie(40 + index) end
            Check("kinds: a new proof forgets the old tied lines: " .. name, ended and ns.Owner.IsActive() == true)

            -- a line whose hit can't be among those there is alone, not tied
            Fresh()
            for index = 1, 10 do Hit(ns, S, 20 + index) Line(ns, S, 20 + index) Line(ns, S, 20 + index) Settle(ns, S, 20.4 + index) end
            Check("kinds: a line whose stamp's hits are all owned is alone: " .. name, ns.Owner.IsActive() == false)
            Fresh()
            for index = 1, 8 do Hit(ns, S, 20 + index) Line(ns, S, 20 + index) Settle(ns, S, 20.4 + index) end
            for index = 1, 5 do Line(ns, S, 30 + index) Hit(ns, S, 30 + index) Hit(ns, S, 30 + index) Settle(ns, S, 30.4 + index) end
            Check("kinds: so is one with hits on the wrong side only: " .. name, ns.Owner.IsActive() == false)

            -- lines a frame late land on strangers' hits in a crowd: each lost proof makes the next one harder
            local function Lose(t)
                for index = 1, 5 do Line(ns, S, t + index) end
                Settle(ns, S, t + 5.4)
            end
            Fresh()
            Lose(20)
            Prove(ns, S, 30)
            local once = ns.Owner.IsActive()
            Prove(ns, S, 40)
            Check("kinds: a lost proof takes ten stamps the next time: " .. name, not once and ns.Owner.IsActive() == true)
            Fresh()
            for _ = 1, 15 do Line(ns, S, 20) end
            Settle(ns, S, 20.4)
            for part = 1, 2 do Prove(ns, S, 20 + 10 * part) end
            Check("kinds: fifteen lone lines in one frame lose it only once: " .. name, ns.Owner.IsActive() == true)
            Fresh()
            for index = 1, 19 do Tie(20 + index) end
            Hit(ns, S, 41) Line(ns, S, 41) Hit(ns, S, 41, "nameplate2")
            Lose(41)
            for part = 1, 9 do Prove(ns, S, 41 + 10 * part) end
            Check("kinds: lone lines after the last tie don't bring it back: " .. name, ns.Owner.IsActive() == false)
            Fresh()
            Lose(20)
            for part = 1, 2 do Prove(ns, S, 20 + 10 * part) end
            for index = 1, 4 do
                Lose(60 * index)
                for part = 1, 8 do Prove(ns, S, 60 * index + 5 + 5 * part) end
            end
            Lose(300)
            for part = 1, 7 do Prove(ns, S, 305 + 5 * part) end
            local early = ns.Owner.IsActive()
            Prove(ns, S, 345)
            Check("kinds: and never more than forty: " .. name, not early and ns.Owner.IsActive() == true)
            Lose(400)
            ns.Core.PLAYER_ENTERING_WORLD()
            Prove(ns, S, 410)
            Check("kinds: five are enough again in a new zone: " .. name, ns.Owner.IsActive() == true)

            UnitClass = function() return "Name", "PRIEST" end
            -- the fight ends, or the group changes, between two events of one frame: the frame still settles whole
            for _, event in ipairs({ "PLAYER_REGEN_ENABLED", "GROUP_ROSTER_UPDATE" }) do
                for order, steps in pairs({ ["line first"] = "sLeo", ["hit first"] = "oeLs" }) do
                    drawn = Fresh()
                    ns.Core.PLAYER_REGEN_DISABLED()
                    for step in steps:gmatch(".") do
                        if step == "L" then Line(ns, S, 20)
                        elseif step == "e" then ns.Core[event]()
                        else Hit(ns, S, 20, step == "o" and "nameplate1" or "nameplate2") end
                    end
                    Settle(ns, S, 20.2)
                    Check(string.format("kinds: %s inside a frame gives you no stranger's hit, %s: %s", event, order, name),
                        #drawn == 0 and ns.Owner.IsActive() == true)
                end
            end

            -- Owner goes off between a line and its hit: the frame settles whole first
            for event, Stop in pairs({ ["a new zone"] = function() ns.Core.PLAYER_ENTERING_WORLD() end,
                ["the lines switched off"] = function() log.on = false end }) do
                drawn = Fresh()
                Hit(ns, S, 20, "nameplate2") Line(ns, S, 20)
                Stop()
                Hit(ns, S, 20)
                Settle(ns, S, 20.2)
                Check(string.format("kinds: %s inside a frame gives you no stranger's hit: %s", event, name),
                    #drawn == 0 and ns.Owner.IsActive() == false and (S.cvars[DAMAGE] == "1") == grouped)
            end

            drawn = Fresh()
            ns.Core.PLAYER_REGEN_DISABLED()
            Hit(ns, S, 20)
            ns.Core.PLAYER_REGEN_ENABLED()
            local isOpen = ns.Ledger.Current() ~= nil
            Line(ns, S, 20)
            local lines = ns.Ledger.Current().lines
            Settle(ns, S, 20.2)
            Check("kinds: a killing blow's fight ends with its frame, and the blow is in its record: " .. name,
                isOpen and ns.Ledger.Current() == nil and lines.paired == 1 and #drawn == 1)

            drawn = Fresh()
            ns.Core.PLAYER_REGEN_DISABLED()
            Hit(ns, S, 20)
            ns.Core.PLAYER_REGEN_ENABLED()
            ns.Core.PLAYER_REGEN_DISABLED()
            local pulled = ns.Ledger.Current()
            Settle(ns, S, 20.2)
            Check("kinds: a pull in that frame starts a fight the old end doesn't close: " .. name,
                pulled ~= nil and ns.Ledger.Current() == pulled)

            -- your hit waits behind a stranger's when the lines lose their proof: Blizzard's numbers were off as it landed
            drawn = Fresh()
            for index = 1, 3 do Line(ns, S, 20 + index) Settle(ns, S, 20.4 + index) end
            Hit(ns, S, 30, "nameplate2")
            S.now = 30.01
            ns.Owner.Flush(30.01)
            Hit(ns, S, 30.02) Line(ns, S, 30.02)
            S.now = 30.03
            ns.Owner.Flush(30.03)
            local held = #drawn == 0 and ns.Owner.IsActive()
            for _ = 1, 4 do Line(ns, S, 30.03) end
            S.now = 30.04
            ns.Owner.Flush(30.04)
            ns.Core.FlushMates(30.04)
            Check("kinds: your hit that waited as the proof ended is still drawn: " .. name,
                held and ns.Owner.IsActive() == false and #drawn == 1)
            UnitClass = nil

            Fresh()
            for _ = 1, 9 do Line(ns, S, 20) end
            Settle(ns, S, 20.4)
            ns.Core.PLAYER_REGEN_DISABLED()
            Prove(ns, S, 30)
            Line(ns, S, 40)
            Settle(ns, S, 40.2)
            Check("kinds: a new proof forgets the old lines without a hit: " .. name, ns.Owner.IsActive() == true)

            -- two of your hits and their lines complete the proof, then a stranger's hit lands on the stamp
            ns, S = Live(120107, grouped)
            for index = 1, 4 do Hit(ns, S, 10 + index) Line(ns, S, 10 + index) end
            local owned = 0
            ns.HitRoute.Route = function() owned = owned + 1 end
            Hit(ns, S, 15) Hit(ns, S, 15) Line(ns, S, 15) Line(ns, S, 15) Hit(ns, S, 15, "nameplate2")
            Settle(ns, S, 15.2)
            Check("kinds: a line of the proof's last stamp takes no later hit: " .. name,
                owned == 0 and ns.Owner.IsActive() == true)

            drawn = Fresh()
            for index = 1, 2 do
                for cast = 1, 2 do
                    S.now = 20 + 10 * index + cast
                    ns.Core.UNIT_SPELLCAST_SUCCEEDED("player", "c", 585)
                end
                ns.Owner.Flush(nil) -- the fight's end
            end
            S.timers[#S.timers].fn()
            Check("kinds: casts without a line add up over short fights: " .. name, ns.Owner.IsActive() == false)

            drawn = Fresh()
            SlashCmdList.COMBATTEXTICONS("off")
            log.on = false
            SlashCmdList.COMBATTEXTICONS("on")
            Hit(ns, S, 40)
            Settle(ns, S, 40.2)
            Check("kinds: /cti off and on starts unproven and loses no hit: " .. name,
                ns.Owner.IsActive() == false and log.on == true and IsShown(drawn))
        end

        ns, S = Live(120107, true)
        S.now = 10
        ns.Core.UNIT_COMBAT("nameplate1", "MISS", "", 0, 1)
        Check("kinds: a miss's plain 0 leaves the amounts secret", ns.SecretAmounts() == true)
        ns.Core.PLAYER_REGEN_DISABLED()
        Prove(ns, S, 10)
        Hit(ns, S, 20) Line(ns, S, 20)
        Settle(ns, S, 20.2)
        local record = ns.Ledger.Current().lines
        Check("kinds: the fight's record counts the lines and their hits",
            record.arrived == 6 and record.ours == 6 and record.paired == 1 and record.state:find("filter=true", 1, true) ~= nil)
        Hit(ns, S, 21) Line(ns, S, 21) Hit(ns, S, 21, "nameplate2")
        Settle(ns, S, 21.2)
        Check("kinds: a line that could not tell counts as tied, not alone", record.tied == 1 and record.alone == nil)
        Check("kinds: the record holds the sides, and \"?\" where the client doesn't say if it keeps lines back",
            record.state:find("sides=? restricted=?", 1, true) ~= nil)
        C_CombatLog.IsCombatLogRestricted = function() return true end
        Check("kinds: and its answer where it does", ns.Owner.State():find("restricted=true", 1, true) ~= nil)
        C_CombatLog.IsCombatLogRestricted = function() return T.Secret(true) end
        Check("kinds: a secret answer is \"?\" too", ns.Owner.State():find("restricted=?", 1, true) ~= nil)

        for name, where in pairs({ raid = { 120107, true, true }, ["retail solo"] = { 120107, false },
            ["Forever solo"] = { 16001, false }, ["Forever raid"] = { 16001, true, true } }) do
            ns, S = Live(where[1], where[2], where[3])
            Prove(ns, S, 10)
            Check("kinds: our filter turns Owner on: " .. name, ns.Owner.IsActive() == true)
        end
        ns, S = Live(120107, true)
        ns.NoteAmount(false)
        Line(ns, S, 10)
        Check("kinds: Owner stays off while amounts are plain", ns.Owner.Active() == false)
        T.CombatLogClear()
    end

    do
        -- retail, solo, secret amounts: a Lava Burst DoT learned from another spell's nature ticks (shaman3's save)
        local LAVA_BURST, PERIOD, FIRE, NATURE = 51505, 1.65, 4, 8
        local function TickAfter(casts, school)
            local rig = Rig({ interface = 120107, solo = true, off = true, setup = function()
                CombatTextIconsCharDB.learned = { [LAVA_BURST] = { school = NATURE, kind = "dot", period = PERIOD, misses = 0 } }
            end })
            for index = 1, casts do
                rig.Cast(100 + 10 * index, "nameplate1", LAVA_BURST)
                rig.Hit(100.6 + 10 * index, "nameplate1", SECRET, school)
                rig.Hit(100 + PERIOD + 10 * index, "nameplate1", SECRET, NATURE) -- else its missing ticks end the DoT
            end
            rig.Cast(300, "nameplate1", LAVA_BURST)

            return rig.Hit(300 + PERIOD, "nameplate1", SECRET, NATURE), rig.ns.Learn.Get(LAVA_BURST)
        end
        local texture, entry = TickAfter(0)
        Check("wrong DoT: with no hit of its own the learned DoT still names its tick",
            texture == "tex:" .. LAVA_BURST and entry ~= nil)
        texture, entry = TickAfter(6, FIRE)
        Check("wrong DoT: casts that hit in fire end a DoT learned in nature",
            texture ~= "tex:" .. LAVA_BURST and texture ~= nil and entry == nil)
    end

    do
        -- the reload line: once, and only while our filter is not the pick
        local function Printed(live, enabled)
            local count, Print = 0, print
            local ns = T.Boot(function(S) S.interface = 120107 end)
            ns.LogFilter.IsLive = function() return live end
            CombatTextIconsDB.enabled = enabled
            print = function(text) if text:find("/reload once", 1, true) then count = count + 1 end end
            for _ = 1, 2 do
                ns.Core.PLAYER_ENTERING_WORLD()
                local timers = T.State().timers
                timers[#timers].fn()
            end
            print = Print

            return count
        end
        Check("kinds: the reload line prints once a session", Printed(false, true) == 1)
        Check("kinds: no reload line once the filter is live, or with the addon off",
            Printed(true, true) == 0 and Printed(false, false) == 0)
    end

    do
        -- a secret school, flag or amount beside a plain one raises nothing on the hit's way, held or not
        for name, active in pairs({ held = true, routed = false }) do
            local rig = Rig({ realOwner = true, off = not active, solo = true })
            local ok = pcall(function()
                rig.Hit(100, "nameplate1", 31)
                rig.S.now = 100
                rig.ns.Core.UNIT_COMBAT("nameplate1", "WOUND", T.Secret(""), SECRET, T.Secret(32))
                rig.ns.Owner.Line(0, 100)
                rig.ns.Owner.Flush(nil)
                rig.ns.Core.FlushMates(nil)
            end)
            Check("kinds: a hit with every field secret raises nothing: " .. name, ok)
        end
    end

    do
        -- Blizzard's own filter counts by its name in the game's language
        T.CombatLogLive()
        local fresh = T.Boot(function(S) S.interface, S.group = 16001, true end)
        Blizzard_CombatLog_Filters.filters[1].name = "Meine Aktionen"
        fresh.Owner.KeepLinesOn()
        local before = fresh.Owner.Active()
        QUICKBUTTON_NAME_MY_ACTIONS = "Meine Aktionen"
        Check("kinds: \"My actions\" is known by the game's own word for it", not before and fresh.Owner.Active() == true)
        fresh.Owner.LinesOff()
        Check("kinds: /cti off ends Owner under it too", fresh.Owner.Active() == false)
        QUICKBUTTON_NAME_MY_ACTIONS = nil
        T.CombatLogClear()
    end

    do
        -- logout writes the filter after Blizzard's numbers are back, so an error in it can't keep them off
        local rig = Kinds()
        local order = {}
        rig.ns.Core.RestoreBlizzard = function() order[#order + 1] = "restore" end
        rig.ns.LogFilter.Save = function(db) order[#order + 1] = db.enabled and "save" or "?" end
        rig.ns.Core.PLAYER_LOGOUT()
        Check("kinds: logout restores Blizzard's numbers, then saves the filter", table.concat(order, " ") == "restore save")
    end
end
