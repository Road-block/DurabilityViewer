-- ==========================================================
-- Durability Viewer v5.1
-- ==========================================================

local ADDON_NAME = "DurabilityViewer"

local slots = {
    {id = 1, name = "Head"}, {id = 3, name = "Shoulder"}, {id = 5, name = "Chest"},
    {id = 6, name = "Waist"}, {id = 7, name = "Legs"}, {id = 8, name = "Feet"},
    {id = 9, name = "Wrist"}, {id = 10, name = "Hands"}, {id = 16, name = "Main Hand"},
    {id = 17, name = "Off Hand"}, {id = 18, name = "Ranged"}
}

local iconFrames = {}
local eventFrame = CreateFrame("Frame")
local containerFrame
local refreshOptionsFunc
local optionsCategory
local arrowFrame
local navDriver
local inCombat = false

-- Navigation state
local targetVendor    -- learned vendor table we're navigating to
local targetMap       -- map ID the vendor was learned on
local targetName      -- vendor name (used to find its nameplate)
local tomTomUID       -- TomTom waypoint we added, so we can remove it
local weSetWaypoint   -- true if we placed the Blizzard user waypoint
local navCacheMap, navCacheX, navCacheY -- vendor position converted to the player's current map

-- Forward declarations (defined further down)
local NavigateToVendor
local StopNavigation
local RefreshMapPins

-- Layout configurations
local LAYOUT_VERTICAL = "vertical"
local LAYOUT_HORIZONTAL = "horizontal"
local LAYOUT_GRID = "grid"
local LAYOUT_CUSTOM = "custom"
local ICON_SIZE = 30
local PADDING = 5
local LABEL_SPACE = 10 -- room for the % text under each icon

local ARRIVAL_YARDS = 5
local ANVIL_TEXTURE = "Interface\\Icons\\Trade_BlackSmithing"

local DEFAULTS = {
    isEnabled = true,
    unlocked = false,
    layout = LAYOUT_VERTICAL,
    gridCols = 3,
    hideAtMax = false,
    hideInCombat = false,
    hideOutsideCity = false,
    showMapPins = true,
    autoRepair = false,
    autoRepairThreshold = 25, -- repair when any item is at or below this %
}

local function Print(msg)
    print("|cFF00FF00[DurabilityViewer]|r " .. msg)
end

local function IsSecret(value)
    if not (issecretvalue or canaccessvalue) then return false end -- not a secret aware client
    if issecretvalue then return issecretvalue(value) end
    if canaccessvalue then return not canaccessvalue(value) end
    return true -- bias towards safety
end

local function GetCVarSafe(name)
    if C_CVar and C_CVar.GetCVar then return C_CVar.GetCVar(name) end
    if GetCVar then return GetCVar(name) end
end

local function SetCVarSafe(name, value)
    if C_CVar and C_CVar.SetCVar then
        C_CVar.SetCVar(name, value)
    elseif SetCVar then
        SetCVar(name, value)
    end
end

-- ----------------------------------------------------------
-- Map math
-- ----------------------------------------------------------

-- Size of a map in yards (width, height). Map coordinates are 0-1 on each
-- axis, and maps are rarely square, so distances/angles must be scaled.
local mapSizeCache = {}
local function GetMapSizeYards(mapID)
    local cached = mapSizeCache[mapID]
    if cached then return cached[1], cached[2] end

    local w, h
    if C_Map.GetMapWorldSize then
        w, h = C_Map.GetMapWorldSize(mapID)
    end
    if (not w or w == 0) and C_Map.GetWorldPosFromMapPos and CreateVector2D then
        local _, p0 = C_Map.GetWorldPosFromMapPos(mapID, CreateVector2D(0, 0))
        local _, p1 = C_Map.GetWorldPosFromMapPos(mapID, CreateVector2D(1, 1))
        if p0 and p1 then
            -- World X runs north/south and world Y east/west
            w = math.abs(p1.y - p0.y)
            h = math.abs(p1.x - p0.x)
        end
    end
    if not w or w == 0 or not h or h == 0 then
        return nil
    end
    mapSizeCache[mapID] = { w, h }
    return w, h
end

-- Offset between two points on a map, in yards (east, south)
local function MapDeltaYards(mapID, x1, y1, x2, y2)
    local w, h = GetMapSizeYards(mapID)
    if not w then
        -- Unknown size: rough guess that keeps relative ordering sane
        w, h = 1000, 1000
    end
    return (x2 - x1) * w, (y2 - y1) * h
end

-- Position of a vendor (learned on vendorMapID) on displayMapID, or nil if
-- it isn't on that map. Lets city vendors show up on the zone map, etc.
local function VendorPosOnMap(vendorMapID, vendor, displayMapID)
    if vendorMapID == displayMapID then return vendor.x, vendor.y end
    if not (C_Map.GetWorldPosFromMapPos and C_Map.GetMapPosFromWorldPos and CreateVector2D) then return end
    local continentID, worldPos = C_Map.GetWorldPosFromMapPos(vendorMapID, CreateVector2D(vendor.x, vendor.y))
    if not continentID or not worldPos then return end
    local _, mapPos = C_Map.GetMapPosFromWorldPos(continentID, worldPos, displayMapID)
    if not mapPos then return end
    local x, y = mapPos.x, mapPos.y
    if not x or x < 0 or x > 1 or y < 0 or y > 1 then return end
    return x, y
end

-- ----------------------------------------------------------
-- Navigation arrow
-- ----------------------------------------------------------
local function InitializeArrow()
    if arrowFrame then return end

    -- Pointer arrow with "Name (NN yd)" right next to it, no box
    arrowFrame = CreateFrame("Frame", "DuraRepairArrow", UIParent)
    arrowFrame:SetSize(200, 28)
    arrowFrame:SetPoint("TOP", UIParent, "TOP", 0, -120)
    arrowFrame:SetFrameStrata("TOOLTIP")
    arrowFrame:Hide()

    arrowFrame.arrow = arrowFrame:CreateTexture(nil, "OVERLAY")
    arrowFrame.arrow:SetPoint("LEFT", arrowFrame, "LEFT", 0, 0)
    if arrowFrame.arrow.SetAtlas and C_Texture and C_Texture.GetAtlasInfo
        and C_Texture.GetAtlasInfo("UI-HUD-Minimap-Arrow-Player") then
        arrowFrame.arrow:SetAtlas("UI-HUD-Minimap-Arrow-Player", false)
    else
        arrowFrame.arrow:SetTexture("Interface\\Minimap\\MinimapArrow")
    end
    arrowFrame.arrow:SetSize(28, 28)

    arrowFrame.text = arrowFrame:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    arrowFrame.text:SetPoint("LEFT", arrowFrame.arrow, "RIGHT", 6, 0)

    -- Resize so the arrow + text stay centered on screen as the text changes
    arrowFrame.SetNavText = function(self, text, showArrow)
        self.text:SetText(text)
        self.arrow:SetShown(showArrow)
        self.text:ClearAllPoints()
        if showArrow then
            self.text:SetPoint("LEFT", self.arrow, "RIGHT", 6, 0)
            self:SetWidth(28 + 6 + self.text:GetStringWidth())
        else
            self.text:SetPoint("LEFT", self, "LEFT", 0, 0)
            self:SetWidth(self.text:GetStringWidth())
        end
    end

    -- The update loop runs on a separate, always-shown frame so the arrow can
    -- come back after being hidden (e.g. leaving and re-entering the zone).
    navDriver = CreateFrame("Frame")
    navDriver:Hide()
    navDriver:SetScript("OnUpdate", function()
        if not targetVendor then
            arrowFrame:Hide()
            navDriver:Hide()
            return
        end

        local mapID = C_Map.GetBestMapForUnit("player")
        local pos = mapID and C_Map.GetPlayerMapPosition(mapID, "player")
        if not pos then
            arrowFrame:Hide()
            return
        end

        if navCacheMap ~= mapID then
            navCacheMap = mapID
            navCacheX, navCacheY = VendorPosOnMap(targetMap, targetVendor, mapID)
        end
        if not navCacheX then
            arrowFrame:Hide() -- vendor isn't on the map we're standing on
            return
        end

        arrowFrame:Show()

        local east, south = MapDeltaYards(mapID, pos.x, pos.y, navCacheX, navCacheY)
        local dist = math.sqrt(east * east + south * south)

        if dist < ARRIVAL_YARDS then
            arrowFrame:SetNavText(string.format("|cFF00FF00At %s!|r", targetName or "Vendor"), false)
            return
        end

        arrowFrame:SetNavText(string.format("%s (%.0f yd)", targetName or "Repair", dist), true)

        local facing = GetPlayerFacing and GetPlayerFacing()
        if facing then
            -- Bearing measured counter-clockwise from north, like GetPlayerFacing
            local bearing = math.atan2(-south, east) - (math.pi / 2)
            arrowFrame.arrow:SetRotation(bearing - facing)
        end
    end)
end

-- ----------------------------------------------------------
-- Friendly nameplates: the overhead anvil lives on the NPC's nameplate,
-- and friendly NPC nameplates are off by default. While navigating we
-- turn them on, make every forced plate invisible (so you don't get health
-- bars over every friendly NPC), and show only our anvil on the vendor.
-- Original CVar values are kept in SavedVariables so a /reload mid-route
-- still restores them.
-- ----------------------------------------------------------
local NAMEPLATE_CVARS = { "nameplateShowFriends", "nameplateShowFriendlyNPCs" }
local pendingNameplateState -- "on" / "off" when a change had to wait for combat to end

-- True when this unit's plate is only visible because we forced it on
local function WeForcedPlateFor(unit)
    local saved = DurabilityViewerDB and DurabilityViewerDB.savedNameplateCVars
    if not saved then return false end
    if UnitIsPlayer(unit) then
        return saved.nameplateShowFriends == "0"
    end
    return saved.nameplateShowFriendlyNPCs == "0" or saved.nameplateShowFriends == "0"
end

local function EnableFriendlyNameplates()
    if DurabilityViewerDB.savedNameplateCVars then
        pendingNameplateState = nil
        return
    end
    if InCombatLockdown() then
        pendingNameplateState = "on"
        return
    end
    local saved = {}
    for _, cv in ipairs(NAMEPLATE_CVARS) do
        local v = GetCVarSafe(cv)
        if v ~= nil then
            saved[cv] = v
            SetCVarSafe(cv, "1")
        end
    end
    -- Forced plates shouldn't steal clicks from the world
    if C_NamePlate and C_NamePlate.GetNamePlateFriendlyClickThrough and C_NamePlate.SetNamePlateFriendlyClickThrough then
        saved.clickThrough = C_NamePlate.GetNamePlateFriendlyClickThrough() and "1" or "0"
        C_NamePlate.SetNamePlateFriendlyClickThrough(true)
    end
    DurabilityViewerDB.savedNameplateCVars = saved
    pendingNameplateState = nil
end

local function RestoreFriendlyNameplates()
    local saved = DurabilityViewerDB.savedNameplateCVars
    if not saved then
        pendingNameplateState = nil
        return
    end
    if InCombatLockdown() then
        pendingNameplateState = "off"
        return
    end
    for _, cv in ipairs(NAMEPLATE_CVARS) do
        if saved[cv] ~= nil then SetCVarSafe(cv, saved[cv]) end
    end
    if saved.clickThrough ~= nil and C_NamePlate and C_NamePlate.SetNamePlateFriendlyClickThrough then
        C_NamePlate.SetNamePlateFriendlyClickThrough(saved.clickThrough == "1")
    end
    DurabilityViewerDB.savedNameplateCVars = nil
    pendingNameplateState = nil
end

-- Update overhead repair icon on a nameplate
local function UpdateNameplateMarker(unit)
    local plate = C_NamePlate.GetNamePlateForUnit(unit)
    if not plate then return end

    local navigating = targetName ~= nil
    if IsSecret(unit) then return end
    local unitName = UnitName(unit)
    if IsSecret(unitName) then return end
    local isVendor = navigating and unitName == targetName
    local canAttack = UnitCanAttack("player", unit)
    if IsSecret(canAttack) then return end
    local friendly = not canAttack

    -- Hide the Blizzard plate (health bar/name) if it's only there because of us
    local hideBar = navigating and friendly and WeForcedPlateFor(unit)
    if plate.UnitFrame then
        if hideBar then
            plate.UnitFrame:SetAlpha(0)
            plate.duraHidden = true
        elseif plate.duraHidden then
            plate.UnitFrame:SetAlpha(1)
            plate.duraHidden = nil
        end
    end

    if isVendor then
        if not plate.duraRepairIcon then
            local icon = plate:CreateTexture(nil, "OVERLAY")
            icon:SetSize(36, 36)
            icon:SetPoint("BOTTOM", plate, "TOP", 0, 10)
            icon:SetTexture(ANVIL_TEXTURE)
            icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
            plate.duraRepairIcon = icon
        end
        plate.duraRepairIcon:Show()
    elseif plate.duraRepairIcon then
        plate.duraRepairIcon:Hide()
    end
end

-- Put a recycled plate back the way Blizzard left it
local function ResetNameplate(unit)
    local plate = C_NamePlate.GetNamePlateForUnit(unit)
    if not plate then return end
    if plate.duraHidden and plate.UnitFrame then
        plate.UnitFrame:SetAlpha(1)
        plate.duraHidden = nil
    end
    if plate.duraRepairIcon then plate.duraRepairIcon:Hide() end
end

local function RefreshAllNameplates()
    if not (C_NamePlate and C_NamePlate.GetNamePlates) then return end
    for _, np in ipairs(C_NamePlate.GetNamePlates()) do
        local unit = np.namePlateUnitToken
        if unit then UpdateNameplateMarker(unit) end
    end
end

-- ----------------------------------------------------------
-- World map anvil pins
-- Every learned vendor gets an anvil on the world map. Vendors learned on
-- one map (e.g. a city) also show on parent maps via world coordinates.
-- The vendor you're navigating to is drawn larger with a gold ring.
-- Left-click a pin to navigate there, right-click it to stop.
-- ----------------------------------------------------------
-- Uses Blizzard's map data-provider/pin system (the same one HandyNotes and
-- TomTom use), so frame level, zoom scaling and positioning are handled by
-- the map itself. The pin template lives in MapPins.xml.
local MAP_PIN_TEMPLATE = "DurabilityViewerMapPinTemplate"
local MAP_PIN_SIZE = 18
local mapProvider

-- Global because the XML template references it by name. Base pin methods
-- from MapCanvasPinMixin are copied in by InitializeMapPins.
DurabilityViewerMapPinMixin = CreateFromMixins(MapCanvasPinMixin)

function DurabilityViewerMapPinMixin:OnLoad()
    MapCanvasPinMixin.OnLoad(self)
    self:SetSize(MAP_PIN_SIZE, MAP_PIN_SIZE)
    self:UseFrameLevelType("PIN_FRAME_LEVEL_AREA_POI")
    -- Stay about the same size on screen as you zoom in
    self:SetScalingLimits(1, 1.0, 1.2)

    self.ring = self:CreateTexture(nil, "BACKGROUND")
    self.ring:SetPoint("TOPLEFT", -2, 2)
    self.ring:SetPoint("BOTTOMRIGHT", 2, -2)
    self.ring:SetColorTexture(1, 0.82, 0, 1)

    self.icon = self:CreateTexture(nil, "ARTWORK")
    self.icon:SetAllPoints()
    self.icon:SetTexture(ANVIL_TEXTURE)
    self.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
end

function DurabilityViewerMapPinMixin:OnAcquired(vendor, vendorMapID, x, y)
    self.vendor = vendor
    self.vendorMapID = vendorMapID
    local isTarget = (vendor == targetVendor)
    local size = isTarget and MAP_PIN_SIZE * 1.4 or MAP_PIN_SIZE
    self:SetSize(size, size)
    self.ring:SetShown(isTarget)
    self:SetPosition(x, y)
end

function DurabilityViewerMapPinMixin:OnMouseEnter()
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    GameTooltip:AddLine("|cFFFFD100Repair:|r " .. (self.vendor.name or "Vendor"))
    if self.vendor == targetVendor then
        GameTooltip:AddLine("Navigating here. Right-click to stop.", 0.7, 0.7, 0.7)
    else
        GameTooltip:AddLine("Left-click to navigate here.", 0.7, 0.7, 0.7)
    end
    GameTooltip:Show()
end

function DurabilityViewerMapPinMixin:OnMouseLeave()
    if GameTooltip:IsOwned(self) then
        GameTooltip_Hide()
    end
end

function DurabilityViewerMapPinMixin:OnMouseClickAction(button)
    if button == "RightButton" then
        if self.vendor == targetVendor then StopNavigation("Navigation stopped.") end
    elseif button == "LeftButton" then
        NavigateToVendor(self.vendorMapID, self.vendor)
        Print(string.format("Navigating to %s.", self.vendor.name or "vendor"))
    end
end

-- Yields every learned vendor that falls on displayMapID
local function ForEachVendorOnMap(displayMapID, fn)
    for vendorMapID, vendors in pairs(DurabilityViewerDB.learnedVendors or {}) do
        for _, vendor in ipairs(vendors) do
            local x, y = VendorPosOnMap(vendorMapID, vendor, displayMapID)
            if x then fn(vendor, vendorMapID, x, y) end
        end
    end
end

RefreshMapPins = function()
    if mapProvider and mapProvider:GetMap() and mapProvider:GetMap():IsShown() then
        mapProvider:RefreshAllData()
    end
end

local function InitializeMapPins()
    if mapProvider then return end
    if not (WorldMapFrame and WorldMapFrame.AddDataProvider and MapCanvasDataProviderMixin and MapCanvasPinMixin) then
        return
    end

    -- Inherit the base pin behaviour without overwriting our own methods
    for k, v in pairs(MapCanvasPinMixin) do
        if DurabilityViewerMapPinMixin[k] == nil then
            DurabilityViewerMapPinMixin[k] = v
        end
    end

    mapProvider = CreateFromMixins(MapCanvasDataProviderMixin)

    function mapProvider:RemoveAllData()
        self:GetMap():RemoveAllPinsByTemplate(MAP_PIN_TEMPLATE)
    end

    function mapProvider:RefreshAllData()
        self:RemoveAllData()
        if not DurabilityViewerDB or not DurabilityViewerDB.showMapPins then return end
        local map = self:GetMap()
        local displayMapID = map:GetMapID()
        if not displayMapID then return end
        ForEachVendorOnMap(displayMapID, function(vendor, vendorMapID, x, y)
            map:AcquirePin(MAP_PIN_TEMPLATE, vendor, vendorMapID, x, y)
        end)
    end

    WorldMapFrame:AddDataProvider(mapProvider)
end

-- /dura mapdebug: explain why anvils do or don't show on the open map
local function MapDebug()
    Print("Map debug:")
    print("  WorldMapFrame: " .. tostring(WorldMapFrame ~= nil)
        .. ", AddDataProvider: " .. tostring(WorldMapFrame and WorldMapFrame.AddDataProvider ~= nil)
        .. ", pin mixins: " .. tostring(MapCanvasPinMixin ~= nil and MapCanvasDataProviderMixin ~= nil))
    print("  Provider registered: " .. tostring(mapProvider ~= nil)
        .. ", showMapPins: " .. tostring(DurabilityViewerDB.showMapPins))
    local playerMap = C_Map.GetBestMapForUnit("player")
    print("  Player map: " .. tostring(playerMap))
    local total = 0
    for mapID, vendors in pairs(DurabilityViewerDB.learnedVendors or {}) do
        for _, v in ipairs(vendors) do
            total = total + 1
            print(string.format("  Learned: %s on map %s at %.1f, %.1f", tostring(v.name), tostring(mapID), v.x * 100, v.y * 100))
        end
    end
    if total == 0 then print("  No vendors learned yet.") end
    if WorldMapFrame and WorldMapFrame:IsShown() and WorldMapFrame.GetMapID then
        local shown = WorldMapFrame:GetMapID()
        local n = 0
        ForEachVendorOnMap(shown, function() n = n + 1 end)
        print(string.format("  Open map %s: %d vendor(s) should be pinned.", tostring(shown), n))
    else
        print("  Open the world map and run this again to check the shown map.")
    end
end

-- ----------------------------------------------------------
-- Navigation
-- ----------------------------------------------------------
NavigateToVendor = function(vendorMapID, vendor)
    -- Replace any previous TomTom waypoint instead of piling them up
    if tomTomUID and TomTom and TomTom.RemoveWaypoint then
        TomTom:RemoveWaypoint(tomTomUID)
    end
    tomTomUID = nil

    targetVendor = vendor
    targetMap = vendorMapID
    targetName = vendor.name
    navCacheMap = nil

    InitializeArrow()
    navDriver:Show()

    -- Blizzard user waypoint
    weSetWaypoint = false
    if C_Map.CanSetUserWaypointOnMap and C_Map.CanSetUserWaypointOnMap(vendorMapID)
        and UiMapPoint and C_Map.SetUserWaypoint then
        C_Map.SetUserWaypoint(UiMapPoint.CreateFromCoordinates(vendorMapID, vendor.x, vendor.y))
        weSetWaypoint = true
        if C_SuperTrack and C_SuperTrack.SetSuperTrackedUserWaypoint then
            C_SuperTrack.SetSuperTrackedUserWaypoint(true)
        end
    end

    -- TomTom support if installed
    if TomTom and TomTom.AddWaypoint then
        tomTomUID = TomTom:AddWaypoint(vendorMapID, vendor.x, vendor.y, {
            title = "Repair: " .. (vendor.name or "Vendor"),
            persistent = false,
            arrivaldistance = ARRIVAL_YARDS,
        })
    end

    -- Turn on friendly NPC nameplates so the vendor gets an anvil overhead.
    -- Plates that appear after this arrive via NAME_PLATE_UNIT_ADDED.
    EnableFriendlyNameplates()
    RefreshAllNameplates()
    RefreshMapPins()
end

StopNavigation = function(reason)
    if not targetVendor then return end
    targetVendor, targetMap, targetName = nil, nil, nil
    navCacheMap = nil
    if arrowFrame then arrowFrame:Hide() end
    if navDriver then navDriver:Hide() end

    if tomTomUID and TomTom and TomTom.RemoveWaypoint then
        TomTom:RemoveWaypoint(tomTomUID)
    end
    tomTomUID = nil

    if weSetWaypoint and C_Map.ClearUserWaypoint then
        C_Map.ClearUserWaypoint()
    end
    weSetWaypoint = false

    RefreshAllNameplates()        -- clears anvils and un-hides plates
    RestoreFriendlyNameplates()   -- then turn friendly plates back to the user's setting
    RefreshMapPins()
    if reason then Print(reason) end
end

-- Find the closest learned vendor that's on the player's current map
local function PointToRepair()
    local mapID = C_Map.GetBestMapForUnit("player")
    local pos = mapID and C_Map.GetPlayerMapPosition(mapID, "player")
    if not pos then
        print("|cFFFFCC00[DurabilityViewer]|r Navigation isn't available here (instances have no map position).")
        return
    end

    local closestVendor, closestMap
    local minDistance = math.huge

    for vendorMapID, vendors in pairs(DurabilityViewerDB.learnedVendors or {}) do
        for _, v in ipairs(vendors) do
            local x, y = VendorPosOnMap(vendorMapID, v, mapID)
            if x then
                local east, south = MapDeltaYards(mapID, pos.x, pos.y, x, y)
                local d = east * east + south * south
                if d < minDistance then
                    minDistance = d
                    closestVendor, closestMap = v, vendorMapID
                end
            end
        end
    end

    if not closestVendor then
        print("|cFFFF0000[DurabilityViewer]|r No known repair vendors in this zone yet. Speak to any repair vendor once to automatically learn their location!")
        return
    end

    NavigateToVendor(closestMap, closestVendor)
    Print(string.format("Finding closest repair: %s!", closestVendor.name or "vendor"))
end

-- Automatically record repair vendors when interacting with them
local function LearnVendorIfCanRepair()
    if not (CanMerchantRepair and CanMerchantRepair()) then return end

    local mapID = C_Map.GetBestMapForUnit("player")
    local pos = mapID and C_Map.GetPlayerMapPosition(mapID, "player")
    if not pos then return end

    local vendorName = UnitName("npc") or "Repair Vendor"
    DurabilityViewerDB.learnedVendors = DurabilityViewerDB.learnedVendors or {}
    DurabilityViewerDB.learnedVendors[mapID] = DurabilityViewerDB.learnedVendors[mapID] or {}
    local list = DurabilityViewerDB.learnedVendors[mapID]

    for _, v in ipairs(list) do
        if v.name == vendorName then
            local east, south = MapDeltaYards(mapID, v.x, v.y, pos.x, pos.y)
            if math.sqrt(east * east + south * south) < 40 then
                -- Same vendor: refine the stored spot (you're standing at it now)
                v.x, v.y = pos.x, pos.y
                return
            end
        end
    end

    table.insert(list, { x = pos.x, y = pos.y, name = vendorName })
    Print(string.format("Saved repair vendor: %s (Zone %d)!", vendorName, mapID))
    RefreshMapPins()
end

-- ----------------------------------------------------------
-- Auto repair
-- ----------------------------------------------------------

-- Lowest durability % across equipped items, or nil if nothing has durability
local function GetLowestDurabilityPercent()
    local lowest
    for _, slotData in ipairs(slots) do
        local current, max = GetInventoryItemDurability(slotData.id)
        if current and max and max > 0 then
            local pct = (current / max) * 100
            if not lowest or pct < lowest then lowest = pct end
        end
    end
    return lowest
end

local function FormatMoney(copper)
    if C_CurrencyInfo and C_CurrencyInfo.GetCoinTextureString then return C_CurrencyInfo.GetCoinTextureString(copper) end
    if GetCoinTextureString then return GetCoinTextureString(copper) end
    return string.format("%dg %ds %dc", math.floor(copper / 10000), math.floor(copper / 100) % 100, copper % 100)
end

-- Called when a merchant window opens
local function TryAutoRepair()
    if not DurabilityViewerDB.autoRepair then return end
    if not (CanMerchantRepair and CanMerchantRepair() and GetRepairAllCost and RepairAllItems) then return end

    local cost, canRepair = GetRepairAllCost()
    if not canRepair or not cost or cost <= 0 then return end

    local lowest = GetLowestDurabilityPercent()
    local threshold = DurabilityViewerDB.autoRepairThreshold or DEFAULTS.autoRepairThreshold
    if not lowest or lowest > threshold then return end

    if GetMoney() < cost then
        print(string.format("|cFFFF0000[DurabilityViewer]|r Not enough gold to repair (%s needed).", FormatMoney(cost)))
        return
    end

    RepairAllItems()
    Print(string.format("Repaired all items for %s (lowest item was %.0f%%).", FormatMoney(cost), lowest))
end

-- ----------------------------------------------------------
-- Durability display
-- ----------------------------------------------------------
local function SaveContainerPosition()
    local point, _, relativePoint, xOfs, yOfs = containerFrame:GetPoint()
    DurabilityViewerDB.containerPos = {
        point = point, relativePoint = relativePoint, x = xOfs, y = yOfs
    }
end

local function InitializeContainer()
    containerFrame = CreateFrame("Frame", "DuraContainer", UIParent, "BackdropTemplate")

    if DurabilityViewerDB.containerPos then
        local p = DurabilityViewerDB.containerPos
        containerFrame:SetPoint(p.point, UIParent, p.relativePoint, p.x, p.y)
    else
        containerFrame:SetPoint("CENTER")
    end

    containerFrame:SetBackdrop({
        bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
        edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
        tile = true, tileSize = 16, edgeSize = 16,
        insets = { left = 4, right = 4, top = 4, bottom = 4 }
    })
    containerFrame:SetBackdropColor(0, 0, 0, 0.5)
    containerFrame:SetBackdropBorderColor(1, 1, 1, 0)

    containerFrame:SetMovable(true)
    containerFrame:SetClampedToScreen(true)
    containerFrame:EnableMouse(false)
    containerFrame:RegisterForDrag("LeftButton")
    containerFrame:SetScript("OnDragStart", function(self)
        if DurabilityViewerDB.unlocked then
            self:StartMoving()
        end
    end)
    containerFrame:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        -- We save the position ourselves; don't let the client's layout cache fight it
        self:SetUserPlaced(false)
        SaveContainerPosition()
    end)
end

local function InitializeIcons()
    for i, slotData in ipairs(slots) do
        local f = CreateFrame("Frame", "DuraIcon" .. slotData.id, containerFrame)
        f:SetSize(ICON_SIZE, ICON_SIZE)

        f:SetMovable(true)
        f:EnableMouse(false)
        f:RegisterForDrag("LeftButton")

        f:SetScript("OnDragStart", function(self)
            if not DurabilityViewerDB.unlocked then return end
            if DurabilityViewerDB.layout == LAYOUT_CUSTOM then
                self:StartMoving()
                self.isMoving = true
            else
                containerFrame:StartMoving()
            end
        end)
        f:SetScript("OnDragStop", function(self)
            if self.isMoving then
                self:StopMovingOrSizing()
                self:SetUserPlaced(false)
                self.isMoving = nil
                -- Save relative to the container so the icon stays put when the
                -- container moves or the UI reloads
                DurabilityViewerDB.customPositions[slotData.id] = {
                    x = self:GetLeft() - containerFrame:GetLeft(),
                    y = self:GetTop() - containerFrame:GetTop(),
                    v = 2,
                }
                self:ClearAllPoints()
                self:SetPoint("TOPLEFT", containerFrame, "TOPLEFT",
                    DurabilityViewerDB.customPositions[slotData.id].x,
                    DurabilityViewerDB.customPositions[slotData.id].y)
            else
                containerFrame:StopMovingOrSizing()
                containerFrame:SetUserPlaced(false)
                SaveContainerPosition()
            end
        end)

        f.icon = f:CreateTexture(nil, "ARTWORK")
        f.icon:SetAllPoints()
        f.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)

        f.text = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        f.text:SetPoint("TOP", f, "BOTTOM", 0, -2)

        f.slotId = slotData.id
        f.index = i
        table.insert(iconFrames, f)
    end
end

local function UpdateLayout()
    if not containerFrame then return end

    local layout = DurabilityViewerDB.layout or LAYOUT_VERTICAL
    local cols = math.max(1, DurabilityViewerDB.gridCols or 3)

    local activeCount = 0
    local maxCols, maxRows = 0, 0

    for _, f in ipairs(iconFrames) do
        local current, max = GetInventoryItemDurability(f.slotId)
        local texture = GetInventoryItemTexture("player", f.slotId)
        if texture and current and max and max > 0 then
            if not DurabilityViewerDB.unlocked and DurabilityViewerDB.hideAtMax and current == max then
                f.isActive = false
            else
                activeCount = activeCount + 1
                f.isActive = true
            end
        else
            f.isActive = false
        end
    end

    local currentActiveIndex = 0
    local customRight, customBottom = 0, 0

    for _, f in ipairs(iconFrames) do
        if not f.isMoving then
            f:ClearAllPoints()
        end

        if f.isActive and not f.isMoving then
            currentActiveIndex = currentActiveIndex + 1

            if layout == LAYOUT_HORIZONTAL then
                f:SetPoint("TOPLEFT", PADDING + ((currentActiveIndex - 1) * (ICON_SIZE + PADDING)), -PADDING)
                maxCols = activeCount
                maxRows = 1

            elseif layout == LAYOUT_GRID then
                local row = math.floor((currentActiveIndex - 1) / cols)
                local col = (currentActiveIndex - 1) % cols
                f:SetPoint("TOPLEFT", PADDING + (col * (ICON_SIZE + PADDING)), -PADDING - (row * (ICON_SIZE + PADDING + LABEL_SPACE)))
                maxCols = math.min(activeCount, cols)
                maxRows = math.ceil(activeCount / cols)

            elseif layout == LAYOUT_CUSTOM then
                local p = DurabilityViewerDB.customPositions[f.slotId]
                local x, y
                if p and p.v == 2 then
                    x, y = p.x, p.y
                else
                    -- Not placed yet (or saved by an old version): start in a column
                    x = PADDING
                    y = -PADDING - ((f.index - 1) * (ICON_SIZE + PADDING + LABEL_SPACE))
                end
                f:SetPoint("TOPLEFT", containerFrame, "TOPLEFT", x, y)
                customRight = math.max(customRight, x + ICON_SIZE)
                customBottom = math.max(customBottom, -y + ICON_SIZE + LABEL_SPACE)

            else -- vertical
                f:SetPoint("TOPLEFT", PADDING, -PADDING - ((currentActiveIndex - 1) * (ICON_SIZE + PADDING + LABEL_SPACE)))
                maxCols = 1
                maxRows = activeCount
            end
        end
    end

    if layout == LAYOUT_CUSTOM then
        containerFrame:SetSize(math.max(60, customRight + PADDING), math.max(60, customBottom + PADDING))
    elseif activeCount > 0 then
        local width = (maxCols * ICON_SIZE) + (math.max(0, maxCols - 1) * PADDING) + (PADDING * 2)
        local height = (maxRows * ICON_SIZE) + (math.max(0, maxRows - 1) * (PADDING + LABEL_SPACE)) + (PADDING * 2) + LABEL_SPACE
        containerFrame:SetSize(width, height)
    else
        containerFrame:SetSize(60, 60)
    end
end

local function UpdateLockState()
    local unlocked = DurabilityViewerDB.unlocked
    containerFrame:EnableMouse(unlocked)
    if unlocked then
        containerFrame:SetBackdropColor(0, 0, 0, 0.8)
        containerFrame:SetBackdropBorderColor(1, 0, 0, 1)
    else
        containerFrame:SetBackdropColor(0, 0, 0, 0)
        containerFrame:SetBackdropBorderColor(1, 1, 1, 0)
    end
    for _, f in ipairs(iconFrames) do
        f:EnableMouse(unlocked)
    end
    if refreshOptionsFunc then refreshOptionsFunc() end
end

local function UpdateDurability()
    if not DurabilityViewerDB or not containerFrame then return end
    local shouldShow = (DurabilityViewerDB.isEnabled == true)

    if not DurabilityViewerDB.unlocked then
        if DurabilityViewerDB.hideInCombat and (inCombat or InCombatLockdown()) then
            shouldShow = false
        end
        if DurabilityViewerDB.hideOutsideCity and not IsResting() then
            shouldShow = false
        end
    end

    if shouldShow then
        containerFrame:Show()
        UpdateLayout()

        for _, f in ipairs(iconFrames) do
            if f.isActive then
                local current, max = GetInventoryItemDurability(f.slotId)
                f.icon:SetTexture(GetInventoryItemTexture("player", f.slotId))
                local percent = (current / max) * 100

                local colorCode = "|cFF00FF00" -- Green
                if percent < 20 then
                    colorCode = "|cFFFF0000" -- Red
                elseif percent < 50 then
                    colorCode = "|cFFFFFF00" -- Yellow
                end

                f.text:SetText(string.format("%s%.0f%%|r", colorCode, percent))
                f:Show()
            else
                f:Hide()
            end
        end
    else
        containerFrame:Hide()
    end
    if refreshOptionsFunc then refreshOptionsFunc() end
end

-- ----------------------------------------------------------
-- Settings panel
-- ----------------------------------------------------------
local function OpenSettingsWindow()
    if Settings and Settings.OpenToCategory then
        if SettingsPanel and not SettingsPanel:IsShown() then
            ShowUIPanel(SettingsPanel)
        end
        if optionsCategory and optionsCategory.GetID then
            Settings.OpenToCategory(optionsCategory:GetID())
        else
            Settings.OpenToCategory("Durability Viewer")
        end
    elseif InterfaceOptionsFrame_OpenToCategory then
        -- Called twice on purpose: the first call can land on the wrong page
        InterfaceOptionsFrame_OpenToCategory("Durability Viewer")
        InterfaceOptionsFrame_OpenToCategory("Durability Viewer")
    end
end

local function CheckboxTemplate()
    if C_XMLUtil and C_XMLUtil.GetTemplateInfo and not C_XMLUtil.GetTemplateInfo("InterfaceOptionsCheckButtonTemplate") then
        return "UICheckButtonTemplate"
    end
    return "InterfaceOptionsCheckButtonTemplate"
end

local function CreateOptionsPanel()
    local panel = CreateFrame("Frame", "DurabilityViewerOptions")
    panel.name = "Durability Viewer"

    local title = panel:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
    title:SetPoint("TOPLEFT", 16, -16)
    title:SetText("Durability Viewer Settings")

    local template = CheckboxTemplate()
    local function CreateCheckbox(name, labelText, onClick)
        local cb = CreateFrame("CheckButton", name, panel, template)
        local fontstring = _G[name .. "Text"] or cb.Text
        if not fontstring then
            fontstring = cb:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
            fontstring:SetPoint("LEFT", cb, "RIGHT", 4, 0)
            cb.Text = fontstring
        end
        fontstring:SetText(labelText)
        cb:SetScript("OnClick", function(self)
            local checked = (self:GetChecked() == true or self:GetChecked() == 1)
            onClick(self, checked)
        end)
        return cb
    end

    local cbEnable = CreateCheckbox("DuraOptEnable", "Enable Durability Viewer", function(self, checked)
        DurabilityViewerDB.isEnabled = checked
        UpdateDurability()
    end)
    cbEnable:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -20)

    local cbUnlock = CreateCheckbox("DuraOptUnlock", "Unlock Container (Move Mode)", function(self, checked)
        DurabilityViewerDB.unlocked = checked
        UpdateLockState()
        UpdateDurability()
    end)
    cbUnlock:SetPoint("TOPLEFT", cbEnable, "BOTTOMLEFT", 0, -10)

    local cbHideMax = CreateCheckbox("DuraOptHideMax", "Hide item slots that are at 100% durability", function(self, checked)
        DurabilityViewerDB.hideAtMax = checked
        UpdateDurability()
    end)
    cbHideMax:SetPoint("TOPLEFT", cbUnlock, "BOTTOMLEFT", 0, -10)

    local cbHideCombat = CreateCheckbox("DuraOptHideCombat", "Hide overall overlay while in combat", function(self, checked)
        DurabilityViewerDB.hideInCombat = checked
        UpdateDurability()
    end)
    cbHideCombat:SetPoint("TOPLEFT", cbHideMax, "BOTTOMLEFT", 0, -10)

    local cbHideCity = CreateCheckbox("DuraOptHideCity", "Hide outside rested areas (only show in cities/inns)", function(self, checked)
        DurabilityViewerDB.hideOutsideCity = checked
        UpdateDurability()
    end)
    cbHideCity:SetPoint("TOPLEFT", cbHideCombat, "BOTTOMLEFT", 0, -10)

    local cbMapPins = CreateCheckbox("DuraOptMapPins", "Show known repair vendors on the world map", function(self, checked)
        DurabilityViewerDB.showMapPins = checked
        RefreshMapPins()
    end)
    cbMapPins:SetPoint("TOPLEFT", cbHideCity, "BOTTOMLEFT", 0, -10)

    local cbAutoRepair = CreateCheckbox("DuraOptAutoRepair", "Auto repair at vendors (uses your gold)", function(self, checked)
        DurabilityViewerDB.autoRepair = checked
    end)
    cbAutoRepair:SetPoint("TOPLEFT", cbMapPins, "BOTTOMLEFT", 0, -10)

    -- Threshold slider, built by hand so it works without OptionsSliderTemplate
    local sliderLabel = panel:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    sliderLabel:SetPoint("TOPLEFT", cbAutoRepair, "BOTTOMLEFT", 30, -8)

    local slider = CreateFrame("Slider", "DuraOptRepairThreshold", panel, "BackdropTemplate")
    slider:SetOrientation("HORIZONTAL")
    slider:SetSize(220, 17)
    slider:SetPoint("TOPLEFT", sliderLabel, "BOTTOMLEFT", 0, -6)
    slider:SetBackdrop({
        bgFile = "Interface\\Buttons\\UI-SliderBar-Background",
        edgeFile = "Interface\\Buttons\\UI-SliderBar-Border",
        tile = true, tileSize = 8, edgeSize = 8,
        insets = { left = 3, right = 3, top = 6, bottom = 6 },
    })
    slider:SetThumbTexture("Interface\\Buttons\\UI-SliderBar-Button-Horizontal")
    slider:SetMinMaxValues(5, 100)
    slider:SetValueStep(5)
    if slider.SetObeyStepOnDrag then slider:SetObeyStepOnDrag(true) end
    slider:EnableMouseWheel(true)

    local sliderLow = slider:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    sliderLow:SetPoint("TOPLEFT", slider, "BOTTOMLEFT", 0, -2)
    sliderLow:SetText("5%")
    local sliderHigh = slider:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    sliderHigh:SetPoint("TOPRIGHT", slider, "BOTTOMRIGHT", 0, -2)
    sliderHigh:SetText("100%")

    local function UpdateSliderLabel(value)
        sliderLabel:SetText(string.format("Repair when any item is at or below: |cFFFFFFFF%d%%|r", value))
    end

    slider:SetScript("OnValueChanged", function(self, value)
        value = math.floor(value / 5 + 0.5) * 5
        DurabilityViewerDB.autoRepairThreshold = value
        UpdateSliderLabel(value)
    end)
    slider:SetScript("OnMouseWheel", function(self, delta)
        self:SetValue(self:GetValue() + delta * 5)
    end)

    local layoutLabel = panel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
    layoutLabel:SetPoint("TOPLEFT", cbAutoRepair, "BOTTOMLEFT", 0, -70)
    layoutLabel:SetText("Quick Layout Selection:")

    local function LayoutButton(text, anchor, relPoint, x, y, onClick)
        local b = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
        b:SetSize(100, 25)
        b:SetPoint(relPoint == "BOTTOMLEFT" and "TOPLEFT" or "LEFT", anchor, relPoint, x, y)
        b:SetText(text)
        b:SetScript("OnClick", function() onClick(); UpdateDurability() end)
        return b
    end

    local btnV = LayoutButton("Vertical", layoutLabel, "BOTTOMLEFT", 0, -10, function()
        DurabilityViewerDB.layout = LAYOUT_VERTICAL
    end)
    local btnH = LayoutButton("Horizontal", btnV, "RIGHT", 10, 0, function()
        DurabilityViewerDB.layout = LAYOUT_HORIZONTAL
    end)
    local btnG = LayoutButton("Grid (3x)", btnH, "RIGHT", 10, 0, function()
        DurabilityViewerDB.layout = LAYOUT_GRID
        DurabilityViewerDB.gridCols = 3
    end)
    LayoutButton("Custom", btnG, "RIGHT", 10, 0, function()
        DurabilityViewerDB.layout = LAYOUT_CUSTOM
    end)

    local navLabel = panel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
    navLabel:SetPoint("TOPLEFT", btnV, "BOTTOMLEFT", 0, -20)
    navLabel:SetText("Navigation & Repair:")

    local btnFind = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
    btnFind:SetSize(150, 25)
    btnFind:SetPoint("TOPLEFT", navLabel, "BOTTOMLEFT", 0, -10)
    btnFind:SetText("Find Nearest Repair")
    btnFind:SetScript("OnClick", function() PointToRepair() end)

    local btnStop = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
    btnStop:SetSize(150, 25)
    btnStop:SetPoint("LEFT", btnFind, "RIGHT", 10, 0)
    btnStop:SetText("Stop Navigation")
    btnStop:SetScript("OnClick", function() StopNavigation("Navigation stopped.") end)

    refreshOptionsFunc = function()
        if not DurabilityViewerDB then return end
        cbEnable:SetChecked(DurabilityViewerDB.isEnabled == true)
        cbUnlock:SetChecked(DurabilityViewerDB.unlocked == true)
        cbHideMax:SetChecked(DurabilityViewerDB.hideAtMax == true)
        cbHideCombat:SetChecked(DurabilityViewerDB.hideInCombat == true)
        cbHideCity:SetChecked(DurabilityViewerDB.hideOutsideCity == true)
        cbMapPins:SetChecked(DurabilityViewerDB.showMapPins == true)
        cbAutoRepair:SetChecked(DurabilityViewerDB.autoRepair == true)
        slider:SetValue(DurabilityViewerDB.autoRepairThreshold or DEFAULTS.autoRepairThreshold)
        UpdateSliderLabel(DurabilityViewerDB.autoRepairThreshold or DEFAULTS.autoRepairThreshold)
    end

    panel:SetScript("OnShow", refreshOptionsFunc)
    panel.refresh = refreshOptionsFunc
    refreshOptionsFunc()

    if Settings and Settings.RegisterCanvasLayoutCategory then
        optionsCategory = Settings.RegisterCanvasLayoutCategory(panel, panel.name)
        Settings.RegisterAddOnCategory(optionsCategory)
    elseif InterfaceOptions_AddCategory then
        InterfaceOptions_AddCategory(panel)
    end
end

-- ----------------------------------------------------------
-- Events
-- ----------------------------------------------------------
eventFrame:RegisterEvent("ADDON_LOADED")
eventFrame:RegisterEvent("PLAYER_LOGIN")
eventFrame:RegisterEvent("UPDATE_INVENTORY_DURABILITY")
eventFrame:RegisterEvent("PLAYER_EQUIPMENT_CHANGED")
eventFrame:RegisterEvent("PLAYER_REGEN_DISABLED")
eventFrame:RegisterEvent("PLAYER_REGEN_ENABLED")
eventFrame:RegisterEvent("PLAYER_UPDATE_RESTING")
eventFrame:RegisterEvent("MERCHANT_SHOW")
eventFrame:RegisterEvent("NAME_PLATE_UNIT_ADDED")
eventFrame:RegisterEvent("NAME_PLATE_UNIT_REMOVED")

local loaded = false

eventFrame:SetScript("OnEvent", function(self, event, arg1)
    if event == "ADDON_LOADED" then
        if arg1 == ADDON_NAME then
            DurabilityViewerDB = DurabilityViewerDB or {}
            for k, v in pairs(DEFAULTS) do
                if DurabilityViewerDB[k] == nil then DurabilityViewerDB[k] = v end
            end
            DurabilityViewerDB.customPositions = DurabilityViewerDB.customPositions or {}
            DurabilityViewerDB.learnedVendors = DurabilityViewerDB.learnedVendors or {}

            inCombat = UnitAffectingCombat("player") and true or false

            InitializeArrow()
            InitializeContainer()
            InitializeIcons()
            CreateOptionsPanel()
            UpdateLockState()
            UpdateDurability()
            loaded = true

            -- A /reload mid-navigation loses the target; put nameplate settings back
            if DurabilityViewerDB.savedNameplateCVars then
                RestoreFriendlyNameplates()
            end
        end
        -- The world map may load after us
        if loaded then InitializeMapPins() end
        return
    end

    if not loaded then return end

    if event == "PLAYER_LOGIN" then
        InitializeMapPins()
    elseif event == "NAME_PLATE_UNIT_ADDED" then
        UpdateNameplateMarker(arg1)
    elseif event == "NAME_PLATE_UNIT_REMOVED" then
        ResetNameplate(arg1)
    elseif event == "MERCHANT_SHOW" then
        LearnVendorIfCanRepair()
        TryAutoRepair()
        local npcName = UnitName("npc")
        if IsSecret(npcName) then return end
        if targetName and npcName == targetName then
            StopNavigation("Arrived at " .. targetName .. ".")
        end
    elseif event == "PLAYER_REGEN_DISABLED" then
        -- InCombatLockdown() is still false when this fires, so track it ourselves
        inCombat = true
        UpdateDurability()
    elseif event == "PLAYER_REGEN_ENABLED" then
        inCombat = false
        UpdateDurability()
        -- CVars can't change in combat; apply anything that was deferred
        if pendingNameplateState == "on" and targetName then
            EnableFriendlyNameplates()
            RefreshAllNameplates()
        elseif pendingNameplateState == "off" then
            RestoreFriendlyNameplates()
        end
    else -- durability / equipment / resting changes
        UpdateDurability()
    end
end)

-- ----------------------------------------------------------
-- Slash commands
-- ----------------------------------------------------------
SLASH_DURABILITY1 = "/dura"
SlashCmdList["DURABILITY"] = function(msg)
    if not loaded then return end
    local args = {}
    for word in string.gmatch(msg or "", "[^ ]+") do table.insert(args, string.lower(word)) end
    local cmd = args[1] or ""

    if cmd == "on" then
        DurabilityViewerDB.isEnabled = true
        UpdateDurability()
        Print("Overlay is ON.")
    elseif cmd == "off" then
        DurabilityViewerDB.isEnabled = false
        UpdateDurability()
        Print("Overlay is OFF.")
    elseif cmd == "lock" or cmd == "unlock" or cmd == "move" then
        if cmd == "move" then
            DurabilityViewerDB.unlocked = not DurabilityViewerDB.unlocked
        else
            DurabilityViewerDB.unlocked = (cmd == "unlock")
        end
        UpdateLockState()
        UpdateDurability()
        if DurabilityViewerDB.unlocked then
            Print("Unlocked (Move Mode). Click and drag any icon or the container to reposition.")
        else
            Print("Locked in position.")
        end
    elseif cmd == "help" then
        print("|cFFFFCC00DurabilityViewer Commands:|r")
        print("  /dura         - Open Settings panel")
        print("  /dura on      - Show overlay")
        print("  /dura off     - Hide overlay")
        print("  /dura unlock  - Unlock for moving (/dura lock to lock, /dura move to toggle)")
        print("  /dura find    - Point arrow to nearest repair vendor")
        print("  /dura stop    - Stop navigating and remove markers")
        print("  /dura autorepair [on|off|<percent>] - Toggle auto repair or set its threshold")
        print("  /dura list    - List every known repair vendor")
        print("  /dura pins    - Toggle repair anvils on the world map")
        print("  /dura mapdebug - Explain why map anvils do/don't show")
        print("  /dura layout v/h/g/c - Change layout (vertical/horizontal/grid/custom)")
    elseif cmd == "find" or cmd == "repair" then
        PointToRepair()
    elseif cmd == "stop" or cmd == "clear" then
        if targetVendor then
            StopNavigation("Navigation stopped.")
        else
            Print("Not navigating.")
        end
    elseif cmd == "autorepair" then
        local val = args[2]
        if val == "on" then
            DurabilityViewerDB.autoRepair = true
        elseif val == "off" then
            DurabilityViewerDB.autoRepair = false
        elseif tonumber(val) then
            local n = math.floor(tonumber(val))
            DurabilityViewerDB.autoRepairThreshold = math.max(5, math.min(100, n))
        else
            DurabilityViewerDB.autoRepair = not DurabilityViewerDB.autoRepair
        end
        if refreshOptionsFunc then refreshOptionsFunc() end
        Print(string.format("Auto repair %s (when any item is at or below %d%%).",
            DurabilityViewerDB.autoRepair and "ON" or "OFF", DurabilityViewerDB.autoRepairThreshold))
    elseif cmd == "mapdebug" then
        MapDebug()
    elseif cmd == "list" then
        -- Every learned repair vendor, grouped by zone
        local zones = {}
        for mapID, vendors in pairs(DurabilityViewerDB.learnedVendors or {}) do
            if #vendors > 0 then
                local info = C_Map.GetMapInfo(mapID)
                table.insert(zones, { id = mapID, name = (info and info.name) or ("Map " .. mapID), vendors = vendors })
            end
        end
        if #zones == 0 then
            Print("No repair vendors learned yet. Open any repair vendor's shop to save them.")
        else
            table.sort(zones, function(a, b) return a.name < b.name end)
            local total = 0
            for _, z in ipairs(zones) do total = total + #z.vendors end
            Print(string.format("%d known repair vendor(s):", total))
            for _, z in ipairs(zones) do
                print(string.format("|cFFFFD100%s|r", z.name))
                for _, v in ipairs(z.vendors) do
                    local marker = (v == targetVendor) and " |cFF00FF00(navigating)|r" or ""
                    print(string.format("  %s - %.1f, %.1f%s", v.name or "Vendor", v.x * 100, v.y * 100, marker))
                end
            end
        end
    elseif cmd == "pins" then
        DurabilityViewerDB.showMapPins = not DurabilityViewerDB.showMapPins
        RefreshMapPins()
        if refreshOptionsFunc then refreshOptionsFunc() end
        Print("World map anvils " .. (DurabilityViewerDB.showMapPins and "ON." or "OFF."))
    elseif cmd == "layout" then
        local val = args[2]
        if val == "v" then DurabilityViewerDB.layout = LAYOUT_VERTICAL; Print("Layout: Vertical")
        elseif val == "h" then DurabilityViewerDB.layout = LAYOUT_HORIZONTAL; Print("Layout: Horizontal")
        elseif val == "g" then DurabilityViewerDB.layout = LAYOUT_GRID; DurabilityViewerDB.gridCols = tonumber(args[3]) or 3; Print("Layout: Grid")
        elseif val == "c" then DurabilityViewerDB.layout = LAYOUT_CUSTOM; Print("Layout: Custom (unlock, then drag icons individually)")
        else Print("Usage: /dura layout v | h | g [columns] | c")
        end
        UpdateDurability()
    else
        OpenSettingsWindow()
    end
end
