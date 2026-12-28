local DEFAULT_DIMENSION = 7300
local Z_OFFSET = 1100
local GROUND_X, GROUND_Y, GROUND_Z = 25, -110, 3.45
-- A full first download may take several minutes. Expire stalled visits only.
local STALL_MS = 120000
local visitSerial = 0

local function resolveDimension()
    local configured = tonumber(get("dimension"))
    if configured and configured >= 1 and configured <= 65535 then
        return math.floor(configured)
    end
    return DEFAULT_DIMENSION
end

local DIMENSION = resolveDimension()

local visits = {}
local readyClients = {}
local queuedEntries = {}
local returnOnSpawn = {}
local noclipStates = {}
local water

local function clearVisit(player)
    local previous = visits[player]
    if not previous then return nil end
    visits[player] = nil
    if previous.timer and isTimer(previous.timer) then killTimer(previous.timer) end
    return previous
end

local function restoreNoclip(player)
    local st = noclipStates[player]
    if not st then return end
    noclipStates[player] = nil
    if isElement(st.vehicle) then
        setElementAlpha(st.vehicle, st.vehAlpha or 255)
    end
    if isElement(player) then
        setElementAlpha(player, st.alpha or 255)
        setPlayerNametagShowing(player, st.nametag ~= false)
    end
end

local function applyNoclip(player, enabled)
    if not isElement(player) then return end
    if not enabled then
        restoreNoclip(player)
        return
    end
    local st = noclipStates[player]
    if not st then
        local curAlpha = getElementAlpha(player) or 255
        st = {
            alpha = curAlpha > 0 and curAlpha or 255,
            nametag = isPlayerNametagShowing(player),
        }
        noclipStates[player] = st
    end
    local veh = getPedOccupiedVehicle(player)
    if st.vehicle and st.vehicle ~= veh and isElement(st.vehicle) then
        setElementAlpha(st.vehicle, st.vehAlpha or 255)
        st.vehicle, st.vehAlpha = nil, nil
    end
    if veh and isElement(veh) and st.vehicle ~= veh then
        local vAlpha = getElementAlpha(veh) or 255
        st.vehicle = veh
        st.vehAlpha = vAlpha > 0 and vAlpha or 255
    end
    setElementAlpha(player, 0)
    setPlayerNametagShowing(player, false)
    if st.vehicle and isElement(st.vehicle) then
        setElementAlpha(st.vehicle, 0)
    end
end

local function leave(player, teleportBack)
    local previous = clearVisit(player)
    if not previous or not isElement(player) then return false end
    restoreNoclip(player)
    if teleportBack ~= false then
        local vehicle = getPedOccupiedVehicle(player)
        if vehicle then removePedFromVehicle(player) end
        setElementInterior(player, previous.interior)
        setElementDimension(player, previous.dimension)
        if not isPedDead(player) then
            setElementPosition(player, previous.x, previous.y, previous.z)
            setElementRotation(player, previous.rx, previous.ry, previous.rz)
        end
    end
    if teleportBack ~= false or previous.pending then
        setElementFrozen(player, previous.frozen)
    end
    triggerClientEvent(player, "customMap:leave", resourceRoot)
    return true
end

addEventHandler("onResourceStart", resourceRoot, function()
    local z = Z_OFFSET - 0.3
    water = createWater(-2600, -2680, z, 2600, -2680, z, -2600, 2520, z, 2600, 2520, z)
    if not water or not setElementDimension(water, DIMENSION) then
        if isElement(water) then destroyElement(water) end
        water = nil
        outputDebugString("[Loot Bay] Falha ao criar a água na dimensão reservada.", 1)
    end
end)

addEvent("customMap:leftDimension", true)
addEventHandler("customMap:leftDimension", resourceRoot, function()
    if not client or source ~= resourceRoot then return end
    if visits[client] and getElementDimension(client) ~= DIMENSION then
        leave(client, false)
    end
end)

addEvent("customMap:setNoclip", true)
addEventHandler("customMap:setNoclip", resourceRoot, function(enabled)
    if not client or source ~= resourceRoot then return end
    if enabled and visits[client] and visits[client].pending then return end
    applyNoclip(client, enabled == true)
end)

local function watchProgress(player, visit)
    if visit.timer and isTimer(visit.timer) then killTimer(visit.timer) end
    visit.timer = setTimer(function()
        if not isElement(player) or visits[player] ~= visit or not visit.pending then return end
        visit.timer = nil
        local inside = getElementDimension(player) == DIMENSION
        leave(player, inside)
        if inside then
            outputChatBox("[Loot Bay] O carregamento parou por 2 minutos. Tente entrar novamente.", player, 255, 205, 120)
        end
    end, STALL_MS, 1)
end

local function enterMap(player)
    if not isElement(player) then return end
    -- A command can arrive while the client is still loading the Lua scripts.
    if not readyClients[player] then
        queuedEntries[player] = true
        return
    end
    restoreNoclip(player)
    local existing = visits[player]
    local previous
    if existing then
        if existing.pending then return end
        previous = existing
        previous.pending = true
    else
        local x, y, z = getElementPosition(player)
        local rx, ry, rz = getElementRotation(player)
        previous = {
            x = x, y = y, z = z, rx = rx, ry = ry, rz = rz,
            dimension = getElementDimension(player), interior = getElementInterior(player),
            frozen = isElementFrozen(player), pending = true,
        }
    end
    visits[player] = previous
    visitSerial = visitSerial + 1
    previous.serial, previous.progress = visitSerial, 0
    returnOnSpawn[player] = nil

    local vehicle = getPedOccupiedVehicle(player)
    if vehicle then removePedFromVehicle(player) end

    if isPedDead(player) then
        spawnPlayer(player, GROUND_X, GROUND_Y, Z_OFFSET + GROUND_Z + 1.2, 0, getElementModel(player), 0, DIMENSION)
    else
        setElementInterior(player, 0)
        setElementDimension(player, DIMENSION)
        setElementPosition(player, GROUND_X, GROUND_Y, Z_OFFSET + GROUND_Z + 1.2)
    end
    setElementFrozen(player, true)
    setElementVelocity(player, 0, 0, 0)
    triggerClientEvent(player, "customMap:enter", resourceRoot, DIMENSION, Z_OFFSET,
        GROUND_X, GROUND_Y, GROUND_Z + Z_OFFSET, previous.serial)
    watchProgress(player, previous)
end

addEvent("customMap:clientReady", true)
addEventHandler("customMap:clientReady", resourceRoot, function()
    if not client or source ~= resourceRoot then return end
    readyClients[client] = true
    if queuedEntries[client] then
        queuedEntries[client] = nil
        enterMap(client)
    end
end)

addCommandHandler("lootbay", enterMap, false, false)
addCommandHandler("tp", enterMap, false, false)

local function pendingVisit(serial)
    if not client or source ~= resourceRoot then return end
    local visit = visits[client]
    if visit and visit.pending and visit.serial == serial and getElementDimension(client) == DIMENSION then
        return visit
    end
end

addEvent("customMap:loadingProgress", true)
addEventHandler("customMap:loadingProgress", resourceRoot, function(serial, completed)
    local visit = pendingVisit(serial)
    if visit and type(completed) == "number" and completed > visit.progress
        and completed <= 65535 and completed == math.floor(completed) then
        visit.progress = completed
        watchProgress(client, visit)
    end
end)

addEvent("customMap:loadFailed", true)
addEventHandler("customMap:loadFailed", resourceRoot, function(serial, reason)
    if not pendingVisit(serial) then return end
    leave(client, true)
    local message = "Não foi possível preparar o mapa. Tente /lootbayperf baixo antes de entrar novamente."
    if reason == "download" then
        message = "O download de um arquivo falhou. Tente /lootbay novamente."
    elseif reason == "ground" then
        message = "Não foi possível confirmar o chão da entrada. Você voltou ao ponto de origem."
    end
    outputChatBox("[Loot Bay] " .. message, client, 255, 205, 120)
end)

addEvent("customMap:groundReady", true)
addEventHandler("customMap:groundReady", resourceRoot, function(serial)
    local visit = pendingVisit(serial)
    if not visit then return end
    visit.pending = false
    if isTimer(visit.timer) then killTimer(visit.timer) end
    visit.timer = nil
    setElementFrozen(client, visit.frozen)
end)

addCommandHandler("sairlootbay", function(player)
    if not isElement(player) then return end
    queuedEntries[player] = nil
    if not visits[player] then return end
    if getElementDimension(player) ~= DIMENSION then
        leave(player, false)
        return
    end
    leave(player, true)
end, false, false)

addEventHandler("onPlayerVehicleEnter", root, function()
    if noclipStates[source] then
        applyNoclip(source, true)
    end
end)

addEventHandler("onPlayerVehicleExit", root, function(veh)
    local st = noclipStates[source]
    if st and st.vehicle == veh then
        if isElement(veh) then
            setElementAlpha(veh, st.vehAlpha or 255)
        end
        st.vehicle, st.vehAlpha = nil, nil
    end
end)

addEventHandler("onPlayerWasted", root, function()
    restoreNoclip(source)
    local previous = clearVisit(source)
    if previous then
        returnOnSpawn[source] = previous
    end
end)

addEventHandler("onPlayerSpawn", root, function()
    local previous = returnOnSpawn[source]
    returnOnSpawn[source] = nil
    if not previous then return end
    if getElementDimension(source) == DIMENSION then
        setElementInterior(source, previous.interior)
        setElementDimension(source, previous.dimension)
    end
    if previous.pending then
        setElementFrozen(source, previous.frozen)
    end
    triggerClientEvent(source, "customMap:leave", resourceRoot)
end)

addEventHandler("onPlayerQuit", root, function()
    restoreNoclip(source)
    clearVisit(source)
    readyClients[source], returnOnSpawn[source], queuedEntries[source] = nil, nil, nil
end)

addEventHandler("onResourceStop", resourceRoot, function()
    for _, player in ipairs(getElementsByType("player")) do
        restoreNoclip(player)
        if visits[player] then
            leave(player, getElementDimension(player) == DIMENSION)
        elseif returnOnSpawn[player] then
            local previous = returnOnSpawn[player]
            returnOnSpawn[player] = nil
            if getElementDimension(player) == DIMENSION then
                setElementInterior(player, previous.interior)
                setElementDimension(player, previous.dimension)
            end
        end
    end
    if isElement(water) then destroyElement(water) end
end)
