-- Carbonite.Quests | Tooltips
-- Quest tooltip generation + supporting helpers. Includes the
-- Synthesize block that builds curated Nx.Quests[id] data from
-- Blizzard\'s live API when the bundled DB lacks an entry, the
-- "show quest not in DB" diagnostic, the Troll Patrol special-case,
-- and the user-facing quest hover tooltip itself.

local L = LibStub('AceLocale-3.0'):GetLocale('Carbonite.Quest', true)

local Nx = _G.Nx
if not Nx then return end
Nx.Quest = Nx.Quest or {}

local SharedAPI = Nx.Compat and Nx.Compat.Api
local QuestAPI = SharedAPI and SharedAPI.Quest
local GetLiveLogInfo = Nx.Quest.GetLiveLogInfo

-- WoW globals aliased as locals.
local bit_band   = bit.band
local floor      = math.floor
local strfind    = strfind  or string.find
local strsub     = strsub   or string.sub
local strlower   = strlower or string.lower
local format     = format   or string.format
local gsub       = gsub     or string.gsub
local GetTime    = GetTime
local UnitGUID   = UnitGUID
local UnitName   = UnitName

-- Promoted from NxQuest.lua.
local GetCachedDifficultyColorStr = Nx.Quest.GetCachedDifficultyColorStr

-- Check accessibility before string operations or retaining tooltip data.
-- Classic clients do not expose these APIs and keep their existing behavior.
local canaccessvalue = _G.canaccessvalue
local issecretvalue = _G.issecretvalue
local function CanUseValue(value)
    if canaccessvalue and not canaccessvalue(value) then
        return false
    end
    return not (issecretvalue and issecretvalue(value))
end

-- Return a tooltip's left text region without assuming Blizzard's global
-- GameTooltip naming. Carbonite's private tooltip uses NxTooltipTextLeftN.
local function GetTooltipLeftLine (tooltip, index)
    if not tooltip then
        return nil
    end

    local line = tooltip["TextLeft" .. index]
    if not line and tooltip.GetName then
        local name = tooltip:GetName()
        if name then
            line = _G[name .. "TextLeft" .. index]
        end
    end
    return line
end

local function NormalizeTooltipLineCount (count)
    if count < 0 then
        return 0
    end
    return floor (count)
end

-- Tooltip counts can be secret on current Retail clients. Copy only an
-- accessible count into addon execution before using it as a loop bound.
local function GetSafeTooltipLineCount (tooltip)
    if not tooltip or not tooltip.NumLines then
        return 0
    end

    local ok, count = pcall (tooltip.NumLines, tooltip)
    if not ok then
        return 0
    end

    if not CanUseValue(count) or type(count) ~= "number" then
        return 0
    end
    return NormalizeTooltipLineCount(count)
end

-------------------------------------------------------------------------------
-- Synthesize Carbonite quest data from Blizzard's live API.
--
-- Carbonite ships a bundled quest DB (Nx.Quests[questID]) with curated
-- Start/End/Objective coordinates. On retail every patch adds quests
-- the bundled DB doesn't know about, and many quests have *chained*
-- objectives (the same questID's objectives change in place as the
-- player progresses — e.g. "talk to NPC A" → "talk to NPC B"). For
-- both cases we fall back to whatever C_QuestLog.GetQuestObjectives
-- returns right now, plus the POI x/y from C_QuestLog.GetQuestsOnMap.
--
-- Two patch flag bits live in Nx.Quests[-questID]:
--   bit 1 = End was synthesized
--   bit 2 = Objectives were synthesized
-- Once bit 2 is set we always re-sync from Blizzard so chain progress
-- updates land. For pristine bundled quests we only fill in missing
-- pieces — we don't overwrite curated coordinates with Blizzard's
-- coarser POI x/y.
-------------------------------------------------------------------------------

function Nx.Quest:RefineLivePoint (mapId, x, y)
    if not mapId or not x or not y or not Nx.Quest.RefineLiveMapId then
        return mapId, x, y
    end
    local wx, wy = Nx.Map:GetWorldPos (mapId, x, y)
    if not wx or not wy or (wx == 0 and wy == 0) then
        return mapId, x, y
    end
    local refined = Nx.Quest.RefineLiveMapId (mapId, wx, wy)
    if refined and refined ~= mapId then
        local zx, zy = Nx.Map:GetZonePos (refined, wx, wy)
        if zx and zy and not (zx == 0 and zy == 0) then
            return refined, zx, zy
        end
    end
    return mapId, x, y
end

function Nx.Quest:LivePointDistance (ourMap, ourX, ourY, mapId, x, y)
    ourMap = tonumber (ourMap)
    ourX, ourY = tonumber (ourX), tonumber (ourY)
    if not ourMap or not ourX or not ourY or not mapId or not x or not y then
        return math.huge
    end
    if ourMap == mapId then
        local dx, dy = ourX - x, ourY - y
        return math.sqrt (dx * dx + dy * dy)
    end
    local winfo = Nx.Map.MapWorldInfo
    local ours, live = winfo[ourMap], winfo[mapId]
    if not ours or not live or ours.Cont ~= live.Cont or not ours.Scale or ours.Scale == 0 then
        return math.huge
    end
    local wx1, wy1 = Nx.Map:GetWorldPos (ourMap, ourX, ourY)
    local wx2, wy2 = Nx.Map:GetWorldPos (mapId, x, y)
    if (wx1 == 0 and wy1 == 0) or (wx2 == 0 and wy2 == 0) then
        return math.huge
    end
    local dx = (wx1 - wx2) / ours.Scale
    local dy = (wy1 - wy2) / ours.Scale * 1.5
    return math.sqrt (dx * dx + dy * dy)
end

function Nx.Quest:PatchQuestFromBlizzard (qId)
    if not qId or qId <= 0 then return false end
    if not C_QuestLog or not C_QuestLog.GetQuestObjectives then return false end

    -- Note: a previous iteration of this function aliased renumbered
    -- retail quests onto same-named bundled IDs (e.g. retail 37444
    -- "Inoculation" → TBC 9303 "Inoculation"). That misroutes
    -- tracking — the bundled coords were Outland Hellfire, the
    -- retail remake is in a different zone. The right answer is to
    -- let the patch fall through to its Blizzard-API synthesis
    -- (GetQuestsOnMap / GetNextWaypoint coords) for unknown qIds;
    -- you lose the bundled area-rect detail but tracking lands at
    -- the actual live objective.

    local objectives = C_QuestLog.GetQuestObjectives (qId)
    local lbCnt = (objectives and #objectives) or 0

    local quest = Nx.Quests[qId] or {}
    local patch = Nx.Quests[-qId] or 0
    local touched = false

    -- Pull a sanitized title up front; used in both the header line
    -- and the Start/End entries so the goto-arrow / tooltip show
    -- something meaningful instead of "?". Pipe is the field
    -- separator so we strip it from the title.
    local title = (C_QuestLog.GetTitleForQuestID and C_QuestLog.GetTitleForQuestID (qId)) or "?"
    title = (title or "?"):gsub("|", "")
    if title == "" then title = "?" end

    -- Header line (name|faction|level|0|0|0). Synthesize if missing.
    if not quest["Quest"] then
        local fac = UnitFactionGroup ("player") == "Horde" and 1 or 2
        local level = 0
        local qi = QuestAPI and QuestAPI:GetLogIndexForQuestID (qId) or 0
        if qi > 0 then
            local info = GetLiveLogInfo and GetLiveLogInfo (qi)
            level = info and info.level or 0
        end
        quest["Quest"] = format ("[[%s|%s|%s|0|0|0]]", title, fac, level)
        touched = true
    end

    -- Try to source x/y from a map Blizzard knows the quest is on.
    local mapId, x, y
    local function tryMap (m)
        if mapId or not m then return end
        local mq = C_QuestLog.GetQuestsOnMap and C_QuestLog.GetQuestsOnMap (m)
        if not mq then return end
        for _, e in ipairs (mq) do
            if e.questID == qId and e.x and e.y then
                mapId, x, y = m, e.x * 100, e.y * 100
                return
            end
        end
    end
    if C_TaskQuest and C_TaskQuest.GetQuestZoneID then
        tryMap (C_TaskQuest.GetQuestZoneID (qId))
    end
    if Nx.Map and Nx.Map.GetCurrentMapId then
        tryMap (Nx.Map:GetCurrentMapId ())
    end
    mapId, x, y = self:RefineLivePoint (mapId, x, y)

    if lbCnt > 0 then
        -- For each Blizzard objective:
        --   * If our static DB has POIs for this slot already, *rename* them
        --     in place — replace the leading desc field with the live text
        --     so tooltips / watch list show the real objective text instead
        --     of "nil". Don't append a new POI; that would render a ghost
        --     icon next to the real ones.
        --   * If the slot is empty AND we never had any objective data at
        --     all (quest was missing from our DB entirely), write a single
        --     Blizzard-derived POI so the watch list still shows something.
        --   * If our DB had any objectives (even partial), preserve its
        --     structure — don't synthesize over curated data like quest
        --     10302's many-area-rect objective which would otherwise be
        --     reduced to a single type-32 point.
        local hadObjectives = quest["Objectives"] ~= nil
        if not quest["Objectives"] then
            quest["Objectives"] = {}
        end
        for i = 1, lbCnt do
            local objText = (objectives[i] and objectives[i].text) or "?"
            objText = (objText:gsub("|", ""))  -- strip pipes from desc
            local slot = quest["Objectives"][i]
            if not slot then
                if not hadObjectives then
                    local obj
                    if mapId and x and y then
                        obj = format ("%s|%s|32|%f|%f|6|6", objText, mapId, x, y)
                    else
                        -- No live coords (the usual case on TBC/Era, where
                        -- GetQuestObjectives answers but there is no POI
                        -- data). Borrow the quest's own End/Start position
                        -- rather than writing the zone-0 sentinel: that
                        -- sentinel shadowed perfectly good bundled coords,
                        -- because a synthesized Objectives table makes
                        -- TrackOnMap stop falling back to Start/End, and
                        -- zone 0 then resolves to no map at all.
                        local _, seMap, _, seX, seY =
                            self:UnpackSE (quest["End"] or quest["Start"])
                        if seMap and seMap ~= 0 and seX and seY then
                            obj = format ("%s|%s|32|%f|%f|6|6",
                                objText, seMap, seX, seY)
                        else
                            -- Last resort: text-only entry with sentinel
                            -- zone 0. The watch list shows it; the map
                            -- cannot pin it until coords arrive on a later
                            -- QUEST_POI_UPDATE.
                            obj = format ("%s|0|32|0|0|6|6", objText)
                        end
                    end
                    quest["Objectives"][i] = { obj }
                    touched = true
                end
                -- else: bundled quest had partial objectives; respect
                -- the curated DB and skip synthesizing.
            elseif #slot == 1 and type(slot[1]) == "string"
                    and slot[1]:match ("^[^|]*|0|32|0|0") and mapId and x and y then
                slot[1] = format ("%s|%s|32|%f|%f|6|6", objText, mapId, x, y)
                touched = true
            else
                for j, poi in ipairs (slot) do
                    if type(poi) == "string" then
                        local rest = poi:match("^[^|]*(|.*)$")
                        if rest then
                            local renamed = objText .. rest
                            if renamed ~= poi then
                                slot[j] = renamed
                                touched = true
                            end
                        end
                    end
                end
            end
        end
        patch = bit.bor (patch, 2)
    end

    -- Resolve End coords with this priority chain:
    --   1. Bundled End that's close to Blizzard's live POI → keep ours
    --      (curated coordinates, often more precise than POI).
    --   2. Bundled End that's far from Blizzard's POI → switch to live
    --      (DB is stale or quest content changed; Blizz is current).
    --   3. No bundled End but live POI available → synthesize from live.
    --   4. No bundled End and no live POI → leave alone; UpdateIcons
    --      falls back to quest["Start"] downstream.
    --
    -- Case 2 is also what catches "complete quest icon parking at the
    -- in-progress objective spot": when a quest goes Complete, Blizz's
    -- POI moves to the turn-in NPC; if our cached End is still at the
    -- kill zone we'll be far from POI and switch.
    --
    -- The whole chain is gated on the quest being complete: for an
    -- in-progress quest the live POI is the objective, and treating it
    -- as End moved the turn-in marker onto the last objective's spot
    -- (visible on Forever, where GetQuestsOnMap is live on a classic DB).
    local previouslyPatchedEnd = bit_band(patch, 1) ~= 0
    local liveOK = mapId and x and y

    -- While the quest is in progress the live POI marks the current
    -- objective, not the turn-in NPC. Only a complete quest's POI is
    -- the ender; otherwise it must not touch End at all.
    local isComplete = (C_QuestLog.IsComplete and C_QuestLog.IsComplete (qId))
        or (C_QuestLog.ReadyForTurnIn and C_QuestLog.ReadyForTurnIn (qId))
        or false

    if liveOK and isComplete then
        local _, ourMap, _, ourX, ourY = self:UnpackSE(quest["End"])
        local distance = self:LivePointDistance (ourMap, ourX, ourY, mapId, x, y)
        -- Threshold tuned for Carbonite's 0..100 zone-percent scale: 8
        -- units ~= 8% of map dimension, generous enough to keep
        -- bundled coords for most curated entries but tight enough to
        -- catch the start-vs-turn-in NPC mismatch case.
        local farFromLive = distance > 8

        if not quest["End"] then
            -- No End yet: take whatever Blizzard has.
            quest["End"] = format("%s|%s|32|%f|%f", title, mapId, x, y)
            patch = bit.bor(patch, 1)
            touched = true
        elseif previouslyPatchedEnd then
            -- We own this entry: refresh to current live coords so the
            -- complete-state turn-in POI propagates.
            quest["End"] = format("%s|%s|32|%f|%f", title, mapId, x, y)
            patch = bit.bor(patch, 1)
            touched = true
        elseif farFromLive then
            -- Bundled entry exists but is far from Blizzard's POI;
            -- bundled DB is stale. Switch to live and flag as patched
            -- so future refreshes follow Blizzard.
            quest["End"] = format("%s|%s|32|%f|%f", title, mapId, x, y)
            patch = bit.bor(patch, 1)
            touched = true
        end
    end

    if touched then
        Nx.Quests[qId] = quest
        Nx.Quests[-qId] = patch
    end
    return touched
end

-------------------------------------------------------------------------------
-- Show quest is not in DB
-------------------------------------------------------------------------------

function Nx.Quest:MsgNotInDB (typ)

    if typ == "O" then
        UIErrorsFrame:AddMessage (L["This objective is not in the database"], 1, 0, 0, 1)
    elseif typ == "Z" then
        UIErrorsFrame:AddMessage (L["This objective zone is not in the database"], 1, 0, 0, 1)
    else
        UIErrorsFrame:AddMessage (L["This quest is not in the database"], 1, 0, 0, 1)
    end
end

-------------------------------------------------------------------------------

-- Troll Patrol: The Alchemist's Apprentice quest

Nx.Quest.AlchemistsApprenticeData = {

    ["Abomination Guts"] = "3~4~3492~5283",
    ["Amberseed"] = "3~3~3496~5157",
    ["Ancient Ectoplasm"] = "3~2~3498~5157",
    ["Blight Crystal"] = "3~2~3488~5347",
    ["Chilled Serpent Mucus"] = "3~3~3509~5342",
    ["Crushed Basilisk Crystals"] = "4~2~3487~5339",
    ["Crystallized Hogsnot"] = "3~4~3494~5157",
    ["Frozen Spider Ichor"] = "3~2~3472~5309",
    ["Ghoul Drool"] = "4~     4~3490~5100",
    ["Hairy Herring Head"] = "Floor~Crate~3511~5127",
    ["Icecrown Bottled Water"] = "2~1~3499~5157",
    ["Knotroot"] = "4~1~3499~5152",
    ["Muddy Mire Maggots"] = "Floor~Sack~3485~5155",
    ["Pickled Eagle Egg"] = "2~2~3497~5157",
    ["Prismatic Mojo"] = "4~3~3491~5289",
    ["Pulverized Gargoyle Teeth"] = "2~4~3494~5157",
    ["Putrid Pirate Perspiration"] = "2~3~3496~5157",
    ["Raptor Claw"] = "3~2~3489~5283",
    ["Seasoned Slider Cider"] = "Floor~Barrel~3508~5317",
    ["Shrunken Dragon's Claw"] = "3~3~3489~5093",
    ["Speckled Guano"] = "2~3~3490~5093",
    ["Spiky Spider Egg"] = "3~4~3510~5095",
    ["Trollbane"] = "3~1~     3505~5095",
    ["Wasp's Wings"] = "3~1~3499~5157",
    ["Withered Batwing"] = "4~3~3496~5153",
}

function CarboniteQuest:OnChat_msg_raid_boss_whisper (event, arg1)

    if arg1 then

        if GetMinimapZoneText() == "Heb'Valok" then

            local self = Nx.Quest    -- Need?
--            Nx.prt ("%s, %s, %s", arg1, arg2 or "nil", arg3 or "nil")

            local name = gsub (arg1, "!", "")

            local data = self.AlchemistsApprenticeData[name]
            if data then
                local shelf, item, x, y = Nx.Split ("~", data)
                x = tonumber (x) * .01
                y = tonumber (y) * .01

                local s = format (L["%s on %s in %s"], name, shelf, item)

                if tonumber (shelf) then
                    s = format (L["%s, shelf %s, item %s"], name, shelf, item)
                end

                self.Map:SetTargetXY (4011, x, y, s)
            end
        end
    end
end

-------------------------------------------------------------------------------
-------------------------------------------------------------------------------
-- Quest tooltips
-------------------------------------------------------------------------------

local function GetQuestTooltipFrame()
    local tip = _G.NxQuestTooltipText
    if tip then
        return tip
    end

    tip = CreateFrame("GameTooltip", "NxQuestTooltipText", UIParent, "GameTooltipTemplate")
    tip:SetFrameStrata("TOOLTIP")
    tip:SetScript("OnUpdate", function(self)
        local source = self.NxSourceTooltip
        if not source then
            self:Hide()
            return
        end
        local shown = source:IsShown()
        if not CanUseValue(shown) or not shown then
            self:Hide()
            self.NxSourceTooltip = nil
        end
    end)
    _G.NxQuestTooltipText = tip
    return tip
end

local function PrepareQuestTooltipFrame(sourceTip)
    local tip = GetQuestTooltipFrame()
    tip:Hide()
    tip:ClearLines()
    -- Never own or anchor an addon frame to Blizzard's GameTooltip on Retail.
    -- The reverse anchor dependency taints its UIWidget layout state and makes
    -- GetNumPoints/GetSize return secret values during AreaPOI cleanup.
    tip:SetOwner(UIParent, "ANCHOR_CURSOR")
    tip.NxSourceTooltip = sourceTip
    return tip
end

function    Nx.Quest.TooltipHook()

    --Nx.prt ("TooltipHook")

    Nx.Quest:TooltipProcess()
end

function    Nx.Quest:TooltipProcess (forceMouseover, sourceTooltip)

    if InCombatLockdown() then
        return
    end

    local sourceTip = sourceTooltip or GameTooltip
    if not sourceTip then
        return
    end

    -- Blizzard's shared tooltip is read-only to Carbonite on Retail. Carbonite
    -- UI can pass Nx.TooltipText explicitly and safely render into that frame.
    local usePrivateTip = Nx.isRetail and sourceTip == GameTooltip
    local firstLine = GetTooltipLeftLine (sourceTip, 1)
    local tipStr = firstLine and firstLine:GetText()
    if not CanUseValue(tipStr) then
        Nx.TooltipLastDiffText = nil
        Nx.TooltipLastDiffNumLines = 0
        local outputTip = usePrivateTip and PrepareQuestTooltipFrame(sourceTip) or sourceTip
        local show = Nx.Quest:TooltipProcessUnitOnly(outputTip, sourceTip)
        if usePrivateTip then
            if show then
                outputTip:Show()
            else
                outputTip:Hide()
                outputTip.NxSourceTooltip = nil
            end
        elseif show then
            sourceTip:Show()
        end
        return
    end

    Nx.TooltipLastDiffText = tipStr
    local outputTip = usePrivateTip and PrepareQuestTooltipFrame(sourceTip) or sourceTip
    local show = Nx.Quest:TooltipProcess2(forceMouseover, tipStr, outputTip, sourceTip)

    if usePrivateTip then
        if show then
            outputTip:Show()
        else
            outputTip:Hide()
        end
    elseif show then
        sourceTip:Show()
    end

    Nx.TooltipLastDiffNumLines = GetSafeTooltipLineCount (sourceTip)
end

local function AddQuestHeading (tip, questStr, cur)
    local color = GetCachedDifficultyColorStr(cur.Level)
    tip:AddLine (format ("%s %s%d %s", questStr, color, cur.Level, cur.Title))
    return color
end

-- Keep unit identity separate from quest membership. A creature with
-- no active links must never enter the item and object prose search.
local function GetTooltipUnitQuests (source, tipStr)
    local name, unit
    if source.GetUnit then
        name, unit = source:GetUnit()
    end
    if not CanUseValue(unit) then
        return nil, true
    end

    -- A Classic mouseover may have a title but no unit token.
    -- Only use mouseover when its readable name agrees with this tooltip.
    if not unit and source == GameTooltip and tipStr and UnitName then
        local mouseoverName = UnitName("mouseover")
        if CanUseValue(mouseoverName) and mouseoverName == tipStr then
            unit = "mouseover"
        end
    end
    if not unit then
        return nil, not CanUseValue(name) or name ~= nil
    end

    local rawGuid = UnitGUID(unit)
    if not CanUseValue(rawGuid) or type(rawGuid) ~= "string" then
        return nil, true
    end
    local _, _, _, _, _, npcID = strsplit('-', rawGuid)
    local links = npcID and Nx.Units2Quests and Nx.Units2Quests[tonumber(npcID)]
    return links, true
end

function Nx.Quest:AddUnitQuestLines (tip, source, questStr, tipStr)
    local unitQuests, isUnit = GetTooltipUnitQuests (source, tipStr)
    if not unitQuests then
        return false, isUnit
    end

    local added = false
    for _, link in ipairs ({Nx.Split('|', unitQuests)}) do
        local questID, objectiveIndex = Nx.Split(',', link)
        local _, cur = self:FindCur (tonumber(questID))
        if cur then
            local color = AddQuestHeading(tip, questStr, cur)
            added = true
            local text = cur[tonumber(objectiveIndex)]
            if CanUseValue(text) and type(text) == "string" then
                local label, count = Nx.Split(':', text)
                if label and count then
                    tip:AddLine (format ("    |cffb0b0b0%s:%s%s", label, color, count))
                else
                    tip:AddLine (format ("    %s%s", color, text))
                end
            end
        end
    end
    return added, isUnit
end

function Nx.Quest:TooltipProcessUnitOnly (outputTip, sourceTip)
    if not Nx.QInit or not Nx.qdb.profile.Quest.AddTooltip then
        return
    end
    local questStr = format (L["|cffffffffQ%suest:"], Nx.TXTBLUE)
    return self:AddUnitQuestLines (outputTip or GameTooltip, sourceTip or GameTooltip, questStr)
end

local function ContainsTooltipText (text, name)
    return CanUseValue(text) and type(text) == "string" and strfind(text, name, 1, true)
end

-- Live quest text can place progress before or after the target.
local function WithoutObjectiveCount (text)
    text = gsub(text, "^%s*%d+%s*/%s*%d+%s+", "")
    text = gsub(text, "%s*:?%s*%d+%s*/%s*%d+%s*$", "")
    return text
end

-- Read the client's kill wording once. Use a sample count only to
-- separate the localized text around the name from the progress.
local function GetKillWording ()
    if type(QUEST_MONSTERS_KILLED) == "string" then
        local ok, sample = pcall(format, QUEST_MONSTERS_KILLED, "%s", 1, 2)
        if ok then
            local prefix, suffix = WithoutObjectiveCount(sample):match("^(.-)%%s(.*)$")
            if prefix then
                return prefix, suffix
            end
        end
    end
    return "", " slain"
end

local killPrefix, killSuffix = GetKillWording()

local function MatchesTooltipObjective (text, name, isUnit)
    if not ContainsTooltipText(text, name) then
        return false
    end
    if not isUnit then
        return true
    end

    -- A word boundary still matches "Thistle Bear" inside a longer name.
    local label = WithoutObjectiveCount(text)
    return label == name or label == killPrefix .. name .. killSuffix
end

local function AddMatchingQuestLines (self, tip, questStr, cur, name, lowerName, isUnit)
    local added = false
    if not isUnit and (ContainsTooltipText(cur.ObjText, name)
            or ContainsTooltipText(cur.DescText, name)
            or ContainsTooltipText(cur.ObjText, lowerName)
            or ContainsTooltipText(cur.DescText, lowerName)) then
        AddQuestHeading(tip, questStr, cur)
        added = true
    end

    for n = 1, cur.LBCnt or 0 do
        local text = cur[n]
        if MatchesTooltipObjective(text, name, isUnit) then
            if not added then
                AddQuestHeading(tip, questStr, cur)
                added = true
            end
            local color, countStart = self:CalcPercentColor (text, cur[n + 100])
            if countStart then
                local label = strsub (text, 1, countStart - 1)
                tip:AddLine (format ("    |cffb0b0b0%s%s%s", label, color, strsub (text, countStart)))
            else
                tip:AddLine (format ("    %s%s", color, text))
            end
        end
    end
    return added
end

function Nx.Quest:TooltipProcess2 (forceMouseover, tipStr, outputTip, sourceTip)

    if not Nx.QInit then
        return
    end
    if not Nx.qdb.profile.Quest.AddTooltip or not CanUseValue(tipStr) then
        return
    end

    local tip = outputTip or GameTooltip
    local source = sourceTip or GameTooltip

    -- Check if already added
    local questStr = format (L["|cffffffffQ%suest:"], Nx.TXTBLUE)

    for n = 2, GetSafeTooltipLineCount (source) do
        local textLine = GetTooltipLeftLine (source, n)
        local s = textLine and textLine:GetText()
        if CanUseValue(s) and s then
            if strfind(s, questStr) then
                return
            end
            if strsub(s, 1, 3) == " - " then    -- Blizz added quest info?

                local fstr = GetTooltipLeftLine (source, n - 1)
                local qTitle = fstr and fstr:GetText()

                local i, cur
                if CanUseValue(qTitle) and qTitle then
                    i, cur = self:FindCur (qTitle)
                end
                if cur then
                    local color = GetCachedDifficultyColorStr(cur.Level)
                    local line = format ("%s %s%d %s", questStr, color, cur.Level, cur.Title)
                    if tip == source then
                        if fstr then
                            fstr:SetText (line)
                        end
                        tip:AddLine (" ")
                    else
                        tip:AddLine (line)
                    end
                    return true
                end

                if tip == source then
                    tip:AddLine (" ")        -- Preserve legacy Classic behavior
                    return true
                end
                return
            end
        end
    end

    if type(tipStr) ~= "string" or #tipStr < 5 or #tipStr >= 100 or self.TTIgnore[tipStr] then
        return
    end

    local added, isUnit = self:AddUnitQuestLines (tip, source, questStr, tipStr)
    if added then
        return true
    end

    -- UPDATE_MOUSEOVER_UNIT can also run before a token is available.
    isUnit = isUnit or (forceMouseover and source == GameTooltip)
    local name = self.TTChange[tipStr] or tipStr
    local lowerName = not isUnit and strlower(name)
    for _, cur in ipairs (self.CurQ) do
        if not cur.Goto and AddMatchingQuestLines(self, tip, questStr, cur, name, lowerName, isUnit) then
            added = true
        end
    end
    return added
end

-------------------------------------------------------------------------------

function Nx.Quest:GetDifficultyColor (level)

    return GetQuestDifficultyColor (level)
end

function Nx.Quest:CalcPercentColor (desc, done)

    local s1, _, i, total = strfind (desc, "(%d+)/(%d+)")

    if done then
        return self.PerColors[9], s1
    else
        i = s1 and floor (tonumber (i) / tonumber (total) * 8.99) + 1 or 1
        return self.PerColors[i], s1
    end
end

-------------------------------------------------------------------------------

-------------------------------------------------------------------------------
