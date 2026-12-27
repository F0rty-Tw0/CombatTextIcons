-- Checks that Owner learns on which side of its line a hit of yours comes, and pairs by it (OwnerSides.lua, Owner.lua).
-- Called by tests/checks.lua with the same T table.

return function(T)
    local Check = T.Check
    local Rig = dofile(T.Root .. "/tests/owner_rig.lua")(T)
    local SECRET = T.Secret(31)
    local LINES = { L = "direct", T = "tick", D = "direct", H = "heal" }

    -- A grouped Owner on our own filter. rig.Stamp(steps) runs one frame and returns the plates of the hits it gave you,
    -- like "1 2": a digit is a hit on that plate, L a direct line, T a tick's, D a dodged cast's, h a heal on a mate, H a
    -- heal's line, M a line under Blizzard's filter. rig.told is what each hit line of that frame found.
    local function Sides()
        local rig = Rig({ realOwner = true })
        local ns, now, routed, isOurs = rig.ns, 100, {}, true
        ns.LogFilter.IsLive = function() return isOurs end
        ns.LogFilter.Kind = function(kind, missed) return kind, missed, kind end
        ns.HitRoute.Route = function(hit) routed[#routed + 1] = hit.unit:match("%d") end

        local OnPair = ns.Owner.OnPair
        ns.Owner.OnPair = function(outcome)
            rig.told[#rig.told + 1] = outcome
            OnPair(outcome)
        end

        -- `soon`: the next frame comes 0.02 s later, before a hit without a line is let go.
        function rig.Stamp(steps, times, soon)
            for _ = 1, times or 1 do
                now, routed, rig.told = now + 1, {}, {}
                for step in steps:gmatch(".") do
                    rig.S.now = now
                    if LINES[step] then ns.Owner.Line(0, now, LINES[step], step == "D")
                    elseif step == "h" then ns.Owner.Heal("party1", now)
                    elseif step == "M" then
                        isOurs = false
                        ns.Owner.Line(0, now)
                        isOurs = true
                    else rig.Hit(now, "nameplate" .. step, SECRET) end
                end
                rig.S.now = now + (soon and 0.02 or 0.1)
                ns.Owner.Flush(rig.S.now)
                if soon then now = now - 0.98 end
            end
            table.sort(routed)

            return table.concat(routed, " ")
        end

        return rig
    end

    -- What the last frame gives you after the frames before it: { steps, times }, ..., steps.
    local function After(...)
        local rig, frames = Sides(), { ... }
        for index = 1, #frames - 1 do rig.Stamp(frames[index][1], frames[index][2]) end

        return rig.Stamp(frames[#frames]), rig
    end

    Check("sides: seven hits before their line are not enough to choose between two", After({ "1L", 7 }, "1L2") == "")
    Check("sides: after eight the hit before the line is yours", After({ "1L", 8 }, "1L2") == "1")
    Check("sides: or the one after it, where yours come after", After({ "L1", 8 }, "1L2") == "2")
    Check("sides: 18 of 20 on one side leave it unknown", After({ "1L", 18 }, { "L1", 2 }, "1L2") == "")
    Check("sides: 19 of 20 don't", After({ "1L", 19 }, { "L1", 1 }, "1L2") == "1")
    Check("sides: one that no longer holds is unknown again", After({ "1L", 200 }, { "L1", 190 }, "1L2") == "")
    Check("sides: each colour has its own", After({ "1L", 8 }, { "T1", 8 }, "1L2") == "1"
        and After({ "1L", 8 }, { "T1", 8 }, "1T2") == "2")
    Check("sides: a line and a hit alone are a pair on the other side too", After({ "1L", 8 }, "L1") == "1")
    Check("sides: with two hits on the other side none is yours", After({ "1L", 8 }, "L12") == "")
    Check("sides: two casts in one frame own a hit each, not the stranger's", After({ "L1", 8 }, "3L1L2") == "1 2")
    Check("sides: the line with a known side chooses first", After({ "1L", 8 }, "1T2L3") == "1 2")
    Check("sides: one that found nothing there waits for no other hit", After({ "1L", 8 }, "L1T2") == "")
    Check("sides: a miss's line on the stamp teaches nothing", After({ "1LD", 8 }, "1L2") == "")
    Check("sides: nor does a second line that wants the hit", After({ "1LT", 8 }, "1L2") == "")
    Check("sides: your drain's own heal between its line and its hit is no hindrance",
        After({ "Lh1", 8 }, "Lh1") == "1" and After({ "1hL", 8 }, "1hL2") == "1")
    Check("sides: nor is that heal's own line, and the hit's side is learned beside it",
        After({ "L1", 8 }, "LhH1") == "1" and After({ "L1hH", 8 }, "1L2") == "2")
    Check("sides: nor is it beside a stranger's hit", After({ "L1", 8 }, "LhH12") == "1")
    Check("sides: five drains like that keep the sides", After({ "L1", 8 }, { "LhH12", 5 }, "1L2") == "2")
    Check("sides: another line between is: the hit is that one's", After({ "L1", 8 }, "1LT2") == "2")
    Check("sides: so is a miss's line", After({ "L1", 8 }, "LD12") == "")
    Check("sides: five lines without a hit forget them", After({ "1L", 60 }, { "L", 5 }, "1L2") == "")
    Check("sides: four don't", After({ "1L", 60 }, { "L", 4 }, "1L2") == "1")

    Check("sides: tied lines that end the proof don't", After({ "1L", 8 }, { "1T2", 20 }, "1L2") == "1")

    do
        local owned, rig = After({ "L1", 8 }, { "1T", 8 }, "L1T")
        Check("sides: two lines never share a hit", owned == "1" and table.concat(rig.told, " ") == "paired alone")
        rig.Stamp("2", 1, true)
        Check("sides: a tick's line takes no hit of the frame before", rig.Stamp("T") == "" and rig.told[1] == "alone")
        Check("sides: a line from before our filter was picked breaks nothing",
            rig.Stamp("M1") == "1" and rig.Stamp("1T") == "1")
        Check("sides: nor does one beside a line of ours that found its hit", After("L1M") == "1" and After("L1M2") == "1 2")
        rig = select(2, After("Lh")) -- a new rig takes over the client's stubs, so it comes last
        Check("sides: a hit's line beside a heal only is alone, not tied", rig.told[1] == "alone")
    end

    do
        local _, rig = After({ "Hh", 8 }, "")
        rig.ns.Owner.Heal("player", 500)
        rig.ns.Owner.Line(0, 500, "heal")
        rig.ns.Owner.Heal("player", 500)
        rig.ns.Owner.Flush(500.1)
        Check("sides: a heal's line learns its side as well",
            rig.ns.Owner.HealOwned(500, 1) == false and rig.ns.Owner.HealOwned(500, 2) == true)
    end

    do
        local _, rig = After({ "1L", 8 }, { "Hh", 8 }, "")
        local Owner = rig.ns.Owner
        rig.Hit(500, "nameplate1", SECRET)
        Owner.Line(0, 500, "heal")
        Owner.Line(0, 500, "direct")
        Owner.Heal("player", 500)
        Owner.Heal("player", 500)
        Owner.Flush(500.1)
        Check("sides: a hit's line between a heal's line and its heal is no hindrance",
            Owner.HealOwned(500, 1) == true and Owner.HealOwned(500, 2) == false)
    end

    Check("batches: the first frame sent apart says nothing beside its lines either", After("123LL") == "")
    Check("batches: until five the hit beside the line is yours", After({ "12LL", 4 }, "12L") == "2")
    Check("batches: then beside says nothing", After({ "12LL", 5 }, "12L") == "")
    Check("batches: as many lines as hits still own them all", After({ "12LL", 5 }, "12LL") == "1 2")
    Check("batches: a lone hit is still yours", After({ "12LL", 5 }, "1L") == "1")
    Check("batches: two lines and one hit are none", After({ "LL1", 5 }, "12L") == "2")
    Check("batches: a drain, its heal and their lines sent apart teach no side",
        After({ "1L", 4 }, { "1hLH", 4 }, "1L2") == "")
    Check("batches: lines before hits are one too", After({ "LL12", 5 }, "L12") == "")
    Check("batches: as many mixed frames keep the sides", After({ "12LL", 5 }, { "1L2L", 5 }, { "1L", 8 }, "1L2") == "1")
    Check("batches: a volley sent apart owns its hits though the side is known", After({ "1L", 8 }, "123LLL") == "1 2 3")
    Check("batches: they outlive the sides", After({ "12LL", 5 }, { "L", 5 }, "12L") == "")

    do
        local _, rig = After({ "1L", 8 }, { "T1", 8 }, "1")
        local State = rig.ns.OwnerSides.State
        Check("sides: the record names them", State() == "direct-,tick+")
        rig.Stamp("12LL", 9)
        Check("sides: or that the client batches", State() == "batched")
        Check("sides: or that none is known", Sides().ns.OwnerSides.State() == "?")
    end
end
