local LOAD_RADIUS = 215
local KEEP_RADIUS = 245
local MAX_MODELS = 180
local LOAD_PER_TICK = 5
local TICK_MS = 100
local RETRY_MS = 5000

local records = {}
local loaded, dictionaries, objects, retryAt, warned = {}, {}, {}, {}, {}
local visit

for _, row in ipairs(lootBayModels) do
    local name, scene, x, y, z, alpha, solid, dictionary, radius = unpack(row)
    if scene == "cidade" then
        records[#records + 1] = {
            name = name, x = x, y = y, z = z, alpha = alpha, solid = solid,
            dictionary = dictionary, radius = radius,
        }
    end
end

local function destroy(element)
    if isElement(element) then destroyElement(element) end
end

local function release(state)
    if state.object then objects[state.object] = nil end
    destroy(state.object)
    engineFreeModel(state.id)
    destroy(state.dff)
    destroy(state.col)
    if state.dictionary then
        local texture = dictionaries[state.dictionary]
        texture.users = texture.users - 1
        if texture.users == 0 then
            destroy(texture.element)
            dictionaries[state.dictionary] = nil
        end
    end
end

local function unload(record)
    release(loaded[record])
    loaded[record] = nil
end

local function clear()
    for record in pairs(loaded) do unload(record) end
    retryAt, warned = {}, {}
end

local function load(record)
    local id = engineRequestModel("object")
    if not id then return false, "engineRequestModel" end
    local state = {id = id}
    local stem = "models/" .. record.name
    if record.solid then
        state.col = engineLoadCOL(stem .. ".col")
        if not state.col or not engineReplaceCOL(state.col, id) then
            release(state)
            return false, "COL"
        end
    end
    if record.dictionary ~= "" then
        local texture = dictionaries[record.dictionary]
        if not texture then
            local element = engineLoadTXD(record.dictionary, false)
            if not element then
                release(state)
                return false, "TXD"
            end
            texture = {element = element, users = 0}
            dictionaries[record.dictionary] = texture
        end
        texture.users = texture.users + 1
        state.dictionary = record.dictionary
        if not engineImportTXD(texture.element, id) then
            release(state)
            return false, "engineImportTXD"
        end
    end
    state.dff = engineLoadDFF(stem .. ".dff")
    if not state.dff or not engineReplaceModel(state.dff, id, record.alpha) then
        release(state)
        return false, "DFF"
    end
    engineSetModelLODDistance(id, 170)
    state.object = createObject(id, record.x, record.y, record.z + visit.offset)
    if not isElement(state.object) or not setElementDimension(state.object, visit.dimension) then
        release(state)
        return false, "createObject/dimensão"
    end
    setElementFrozen(state.object, true)
    if not record.solid then setElementCollisionsEnabled(state.object, false) end
    loaded[record] = state
    objects[state.object] = record
    return true
end

local function candidates(x, y, z)
    local nearby = {}
    for _, record in ipairs(records) do
        local dx, dy, dz = record.x - x, record.y - y, record.z - z
        local distance = math.max(0, math.sqrt(dx * dx + dy * dy + dz * dz) - record.radius)
        if distance <= (loaded[record] and KEEP_RADIUS or LOAD_RADIUS) then
            local priority = distance
            if record.solid and distance < 55 then priority = priority - 65 end
            if loaded[record] then priority = priority - 12 end
            nearby[#nearby + 1] = {record = record, priority = priority}
        end
    end
    table.sort(nearby, function(a, b)
        if a.priority ~= b.priority then return a.priority < b.priority end
        return a.record.name < b.record.name
    end)
    return nearby
end

local function confirmGround()
    if not visit.waiting then return end
    local x, y, z = visit.x, visit.y, visit.ground
    local hit, _, _, ground, object = processLineOfSight(
        x, y, z + 2, x, y, z - 1, false, false, false, true, false,
        false, false, false, localPlayer
    )
    if hit and objects[object] and math.abs(ground - z) < 0.35 then
        visit.waiting = false
        triggerServerEvent("lootBay:groundReady", resourceRoot)
    end
end

local function stream()
    if not visit then return end
    if getElementDimension(localPlayer) ~= visit.dimension then
        if visit.active then
            clear()
            visit = nil
        end
        return
    end
    visit.active = true
    local x, y, z = getElementPosition(localPlayer)
    local nearby = candidates(x, y, z - visit.offset)
    local wanted = {}
    local limit = math.min(#nearby, MAX_MODELS)
    for i = 1, limit do wanted[nearby[i].record] = true end
    for record in pairs(loaded) do
        if not wanted[record] then unload(record) end
    end
    local now, attempts = getTickCount(), 0
    for i = 1, limit do
        local record = nearby[i].record
        if not loaded[record] and (not retryAt[record] or now >= retryAt[record]) then
            local ok, step = load(record)
            attempts = attempts + 1
            if ok then
                retryAt[record], warned[record] = nil, nil
            else
                retryAt[record] = now + RETRY_MS
                if not warned[record] then
                    outputDebugString(("[Loot Bay] Falha ao carregar %s (%s)."):format(record.name, step), 2)
                    warned[record] = true
                end
            end
            if attempts == LOAD_PER_TICK then break end
        end
    end
    confirmGround()
end

addEvent("lootBay:enter", true)
addEventHandler("lootBay:enter", resourceRoot, function(dimension, offset, x, y, ground)
    clear()
    visit = {dimension = dimension, offset = offset, x = x, y = y, ground = ground, waiting = true}
    stream()
end)

addEvent("lootBay:leave", true)
addEventHandler("lootBay:leave", resourceRoot, function()
    visit = nil
    clear()
end)

addEventHandler("onClientResourceStart", resourceRoot, function()
    setTimer(stream, TICK_MS, 0)
    triggerServerEvent("lootBay:clientReady", resourceRoot)
end)

addEventHandler("onClientResourceStop", resourceRoot, clear)
