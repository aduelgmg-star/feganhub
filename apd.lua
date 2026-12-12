-- Anime Pixel Defense | Luna UI Hub
-- Features: Auto Join, Auto Start, Select Mode, Anti-AFK, Auto Play, Macro (Record / Play / Save / Load)

local Players = game:GetService("Players")
local HttpService = game:GetService("HttpService")
local VirtualUser = game:GetService("VirtualUser")
local LocalPlayer = Players.LocalPlayer

local ClientState = require(LocalPlayer.PlayerScripts:WaitForChild("PixelTDClient"):WaitForChild("ClientState"))
local Config = ClientState.Config or {}
local G = ClientState.G
local Remotes = ClientState.Remotes

-- Safe cleanup helper (works with Real's live-reload STATE and standalone)
local function onCleanup(fn)
    if STATE and STATE.onCleanup then
        STATE.onCleanup(fn)
    end
end

local function connectSignal(signal, fn)
    if STATE and STATE.connect then
        return STATE.connect(signal, fn)
    end
    return signal:Connect(fn)
end

local function isAlive()
    if STATE and STATE.alive then
        return STATE.alive()
    end
    return true
end

-- Build mode & map catalogs from game Config
local MODES = { "Story", "Dungeon", "Raid", "Event" }
local DIFFICULTIES = { "easy", "hard" }

local function getMapsForMode(mode)
    local order = Config.StageOrder and Config.StageOrder[mode]
    if type(order) == "table" and #order > 0 then
        local list = {}
        for _, m in ipairs(order) do
            table.insert(list, tostring(m))
        end
        return list
    end
    return { "ShinobiVillage" }
end

-- Script State
local Settings = {
    Mode = "Story",
    Map = getMapsForMode("Story")[1],
    Act = 1,
    Difficulty = "easy",
    AutoJoin = false,
    AutoRetry = false,
    AutoStart = false,
    AutoSkip = false,
    AntiAFK = true,
    AutoPlay = false,
    AutoUpgrade = true,
    AutoAbility = true,
    AutoPlayDelay = 0.6,
    PlacePriorityMode = "Custom Order",
    PlaceOrder = "1,2,3,4,5,6",
    PlaceOnlySpecified = false,
    FinishPlacingFirst = false,
    UseCustomLane = true,
    LaneDistance = 50,
    UpgradePriorityMode = "Same as Place Order",
    UpgradeOrder = "1,2,3,4,5,6",
    MacroName = "default_macro",
    MacroLoop = true,
    AutoSaveConfig = false,
    AutoSaveName = "autosave",
}

local Macro = {
    Recording = false,
    Playing = false,
    Steps = {},
    RecordStart = 0,
    Status = "Idle",
}

-- Anti-AFK (Roblox Idled + Game IdleTimeout block)
-- Roblox's own 20-minute idle disconnect.
connectSignal(LocalPlayer.Idled, function()
    if not Settings.AntiAFK then return end
    -- Separate pcalls: some executors are missing CaptureController but still allow the click.
    pcall(function() VirtualUser:CaptureController() end)
    pcall(function() VirtualUser:ClickButton2(Vector2.new(0, 0)) end)
end)

-- Game AFK system: PixelTDClient.AutoStage fires Remotes.IdleTimeout after
-- Config.IdleSeconds (900s) in the lobby, and the server then teleports the player
-- to Config.AfkPlaceId. Resolve the remotes lazily and cache them.
local IdleTimeoutRemote, RunActionRemote
local function getIdleTimeoutRemote()
    if IdleTimeoutRemote and IdleTimeoutRemote.Parent then return IdleTimeoutRemote end
    IdleTimeoutRemote = Remotes and Remotes:FindFirstChild("IdleTimeout")
    return IdleTimeoutRemote
end
local function getRunActionRemote()
    if RunActionRemote and RunActionRemote.Parent then return RunActionRemote end
    RunActionRemote = Remotes and Remotes:FindFirstChild("RunAction")
    return RunActionRemote
end

-- Namecall hook for Anti-AFK (IdleTimeout) and Macro Recording (RunAction)
local function handleRunActionRecord(action, ...)
    if not Macro.Recording then
        return
    end
    local args = { ... }
    local dt = math.max(0, os.clock() - Macro.RecordStart)
    if action == "place" then
        -- args: serial, unitId, x, y
        table.insert(Macro.Steps, {
            t = dt,
            action = "place",
            unitId = args[2],
            x = args[3],
            y = args[4],
            serial = args[1],
        })
    elseif action == "upgrade" then
        -- args: serial
        local unitX, unitY, unitId
        if G and G.towers then
            for _, t in ipairs(G.towers) do
                if t.serial == args[1] then
                    unitX, unitY, unitId = t.x, t.y, t.id
                    break
                end
            end
        end
        table.insert(Macro.Steps, {
            t = dt,
            action = "upgrade",
            serial = args[1],
            x = unitX,
            y = unitY,
            unitId = unitId,
        })
    elseif action == "sell" then
        local unitX, unitY
        if G and G.towers then
            for _, t in ipairs(G.towers) do
                if t.serial == args[1] then
                    unitX, unitY = t.x, t.y
                    break
                end
            end
        end
        table.insert(Macro.Steps, {
            t = dt,
            action = "sell",
            serial = args[1],
            x = unitX,
            y = unitY,
        })
    elseif action == "priority" then
        table.insert(Macro.Steps, {
            t = dt,
            action = "priority",
            serial = args[1],
            priority = args[2],
        })
    end
end

-- Real's namecallHook contract: fn(self, method, ...). Return a value to
-- substitute the call's result, return nil/nothing to let the original run.
-- So blocking requires returning a non-nil value; a bare `return` lets the
-- original FireServer go through and the idle report still reaches the server.
if STATE and STATE.namecallHook then
    STATE.namecallHook("FireServer", function(self, method, ...)
        if Settings.AntiAFK and self == getIdleTimeoutRemote() then
            return true -- swallow the idle report: original FireServer never runs
        end
        if Macro.Recording and self == getRunActionRemote() then
            local args = { ... }
            task.spawn(handleRunActionRecord, args[1], select(2, ...))
        end
        return nil -- let the original FireServer run
    end)
end

-- Game Helpers
local function getEquippedUnits()
    local units = {}
    local seen = {}

    if type(ClientState.slots) == "table" then
        for i, s in ipairs(ClientState.slots) do
            if type(s) == "table" and type(s.id) == "string" and s.id ~= "" and not seen[s.id] then
                seen[s.id] = true
                table.insert(units, { id = s.id, slot = i })
            end
        end
    end

    if #units == 0 and ClientState.ownedLoadout then
        local ok, loadout = pcall(ClientState.ownedLoadout)
        if ok and type(loadout) == "table" then
            for i, u in ipairs(loadout) do
                local id = type(u) == "string" and u or (type(u) == "table" and u.id)
                if type(id) == "string" and id ~= "" and not seen[id] then
                    seen[id] = true
                    table.insert(units, { id = id, slot = i })
                end
            end
        end
    end

    if #units == 0 and ClientState.Data and type(ClientState.Data.equipped) == "table" then
        local idx = 1
        for unitId, isEq in pairs(ClientState.Data.equipped) do
            if isEq == true and type(unitId) == "string" and not seen[unitId] then
                seen[unitId] = true
                table.insert(units, { id = unitId, slot = idx })
                idx += 1
            end
        end
    end

    return units
end

local function formatLoadoutText()
    local loadout = getEquippedUnits()
    if #loadout == 0 then
        return "No equipped units detected."
    end
    local parts = {}
    for _, u in ipairs(loadout) do
        local def = ClientState.Towers and ClientState.Towers[u.id]
        local displayName = (def and def.name) or u.id
        table.insert(parts, string.format("[%d] %s", u.slot or 0, displayName))
    end
    return table.concat(parts, " | ")
end

local function parseOrderTokens(orderStr)
    local tokens = {}
    if type(orderStr) ~= "string" then return tokens end
    for token in orderStr:gmatch("[^,]+") do
        local trimmed = token:match("^%s*(.-)%s*$")
        if trimmed and trimmed ~= "" then
            table.insert(tokens, trimmed)
        end
    end
    return tokens
end

local function unitMatchesToken(unit, token)
    local slotNum = tonumber(token)
    if slotNum and unit.slot == slotNum then
        return true
    end
    local lowerTok = token:lower()
    if unit.id:lower():find(lowerTok, 1, true) then
        return true
    end
    local def = ClientState.Towers and ClientState.Towers[unit.id]
    if def and type(def.name) == "string" and def.name:lower():find(lowerTok, 1, true) then
        return true
    end
    return false
end

local function getUnitCost(unitId)
    local def = ClientState.Towers and ClientState.Towers[unitId]
    return (def and def.stats and def.stats.cost) or 999999
end

local function getOrderedPlaceLoadout()
    local loadout = getEquippedUnits()
    if #loadout == 0 then return loadout end

    local mode = Settings.PlacePriorityMode or "Custom Order"
    if mode == "Cheapest First" then
        table.sort(loadout, function(a, b)
            return getUnitCost(a.id) < getUnitCost(b.id)
        end)
        return loadout
    elseif mode == "Most Expensive First" then
        table.sort(loadout, function(a, b)
            return getUnitCost(a.id) > getUnitCost(b.id)
        end)
        return loadout
    elseif mode:match("^Slot %d+ First$") then
        local firstSlot = tonumber(mode:match("%d+"))
        table.sort(loadout, function(a, b)
            if a.slot == firstSlot and b.slot ~= firstSlot then return true end
            if b.slot == firstSlot and a.slot ~= firstSlot then return false end
            return (a.slot or 99) < (b.slot or 99)
        end)
        return loadout
    end

    -- Custom Order
    local tokens = parseOrderTokens(Settings.PlaceOrder)
    if #tokens == 0 then return loadout end

    local ordered = {}
    local used = {}
    for _, tok in ipairs(tokens) do
        for _, u in ipairs(loadout) do
            if not used[u.id] and unitMatchesToken(u, tok) then
                used[u.id] = true
                table.insert(ordered, u)
            end
        end
    end
    if not Settings.PlaceOnlySpecified then
        for _, u in ipairs(loadout) do
            if not used[u.id] then
                table.insert(ordered, u)
            end
        end
    end
    return ordered
end

local function getRankMapFromOrder(orderStr)
    local loadout = getEquippedUnits()
    local tokens = parseOrderTokens(orderStr)
    local rank = {}
    local idx = 1
    for _, tok in ipairs(tokens) do
        for _, u in ipairs(loadout) do
            if not rank[u.id] and unitMatchesToken(u, tok) then
                rank[u.id] = idx
                idx += 1
            end
        end
    end
    for _, u in ipairs(loadout) do
        if not rank[u.id] then
            rank[u.id] = idx
            idx += 1
        end
    end
    return rank
end

local function getTowerUpgradeCost(tower)
    if not tower or (tower.def and tower.def.selfUpgrade) then return nil end
    if ClientState.upgradeCost then
        local ok, c = pcall(ClientState.upgradeCost, tower)
        if ok and type(c) == "number" then
            return c
        end
    end
    return nil
end

local function getOrderedUpgradeTowers()
    if not G or not G.towers then return {} end
    local list = {}
    for _, t in ipairs(G.towers) do
        if t and not t.minion and not t.remote and getTowerUpgradeCost(t) ~= nil then
            table.insert(list, t)
        end
    end

    local mode = Settings.UpgradePriorityMode or "Same as Place Order"
    if mode == "Cheapest Upgrade First" then
        table.sort(list, function(a, b)
            return (getTowerUpgradeCost(a) or math.huge) < (getTowerUpgradeCost(b) or math.huge)
        end)
    elseif mode == "Most Expensive First" then
        table.sort(list, function(a, b)
            return (getTowerUpgradeCost(a) or 0) > (getTowerUpgradeCost(b) or 0)
        end)
    elseif mode == "Lowest Level First" then
        table.sort(list, function(a, b)
            if (a.level or 1) ~= (b.level or 1) then
                return (a.level or 1) < (b.level or 1)
            end
            return (a.serial or 0) < (b.serial or 0)
        end)
    elseif mode == "Highest Level First" then
        table.sort(list, function(a, b)
            if (a.level or 1) ~= (b.level or 1) then
                return (a.level or 1) > (b.level or 1)
            end
            return (a.serial or 0) < (b.serial or 0)
        end)
    else
        local rank = {}
        if mode == "Same as Place Order" then
            for idx, u in ipairs(getOrderedPlaceLoadout()) do
                rank[u.id] = idx
            end
        else
            rank = getRankMapFromOrder(Settings.UpgradeOrder)
        end
        table.sort(list, function(a, b)
            local ra = rank[a.id] or 999
            local rb = rank[b.id] or 999
            if ra ~= rb then
                return ra < rb
            end
            return (a.level or 1) < (b.level or 1)
        end)
    end
    return list
end

local function getLoadoutForStartGame(mode, map)
    local isConveyor = Config.isConveyor and Config.isConveyor(mode, map)
    if isConveyor then
        return {}
    end
    if ClientState.ownedLoadout then
        local ok, loadout = pcall(ClientState.ownedLoadout)
        if ok and type(loadout) == "table" and #loadout > 0 then
            return loadout
        end
    end
    local ids = {}
    for _, u in ipairs(getEquippedUnits()) do
        if u.id then
            table.insert(ids, u.id)
        end
    end
    return ids
end

local function applySelectedMode()
    if not G then return end
    G.runMode = Settings.Mode
    G.runMap = Settings.Map
    G.runAct = Settings.Act
    G.runDifficulty = Settings.Difficulty
    G.partySize = G.partySize or 1
end

local function hideLobbyUI()
    if ClientState.hideModeSelect then
        pcall(ClientState.hideModeSelect)
    end
    if ClientState.hideEventScreens then
        pcall(ClientState.hideEventScreens)
    end
    if ClientState.menu and ClientState.menu:IsA("GuiObject") then
        ClientState.menu.Visible = false
    end
    if ClientState.stageScreen and ClientState.stageScreen:IsA("GuiObject") then
        ClientState.stageScreen.Visible = false
    end
    if ClientState.invScreen and ClientState.invScreen:IsA("GuiObject") then
        ClientState.invScreen.Visible = false
    end
    if ClientState.sumScreen and ClientState.sumScreen:IsA("GuiObject") then
        ClientState.sumScreen.Visible = false
    end
    if ClientState.hudLayer and ClientState.hudLayer:IsA("GuiObject") and G and G.state == "playing" then
        ClientState.hudLayer.Visible = true
    end
end

local function joinSelectedStage()
    applySelectedMode()
    local loadout = getLoadoutForStartGame(Settings.Mode, Settings.Map)
    if ClientState.startGame then
        pcall(function()
            ClientState.startGame(loadout, false)
        end)
    elseif Remotes and Remotes:FindFirstChild("StartRun") then
        Remotes.StartRun:FireServer(
            Settings.Mode,
            Settings.Map,
            Settings.Act,
            1,
            Settings.Difficulty,
            G and G.runVariant
        )
    end
    task.defer(hideLobbyUI)
end

local function retryCurrentStage()
    if ClientState.squad and ClientState.squadSend then
        if type(ClientState.squad.votes) ~= "table" or ClientState.squad.votes.mine ~= "retry" then
            pcall(ClientState.squadSend, "vote", "retry")
        end
        return
    end

    local mode = (G and G.runMode) or Settings.Mode
    local map = (G and G.runMap) or Settings.Map
    if G and not G.runMode then
        applySelectedMode()
    end

    local loadout = getLoadoutForStartGame(mode, map)
    if #loadout == 0 and not (Config.isConveyor and Config.isConveyor(mode, map)) then
        return
    end

    if ClientState.startGame then
        pcall(function()
            ClientState.startGame(loadout, false)
        end)
    end
end

local function canPlaceUnitAt(unitId, x, y)
    local towerDef = ClientState.Towers and ClientState.Towers[unitId]
    if not towerDef or not towerDef.stats then return false end
    if towerDef.stats.requiresHill and ClientState.isOnHill and not ClientState.isOnHill(x, y) then
        return false
    end
    if ClientState.canPlace then
        local ok, valid = pcall(ClientState.canPlace, x, y, true)
        if ok then
            return valid == true
        end
    end
    return true
end

local function placeUnitAt(unitId, x, y)
    if not G or G.state ~= "playing" then return false end
    local towerDef = ClientState.Towers and ClientState.Towers[unitId]
    if not towerDef or not towerDef.stats then return false end
    local cost = towerDef.stats.cost or 0
    if (G.money or 0) < cost then return false end

    if not canPlaceUnitAt(unitId, x, y) then
        return false
    end

    if ClientState.tryPlace then
        local prevPlacing = G.placing
        local beforeCount = G.towers and #G.towers or 0
        G.placing = unitId
        local ok = pcall(ClientState.tryPlace, x, y)
        if G.placing == unitId then
            G.placing = prevPlacing
        end
        return ok and G.towers and #G.towers > beforeCount
    end
    return false
end

local function getEnemyBasePos()
    local vw = ClientState.VW or 480
    if ClientState.pathPos then
        local ok, sx, sy = pcall(ClientState.pathPos, 0)
        if ok and type(sx) == "number" and type(sy) == "number" then
            return math.clamp(sx, 12, vw - 12), math.clamp(sy, 36, 216)
        end
    end
    return 24, 100
end

local function findValidSpotNearEnemyBase(unitId)
    local vw = ClientState.VW or 480
    local baseX, baseY = getEnemyBasePos()

    local bestX, bestY, bestDist = nil, nil, math.huge
    for x = 16, vw - 16, 4 do
        for y = 36, 216, 4 do
            if canPlaceUnitAt(unitId, x, y) then
                local dist = (x - baseX) ^ 2 + (y - baseY) ^ 2
                if dist < bestDist then
                    bestDist = dist
                    bestX, bestY = x, y
                end
            end
        end
    end
    return bestX, bestY
end

-- ==========================================
-- Smart Auto Play (single distance along enemy path)
-- 0% = enemy base, 100% = our base
-- ==========================================
local function getLaneDistance()
    return math.clamp(tonumber(Settings.LaneDistance) or 50, 0, 100)
end

local function pathPointAtPercent(pct)
    local len = ClientState.pathLen
    if type(len) ~= "number" or len <= 0 or not ClientState.pathPos then
        return nil
    end
    local ok, px, py = pcall(ClientState.pathPos, math.clamp(pct, 0, 100) / 100 * len)
    if ok and type(px) == "number" and type(py) == "number" then
        return px, py
    end
    return nil
end

local function findValidSpotAround(unitId, px, py, maxRadius)
    local vw = ClientState.VW or 480
    for radius = 4, maxRadius or 40, 4 do
        local steps = math.max(8, math.floor(radius))
        for i = 0, steps - 1 do
            local ang = (i / steps) * math.pi * 2
            local x = math.clamp(px + math.cos(ang) * radius, 12, vw - 12)
            local y = math.clamp(py + math.sin(ang) * radius, 36, 216)
            if canPlaceUnitAt(unitId, x, y) then
                return x, y
            end
        end
    end
    return nil
end

local function findCustomLaneSpot(unitId, slot)
    local target = getLaneDistance()

    -- Try the chosen distance first, then spread within +-10% of the lane.
    local px, py = pathPointAtPercent(target)
    if px then
        local x, y = findValidSpotAround(unitId, px, py, 44)
        if x then return x, y end
    end

    for step = 1, 10 do
        for _, dir in ipairs({ 1, -1 }) do
            local pct = target + step * dir
            if pct >= 0 and pct <= 100 then
                local qx, qy = pathPointAtPercent(pct)
                if qx then
                    local x, y = findValidSpotAround(unitId, qx, qy, 28)
                    if x then return x, y end
                end
            end
        end
    end
    return nil
end

local function findTowerBySerialOrPos(serial, x, y)
    if not G or not G.towers then return nil end
    for _, t in ipairs(G.towers) do
        if serial and t.serial == serial then
            return t
        end
    end
    if x and y then
        local best, bestDist = nil, 25
        for _, t in ipairs(G.towers) do
            local d = math.hypot((t.x or 0) - x, (t.y or 0) - y)
            if d < bestDist then
                best, bestDist = t, d
            end
        end
        return best
    end
    return nil
end

local function upgradeTower(tower)
    if not tower or not G or G.state ~= "playing" then return false end
    if ClientState.selectTower and ClientState.upgradeSelected then
        local prev = G.selected
        ClientState.selectTower(tower)
        local ok, upgraded = pcall(ClientState.upgradeSelected)
        if prev and prev ~= tower then
            pcall(ClientState.selectTower, prev)
        end
        return ok and upgraded
    end
    return false
end

-- Macro Persistence
local MACRO_FOLDER = "AnimePixelDefense_Macros"
local function ensureMacroFolder()
    if isfolder and makefolder and not isfolder(MACRO_FOLDER) then
        pcall(makefolder, MACRO_FOLDER)
    end
end

local function saveMacroToFile(name)
    if not writefile then return false, "writefile not supported" end
    ensureMacroFolder()
    local path = MACRO_FOLDER .. "/" .. name .. ".json"
    local ok, encoded = pcall(HttpService.JSONEncode, HttpService, Macro.Steps)
    if not ok then return false, "JSON encode failed" end
    writefile(path, encoded)
    return true, path
end

local function loadMacroFromFile(name)
    if not readfile or not isfile then return false, "readfile not supported" end
    local path = MACRO_FOLDER .. "/" .. name .. ".json"
    if not isfile(path) then return false, "File not found: " .. path end
    local ok, decoded = pcall(HttpService.JSONDecode, HttpService, readfile(path))
    if not ok or type(decoded) ~= "table" then return false, "Invalid JSON" end
    Macro.Steps = decoded
    return true, #decoded
end

-- Background Automation Loops
task.spawn(function()
    while isAlive() do
        task.wait(0.8)
        if not G then continue end

        -- Keep lobby UI hidden while in a match
        if G.state == "playing" and ClientState.menu and ClientState.menu.Visible then
            hideLobbyUI()
        end

        -- Auto Start / Auto Skip
        if Settings.AutoStart and ClientState.setAutoStart then
            pcall(ClientState.setAutoStart, true)
        end
        if Settings.AutoSkip and ClientState.setAutoSkip then
            pcall(ClientState.setAutoSkip, true)
        end

        -- Auto Join (when in menu)
        if Settings.AutoJoin and G.state == "menu" then
            joinSelectedStage()
            task.wait(2.5)
        end

        -- Auto Retry (when match ends: G.state is "won" or "lost")
        if Settings.AutoRetry and (G.state == "won" or G.state == "lost") then
            if not ClientState.retryButton or ClientState.retryButton.Visible then
                task.wait(0.8)
                if Settings.AutoRetry and isAlive() and (G.state == "won" or G.state == "lost") then
                    retryCurrentStage()
                    task.wait(2.5)
                end
            end
        end
    end
end)

-- Auto Play Loop
task.spawn(function()
    while isAlive() do
        task.wait(Settings.AutoPlayDelay or 0.6)
        if not Settings.AutoPlay or not G or G.state ~= "playing" then
            continue
        end

        -- Try placing equipped units in custom priority order
        local loadout = getOrderedPlaceLoadout()
        local hasUnplacedSlots = false
        for _, u in ipairs(loadout) do
            if not Settings.AutoPlay or not isAlive() or G.state ~= "playing" then break end
            local def = ClientState.Towers and ClientState.Towers[u.id]
            local cost = def and def.stats and def.stats.cost or 999999
            local maxPlaced = (ClientState.maxPlacedFor and ClientState.maxPlacedFor(u.id)) or (def and def.stats and def.stats.maxPlaced) or 4
            local currentPlaced = 0
            if G.towers then
                for _, t in ipairs(G.towers) do
                    if t.id == u.id and not t.minion and not t.remote then
                        currentPlaced += 1
                    end
                end
            end
            if currentPlaced < maxPlaced then
                hasUnplacedSlots = true
                if (G.money or 0) >= cost then
                    local x, y
                    if Settings.UseCustomLane then
                        x, y = findCustomLaneSpot(u.id, u.slot)
                    else
                        x, y = findValidSpotNearEnemyBase(u.id)
                    end
                    if x and y then
                        placeUnitAt(u.id, x, y)
                        task.wait(0.25)
                    end
                elseif Settings.FinishPlacingFirst then
                    -- Hold cash for the highest-priority unplaced unit
                    break
                end
            end
        end

        -- Try upgrading placed towers according to Upgrade Priority
        if Settings.AutoUpgrade and (not Settings.FinishPlacingFirst or not hasUnplacedSlots) then
            for _, t in ipairs(getOrderedUpgradeTowers()) do
                if not Settings.AutoPlay or not isAlive() or G.state ~= "playing" then break end
                local upCost = getTowerUpgradeCost(t)
                if upCost and (G.money or 0) >= upCost then
                    if upgradeTower(t) then
                        task.wait(0.2)
                    end
                elseif Settings.UpgradePriorityMode == "Custom Order" or Settings.UpgradePriorityMode == "Same as Place Order" or Settings.UpgradePriorityMode == "Most Expensive First" then
                    -- Wait for cash for the top priority unit instead of spending it on lower priority units
                    break
                end
            end
        end

        -- Auto Ability
        if Settings.AutoAbility and ClientState.useAbility and G.towers then
            for _, t in ipairs(G.towers) do
                if t.abilityReady or (t.def and t.def.ability) then
                    pcall(ClientState.useAbility, t)
                end
            end
        end
    end
end)

-- Macro Playback Loop
task.spawn(function()
    while isAlive() do
        task.wait(0.25)
        if not Macro.Playing or #Macro.Steps == 0 then
            continue
        end
        if not G or G.state ~= "playing" then
            Macro.Status = "Waiting for match..."
            continue
        end

        local serialMap = {}
        for idx, step in ipairs(Macro.Steps) do
            if not Macro.Playing or not isAlive() or G.state ~= "playing" then
                break
            end
            Macro.Status = string.format("Step %d/%d (%s)", idx, #Macro.Steps, step.action)

            if step.action == "place" then
                local placed = false
                while Macro.Playing and isAlive() and G.state == "playing" and not placed do
                    local beforeCount = G.towers and #G.towers or 0
                    if placeUnitAt(step.unitId, step.x, step.y) then
                        placed = true
                        if G.towers and #G.towers > beforeCount then
                            local newTower = G.towers[#G.towers]
                            if step.serial and newTower then
                                serialMap[step.serial] = newTower.serial
                            end
                        end
                    else
                        task.wait(0.35)
                    end
                end
            elseif step.action == "upgrade" then
                local targetSerial = serialMap[step.serial] or step.serial
                local tower = findTowerBySerialOrPos(targetSerial, step.x, step.y)
                if tower then
                    while Macro.Playing and isAlive() and G.state == "playing" do
                        if upgradeTower(tower) then
                            break
                        end
                        task.wait(0.35)
                    end
                end
            elseif step.action == "sell" then
                local targetSerial = serialMap[step.serial] or step.serial
                local tower = findTowerBySerialOrPos(targetSerial, step.x, step.y)
                if tower and ClientState.selectTower and ClientState.sellSelected then
                    ClientState.selectTower(tower)
                    pcall(ClientState.sellSelected)
                end
            elseif step.action == "priority" and Remotes and Remotes:FindFirstChild("RunAction") then
                local targetSerial = serialMap[step.serial] or step.serial
                Remotes.RunAction:FireServer("priority", targetSerial, step.priority)
            end
            task.wait(0.15)
        end

        Macro.Status = "Finished"
        if not Macro.Loop then
            Macro.Playing = false
        else
            -- Wait until a new match starts before replaying
            while Macro.Playing and isAlive() and G.state == "playing" do
                task.wait(0.5)
            end
        end
    end
end)

-- ==========================================
-- Luna UI Setup
-- ==========================================
-- Luna fires a "Luna Is Deprecated" notification on load using Icon = "warning"
-- with ImageSource = "Material", but Luna's Material table has no "warning" key.
-- GetIcon returns nil and the Image assignment throws. ConfirmLuna skips that notice.
if getgenv then
    getgenv().ConfirmLuna = true
end
local Luna = loadstring(game:HttpGet("https://raw.githubusercontent.com/Nebula-Softworks/Luna-Interface-Suite/master/source.lua", true))()

local Window = Luna:CreateWindow({
    Name = "Anime Pixel Defense",
    Subtitle = "Luna Hub",
    LogoID = "0",
    LoadingEnabled = false,
    LoadingTitle = "Anime Pixel Defense",
    LoadingSubtitle = "Loading...",
    ConfigSettings = {
        RootFolder = nil,
        ConfigFolder = "AnimePixelDefenseLuna",
    },
    KeySystem = false,
})

onCleanup(function()
    Settings.AutoJoin = false
    Settings.AutoRetry = false
    Settings.AutoPlay = false
    Macro.Recording = false
    Macro.Playing = false
    -- Destroy any Luna ScreenGui on reload
    local containers = { game:GetService("CoreGui") }
    if gethui then
        local ok, hui = pcall(gethui)
        if ok and hui then
            table.insert(containers, hui)
        end
    end
    for _, container in ipairs(containers) do
        for _, child in ipairs(container:GetChildren()) do
            if child:IsA("ScreenGui") and (child.Name:find("Luna") or child.Name == "APD_HubToggle") then
                pcall(function() child:Destroy() end)
            end
        end
    end
end)

-- Floating Hub Open/Close Button using custom image
task.spawn(function()
    local UserInputService = game:GetService("UserInputService")
    local container = (gethui and select(2, pcall(gethui))) or game:GetService("CoreGui")

    local old = container:FindFirstChild("APD_HubToggle")
    if old then pcall(function() old:Destroy() end) end

    local gui = Instance.new("ScreenGui")
    gui.Name = "APD_HubToggle"
    gui.IgnoreGuiInset = true
    gui.ResetOnSpawn = false
    gui.DisplayOrder = 999
    gui.Parent = container

    local btn = Instance.new("ImageButton")
    btn.Name = "ToggleButton"
    btn.Size = UDim2.fromOffset(56, 56)
    btn.Position = UDim2.new(0, 18, 0.5, -28)
    btn.BackgroundColor3 = Color3.fromRGB(20, 20, 28)
    btn.BorderSizePixel = 0
    btn.ScaleType = Enum.ScaleType.Crop
    btn.AutoButtonColor = true
    btn.Parent = gui

    if getcustomasset and isfile and isfile("apd_hub_toggle.jpg") then
        local ok, assetId = pcall(getcustomasset, "apd_hub_toggle.jpg")
        if ok and type(assetId) == "string" then
            btn.Image = assetId
        end
    end

    local corner = Instance.new("UICorner")
    corner.CornerRadius = UDim.new(1, 0)
    corner.Parent = btn

    local stroke = Instance.new("UIStroke")
    stroke.Thickness = 2
    stroke.Color = Color3.fromRGB(220, 85, 95)
    stroke.Parent = btn

    local function toggleHub()
        local luna = container:FindFirstChild("Luna UI") or game:GetService("CoreGui"):FindFirstChild("Luna UI")
        if not luna then return end
        local smartWin = luna:FindFirstChild("SmartWindow")
        if not smartWin or not smartWin:IsA("GuiObject") then return end
        local nextState = not smartWin.Visible
        smartWin.Visible = nextState
        for _, name in ipairs({ "ShadowHolder", "Drag", "MobileSupport" }) do
            local obj = luna:FindFirstChild(name)
            if obj and obj:IsA("GuiObject") then
                obj.Visible = nextState
            end
        end
    end

    -- Draggable + click-to-toggle (ignores drags > 6px)
    local dragging = false
    local dragMoved = false
    local dragStart, startPos

    connectSignal(btn.InputBegan, function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
            dragging = true
            dragMoved = false
            dragStart = input.Position
            startPos = btn.Position
        end
    end)

    connectSignal(UserInputService.InputChanged, function(input)
        if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
            local delta = input.Position - dragStart
            if delta.Magnitude > 6 then
                dragMoved = true
            end
            btn.Position = UDim2.new(
                startPos.X.Scale,
                startPos.X.Offset + delta.X,
                startPos.Y.Scale,
                startPos.Y.Offset + delta.Y
            )
        end
    end)

    connectSignal(UserInputService.InputEnded, function(input)
        if dragging and (input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch) then
            dragging = false
            if not dragMoved then
                toggleHub()
            end
        end
    end)
end)

-- Tab: Main (dashboard)
local MainTab = Window:CreateTab({
    Name = "Main",
    Icon = "home",
    ImageSource = "Material",
    ShowTitle = true,
})

local StatusParagraph = MainTab:CreateParagraph({
    Title = "Status",
    Text = "Not in a run.",
})

local function refreshStatus()
    if not StatusParagraph then return end
    local lines = {}
    if G then
        table.insert(lines, "State: " .. tostring(G.state))
        table.insert(lines, "Mode: " .. tostring(G.runMode) .. "  |  Map: " .. tostring(G.runMap))
        table.insert(lines, "Act: " .. tostring(G.runAct) .. "  |  Wave: " .. tostring(G.wave))
        table.insert(lines, "Cash: " .. tostring(G.money) .. "  |  HP: " .. tostring(G.hp))
    else
        table.insert(lines, "Waiting for a run...")
    end
    table.insert(lines, "Autoplay distance: " .. tostring(Settings.LaneDistance) .. "%")
    pcall(function()
        StatusParagraph:Set({ Title = "Status", Text = table.concat(lines, "\n") })
    end)
end

MainTab:CreateButton({
    Name = "Refresh Status",
    Description = "Reads the current run info from the game",
    Callback = refreshStatus,
})

-- Tab: Farm (stage selection and joining)
local FarmTab = Window:CreateTab({
    Name = "Farm",
    Icon = "computer",
    ImageSource = "Material",
    ShowTitle = true,
})

local MapDropdown
FarmTab:CreateDropdown({
    Name = "Select Mode",
    Description = "Choose game mode",
    Options = MODES,
    CurrentOption = { Settings.Mode },
    MultipleOptions = false,
    Callback = function(opt)
        local val = type(opt) == "table" and opt[1] or opt
        Settings.Mode = val
        local maps = getMapsForMode(val)
        Settings.Map = maps[1]
        if MapDropdown and MapDropdown.Set then
            pcall(function()
                MapDropdown:Set({ Options = maps, CurrentOption = { maps[1] } })
            end)
        end
    end,
}, "APD_Mode")

MapDropdown = FarmTab:CreateDropdown({
    Name = "Select Map",
    Description = "Choose stage map",
    Options = getMapsForMode(Settings.Mode),
    CurrentOption = { Settings.Map },
    MultipleOptions = false,
    Callback = function(opt)
        Settings.Map = type(opt) == "table" and opt[1] or opt
    end,
}, "APD_Map")

FarmTab:CreateDropdown({
    Name = "Select Difficulty",
    Description = "Choose stage difficulty",
    Options = DIFFICULTIES,
    CurrentOption = { Settings.Difficulty },
    MultipleOptions = false,
    Callback = function(opt)
        Settings.Difficulty = type(opt) == "table" and opt[1] or opt
    end,
}, "APD_Difficulty")

FarmTab:CreateSlider({
    Name = "Act",
    Range = { 1, 6 },
    Increment = 1,
    CurrentValue = 1,
    Callback = function(val)
        Settings.Act = val
    end,
}, "APD_Act")

FarmTab:CreateButton({
    Name = "Join Selected Stage Now",
    Description = "Immediately start the selected mode/map/act",
    Callback = function()
        joinSelectedStage()
    end,
})

FarmTab:CreateToggle({
    Name = "Auto Join",
    Description = "Automatically join selected stage when in menu",
    CurrentValue = false,
    Callback = function(val)
        Settings.AutoJoin = val
    end,
}, "APD_AutoJoin")

FarmTab:CreateToggle({
    Name = "Auto Retry",
    Description = "Automatically restart stage when match ends",
    CurrentValue = false,
    Callback = function(val)
        Settings.AutoRetry = val
    end,
}, "APD_AutoRetry")

FarmTab:CreateToggle({
    Name = "Auto Start Waves",
    Description = "Enable built-in Auto Start",
    CurrentValue = false,
    Callback = function(val)
        Settings.AutoStart = val
        if ClientState.setAutoStart then
            pcall(ClientState.setAutoStart, val)
        end
    end,
}, "APD_AutoStart")

FarmTab:CreateToggle({
    Name = "Auto Skip Waves",
    Description = "Enable built-in Auto Skip",
    CurrentValue = false,
    Callback = function(val)
        Settings.AutoSkip = val
        if ClientState.setAutoSkip then
            pcall(ClientState.setAutoSkip, val)
        end
    end,
}, "APD_AutoSkip")

-- Tab: Priority (placement & upgrade priority)
local PriorityTab = Window:CreateTab({
    Name = "Priority",
    Icon = "format_list_bulleted",
    ImageSource = "Material",
    ShowTitle = true,
})

local LoadoutParagraph = PriorityTab:CreateParagraph({
    Title = "Equipped Slots",
    Text = formatLoadoutText(),
})

PriorityTab:CreateButton({
    Name = "Refresh Equipped Slots",
    Description = "Updates the slot list above to match your current team",
    Callback = function()
        if LoadoutParagraph and LoadoutParagraph.Set then
            pcall(function()
                LoadoutParagraph:Set({ Title = "Equipped Slots", Text = formatLoadoutText() })
            end)
        end
    end,
})

PriorityTab:CreateDropdown({
    Name = "Place First Mode",
    Description = "Choose which unit/slot Auto Play places first",
    Options = {
        "Custom Order",
        "Slot 1 First",
        "Slot 2 First",
        "Slot 3 First",
        "Slot 4 First",
        "Slot 5 First",
        "Slot 6 First",
        "Cheapest First",
        "Most Expensive First",
    },
    CurrentOption = { Settings.PlacePriorityMode },
    MultipleOptions = false,
    Callback = function(opt)
        Settings.PlacePriorityMode = type(opt) == "table" and opt[1] or opt
    end,
}, "APD_PlacePriorityMode")

PriorityTab:CreateInput({
    Name = "Custom Place Order",
    Description = "Comma-separated slot numbers or unit names (e.g. 4,1,2,3,5,6)",
    PlaceholderText = "1,2,3,4,5,6",
    CurrentValue = "1,2,3,4,5,6",
    RemoveTextAfterFocusLost = false,
    Callback = function(text)
        if text and text:gsub("%s+", "") ~= "" then
            Settings.PlaceOrder = text
        end
    end,
}, "APD_PlaceOrder")

PriorityTab:CreateToggle({
    Name = "Place Only Specified",
    Description = "Only place slots/names listed in Custom Place Order",
    CurrentValue = false,
    Callback = function(val)
        Settings.PlaceOnlySpecified = val
    end,
}, "APD_PlaceOnlySpecified")

PriorityTab:CreateToggle({
    Name = "Finish Placing Before Upgrading",
    Description = "Place all priority units to max limit before spending cash on upgrades",
    CurrentValue = false,
    Callback = function(val)
        Settings.FinishPlacingFirst = val
    end,
}, "APD_FinishPlacingFirst")

PriorityTab:CreateDropdown({
    Name = "Upgrade Priority",
    Description = "Choose which placed units Auto Upgrade focuses on first",
    Options = {
        "Same as Place Order",
        "Custom Order",
        "Cheapest Upgrade First",
        "Most Expensive First",
        "Lowest Level First",
        "Highest Level First",
    },
    CurrentOption = { Settings.UpgradePriorityMode },
    MultipleOptions = false,
    Callback = function(opt)
        Settings.UpgradePriorityMode = type(opt) == "table" and opt[1] or opt
    end,
}, "APD_UpgradePriorityMode")

PriorityTab:CreateInput({
    Name = "Custom Upgrade Order",
    Description = "Used when Upgrade Priority is 'Custom Order' (e.g. 4,1,2)",
    PlaceholderText = "1,2,3,4,5,6",
    CurrentValue = "1,2,3,4,5,6",
    RemoveTextAfterFocusLost = false,
    Callback = function(text)
        if text and text:gsub("%s+", "") ~= "" then
            Settings.UpgradeOrder = text
        end
    end,
}, "APD_UpgradeOrder")

-- Tab: AutoPlay
local AutoPlayTab = Window:CreateTab({
    Name = "AutoPlay",
    Icon = "sports_esports",
    ImageSource = "Material",
    ShowTitle = true,
})

AutoPlayTab:CreateToggle({
    Name = "Anti-AFK",
    Description = "Prevents Roblox idle kick and blocks game IdleTimeout",
    CurrentValue = true,
    Callback = function(val)
        Settings.AntiAFK = val
    end,
}, "APD_AntiAFK")

AutoPlayTab:CreateToggle({
    Name = "Auto Play",
    Description = "Automatically places your equipped units on valid spots",
    CurrentValue = false,
    Callback = function(val)
        Settings.AutoPlay = val
    end,
}, "APD_AutoPlay")

AutoPlayTab:CreateToggle({
    Name = "Auto Upgrade",
    Description = "Automatically upgrades placed units when you have enough cash",
    CurrentValue = true,
    Callback = function(val)
        Settings.AutoUpgrade = val
    end,
}, "APD_AutoUpgrade")

-- Smart Auto Play: one distance % along the enemy path (0% enemy base, 100% our base)
AutoPlayTab:CreateSection("Smart Auto Play")

AutoPlayTab:CreateSlider({
    Name = "Autoplay Distance",
    Description = "Where on the lane towers get placed. 0% = enemy base, 100% = our base",
    Range = { 0, 100 },
    Increment = 0.1,
    CurrentValue = 50,
    Callback = function(val)
        Settings.LaneDistance = val
    end,
}, "APD_AutoPlayDistance")

AutoPlayTab:CreateToggle({
    Name = "Enabled",
    Description = "When on, Auto Play places towers at the Autoplay Distance above",
    CurrentValue = true,
    Callback = function(val)
        Settings.UseCustomLane = val
    end,
}, "APD_UseCustomLane")

-- Tab 3: Macro
local MacroTab = Window:CreateTab({
    Name = "Macro",
    Icon = "description",
    ImageSource = "Material",
    ShowTitle = true,
})

MacroTab:CreateInput({
    Name = "Macro Name",
    Description = "Filename for saving/loading macros",
    PlaceholderText = "default_macro",
    CurrentValue = "default_macro",
    RemoveTextAfterFocusLost = false,
    Callback = function(text)
        if text and text ~= "" then
            Settings.MacroName = text
        end
    end,
}, "APD_MacroName")

MacroTab:CreateToggle({
    Name = "Record Macro",
    Description = "Records unit placements, upgrades, sells & target priority",
    CurrentValue = false,
    Callback = function(val)
        if val then
            Macro.Steps = {}
            Macro.RecordStart = os.clock()
            Macro.Recording = true
            Macro.Status = "Recording..."
        else
            Macro.Recording = false
            Macro.Status = "Recorded " .. #Macro.Steps .. " steps"
        end
    end,
}, "APD_MacroRecord")

MacroTab:CreateToggle({
    Name = "Play Macro",
    Description = "Replays recorded steps automatically in-match",
    CurrentValue = false,
    Callback = function(val)
        Macro.Playing = val
        if not val then
            Macro.Status = "Stopped"
        end
    end,
}, "APD_MacroPlay")

MacroTab:CreateToggle({
    Name = "Loop Macro",
    Description = "Re-run macro on each new match",
    CurrentValue = true,
    Callback = function(val)
        Settings.MacroLoop = val
    end,
}, "APD_MacroLoop")

MacroTab:CreateButton({
    Name = "Save Macro",
    Description = "Save current macro steps to workspace folder",
    Callback = function()
        local ok, info = saveMacroToFile(Settings.MacroName)
        if Luna.Notification then
            Luna:Notification({
                Title = ok and "Macro Saved" or "Save Failed",
                Content = tostring(info),
                Icon = "save",
                ImageSource = "Material",
            })
        end
    end,
})

MacroTab:CreateButton({
    Name = "Load Macro",
    Description = "Load macro steps from workspace folder",
    Callback = function()
        local ok, info = loadMacroFromFile(Settings.MacroName)
        if Luna.Notification then
            Luna:Notification({
                Title = ok and "Macro Loaded" or "Load Failed",
                Content = ok and ("Loaded " .. tostring(info) .. " steps") or tostring(info),
                Icon = "folder_open",
                ImageSource = "Material",
            })
        end
    end,
})

MacroTab:CreateButton({
    Name = "Clear Macro",
    Description = "Clear recorded macro steps from memory",
    Callback = function()
        Macro.Steps = {}
        Macro.Status = "Cleared"
    end,
})

-- Tab: Ability
local AbilityTab = Window:CreateTab({
    Name = "Ability",
    Icon = "device_hub",
    ImageSource = "Material",
    ShowTitle = true,
})

AbilityTab:CreateParagraph({
    Title = "Auto Ability",
    Text = "Activates each placed unit's ability automatically as soon as it is off cooldown.",
})

AbilityTab:CreateToggle({
    Name = "Auto Ability",
    Description = "Automatically activates unit abilities when ready",
    CurrentValue = true,
    Callback = function(val)
        Settings.AutoAbility = val
    end,
}, "APD_AutoAbility")

-- Tab: Shop
local ShopTab = Window:CreateTab({
    Name = "Shop",
    Icon = "shopping_cart",
    ImageSource = "Material",
    ShowTitle = true,
})

ShopTab:CreateParagraph({
    Title = "Shop",
    Text = "No shop automation for Anime Pixel Defense yet.",
})

-- Tab: Event
local EventTab = Window:CreateTab({
    Name = "Event",
    Icon = "local_activity",
    ImageSource = "Material",
    ShowTitle = true,
})

EventTab:CreateParagraph({
    Title = "Event",
    Text = "Event maps are played through the Farm tab: set Mode to Event, pick a map and join.",
})

-- Tab 4: Misc (Config, Auto Save Config, Make Config)
local MiscTab = Window:CreateTab({
    Name = "Misc",
    Icon = "settings",
    ImageSource = "Material",
    ShowTitle = true,
})

MiscTab:CreateSection("Auto Save Config")

MiscTab:CreateInput({
    Name = "Auto Save Target",
    Description = "Config name used by Auto Save",
    PlaceholderText = "autosave",
    CurrentValue = "autosave",
    RemoveTextAfterFocusLost = false,
    Callback = function(text)
        if text and text:gsub("%s+", "") ~= "" then
            Settings.AutoSaveName = text
        end
    end,
}, "APD_AutoSaveName")

MiscTab:CreateToggle({
    Name = "Auto Save Config",
    Description = "Automatically saves settings whenever anything changes (also sets autoload)",
    CurrentValue = false,
    Callback = function(val)
        Settings.AutoSaveConfig = val
        if val and Luna.SaveConfig then
            local target = (Settings.AutoSaveName and Settings.AutoSaveName ~= "") and Settings.AutoSaveName or "autosave"
            pcall(function()
                Luna:SaveConfig(target)
                if writefile and Luna.Folder then
                    writefile(Luna.Folder .. "/settings/autoload.txt", target)
                end
            end)
        end
    end,
}, "APD_AutoSaveConfig")

-- Auto Save watcher loop
task.spawn(function()
    local lastSnapshot = ""
    while isAlive() do
        task.wait(1.5)
        if Settings.AutoSaveConfig and Luna.SaveConfig then
            local ok, snap = pcall(HttpService.JSONEncode, HttpService, Settings)
            if ok and snap ~= lastSnapshot then
                lastSnapshot = snap
                local target = (Settings.AutoSaveName and Settings.AutoSaveName ~= "") and Settings.AutoSaveName or "autosave"
                pcall(function()
                    Luna:SaveConfig(target)
                    if writefile and Luna.Folder then
                        writefile(Luna.Folder .. "/settings/autoload.txt", target)
                    end
                end)
            end
        end
    end
end)

-- Luna Built-in Config Creator (Make Config), Select/Load/Overwrite/Autoload
if MiscTab.BuildConfigSection then
    MiscTab:BuildConfigSection()
end

-- Tab: Theme
local ThemeTab = Window:CreateTab({
    Name = "Theme",
    Icon = "settings",
    ImageSource = "Material",
    ShowTitle = true,
})

local function applyThemeGradient(c1, c2, c3)
    Luna.ThemeGradient = ColorSequence.new{
        ColorSequenceKeypoint.new(0.00, c1),
        ColorSequenceKeypoint.new(0.50, c2),
        ColorSequenceKeypoint.new(1.00, c3),
    }
    local hui = gethui and gethui() or game:GetService("CoreGui")
    local ui = hui:FindFirstChild("Luna UI") or game:GetService("CoreGui"):FindFirstChild("Luna UI")
    local remote = ui and ui:FindFirstChild("ThemeRemote", true)
    if remote then
        remote.Value = not remote.Value
    end
end

ThemeTab:CreateParagraph({
    Title = "Theme",
    Text = "Pick a gradient accent for the interface.",
})

local themes = {
    ["Ocean"] = { Color3.fromRGB(117, 164, 206), Color3.fromRGB(123, 201, 201), Color3.fromRGB(224, 138, 184) },
    ["Sunset"] = { Color3.fromRGB(255, 145, 77), Color3.fromRGB(255, 94, 98), Color3.fromRGB(255, 195, 113) },
    ["Purple"] = { Color3.fromRGB(160, 120, 255), Color3.fromRGB(99, 179, 237), Color3.fromRGB(236, 110, 173) },
    ["Emerald"] = { Color3.fromRGB(67, 206, 162), Color3.fromRGB(24, 160, 251), Color3.fromRGB(147, 237, 199) },
    ["Mono"] = { Color3.fromRGB(235, 235, 235), Color3.fromRGB(160, 160, 160), Color3.fromRGB(235, 235, 235) },
}

for name, colors in pairs(themes) do
    ThemeTab:CreateButton({
        Name = name,
        Description = "Apply the " .. name .. " gradient",
        Callback = function()
            applyThemeGradient(colors[1], colors[2], colors[3])
        end,
    })
end

-- Tab: Test
local TestTab = Window:CreateTab({
    Name = "Test",
    Icon = "settings",
    ImageSource = "Material",
    ShowTitle = true,
})

TestTab:CreateParagraph({
    Title = "Diagnostics",
    Text = "Prints hub status to the developer console: game state, path length, towers and Autoplay Distance.",
})

TestTab:CreateButton({
    Name = "Print Debug Info",
    Callback = function()
        local towers = 0
        if G and G.towers then
            for _, t in ipairs(G.towers) do
                if not t.minion and not t.remote then
                    towers += 1
                end
            end
        end
        print(string.format(
            "[APD] state=%s act=%s money=%s towers=%d pathLen=%s distance=%s%% enabled=%s",
            tostring(G and G.state),
            tostring(G and G.runAct),
            tostring(G and G.money),
            towers,
            tostring(ClientState.pathLen),
            tostring(Settings.LaneDistance),
            tostring(Settings.UseCustomLane)
        ))
    end,
})

if Luna.LoadAutoloadConfig then
    pcall(function()
        Luna:LoadAutoloadConfig()
    end)
end
