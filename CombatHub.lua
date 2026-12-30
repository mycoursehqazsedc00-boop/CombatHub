--[[
    CombatHub
    Shared combat event dispatcher and cache coordinator for Vanilla WoW 1.12 / Turtle WoW.
    Strict Lua 5.0 (Vanilla-Safe Mode).
]]

CombatHub = CombatHub or {}
local CH = CombatHub

CH.VERSION = "1.4.0"

-------------------------------------------------------------------------
-- Mod Detection (refreshed on PLAYER_LOGIN)
-------------------------------------------------------------------------
CH.mods = {
    nampower   = false,
    superwow   = false,
    classicapi = false,
    dpslog     = false,
}

local function DetectMods()
    CH.mods.nampower   = (type(GetNampowerVersion) == "function")
    CH.mods.superwow   = (SUPERWOW_VERSION ~= nil)
    CH.mods.classicapi = (CLASSIC_API_VERSION ~= nil)
    CH.mods.dpslog     = (type(GetWeirdUtilsVersion) == "function" and GetWeirdUtilsVersion("dpslog") ~= nil)
end

-------------------------------------------------------------------------
-- Shared GUID, Roster & Spell Caches
-------------------------------------------------------------------------
local playerGUID = nil
local petGUID    = nil

local guidNameCache = {}
local guidNameCount = 0
local MAX_GUID_CACHE = 800

local guidUnitCache = {}
local petOwnerCache = {}
local rosterCacheCount = 0

local guardianOwnerCache = {}
local guardianOwnerCount = 0
local guardianNegTime = {}
local guardianNegCount = 0
local MAX_GUARDIAN_CACHE = 400
local NEG_GUARDIAN_TTL = 2.0

local spellCache = {}
local spellCacheCount = 0
local MAX_SPELL_CACHE = 600

local function ReadUnitGUID(unit)
    if CH.mods.nampower and type(GetUnitGUID) == "function" then
        local g = GetUnitGUID(unit)
        if g and g ~= "" then return g end
    end
    if CH.mods.superwow and type(UnitExists) == "function" then
        local exists, g = UnitExists(unit)
        if exists and g and g ~= "" then return g end
    end
    if type(UnitGUID) == "function" then
        local g = UnitGUID(unit)
        if g and g ~= "" then return g end
    end
    return nil
end

local function WipeTable(t)
    if not t then return end
    if type(table.wipe) == "function" then
        table.wipe(t)
        return
    end
    local k
    for k in pairs(t) do
        t[k] = nil
    end
end

local function StoreGuidName(guid, name)
    if not guid or guid == "" or not name or name == "" or name == "Unknown" or name == UNKNOWNOBJECT then return end
    if not guidNameCache[guid] then
        if guidNameCount >= MAX_GUID_CACHE then
            WipeTable(guidNameCache)
            guidNameCount = 0
        end
        guidNameCount = guidNameCount + 1
    end
    guidNameCache[guid] = name
end

local function CacheRosterUnit(unit, ownerGuid)
    local g = ReadUnitGUID(unit)
    if not g then return nil end
    if not guidUnitCache[g] then
        rosterCacheCount = rosterCacheCount + 1
    end
    if not (g == playerGUID and guidUnitCache[g] == "player") and not (g == petGUID and guidUnitCache[g] == "pet") then
        guidUnitCache[g] = unit
    end
    if ownerGuid then
        petOwnerCache[g] = ownerGuid
    end
    local name = UnitName(unit)
    StoreGuidName(g, name)
    return g
end

function CH:RefreshSelfGUIDs()
    local oldPet = petGUID
    playerGUID = ReadUnitGUID("player")
    petGUID    = ReadUnitGUID("pet")
    if oldPet and oldPet ~= petGUID then
        if guidUnitCache[oldPet] then
            guidUnitCache[oldPet] = nil
            if rosterCacheCount > 0 then
                rosterCacheCount = rosterCacheCount - 1
            end
        end
        petOwnerCache[oldPet] = nil
    end
    if playerGUID then
        if not guidUnitCache[playerGUID] then
            rosterCacheCount = rosterCacheCount + 1
        end
        guidUnitCache[playerGUID] = "player"
        StoreGuidName(playerGUID, UnitName("player"))
    end
    if petGUID then
        if not guidUnitCache[petGUID] then
            rosterCacheCount = rosterCacheCount + 1
        end
        guidUnitCache[petGUID] = "pet"
        if playerGUID then
            petOwnerCache[petGUID] = playerGUID
        end
        StoreGuidName(petGUID, UnitName("pet"))
    end
end

function CH:RefreshRosterCache()
    WipeTable(guidUnitCache)
    WipeTable(petOwnerCache)
    rosterCacheCount = 0

    self:RefreshSelfGUIDs()

    local numRaid = GetNumRaidMembers and GetNumRaidMembers() or 0
    if numRaid > 0 then
        local i
        for i = 1, numRaid do
            local unit = "raid" .. i
            local ownerG = CacheRosterUnit(unit, nil)
            if ownerG then
                CacheRosterUnit("raidpet" .. i, ownerG)
            end
        end
    else
        local numParty = GetNumPartyMembers and GetNumPartyMembers() or 0
        if numParty > 0 then
            local i
            for i = 1, numParty do
                local unit = "party" .. i
                local ownerG = CacheRosterUnit(unit, nil)
                if ownerG then
                    CacheRosterUnit("partypet" .. i, ownerG)
                end
            end
        end
    end
end

function CH:GetPlayerGUID()
    if not playerGUID then
        self:RefreshSelfGUIDs()
    end
    return playerGUID
end

function CH:GetPetGUID()
    return petGUID
end

function CH:GetUnitToken(guid)
    if not guid or guid == "" then return nil end
    return guidUnitCache[guid]
end

local OWNER_UNIT_FIELDS = { "summonedBy", "createdBy", "charmedBy" }

local function IsNonZeroGuid(g)
    return type(g) == "string" and g ~= "" and g ~= "0x0000000000000000"
end

local function RegisterGuardianOwner(guardianGuid, ownerGuid)
    if not IsNonZeroGuid(guardianGuid) or not IsNonZeroGuid(ownerGuid) then return end
    if not guardianOwnerCache[guardianGuid] then
        if guardianOwnerCount >= MAX_GUARDIAN_CACHE then
            WipeTable(guardianOwnerCache)
            guardianOwnerCount = 0
        end
        guardianOwnerCount = guardianOwnerCount + 1
    end
    guardianOwnerCache[guardianGuid] = ownerGuid
    guardianNegTime[guardianGuid] = nil
end

function CH:GetOwnerGUID(petGuid)
    if not IsNonZeroGuid(petGuid) then return nil end
    local owner = petOwnerCache[petGuid]
    if owner then return owner end

    local cached = guardianOwnerCache[petGuid]
    if cached then return cached end

    local now = GetTime and GetTime() or 0
    local negAt = guardianNegTime[petGuid]
    if negAt and (now - negAt) < NEG_GUARDIAN_TTL then
        return nil
    end

    if CH.mods.classicapi and type(UnitOwnerGUID) == "function" then
        local ok, oguid = pcall(UnitOwnerGUID, petGuid)
        if ok and IsNonZeroGuid(oguid) then
            owner = oguid
        end
    end
    if not owner and CH.mods.nampower and type(GetUnitGUID) == "function" then
        local ok, oguid = pcall(GetUnitGUID, petGuid .. "owner")
        if ok and IsNonZeroGuid(oguid) then
            owner = oguid
        end
    end
    if not owner and CH.mods.superwow and type(UnitExists) == "function" then
        local ok, exists, oguid = pcall(UnitExists, petGuid .. "owner")
        if ok and exists and IsNonZeroGuid(oguid) then
            owner = oguid
        end
    end
    if not owner and CH.mods.nampower and type(GetUnitField) == "function" then
        local i
        for i = 1, 3 do
            local ok, oguid = pcall(GetUnitField, petGuid, OWNER_UNIT_FIELDS[i])
            if ok and IsNonZeroGuid(oguid) then
                owner = oguid
                break
            end
        end
    end

    if owner then
        if guardianOwnerCount >= MAX_GUARDIAN_CACHE then
            WipeTable(guardianOwnerCache)
            guardianOwnerCount = 0
        end
        guardianOwnerCache[petGuid] = owner
        guardianOwnerCount = guardianOwnerCount + 1
        guardianNegTime[petGuid] = nil
        return owner
    end

    if guardianNegCount >= MAX_GUARDIAN_CACHE then
        WipeTable(guardianNegTime)
        guardianNegCount = 0
    end
    if not guardianNegTime[petGuid] then
        guardianNegCount = guardianNegCount + 1
    end
    guardianNegTime[petGuid] = now
    return nil
end

function CH:ResolveUnitName(guid)
    if not guid or guid == "" then return nil end
    local cached = guidNameCache[guid]
    if cached then return cached end

    local name
    if CH.mods.superwow or CH.mods.nampower then
        local ok, n = pcall(UnitName, guid)
        if ok then name = n end
    end
    if (not name or name == "" or name == "Unknown" or name == UNKNOWNOBJECT) and CH.mods.classicapi and type(UnitNameFromGUID) == "function" then
        local ok, n = pcall(UnitNameFromGUID, guid)
        if ok then name = n end
    end
    if name and name ~= "" and name ~= "Unknown" and name ~= UNKNOWNOBJECT then
        if guidNameCount >= MAX_GUID_CACHE then
            WipeTable(guidNameCache)
            guidNameCount = 0
        end
        guidNameCache[guid] = name
        guidNameCount = guidNameCount + 1
        return name
    end
    return nil
end

local spellInfoBuf = {}

function CH:ResolveSpell(spellId)
    if not spellId or spellId == 0 then return nil end
    local entry = spellCache[spellId]
    if entry then return entry end

    local name, rank, icon
    if CH.mods.superwow and type(SpellInfo) == "function" then
        name, rank, icon = SpellInfo(spellId)
    end
    if (not name or name == "") and CH.mods.nampower and type(GetSpellNameAndRankForId) == "function" then
        local n, r = GetSpellNameAndRankForId(spellId)
        name = n
        rank = r
    end
    if (not icon or icon == "") and CH.mods.nampower and type(GetSpellRecField) == "function" and type(GetSpellIconTexture) == "function" then
        local iconId = GetSpellRecField(spellId, "spellIconID")
        if iconId then
            icon = GetSpellIconTexture(iconId)
        end
    end
    if (not name or name == "" or not icon or icon == "") and CH.mods.classicapi and type(C_Spell) == "table" and type(C_Spell.GetSpellInfo) == "function" then
        local info = C_Spell.GetSpellInfo(spellId, spellInfoBuf)
        if info then
            if not name or name == "" then name = info.name end
            if not rank or rank == "" then rank = info.rank end
            if not icon or icon == "" then icon = info.iconID end
        end
    elseif (not name or name == "") and type(GetSpellInfo) == "function" then
        local n, r, ic = GetSpellInfo(spellId)
        name = name or n
        rank = rank or r
        icon = icon or ic
    end

    if name and name ~= "" then
        if spellCacheCount >= MAX_SPELL_CACHE then
            WipeTable(spellCache)
            spellCacheCount = 0
        end
        entry = { name = name, rank = rank or "", icon = icon }
        spellCache[spellId] = entry
        spellCacheCount = spellCacheCount + 1
        return entry
    end
    return nil
end

function CH:ClearCaches()
    WipeTable(guidNameCache)
    guidNameCount = 0
    WipeTable(guidUnitCache)
    WipeTable(petOwnerCache)
    rosterCacheCount = 0
    WipeTable(guardianOwnerCache)
    guardianOwnerCount = 0
    WipeTable(guardianNegTime)
    guardianNegCount = 0
    WipeTable(spellCache)
    spellCacheCount = 0
    self:RefreshRosterCache()
end

-------------------------------------------------------------------------
-- Event Registry & Reference-Counted Subscription
-------------------------------------------------------------------------
local hubFrame = CreateFrame("Frame", "CombatHubFrame")

-- subscribers[id] = { id=id, name=displayName, events={...}, callback=fn, filter=nil|"self"|"self_or_pet", active=true }
local subscribers = {}
local subscriberOrder = {}
-- eventListeners[eventName] = { sub1, sub2, ... }
local eventListeners = {}

-- Stats
CH.stats = {
    dispatched = 0,
    filteredOut = 0,
    registeredEvents = 0,
    errors = 0,
}
CH.debugTrace = false

local function Trace(msg)
    if CH.debugTrace and DEFAULT_CHAT_FRAME then
        DEFAULT_CHAT_FRAME:AddMessage("|cff66ccffCombatHub|r: " .. tostring(msg))
    end
end

local CORE_EVENTS = {
    PLAYER_LOGIN                    = true,
    PLAYER_ENTERING_WORLD           = true,
    PARTY_MEMBERS_CHANGED           = true,
    RAID_ROSTER_UPDATE              = true,
    UNIT_PET                        = true,
    UNIT_PET_GUID                   = true,
    INSTANCE_ENCOUNTER_ENGAGE_UNIT  = true,
}

local twtActive = false

local function IsCoreEvent(ev)
    if CORE_EVENTS[ev] then return true end
    if ev == "COMBAT_LOG_EVENT_UNFILTERED" and CH.mods.classicapi then return true end
    if ev == "UNIT_DIED" and CH.mods.nampower then return true end
    if ev == "CHAT_MSG_ADDON" and twtActive then return true end
    return false
end

local function SyncEventRegistration(ev)
    local list = eventListeners[ev]
    if (list and table.getn(list) > 0) or IsCoreEvent(ev) then
        hubFrame:RegisterEvent(ev)
    else
        hubFrame:UnregisterEvent(ev)
        eventListeners[ev] = nil
    end

    local count = 0
    for _ in pairs(eventListeners) do
        count = count + 1
    end
    CH.stats.registeredEvents = count
end

-------------------------------------------------------------------------
-- Shared Single-Unpack CLEU Cache (24-arg buffer)
-------------------------------------------------------------------------
local cleuBuf = {}
local cleuActive = false

local function CaptureCurrentCLEU()
    if type(CombatLogGetCurrentEventInfo) ~= "function" then
        cleuActive = false
        return false
    end
    cleuBuf[1], cleuBuf[2], cleuBuf[3], cleuBuf[4], cleuBuf[5], cleuBuf[6],
    cleuBuf[7], cleuBuf[8], cleuBuf[9], cleuBuf[10], cleuBuf[11], cleuBuf[12],
    cleuBuf[13], cleuBuf[14], cleuBuf[15], cleuBuf[16], cleuBuf[17], cleuBuf[18],
    cleuBuf[19], cleuBuf[20], cleuBuf[21], cleuBuf[22], cleuBuf[23], cleuBuf[24] =
        CombatLogGetCurrentEventInfo()
    cleuActive = true
    return true
end

local function GetCLEUCoreFields()
    if not cleuActive then return nil, nil, nil end
    if type(cleuBuf[1]) == "number" then
        -- ClassicAPI 11-arg base: timestamp, subevent, hideCaster, srcGUID, ..., dstGUID
        return cleuBuf[2], cleuBuf[4], cleuBuf[8]
    elseif type(cleuBuf[1]) == "string" then
        -- WeirdUtils dpslog 9-arg base: subevent, srcGUID, srcName, srcFlags, srcRaidFlags, dstGUID
        return cleuBuf[1], cleuBuf[2], cleuBuf[6]
    end
    return nil, nil, nil
end

function CH:GetCurrentCLEU()
    if cleuActive then
        return cleuBuf[1], cleuBuf[2], cleuBuf[3], cleuBuf[4], cleuBuf[5], cleuBuf[6],
            cleuBuf[7], cleuBuf[8], cleuBuf[9], cleuBuf[10], cleuBuf[11], cleuBuf[12],
            cleuBuf[13], cleuBuf[14], cleuBuf[15], cleuBuf[16], cleuBuf[17], cleuBuf[18],
            cleuBuf[19], cleuBuf[20], cleuBuf[21], cleuBuf[22], cleuBuf[23], cleuBuf[24]
    end
    if type(CombatLogGetCurrentEventInfo) == "function" then
        return CombatLogGetCurrentEventInfo()
    end
    return nil
end

-------------------------------------------------------------------------
-- Custom Internal Topic Bus (Vampify -> GreedMeter, TWT Bus, Encounters)
-------------------------------------------------------------------------
-- topicListeners[topic] = { { id=id, callback=fn, active=true, errorCount=0, lastErrorTime=0 }, ... }
local topicListeners = {}

function CH:SubscribeTopic(id, topic, callback)
    if not id or not topic or type(callback) ~= "function" then return false end
    self:UnsubscribeTopic(id, topic)
    local list = topicListeners[topic]
    local nextList = {}
    if list then
        local i
        for i = 1, table.getn(list) do
            nextList[i] = list[i]
        end
    end
    table.insert(nextList, {
        id            = id,
        topic         = topic,
        callback      = callback,
        active        = true,
        errorCount    = 0,
        lastErrorTime = 0,
    })
    topicListeners[topic] = nextList
    Trace("Subscribed topic: " .. tostring(id) .. " -> " .. tostring(topic))
    return true
end

function CH:UnsubscribeTopic(id, topic)
    if not id or not topic then return false end
    local list = topicListeners[topic]
    if not list then return false end
    local nextList = {}
    local removed = false
    local i
    for i = 1, table.getn(list) do
        local sub = list[i]
        if sub.id == id then
            sub.active = false
            removed = true
        else
            table.insert(nextList, sub)
        end
    end
    if table.getn(nextList) > 0 then
        topicListeners[topic] = nextList
    else
        topicListeners[topic] = nil
    end
    return removed
end

function CH:Publish(topic, a1, a2, a3, a4, a5, a6)
    local list = topicListeners[topic]
    if not list then return end
    local n = table.getn(list)
    local i
    for i = 1, n do
        local sub = list[i]
        if sub and sub.active then
            local ok, err = pcall(sub.callback, topic, a1, a2, a3, a4, a5, a6)
            if not ok then
                CH.stats.errors = CH.stats.errors + 1
                sub.errorCount = (sub.errorCount or 0) + 1
                local now = GetTime and GetTime() or 0
                if DEFAULT_CHAT_FRAME and (sub.errorCount == 1 or (now - (sub.lastErrorTime or 0)) >= 10) then
                    sub.lastErrorTime = now
                    DEFAULT_CHAT_FRAME:AddMessage("|cffff4444CombatHub|r [topic:" .. tostring(topic) .. "/" .. tostring(sub.id) .. "] error #" .. tostring(sub.errorCount) .. ": " .. tostring(err))
                end
            end
        end
    end
end

-------------------------------------------------------------------------
-- Boss Encounter Tracker (ClassicAPI INSTANCE_ENCOUNTER_ENGAGE_UNIT)
-------------------------------------------------------------------------
local encounterActive = false
local encounterName = nil
local encounterStartTime = 0
local encounterFirstGuid = nil
local encounterBossGuids = {}
local encounterDeadGuids = {}
local pendingEncounterEnd = false

local encounterEndFrame = CreateFrame("Frame", "CombatHubEncounterEndFrame")
encounterEndFrame:Hide()

local function MarkBossDead(guid)
    if not encounterActive or not IsNonZeroGuid(guid) then return end
    if encounterBossGuids[guid] then
        encounterDeadGuids[guid] = true
    end
end

local function EndEncounter(forceWipe)
    pendingEncounterEnd = false
    encounterEndFrame:Hide()
    if not encounterActive then return end
    local endedName = encounterName
    local isKill = false
    if not forceWipe then
        local total, dead = 0, 0
        local g
        for g in pairs(encounterBossGuids) do
            total = total + 1
            if encounterDeadGuids[g] then
                dead = dead + 1
            end
        end
        if total > 0 and dead == total then
            isKill = true
        end
    end

    encounterActive = false
    encounterName = nil
    encounterStartTime = 0
    encounterFirstGuid = nil
    WipeTable(encounterBossGuids)
    WipeTable(encounterDeadGuids)

    CH:Publish("ENCOUNTER_STATE", "END", endedName, isKill)
end

encounterEndFrame:SetScript("OnUpdate", function()
    this:Hide()
    if pendingEncounterEnd then
        EndEncounter(false)
    end
end)

local function SyncBossEncounter()
    local anyBoss = false
    local firstName, firstGuid
    local i
    for i = 1, 5 do
        local unit = "boss" .. i
        if UnitExists and UnitExists(unit) then
            anyBoss = true
            local g = ReadUnitGUID(unit)
            if IsNonZeroGuid(g) then
                encounterBossGuids[g] = true
                if not firstGuid then firstGuid = g end
            end
            if not firstName then
                local n = UnitName(unit)
                if n and n ~= "" and n ~= "Unknown" and n ~= UNKNOWNOBJECT then
                    firstName = n
                end
            end
        end
    end

    if anyBoss then
        pendingEncounterEnd = false
        encounterEndFrame:Hide()
        if not encounterActive then
            encounterActive = true
            encounterName = firstName or "Boss"
            encounterStartTime = GetTime and GetTime() or 0
            encounterFirstGuid = firstGuid
            WipeTable(encounterDeadGuids)
            CH:Publish("ENCOUNTER_STATE", "START", encounterName, encounterFirstGuid)
        end
    elseif encounterActive and not pendingEncounterEnd then
        -- Defer 1 frame tick so UNIT_DIED queued in the same CombatLog::Queue calls MarkBossDead first.
        pendingEncounterEnd = true
        encounterEndFrame:Show()
    end
end

function CH:GetEncounterState()
    return encounterActive, encounterName, encounterStartTime, encounterFirstGuid
end

-------------------------------------------------------------------------
-- Shared TWT Threat Bus (Turtle WoW build > 6000)
-------------------------------------------------------------------------
local TWT_POLL_INTERVAL = 0.5
local twtConsumers = {}      -- [id] = { rows = N, tankMode = bool }
local twtMaxRows = 0
local twtWantTankMode = false
local twtElapsed = 0
local twtEntries = {}        -- reused entry pool for TWT_THREAT
local twtTankEntries = {}    -- reused entry pool for TWT_TANK

local function IsTurtleWoWBuild()
    if type(GetBuildInfo) ~= "function" then return false end
    local _, build = GetBuildInfo()
    return (tonumber(build) or 0) > 6000
end

local twtPollFrame = CreateFrame("Frame", "CombatHubTWTPollFrame")
twtPollFrame:Hide()

local function SyncTWTState()
    local maxR = 0
    local wantTM = false
    local _, info
    for _, info in pairs(twtConsumers) do
        if info and info.rows and info.rows > maxR then
            maxR = info.rows
        end
        if info and info.tankMode then
            wantTM = true
        end
    end
    twtMaxRows = maxR
    twtWantTankMode = wantTM
    twtActive = (twtMaxRows > 0 and IsTurtleWoWBuild())

    if twtActive then
        twtElapsed = TWT_POLL_INTERVAL
        twtPollFrame:Show()
    else
        twtPollFrame:Hide()
    end
    SyncEventRegistration("CHAT_MSG_ADDON")
end

function CH:SetTWTConsumer(id, maxRows, wantTankMode)
    if not id then return false end
    local rows = tonumber(maxRows) or 0
    if rows <= 0 then
        twtConsumers[id] = nil
    else
        twtConsumers[id] = {
            rows     = math.floor(rows),
            tankMode = wantTankMode and true or false,
        }
    end
    SyncTWTState()
    return twtActive
end

twtPollFrame:SetScript("OnUpdate", function()
    if not twtActive then
        this:Hide()
        return
    end
    twtElapsed = twtElapsed + (arg1 or 0)
    if twtElapsed < TWT_POLL_INTERVAL then return end
    twtElapsed = 0

    local channel
    if GetNumRaidMembers and GetNumRaidMembers() > 0 then
        channel = "RAID"
    elseif GetNumPartyMembers and GetNumPartyMembers() > 0 then
        channel = "PARTY"
    else
        return
    end

    if not UnitAffectingCombat or not UnitAffectingCombat("player") then return end
    if not UnitExists or not UnitExists("target") then return end
    if UnitIsDead and UnitIsDead("target") then return end
    if not UnitCanAttack or not UnitCanAttack("player", "target") then return end
    if not UnitAffectingCombat("target") then return end

    local prefix = twtWantTankMode and "TWT_UDTSv4_TM" or "TWT_UDTSv4"
    SendAddonMessage(prefix, "limit=" .. tostring(twtMaxRows), channel)
end)

local function ParseAndPublishTWT(rawMsg)
    if type(rawMsg) ~= "string" then return end
    local tStart = string.find(rawMsg, "TWTv4=", 1, true)
    if not tStart then return end

    local threatPart = rawMsg
    local tankPart = nil
    local hash = string.find(rawMsg, "#", tStart, true)
    if hash then
        threatPart = string.sub(rawMsg, tStart + 6, hash - 1)
        tankPart = string.sub(rawMsg, hash + 1)
    else
        threatPart = string.sub(rawMsg, tStart + 6)
    end

    local count = 0
    local pos = 1
    local len = string.len(threatPart)
    while pos <= len do
        local semi = string.find(threatPart, ";", pos, true) or (len + 1)
        if semi > pos then
            local c1 = string.find(threatPart, ":", pos, true)
            if c1 and c1 < semi then
                local c2 = string.find(threatPart, ":", c1 + 1, true)
                local c3 = c2 and c2 < semi and string.find(threatPart, ":", c2 + 1, true)
                if c2 and c3 and c3 < semi then
                    local c4 = string.find(threatPart, ":", c3 + 1, true)
                    local player = string.sub(threatPart, pos, c1 - 1)
                    if player ~= "" then
                        local tankStr   = string.sub(threatPart, c1 + 1, c2 - 1)
                        local threatStr = string.sub(threatPart, c2 + 1, c3 - 1)
                        local percStr, meleeStr
                        if c4 and c4 < semi then
                            percStr  = string.sub(threatPart, c3 + 1, c4 - 1)
                            meleeStr = string.sub(threatPart, c4 + 1, semi - 1)
                        else
                            percStr  = string.sub(threatPart, c3 + 1, semi - 1)
                            meleeStr = "0"
                        end
                        count = count + 1
                        local row = twtEntries[count]
                        if not row then
                            row = {}
                            twtEntries[count] = row
                        end
                        row.name   = player
                        row.tank   = (tankStr == "1")
                        row.threat = tonumber(threatStr) or 0
                        row.perc   = tonumber(percStr) or 0
                        row.melee  = (meleeStr == "1")
                    end
                end
            end
        end
        pos = semi + 1
    end

    CH:Publish("TWT_THREAT", twtEntries, count, rawMsg)

    if tankPart then
        local tmStart = string.find(tankPart, "TMTv1=", 1, true)
        if tmStart then
            local tData = string.sub(tankPart, tmStart + 6)
            local tCount = 0
            local tp = 1
            local tlen = string.len(tData)
            while tp <= tlen do
                local semi = string.find(tData, ";", tp, true) or (tlen + 1)
                if semi > tp then
                    local c1 = string.find(tData, ":", tp, true)
                    if c1 and c1 < semi then
                        local c2 = string.find(tData, ":", c1 + 1, true)
                        local c3 = c2 and c2 < semi and string.find(tData, ":", c2 + 1, true)
                        if c2 and c3 and c3 < semi then
                            local creature = string.sub(tData, tp, c1 - 1)
                            local guid     = string.sub(tData, c1 + 1, c2 - 1)
                            local secName  = string.sub(tData, c2 + 1, c3 - 1)
                            local secPerc  = string.sub(tData, c3 + 1, semi - 1)
                            tCount = tCount + 1
                            local row = twtTankEntries[tCount]
                            if not row then
                                row = {}
                                twtTankEntries[tCount] = row
                            end
                            row.creature     = creature
                            row.guid         = guid
                            row.secondPlayer = secName
                            row.secondPerc   = tonumber(secPerc) or 0
                        end
                    end
                end
                tp = semi + 1
            end
            CH:Publish("TWT_TANK", twtTankEntries, tCount, rawMsg)
        end
    end
end

-- Helper: check if playerGUID (or optionally petGUID) matches any GUID field of the event.
-- In Nampower events, arg1 and arg2 are almost always target/caster or attacker/target GUIDs;
-- AURA_CAST_ON_* passes (spellId, casterGuid, targetGuid);
-- SPELL_START_* and SPELL_GO_* pass (itemId, spellId, casterGuid, targetGuid, ...).
local function MatchesSelfFilter(filter, ev, a1, a2, a3, a4)
    if not filter then return true end
    local me = playerGUID
    if not me then return true end

    if ev == "SPELL_FAILED_SELF" or ev == "SPELL_DELAYED_SELF"
        or ev == "BUFF_UPDATE_DURATION_SELF" or ev == "DEBUFF_UPDATE_DURATION_SELF" then
        return true
    end

    local g1, g2
    if ev == "COMBAT_LOG_EVENT_UNFILTERED" then
        if cleuActive then
            local _, srcG, dstG = GetCLEUCoreFields()
            g1, g2 = srcG, dstG
        elseif type(arg1) == "number" then
            g1, g2 = arg4, arg8
        elseif type(arg1) == "string" then
            g1, g2 = arg2, arg6
        elseif type(CombatLogGetCurrentEventInfo) == "function" then
            local c1, c2, _, c4, _, c6, _, c8 = CombatLogGetCurrentEventInfo()
            if type(c1) == "number" then
                g1, g2 = c4, c8
            elseif type(c1) == "string" then
                g1, g2 = c2, c6
            else
                return true
            end
        else
            return true
        end
    elseif ev == "SPELL_CAST_EVENT" then
        g1, g2 = me, a4
    elseif ev == "SPELL_CHANNEL_START" or ev == "SPELL_CHANNEL_UPDATE" then
        g1, g2 = me, a2
    elseif ev == "UNIT_DIED" then
        g1, g2 = a1, nil
    elseif ev == "AURA_CAST_ON_SELF" or ev == "AURA_CAST_ON_OTHER" then
        g1, g2 = a2, a3
    elseif ev == "SPELL_START_SELF" or ev == "SPELL_START_OTHER"
        or ev == "SPELL_GO_SELF" or ev == "SPELL_GO_OTHER" then
        g1, g2 = a3, a4
    else
        g1, g2 = a1, a2
    end

    if filter == "self" then
        return (g1 == me or g2 == me)
    elseif filter == "self_or_pet" then
        if g1 == me or g2 == me then return true end
        local pet = petGUID
        if pet and (g1 == pet or g2 == pet) then return true end
        return false
    elseif filter == "self_pet_or_guardian" then
        if g1 == me or g2 == me then return true end
        local pet = petGUID
        if pet and (g1 == pet or g2 == pet) then return true end
        if (g1 and CH:GetOwnerGUID(g1) == me) or (g2 and CH:GetOwnerGUID(g2) == me) then
            return true
        end
        return false
    end
    return true
end

--[[
    Subscribe(id, displayName, events, callback, filter)
      id: unique string key (e.g. "KLHThreatMeter", "GreedMeter", "EavesDrop", "Vampify_Damage")
      displayName: human-readable label for /chub status
      events: array of event names
      callback: function(ev, a1, a2, a3, a4, a5, a6, a7, a8, a9)
      filter: nil (all), "self", or "self_or_pet"
]]
function CH:Subscribe(id, displayName, events, callback, filter)
    if not id or type(events) ~= "table" or type(callback) ~= "function" then return false end

    -- Clean previous subscription if re-subscribing
    if subscribers[id] then
        self:Unsubscribe(id)
    end

    local sub = {
        id            = id,
        name          = displayName or id,
        events        = events,
        callback      = callback,
        filter        = filter,
        active        = true,
        errorCount    = 0,
        lastErrorTime = 0,
    }
    subscribers[id] = sub
    table.insert(subscriberOrder, id)

    local i
    for i = 1, table.getn(events) do
        local ev = events[i]
        local oldList = eventListeners[ev]
        local newList = {}
        if oldList then
            local j
            for j = 1, table.getn(oldList) do
                newList[j] = oldList[j]
            end
        end
        table.insert(newList, sub)
        eventListeners[ev] = newList
        SyncEventRegistration(ev)
    end

    Trace("Subscribed: " .. tostring(sub.name) .. " (" .. table.getn(events) .. " events, filter=" .. tostring(filter or "none") .. ")")
    return true
end

function CH:Unsubscribe(id)
    local sub = subscribers[id]
    if not sub then return false end
    sub.active = false

    local i
    for i = 1, table.getn(sub.events) do
        local ev = sub.events[i]
        local list = eventListeners[ev]
        if list then
            local newList = {}
            local j
            for j = 1, table.getn(list) do
                if list[j] ~= sub then
                    table.insert(newList, list[j])
                end
            end
            eventListeners[ev] = newList
            SyncEventRegistration(ev)
        end
    end

    subscribers[id] = nil
    for i = table.getn(subscriberOrder), 1, -1 do
        if subscriberOrder[i] == id then
            table.remove(subscriberOrder, i)
        end
    end
    Trace("Unsubscribed: " .. tostring(id))
    return true
end

function CH:IsSubscribed(id)
    return subscribers[id] ~= nil
end

-------------------------------------------------------------------------
-- Deferred Post-Login Hook Queue
-- Runs 1 frame after PLAYER_LOGIN so all addons finish their own init first.
-------------------------------------------------------------------------
local postLoginQueue = {}
local postLoginRan = false
local deferFrame = CreateFrame("Frame", "CombatHubDeferFrame")
deferFrame:Hide()

function CH:OnPostLogin(fn)
    if type(fn) ~= "function" then return end
    if postLoginRan then
        fn()
        return
    end
    table.insert(postLoginQueue, fn)
end

deferFrame:SetScript("OnUpdate", function()
    this:Hide()
    postLoginRan = true
    CH:RefreshRosterCache()
    local i
    for i = 1, table.getn(postLoginQueue) do
        local ok, err = pcall(postLoginQueue[i])
        if not ok and DEFAULT_CHAT_FRAME then
            DEFAULT_CHAT_FRAME:AddMessage("|cffff4444CombatHub adapter error|r: " .. tostring(err))
        end
    end
    postLoginQueue = {}
end)

-------------------------------------------------------------------------
-- Core Event Dispatcher
-------------------------------------------------------------------------
hubFrame:RegisterEvent("PLAYER_LOGIN")
hubFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
hubFrame:RegisterEvent("PARTY_MEMBERS_CHANGED")
hubFrame:RegisterEvent("RAID_ROSTER_UPDATE")
hubFrame:RegisterEvent("UNIT_PET")
if type(GetNampowerVersion) == "function" then
    hubFrame:RegisterEvent("UNIT_PET_GUID")
end

hubFrame:SetScript("OnEvent", function()
    local ev = event
    if ev == "PLAYER_LOGIN" then
        DetectMods()
        CH:RefreshRosterCache()
        if CH.mods.nampower then
            this:RegisterEvent("UNIT_PET_GUID")
            this:RegisterEvent("UNIT_DIED")
        end
        if CH.mods.classicapi then
            this:RegisterEvent("INSTANCE_ENCOUNTER_ENGAGE_UNIT")
            this:RegisterEvent("COMBAT_LOG_EVENT_UNFILTERED")
            SyncBossEncounter()
        end
        if twtActive then
            this:RegisterEvent("CHAT_MSG_ADDON")
        end
        deferFrame:Show()
        return
    end

    if ev == "PLAYER_ENTERING_WORLD" then
        if encounterActive then
            EndEncounter(true)
        end
        CH:RefreshRosterCache()
        if CH.mods.classicapi then
            SyncBossEncounter()
        end
    elseif ev == "PARTY_MEMBERS_CHANGED" or ev == "RAID_ROSTER_UPDATE" then
        CH:RefreshRosterCache()
    elseif ev == "INSTANCE_ENCOUNTER_ENGAGE_UNIT" then
        SyncBossEncounter()
    elseif ev == "UNIT_DIED" then
        MarkBossDead(arg1)
    elseif ev == "CHAT_MSG_ADDON" then
        if twtActive and type(arg2) == "string" and string.find(arg2, "TWTv4=", 1, true) then
            ParseAndPublishTWT(arg2)
        end
    elseif ev == "UNIT_PET_GUID" then
        if arg2 == 1 or arg5 == 1 or not arg1 then
            CH:RefreshSelfGUIDs()
        elseif type(arg7) == "number" and arg7 > 0 then
            local ownerG = ReadUnitGUID("raid" .. arg7)
            if ownerG then
                CacheRosterUnit("raidpet" .. arg7, ownerG)
            end
        elseif type(arg6) == "number" and arg6 > 0 then
            local ownerG = ReadUnitGUID("party" .. arg6)
            if ownerG then
                CacheRosterUnit("partypet" .. arg6, ownerG)
            end
        end
    elseif ev == "UNIT_PET" then
        if arg1 == "player" then
            CH:RefreshSelfGUIDs()
        elseif type(arg1) == "string" then
            local petUnit
            if string.find(arg1, "^raid%d+$") then
                petUnit = string.gsub(arg1, "^raid", "raidpet")
            elseif string.find(arg1, "^party%d+$") then
                petUnit = string.gsub(arg1, "^party", "partypet")
            end
            if petUnit then
                local ownerG = ReadUnitGUID(arg1)
                if ownerG then
                    CacheRosterUnit(petUnit, ownerG)
                end
            end
        end
    end

    if ev == "COMBAT_LOG_EVENT_UNFILTERED" then
        if CaptureCurrentCLEU() then
            local subev, srcG, dstG = GetCLEUCoreFields()
            if subev == "SPELL_SUMMON" then
                RegisterGuardianOwner(dstG, srcG)
            elseif subev == "UNIT_DIED" then
                MarkBossDead(dstG)
            end
        end
    end

    local list = eventListeners[ev]
    if not list then
        cleuActive = false
        return
    end

    local a1, a2, a3, a4, a5, a6, a7, a8, a9 = arg1, arg2, arg3, arg4, arg5, arg6, arg7, arg8, arg9
    local n = table.getn(list)
    local i
    for i = 1, n do
        local sub = list[i]
        if sub and sub.active then
            if MatchesSelfFilter(sub.filter, ev, a1, a2, a3, a4) then
                CH.stats.dispatched = CH.stats.dispatched + 1
                local ok, err = pcall(sub.callback, ev, a1, a2, a3, a4, a5, a6, a7, a8, a9)
                if not ok then
                    CH.stats.errors = CH.stats.errors + 1
                    sub.errorCount = (sub.errorCount or 0) + 1
                    local now = GetTime and GetTime() or 0
                    if DEFAULT_CHAT_FRAME and (sub.errorCount == 1 or (now - (sub.lastErrorTime or 0)) >= 10) then
                        sub.lastErrorTime = now
                        DEFAULT_CHAT_FRAME:AddMessage("|cffff4444CombatHub|r [" .. tostring(sub.name) .. "] error #" .. tostring(sub.errorCount) .. ": " .. tostring(err))
                    end
                end
            else
                CH.stats.filteredOut = CH.stats.filteredOut + 1
            end
        end
    end
    cleuActive = false
end)

-------------------------------------------------------------------------
-- Helper to invoke a legacy OnEvent frame handler cleanly
-------------------------------------------------------------------------
function CH:InvokeFrameOnEvent(targetFrame, handler, ev, a1, a2, a3, a4, a5, a6, a7, a8, a9)
    if not targetFrame or not handler then return end
    local prevThis  = this
    local prevEvent = event
    local p1, p2, p3, p4, p5, p6, p7, p8, p9 = arg1, arg2, arg3, arg4, arg5, arg6, arg7, arg8, arg9
    local p10, p11, p12, p13, p14, p15, p16, p17, p18, p19, p20, p21, p22, p23, p24 =
        arg10, arg11, arg12, arg13, arg14, arg15, arg16, arg17, arg18, arg19, arg20, arg21, arg22, arg23, arg24

    this  = targetFrame
    event = ev
    arg1, arg2, arg3, arg4, arg5, arg6, arg7, arg8, arg9 = a1, a2, a3, a4, a5, a6, a7, a8, a9

    local ok, err = pcall(handler, targetFrame, ev, a1, a2, a3, a4, a5, a6, a7, a8, a9)

    this  = prevThis
    event = prevEvent
    arg1, arg2, arg3, arg4, arg5, arg6, arg7, arg8, arg9 = p1, p2, p3, p4, p5, p6, p7, p8, p9
    arg10, arg11, arg12, arg13, arg14, arg15, arg16, arg17, arg18, arg19, arg20, arg21, arg22, arg23, arg24 =
        p10, p11, p12, p13, p14, p15, p16, p17, p18, p19, p20, p21, p22, p23, p24

    if not ok then
        error(err, 0)
    end
end

-------------------------------------------------------------------------
-- Slash Command: /combathub, /chub
-------------------------------------------------------------------------
local PERF_ADDONS = {
    "CombatHub",
    "KLHThreatMeter",
    "GreedMeter",
    "EavesDrop",
    "vampify",
}

local function FormatNampowerVersion()
    if not CH.mods.nampower or type(GetNampowerVersion) ~= "function" then return "false" end
    local maj, min, pat = GetNampowerVersion()
    if maj and min and pat then
        return tostring(maj) .. "." .. tostring(min) .. "." .. tostring(pat)
    end
    return "true"
end

local function FormatClassicAPIVersion()
    if not CH.mods.classicapi or type(CLASSIC_API_VERSION) ~= "number" then return "false" end
    local v = CLASSIC_API_VERSION
    if v >= 99990000 then return "dev" end
    local maj = math.floor(v / 10000)
    local min = math.floor(math.mod(v, 10000) / 100)
    local pat = math.mod(v, 100)
    return tostring(maj) .. "." .. tostring(min) .. "." .. tostring(pat)
end

function CH:PrintPerf()
    if not DEFAULT_CHAT_FRAME then return end
    local p = DEFAULT_CHAT_FRAME
    local hasMem = (type(UpdateAddOnMemoryUsage) == "function" and type(GetAddOnMemoryUsage) == "function")
    local hasProfiler = (type(C_AddOnProfiler) == "table" and type(C_AddOnProfiler.GetAddOnMetric) == "function")
    if not hasMem and not hasProfiler then
        p:AddMessage("|cff66ccffCombatHub|r: Profiling requires ClassicAPI (GetAddOnMemoryUsage / C_AddOnProfiler).")
        return
    end

    if hasMem then
        UpdateAddOnMemoryUsage()
    end
    local cpuEnabled = (not hasProfiler and GetCVar and GetCVar("scriptProfile") == "1" and type(UpdateAddOnCPUUsage) == "function" and type(GetAddOnCPUUsage) == "function")
    if cpuEnabled then
        UpdateAddOnCPUUsage()
    end

    local mRecent = (Enum and Enum.AddOnProfilerMetric and Enum.AddOnProfilerMetric.RecentAverageTime) or 1
    local mEnc    = (Enum and Enum.AddOnProfilerMetric and Enum.AddOnProfilerMetric.EncounterAverageTime) or 2
    local mPeak   = (Enum and Enum.AddOnProfilerMetric and Enum.AddOnProfilerMetric.PeakTime) or 4
    local mOver5  = (Enum and Enum.AddOnProfilerMetric and Enum.AddOnProfilerMetric.CountTimeOver5Ms) or 6

    p:AddMessage("|cff66ccffCombatHub v" .. CH.VERSION .. "|r Performance:")
    local getCanonicalName = (type(C_AddOns) == "table" and type(C_AddOns.GetAddOnName) == "function") and C_AddOns.GetAddOnName or nil
    local i
    for i = 1, table.getn(PERF_ADDONS) do
        local name = PERF_ADDONS[i]
        if getCanonicalName then
            local ok, canonical = pcall(getCanonicalName, name)
            if ok and type(canonical) == "string" and canonical ~= "" then
                name = canonical
            end
        end
        local loaded = (IsAddOnLoaded and IsAddOnLoaded(name))
        if not loaded and name == "vampify" and IsAddOnLoaded and IsAddOnLoaded("Vampify") then
            name = "Vampify"
            loaded = true
        end
        if loaded then
            local line = "  " .. name .. ":"
            if hasMem then
                local mem = GetAddOnMemoryUsage(name) or 0
                line = line .. " |cffffff00" .. string.format("%.1f KB", mem) .. "|r"
            end
            if hasProfiler then
                local avg   = C_AddOnProfiler.GetAddOnMetric(name, mRecent) or 0
                local enc   = C_AddOnProfiler.GetAddOnMetric(name, mEnc) or 0
                local peak  = C_AddOnProfiler.GetAddOnMetric(name, mPeak) or 0
                local over5 = C_AddOnProfiler.GetAddOnMetric(name, mOver5) or 0
                line = line .. " | Avg |cff33ff33" .. string.format("%.2fms", avg)
                    .. "|r | Enc |cff66ccff" .. string.format("%.2fms", enc)
                    .. "|r | Peak |cffffcc00" .. string.format("%.2fms", peak)
                    .. "|r | >5ms: " .. tostring(over5)
            elseif cpuEnabled then
                local cpu = GetAddOnCPUUsage(name) or 0
                line = line .. " | |cff33ff33" .. string.format("%.2f ms", cpu) .. "|r"
            end
            p:AddMessage(line)
        else
            p:AddMessage("  " .. name .. ": |cff888888not loaded|r")
        end
    end

    if not hasProfiler then
        if cpuEnabled and type(GetFrameCPUUsage) == "function" then
            local ms, calls = GetFrameCPUUsage(hubFrame, false)
            p:AddMessage("  CombatHubFrame: |cff33ff33" .. string.format("%.2f ms", ms or 0) .. "|r (" .. tostring(calls or 0) .. " calls)")
        elseif not cpuEnabled then
            p:AddMessage("  CPU profiling is OFF (run |cffffff00/console scriptProfile 1|r then |cffffff00/reload|r to measure ms).")
        end
    end
end

function CH:PrintStatus()
    if not DEFAULT_CHAT_FRAME then return end
    local p = DEFAULT_CHAT_FRAME
    p:AddMessage("|cff66ccffCombatHub v" .. CH.VERSION .. "|r Status:")
    p:AddMessage("  Mods: Nampower=" .. FormatNampowerVersion()
        .. ", SuperWoW=" .. tostring(CH.mods.superwow)
        .. ", ClassicAPI=" .. FormatClassicAPIVersion()
        .. ", DPSLog=" .. tostring(CH.mods.dpslog))
    p:AddMessage("  Active hub events: |cffffff00" .. tostring(CH.stats.registeredEvents)
        .. "|r | Dispatched: |cff33ff33" .. tostring(CH.stats.dispatched)
        .. "|r | Filtered out: |cff99ccff" .. tostring(CH.stats.filteredOut)
        .. "|r | Errors: |cffff6666" .. tostring(CH.stats.errors) .. "|r")
    p:AddMessage("  Caches: GUID=" .. tostring(guidNameCount)
        .. ", Roster=" .. tostring(rosterCacheCount)
        .. ", Spell=" .. tostring(spellCacheCount))

    local n = table.getn(subscriberOrder)
    if n == 0 then
        p:AddMessage("  Subscribers: |cffff8800none|r")
    else
        p:AddMessage("  Subscribers (" .. tostring(n) .. "):")
        local i
        for i = 1, n do
            local sub = subscribers[subscriberOrder[i]]
            if sub then
                p:AddMessage("    - |cff33ff33" .. sub.name .. "|r ("
                    .. tostring(table.getn(sub.events)) .. " events, filter="
                    .. tostring(sub.filter or "all") .. ")")
            end
        end
    end
end

SLASH_COMBATHUB1 = "/combathub"
SLASH_COMBATHUB2 = "/chub"
SlashCmdList["COMBATHUB"] = function(msg)
    local cmd = string.lower(string.gsub(msg or "", "^%s*(.-)%s*$", "%1"))
    if cmd == "trace" then
        CH.debugTrace = not CH.debugTrace
        if DEFAULT_CHAT_FRAME then
            DEFAULT_CHAT_FRAME:AddMessage("|cff66ccffCombatHub|r trace: " .. (CH.debugTrace and "|cff33ff33ON|r" or "|cffff3333OFF|r"))
        end
    elseif cmd == "clear" then
        CH:ClearCaches()
        if DEFAULT_CHAT_FRAME then
            DEFAULT_CHAT_FRAME:AddMessage("|cff66ccffCombatHub|r: GUID and Spell caches cleared.")
        end
    elseif cmd == "perf" then
        CH:PrintPerf()
    else
        CH:PrintStatus()
    end
end
