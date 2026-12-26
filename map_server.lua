local DEFAULT_DIMENSION = 7300
local Z_OFFSET = 1100
local GROUND_X, GROUND_Y, GROUND_Z = 25, -110, 3.45
local SPAWN_WAIT = 60000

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
local returnOnSpawn = {}
local water

local function message(player, text)
    if isElement(player) then
        outputChatBox("[Loot Bay] " .. text, player, 145, 230, 240)
    end
end

local function clearVisit(player)
    local previous = visits[player]
    if not previous then return nil end
    visits[player] = nil
    if isTimer(previous.timer) then killTimer(previous.timer) end
    return previous
end

local function leave(player, teleportBack)
    local previous = clearVisit(player)
    if not previous or not isElement(player) then return false end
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

addEvent("customMap:clientReady", true)
addEventHandler("customMap:clientReady", resourceRoot, function()
    if client and source == resourceRoot then readyClients[client] = true end
end)

addEvent("customMap:leftDimension", true)
addEventHandler("customMap:leftDimension", resourceRoot, function()
    if not client or source ~= resourceRoot then return end
    if visits[client] and getElementDimension(client) ~= DIMENSION then
        leave(client, false)
    end
end)

local function enterMap(player)
    if not isElement(player) then return end
    if visits[player] then
        if getElementDimension(player) == DIMENSION then
            message(player, "Você já está em Loot Bay. Use /sairlootbay para voltar.")
            return
        end
        leave(player, false)
    end
    if not readyClients[player] then
        message(player, "Aguarde o cliente terminar de baixar e iniciar o mapa.")
        return
    end
    if not isElement(water) then
        message(player, "O mapa está indisponível. Consulte o log do servidor.")
        return
    end
    if isPedDead(player) or getPedOccupiedVehicle(player) then
        message(player, "Entre com o personagem vivo e a pé.")
        return
    end
    local x, y, z = getElementPosition(player)
    local rx, ry, rz = getElementRotation(player)
    local previous = {
        x = x, y = y, z = z, rx = rx, ry = ry, rz = rz,
        dimension = getElementDimension(player), interior = getElementInterior(player),
        frozen = isElementFrozen(player), pending = true,
    }
    visits[player] = previous
    returnOnSpawn[player] = nil
    setElementFrozen(player, true)
    setElementInterior(player, 0)
    setElementDimension(player, DIMENSION)
    setElementPosition(player, GROUND_X, GROUND_Y, Z_OFFSET + GROUND_Z + 1.2)
    setElementVelocity(player, 0, 0, 0)
    triggerClientEvent(player, "customMap:enter", resourceRoot, DIMENSION, Z_OFFSET,
        GROUND_X, GROUND_Y, GROUND_Z + Z_OFFSET)
    message(player, "Carregando a cidade (na primeira visita os arquivos da região são baixados sob demanda). Use /sairlootbay para cancelar.")
    previous.timer = setTimer(function()
        if not isElement(player) or visits[player] ~= previous then return end
        if getElementDimension(player) ~= DIMENSION then
            leave(player, false)
            return
        end
        leave(player, true)
        message(player, "A colisão do ponto de entrada não foi confirmada. Tente novamente ou veja o log do cliente.")
    end, SPAWN_WAIT, 1)
end

addCommandHandler("lootbay", enterMap)

addEvent("customMap:groundReady", true)
addEventHandler("customMap:groundReady", resourceRoot, function()
    if not client or source ~= resourceRoot then return end
    local visit = visits[client]
    if not visit or not visit.pending or getElementDimension(client) ~= DIMENSION then return end
    visit.pending = false
    if isTimer(visit.timer) then killTimer(visit.timer) end
    setElementFrozen(client, visit.frozen)
    message(client, "Cidade carregada. Use /sairlootbay para voltar.")
end)

addCommandHandler("sairlootbay", function(player)
    if not isElement(player) then return end
    if not visits[player] then
        message(player, "Você não está em Loot Bay.")
        return
    end
    if getElementDimension(player) ~= DIMENSION then
        leave(player, false)
        message(player, "Você já saiu da dimensão de Loot Bay.")
        return
    end
    leave(player, true)
    message(player, "Você saiu de Loot Bay.")
end)

addEventHandler("onPlayerWasted", root, function()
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
    clearVisit(source)
    readyClients[source], returnOnSpawn[source] = nil, nil
end)

addEventHandler("onResourceStop", resourceRoot, function()
    for _, player in ipairs(getElementsByType("player")) do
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
