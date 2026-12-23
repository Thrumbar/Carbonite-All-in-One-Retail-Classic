-- Run offline with Lua 5.1 from Interface/AddOns after applying the patch.
-- lua Carbonite.Quests/Tests/UnitTooltip.lua
-- This file is deliberately absent from the addon manifests.
--
-- In-game check in Darkshore with quest 2138 active and tooltips enabled
-- 1. After /reload, alternate ordinary and rabid bears out of combat.
-- 2. Only the rabid bear should show this quest, once, at the watch count.
-- 3. Kill one rabid bear and re-hover each type. Check the new count.
-- 4. Record build, interface, screenshots and any Lua errors. Verify an
--    unrelated item tooltip still displays its quest. Other quests may
--    legitimately appear on the ordinary bear.

local function loadAddonFile(path)
    assert(loadfile(path))()
end

-- Mock only the client and initialization needed by the tooltip code.
local secret = {}
local combat, guid, mouseoverName
function canaccessvalue(value) return value ~= secret end
function issecretvalue(value) return value == secret end
function InCombatLockdown() return combat end
function UnitGUID(token) assert(token == "mouseover") return guid end
function UnitName(token) assert(token == "mouseover") return mouseoverName end
function LibStub()
    return { GetLocale = function()
        return setmetatable({}, { __index = function(_, key) return key end })
    end }
end
function strsplit(delimiter, text)
    local pieces, pos = {}, 1
    while true do
        local nextPos = string.find(text, delimiter, pos, true)
        if not nextPos then
            pieces[#pieces + 1] = string.sub(text, pos)
            return unpack(pieces)
        end
        pieces[#pieces + 1] = string.sub(text, pos, nextPos - 1)
        pos = nextPos + 1
    end
end

CarboniteQuest, bit = {}, {}
Nx = {
    QInit = true, TXTBLUE = "|cff3399ff",
    qdb = { profile = { Quest = { AddTooltip = true } } },
    Quest = {
        TTIgnore = {}, TTChange = { ["Bloodberry Bush"] = "Bloodberries" },
        GetCachedDifficultyColorStr = function() return "|cffffff00" end,
        PerColors = setmetatable({}, { __index = function() return "|cffaaaa00" end }),
    },
}
loadAddonFile("Carbonite/Util/NxSplit.lua")
loadAddonFile("Carbonite.Quests/Detection.lua")
loadAddonFile("Carbonite.Quests/Tooltips.lua")

local function newTip(name, token, title)
    local tip = { lines = {} }
    function tip:GetUnit() return name, token end
    function tip:NumLines() return #self.lines end
    function tip:Show() self.shown = true end
    function tip:Hide() self.shown = false end
    function tip:SetOwner() end
    function tip:ClearLines() self.lines = {} end
    function tip:AddLine(text)
        local index = #self.lines + 1
        self.lines[index] = text
        self["TextLeft" .. index] = {
            GetText = function() return self.lines[index] end,
            SetText = function(_, value) self.lines[index] = value end,
        }
    end
    if title then tip:AddLine(title) end
    return tip
end

local title = "Cleansing of the Infected"
local progress = "11/20 Rabid Thistle Bear slain"
local normal, rabid = "Thistle Bear", "Rabid Thistle Bear"
local cur = {
    QId = 2138, Title = title, Level = 16, LBCnt = 1, [1] = progress,
    ObjText = "Slay 20 Rabid Thistle Bears.", DescText = "Look for Rabid Thistle Bears.",
}
local quest = Nx.Quest
quest.CurQ = { cur }

local function hover(name, id, token, firstLine)
    guid = id and ("Creature-0-1-1-1-" .. id .. "-0000000001") or nil
    mouseoverName = name
    GameTooltip = newTip(name, token, firstLine or name)
    GameTooltip:AddLine("Level 12")
    GameTooltip:AddLine("Beast")
    quest:TooltipProcess()
    return GameTooltip
end

local total, failed = 0, 0
local function check(label, valid)
    total = total + 1
    if not valid then
        failed = failed + 1
        print("FAIL " .. label)
    end
end
local function contains(tip, text)
    for _, line in ipairs(tip.lines) do
        if type(line) == "string" and line:find(text, 1, true) then return true end
    end
    return false
end
local function hasProgress(tip, expected)
    return tip:NumLines() == 5 and contains(tip, title) and contains(tip, expected)
end

-- Load each real NPC index. Exercise identical live quest snapshots across
-- data sets, independent of whether that quest is offered by a given client.
for _, flavor in ipairs({"classic", "camelot", "tbc", "wrath", "cata", "mop", "retail"}) do
    Nx.Units2Quests = {}
    loadAddonFile("Carbonite.Quests/Data/" .. flavor .. "/Units2Quests.lua")
    Nx.Units2Quests:Load()
    local tip = hover(normal, 2163, "mouseover")
    check(flavor .. " ordinary bear has no added lines", tip:NumLines() == 3)
    tip = hover(rabid, 2164, "mouseover")
    check(flavor .. " rabid bear shows current progress once", hasProgress(tip, progress))
    quest:TooltipProcess()
    check(flavor .. " repeated scan does not duplicate lines", tip:NumLines() == 5)
    tip = hover("Grizzled Thistle Bear", 2165, "mouseover")
    check(flavor .. " grizzled bear is unrelated", tip:NumLines() == 3)
end

-- Classic's item-drop link is intentional. It must not pull in the
-- unrelated kill quest on an ordinary bear or hide other valid links.
Nx.Units2Quests = {}
loadAddonFile("Carbonite.Quests/Data/classic/Units2Quests.lua")
Nx.Units2Quests:Load()
quest.CurQ[2] = {
    QId = 418, Level = 11, Title = "Thelsamar Blood Sausages", LBCnt = 2,
    [1] = "0/3 Boar Intestines", [2] = "1/3 Bear Meat", ObjText = "", DescText = "",
}
local tip = hover(normal, 2163, "mouseover")
check("ordinary bear retains its item drop", contains(tip, "1/3 Bear Meat") and not contains(tip, title))
tip = hover(rabid, 2164, "mouseover")
check("rabid bear has both valid links", contains(tip, "1/3 Bear Meat") and contains(tip, progress))
quest.CurQ[2] = nil
cur[1] = "12/20 Rabid Thistle Bear slain"
check("progress update", hasProgress(hover(rabid, 2164, "mouseover"), cur[1]))
cur[1] = progress
check("no quest on name-only ordinary bear", hover(normal, nil, nil):NumLines() == 3)
check("no quest with missing GUID", hover(normal, nil, "mouseover"):NumLines() == 3)
check("no quest with restricted token", hover(normal, nil, secret):NumLines() == 3)
check("ID match with restricted heading", hasProgress(hover(rabid, 2164, "mouseover", secret), progress))
check("ID match with localized text", hasProgress(hover("Ours malade", 2164, "mouseover"), progress))
GameTooltip = newTip(nil, nil, normal)
mouseoverName, guid = normal, "Creature-0-1-1-1-2163-0000000001"
quest:TooltipProcess()
check("matching mouseover when token is absent", GameTooltip:NumLines() == 1)
mouseoverName, guid = nil, nil
GameTooltip = newTip(nil, nil, normal)
quest:TooltipProcess(true)
check("early mouseover event", GameTooltip:NumLines() == 1)
guid = secret
GameTooltip = newTip(normal, "mouseover", normal)
quest:TooltipProcess()
check("unreadable GUID", GameTooltip:NumLines() == 1)

-- Simulate the deferred NPC table load and quests without a mapping.
local index = Nx.Units2Quests
Nx.Units2Quests = nil
check("index missing during startup", hover(normal, 2163, "mouseover"):NumLines() == 3)
Nx.Units2Quests = {}
check("unindexed suffix rejected", hover(normal, 2163, "mouseover"):NumLines() == 3)
check("unindexed prefix rejected", hover("Rabid Thistle", 998, "mouseover"):NumLines() == 3)
check("unindexed exact count-first label", hasProgress(hover(rabid, 2164, "mouseover"), progress))
cur[1] = "Rabid Thistle Bear slain: 11/20"
tip = hover(rabid, nil, "mouseover")
check("unindexed exact count-last label", contains(tip, "Rabid Thistle Bear slain") and contains(tip, "11/20"))
check("unindexed count-last suffix rejected", hover(normal, nil, "mouseover"):NumLines() == 3)
cur[1], cur[2], cur.LBCnt = progress, "1/4 Thistle Bear", 2
tip = hover(normal, nil, "mouseover")
check("one exact row among overlapping names", hasProgress(tip, "1/4 Thistle Bear") and not contains(tip, progress))
cur[1], cur[2], cur.LBCnt = "3/5 Wolf (Alpha) slain", nil, 1
check("literal punctuation", hasProgress(hover("Wolf (Alpha)", nil, "mouseover"), cur[1]))
cur[1] = secret
check("unreadable objective", hover(normal, nil, "mouseover"):NumLines() == 3)
cur[1] = "Unrelated"
check("quest prose alone is insufficient", hover(normal, nil, "mouseover"):NumLines() == 3)
cur[1] = progress
Nx.Units2Quests = index
cur[1] = secret
tip = hover(rabid, 2164, "mouseover")
check("mapped restricted row", tip:NumLines() == 4 and contains(tip, title))
cur[1] = progress
GameTooltip = newTip(rabid, "mouseover", rabid)
GameTooltip:AddLine(title)
GameTooltip:AddLine(" - " .. progress)
quest:TooltipProcess()
check("native quest block retained once", GameTooltip:NumLines() == 4
    and contains(GameTooltip, "16 " .. title) and GameTooltip.lines[3] == " - " .. progress)
quest:TooltipProcess()
check("native quest block is not duplicated", GameTooltip:NumLines() == 4)

-- Preserve other tooltip sources and the combat and settings gates.
mouseoverName = nil
GameTooltip = newTip(nil, nil, "Thistle Bears")
quest:TooltipProcess()
check("non-unit prose still matches", contains(GameTooltip, title))
cur[1] = "3/5 Bloodberries collected"
GameTooltip = newTip(nil, nil, "Bloodberry Bush")
quest:TooltipProcess()
check("object alias", contains(GameTooltip, cur[1]))
cur[1] = "Bear Meat: 1/3"
GameTooltip = newTip(nil, nil, "Bear Meat")
quest:TooltipProcess()
check("item objective", contains(GameTooltip, "1/3") and contains(GameTooltip, title))
cur[1] = progress
combat = true
check("combat skip", hover(rabid, 2164, "mouseover"):NumLines() == 3)
combat = false
Nx.qdb.profile.Quest.AddTooltip = false
check("disabled preference", hover(rabid, 2164, "mouseover"):NumLines() == 3)
Nx.qdb.profile.Quest.AddTooltip = true
Nx.isRetail = true
NxQuestTooltipText = newTip()
tip = hover(rabid, 2164, "mouseover")
check("private retail output", tip:NumLines() == 3 and contains(NxQuestTooltipText, progress) and NxQuestTooltipText.shown)
tip = hover(normal, 2163, "mouseover")
check("private retail output cleared", not NxQuestTooltipText.shown and NxQuestTooltipText:NumLines() == 0)
Nx.isRetail = false
quest.CurQ = {}
check("quest removed", hover(rabid, 2164, "mouseover"):NumLines() == 3)
quest.CurQ = { cur }

-- Reload just the tooltip module to exercise another client locale.
QUEST_MONSTERS_KILLED = "%s erlegt: %d/%d"
loadAddonFile("Carbonite.Quests/Tooltips.lua")
cur[1] = "11/20 Tollwütiger Distelbär erlegt"
check("localized full target", hasProgress(hover("Tollwütiger Distelbär", nil, "mouseover"), cur[1]))
check("localized partial target", hover("Distelbär", nil, "mouseover"):NumLines() == 3)

QUEST_MONSTERS_KILLED = "%d/%d %s"
loadAddonFile("Carbonite.Quests/Tooltips.lua")
cur[1] = progress
check("unsupported client format is safe", hasProgress(hover(rabid, nil, "mouseover"), progress))

print(string.format("%d/%d tooltip checks passed", total - failed, total))
assert(failed == 0, "tooltip regressions detected")
