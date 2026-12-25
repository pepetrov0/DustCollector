local ADDON_NAME = ...

local TAG = "|cff33ff99Dust Collector|r"
local ADDON_VERSION = GetAddOnMetadata("DustCollector", "Version") or "?"

local DEFAULTS = {
    enabled    = false,
    maxQuality = 2, -- 2 = Uncommon (green)
}

local QUALITY_NAMES = {
    [0] = "Poor",
    [1] = "Common",
    [2] = "Uncommon",
    [3] = "Rare",
    [4] = "Epic",
}

local QUALITY_ALIASES = {
    poor = 0,     gray = 0,   grey = 0,
    common = 1,   white = 1,
    uncommon = 2, green = 2,
    rare = 3,     blue = 3,
    epic = 4,     purple = 4,
}

local ROLL_PASS        = 0
local ROLL_GREED       = 2
local ROLL_DISENCHANT  = 3

local db
local ignore, autopass -- account-wide, unlike db
local pending = {} -- rollIDs that we rolled on ourselves
local rolling = nil -- true while RollOnLoot() is executing, see HandleRoll

local function Print(msg)
    DEFAULT_CHAT_FRAME:AddMessage(TAG .. " " .. msg)
end

local function QualityText(q)
    local name = QUALITY_NAMES[q] or tostring(q)
    local c = ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[q]
    if c and c.hex then
        return c.hex .. name .. "|r"
    end
    return name
end

local function InitDB()
    DustCollectorDB = DustCollectorDB or {}
    for k, v in pairs(DEFAULTS) do
        if DustCollectorDB[k] == nil then
            DustCollectorDB[k] = v
        end
    end
    db = DustCollectorDB

    DustCollectorAccountDB = DustCollectorAccountDB or {}
    ignore = DustCollectorAccountDB.ignore or {} -- [itemID] = true
    DustCollectorAccountDB.ignore = ignore
    autopass = DustCollectorAccountDB.autopass or {} -- [itemID] = true
    DustCollectorAccountDB.autopass = autopass
    -- move a list saved per character into the account-wide one
    for id in pairs(db.ignore or {}) do
        ignore[id] = true
    end
    db.ignore = nil
end

------------------------------------------------------------
-- Rolling
------------------------------------------------------------
local function HandleRoll(rollID)
    if not db or not db.enabled then return end

    local _, itemName, _, quality, _, _, canGreed, canDisenchant = GetLootRollItemInfo(rollID)
    if not quality then return end

    -- Fetch the link before rolling: RollOnLoot fires CANCEL_LOOT_ROLL
    -- synchronously and roll data may be gone afterwards.
    local link = GetLootRollItemLink(rollID)
    local itemID = link and tonumber(link:match("item:(%d+)"))
    if itemID and ignore[itemID] then return end

    local rollType, action
    -- listed items are passed whatever their rarity
    if itemID and autopass[itemID] then
        rollType, action = ROLL_PASS, "Passed on"
    elseif quality > db.maxQuality then
        return
    elseif canDisenchant then
        rollType, action = ROLL_DISENCHANT, "Rolled disenchant on"
    elseif canGreed then
        rollType, action = ROLL_GREED, "Rolled greed on"
    else
        return
    end

    local itemText = link or itemName or "?"

    -- Events fired by RollOnLoot dispatch synchronously, so set the flag first
    -- and guard the handler: without it, the CANCEL_LOOT_ROLL fired by our own
    -- roll would erase pending[rollID] before the bind prompt ever gets seen.
    pending[rollID] = true
    rolling = true
    Print(action .. " " .. itemText)
    RollOnLoot(rollID, rollType)
    rolling = nil

    if not GetLootRollItemInfo(rollID) then
        -- No bind prompt was triggered: the roll resolved already, drop the flag
        pending[rollID] = nil
    end
end

-- hidden tooltip: showing an uncached item in it makes the client ask the server
local scanner = CreateFrame("GameTooltip", "DustCollectorScanTooltip", nil, "GameTooltipTemplate")

local function ItemText(id)
    local _, link = GetItemInfo(id)
    if link then return link end

    scanner:SetOwner(UIParent, "ANCHOR_NONE")
    scanner:SetHyperlink("item:" .. id)
    -- the answer arrives later, so show a clickable placeholder for now
    return string.format("|Hitem:%d|h[item %d]|h", id, id)
end

------------------------------------------------------------
-- Events
------------------------------------------------------------
local frame = CreateFrame("Frame")

local queue = {} -- rollIDs waiting to be handled on the next frame

local function OnUpdate(self)
    self:SetScript("OnUpdate", nil)
    for _, rollID in ipairs(queue) do
        HandleRoll(rollID)
    end
    wipe(queue) -- reuse the table instead of allocating one per roll
end

frame:RegisterEvent("ADDON_LOADED")
frame:RegisterEvent("PLAYER_LOGIN")
frame:RegisterEvent("START_LOOT_ROLL")
frame:RegisterEvent("CONFIRM_LOOT_ROLL")
frame:RegisterEvent("CONFIRM_DISENCHANT_ROLL") -- disenchant prompts use this one
frame:RegisterEvent("CANCEL_LOOT_ROLL")

frame:SetScript("OnEvent", function(self, event, arg1, arg2)
    if event == "ADDON_LOADED" then
        if arg1 == ADDON_NAME then
            InitDB()
            Print("v" .. ADDON_VERSION .. " loaded. /dc for help.")
            self:UnregisterEvent("ADDON_LOADED")
        end

    elseif event == "PLAYER_LOGIN" then
        -- fetch missing names now so /dc list has them when asked
        for _, list in ipairs({ ignore, autopass }) do
            for id in pairs(list) do
                ItemText(id)
            end
        end

    elseif event == "START_LOOT_ROLL" then
        pending[arg1] = nil -- clear any stale entry from an earlier roll
        -- Don't roll inside this handler: rolling makes the client fire
        -- CANCEL_LOOT_ROLL immediately, and if that happens before other
        -- addons (e.g. ElvUI's roll bars) have processed START_LOOT_ROLL,
        -- they never see the cancel and their frame stays up forever.
        -- Defer to the next frame instead.
        queue[#queue + 1] = arg1
        self:SetScript("OnUpdate", OnUpdate)

    elseif event == "CONFIRM_LOOT_ROLL" or event == "CONFIRM_DISENCHANT_ROLL" then
        -- A roll on a bind-on-pickup item is awaiting confirmation. Greed
        -- prompts fire CONFIRM_LOOT_ROLL, disenchant prompts fire
        -- CONFIRM_DISENCHANT_ROLL (FrameXML/UIParent.lua: both show the
        -- StaticPopupDialogs["CONFIRM_LOOT_ROLL"] popup).
        -- Only auto-confirm bind prompts for rolls we made ourselves
        if pending[arg1] then
            ConfirmLootRoll(arg1, arg2)
            StaticPopup_Hide("CONFIRM_LOOT_ROLL", arg1) -- arg1 == dialog.data
            pending[arg1] = nil
        end

    elseif event == "CANCEL_LOOT_ROLL" then
        -- Ignore the synchronous cancel caused by our own RollOnLoot call so
        -- the flag survives until the bind prompt fires (or resolves).
        if not rolling then
            pending[arg1] = nil
        end
    end
end)

------------------------------------------------------------
-- Slash commands
------------------------------------------------------------
local function PrintStatus()
    Print(string.format("%s, rolling on items up to %s.",
        db.enabled and "|cff00ff00ON|r" or "|cffff0000OFF|r",
        QualityText(db.maxQuality)))
end

local function PrintHelp()
    Print("commands:")
    DEFAULT_CHAT_FRAME:AddMessage("  /dc on | off | toggle  - enable or disable")
    DEFAULT_CHAT_FRAME:AddMessage("  /dc <rarity>  - set max quality (e.g. /dc blue or /dc 3)")
    DEFAULT_CHAT_FRAME:AddMessage("  /dc ignore <item>  - never auto-roll this item (link or ID)")
    DEFAULT_CHAT_FRAME:AddMessage("  /dc pass <item>  - always pass on this item, any rarity")
    DEFAULT_CHAT_FRAME:AddMessage("  /dc remove <item>  - take it off either list")
    DEFAULT_CHAT_FRAME:AddMessage("  /dc list  - show ignored and auto-passed items")
    DEFAULT_CHAT_FRAME:AddMessage("  /dc status  - show current settings")
end

-- value is a bare item ID or one or more shift-clicked item links
-- with a list: add to it; without: remove from both. An item is on one list at most.
local function SetListed(value, list, cmd, done)
    local ids = {}
    for id in value:gmatch("item:(%d+)") do
        ids[#ids + 1] = tonumber(id)
    end
    ids[1] = ids[1] or tonumber(value:match("^%d+$"))

    if not ids[1] then
        Print("shift-click an item or give its ID, e.g. /dc " .. cmd .. " 12345.")
        return
    end

    for _, id in ipairs(ids) do
        ignore[id], autopass[id] = nil, nil
        if list then list[id] = true end
        Print(done .. ItemText(id))
    end
end

local function PrintList(list, name, title)
    if not next(list) then
        Print(name .. " list is empty.")
        return
    end

    Print(title)
    for id in pairs(list) do
        DEFAULT_CHAT_FRAME:AddMessage("- " .. ItemText(id))
    end
end

local function SetRarity(value)
    local q = QUALITY_ALIASES[value] or tonumber(value)
    if not QUALITY_NAMES[q or ""] then
        Print("unknown rarity '" .. value .. "'. Use poor, common, uncommon, rare, epic (or 0-4).")
        return
    end

    db.maxQuality = q
    PrintStatus()
end

SLASH_DUSTCOLLECTOR1 = "/dustcollector"
SLASH_DUSTCOLLECTOR2 = "/dc"

SlashCmdList["DUSTCOLLECTOR"] = function(msg)
    if not db then return end

    msg = (msg or ""):lower()
    local cmd, arg = msg:match("^(%S*)%s*(.-)$")

    if cmd == "on" then
        db.enabled = true
        PrintStatus()

    elseif cmd == "off" then
        db.enabled = false
        PrintStatus()

    elseif cmd == "toggle" then
        db.enabled = not db.enabled
        PrintStatus()

    elseif cmd == "ignore" then
        SetListed(arg, ignore, cmd, "will never auto-roll ")

    elseif cmd == "pass" then
        SetListed(arg, autopass, cmd, "will always pass on ")

    elseif cmd == "remove" then
        SetListed(arg, nil, cmd, "removed from your lists: ")

    elseif cmd == "list" then
        PrintList(ignore, "ignore", "never auto-rolls on:")
        PrintList(autopass, "auto-pass", "always passes on:")

    elseif cmd == "status" then
        PrintStatus()

    elseif cmd == "" then
        PrintStatus()
        PrintHelp()

    else
        -- /dc blue, /dc 3, ...
        SetRarity(cmd)
    end
end
