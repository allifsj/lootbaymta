local DIMENSION = 7300
local Z_OFFSET = 1100
local GROUND_X, GROUND_Y, GROUND_Z = 25, -110, 3.45
local SPAWN_WAIT = 20000

local visits = {}
local readyClients = {}
local returnOnSpawn = {}
local water

local function message(player, text)
    outputChatBox("[Loot Bay] " .. text, player, 145, 230, 240)
end

local function leave(player)
    local previous = visits[player]
    if not previous then return end
    visits[player] = nil
    if isTimer(previous.timer) then killTimer(previous.timer) end
    local vehicle = getPedOccupiedVehicle(player)
    if vehicle then removePedFromVehicle(player) end
    setElementInterior(player, previous.interior)
    setElementDimension(player, previous.dimension)
    if not isPedDead(player) then
        setElementPosition(player, previous.x, previous.y, previous.z)
        setElementRotation(player, previous.rx, previous.ry, previous.rz)
    end
    setElementFrozen(player, previous.frozen)
    triggerClientEvent(player, "lootBay:leave", resourceRoot)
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

addEvent("lootBay:clientReady", true)
addEventHandler("lootBay:clientReady", resourceRoot, function()
    if client and source == resourceRoot then readyClients[client] = true end
end)

local function enterLootBay(player)
    if not isElement(player) then return end
    if visits[player] then
        message(player, "Você já está em Loot Bay. Use /sairlootbay para voltar.")
        return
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
    setElementFrozen(player, true)
    setElementInterior(player, 0)
    setElementDimension(player, DIMENSION)
    setElementPosition(player, GROUND_X, GROUND_Y, Z_OFFSET + GROUND_Z + 1.2)
    setElementVelocity(player, 0, 0, 0)
    triggerClientEvent(player, "lootBay:enter", resourceRoot, DIMENSION, Z_OFFSET,
        GROUND_X, GROUND_Y, GROUND_Z + Z_OFFSET)
    message(player, "Carregando a cidade e a colisão do ponto de entrada.")
    previous.timer = setTimer(function()
        if not isElement(player) or visits[player] ~= previous then return end
        leave(player)
        message(player, "A colisão do ponto de entrada não foi confirmada. Tente novamente ou veja o log do cliente.")
    end, SPAWN_WAIT, 1)
end

addCommandHandler("lootbay", enterLootBay)
addCommandHandler("tele", enterLootBay)

addEvent("lootBay:groundReady", true)
addEventHandler("lootBay:groundReady", resourceRoot, function()
    if not client or source ~= resourceRoot then return end
    local visit = visits[client]
    if not visit or not visit.pending or getElementDimension(client) ~= DIMENSION then return end
    visit.pending = false
    if isTimer(visit.timer) then killTimer(visit.timer) end
    setElementFrozen(client, visit.frozen)
    message(client, "Cidade carregada. Use /sairlootbay para voltar.")
end)

addCommandHandler("sairlootbay", function(player)
    if not isElement(player) or not visits[player] then return end
    leave(player)
    message(player, "Você saiu de Loot Bay.")
end)

addEventHandler("onPlayerWasted", root, function()
    local previous = visits[source]
    if previous then
        returnOnSpawn[source] = previous
        leave(source)
    end
end)

addEventHandler("onPlayerSpawn", root, function()
    local previous = returnOnSpawn[source]
    returnOnSpawn[source] = nil
    if previous and getElementDimension(source) == DIMENSION then
        setElementInterior(source, previous.interior)
        setElementDimension(source, previous.dimension)
    end
end)

addEventHandler("onPlayerQuit", root, function()
    local previous = visits[source]
    if previous and isTimer(previous.timer) then killTimer(previous.timer) end
    visits[source], readyClients[source], returnOnSpawn[source] = nil, nil, nil
end)

addEventHandler("onResourceStop", resourceRoot, function()
    for _, player in ipairs(getElementsByType("player")) do leave(player) end
    if isElement(water) then destroyElement(water) end
end)

