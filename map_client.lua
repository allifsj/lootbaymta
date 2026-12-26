local LOAD_RADIUS = 215
local KEEP_RADIUS = 245
local MAX_MODELS = 180
local LOAD_PER_TICK = 5
local INITIAL_LOAD_PER_TICK = 10
local MAX_INFLIGHT = 12
local INITIAL_MAX_INFLIGHT = 6
local TICK_MS = 100
local RETRY_MS = 5000
local MIN_LOD_DISTANCE = 170
local MAX_LOD_DISTANCE = 300
local LOD_MARGIN = 120

local records = {}
local loaded, dictionaries, objects, retryAt, warned = {}, {}, {}, {}, {}
local readyFiles, downloading, downloadRetryAt, downloadWarned = {}, {}, {}, {}
local inflightCount = 0
local visit
local savedOcclusions
local renderAttached = false
local screenW, screenH = guiGetScreenSize()

if type(customMapData) == "table" then
    for _, row in ipairs(customMapData) do
        local name, scene, x, y, z, alpha, solid, dictionary, radius = unpack(row)
        if scene == "map" then
            local files = {}
            if solid then files[#files + 1] = "models/" .. name .. ".col" end
            if dictionary ~= "" then files[#files + 1] = dictionary end
            files[#files + 1] = "models/" .. name .. ".dff"
            records[#records + 1] = {
                name = name, x = x, y = y, z = z, alpha = alpha, solid = solid,
                dictionary = dictionary, radius = radius, files = files,
            }
        end
    end
    customMapData = nil
end

local function destroy(element)
    if isElement(element) then destroyElement(element) end
end

local function drawLoadingStatus()
    if not visit or not visit.waiting then return end
    local text = inflightCount > 0
        and ("Loot Bay — baixando e carregando a região (%d arquivo(s) em andamento)..."):format(inflightCount)
        or "Loot Bay — carregando a cidade e a colisão do ponto de entrada..."
    local y = math.floor(screenH * 0.78)
    dxDrawText(text, 1, y + 1, screenW + 1, y + 31, tocolor(0, 0, 0, 200), 1.1, "default-bold", "center", "center")
    dxDrawText(text, 0, y, screenW, y + 30, tocolor(145, 230, 240, 255), 1.1, "default-bold", "center", "center")
end

local function setLoadingOverlay(enabled)
    if enabled and not renderAttached then
        addEventHandler("onClientRender", root, drawLoadingStatus)
        renderAttached = true
    elseif not enabled and renderAttached then
        removeEventHandler("onClientRender", root, drawLoadingStatus)
        renderAttached = false
    end
end

local function applyEnvironment()
    if savedOcclusions == nil then
        savedOcclusions = getOcclusionsEnabled()
        if savedOcclusions then
            setOcclusionsEnabled(false)
        end
    end
end

local function restoreEnvironment()
    if savedOcclusions ~= nil then
        setOcclusionsEnabled(savedOcclusions)
        savedOcclusions = nil
    end
end

local function release(state)
    if state.object then objects[state.object] = nil end
    destroy(state.object)
    if state.id then engineFreeModel(state.id) end
    destroy(state.dff)
    destroy(state.col)
    if state.dictionary then
        local texture = dictionaries[state.dictionary]
        if texture then
            texture.users = texture.users - 1
            if texture.users <= 0 then
                destroy(texture.element)
                dictionaries[state.dictionary] = nil
            end
        end
    end
end

local function unload(record)
    local state = loaded[record]
    if not state then return end
    release(state)
    loaded[record] = nil
end

local function clear()
    for record in pairs(loaded) do unload(record) end
    retryAt, warned = {}, {}
end

local function isRecordReady(record)
    for _, path in ipairs(record.files) do
        if not readyFiles[path] then return false end
    end
    return true
end

local function queueDownloads(record, now, maxInflight)
    for _, path in ipairs(record.files) do
        if inflightCount >= maxInflight then return false end
        if not readyFiles[path] and not downloading[path]
            and (not downloadRetryAt[path] or now >= downloadRetryAt[path])
        then
            downloading[path] = true
            inflightCount = inflightCount + 1
            if not downloadFile(path) then
                if downloading[path] then
                    downloading[path] = nil
                    inflightCount = math.max(0, inflightCount - 1)
                end
                downloadRetryAt[path] = now + RETRY_MS
                if not downloadWarned[path] then
                    outputDebugString(("[Loot Bay] Falha ao solicitar download de %s."):format(path), 2)
                    downloadWarned[path] = true
                end
            end
        end
    end
    return true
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
    local lodDistance = math.max(MIN_LOD_DISTANCE, math.min(MAX_LOD_DISTANCE, math.ceil(record.radius + LOD_MARGIN)))
    engineSetModelLODDistance(id, lodDistance)
    state.object = createObject(id, record.x, record.y, record.z + visit.offset)
    if not isElement(state.object) or not setElementDimension(state.object, visit.dimension) then
        release(state)
        return false, "createObject/dimensão"
    end
    setElementFrozen(state.object, true)
    setObjectBreakable(state.object, false)
    if not record.solid then setElementCollisionsEnabled(state.object, false) end
    loaded[record] = state
    objects[state.object] = record
    return true
end

local function candidates(x, y, z)
    local nearby = {}
    for _, record in ipairs(records) do
        local dx, dy, dz = record.x - x, record.y - y, record.z - z
        local centerDist = math.sqrt(dx * dx + dy * dy + dz * dz)
        local distance = math.max(0, centerDist - record.radius)
        if distance <= (loaded[record] and KEEP_RADIUS or LOAD_RADIUS) then
            local priority = distance + centerDist * 0.001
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
    if not visit or not visit.waiting then return end
    local x, y, z = visit.x, visit.y, visit.ground
    local hit, _, _, ground, object = processLineOfSight(
        x, y, z + 2, x, y, z - 1, false, false, false, true, false,
        false, false, false, localPlayer
    )
    if hit and objects[object] and math.abs(ground - z) < 0.5 then
        visit.waiting = false
        setLoadingOverlay(false)
        triggerServerEvent("customMap:groundReady", resourceRoot)
    end
end

local function stream()
    if not visit then return end
    if getElementDimension(localPlayer) ~= visit.dimension then
        if visit.active then
            visit = nil
            setLoadingOverlay(false)
            clear()
            restoreEnvironment()
            triggerServerEvent("customMap:leftDimension", resourceRoot)
        end
        return
    end
    visit.active = true
    applyEnvironment()
    local x, y, z = getElementPosition(localPlayer)
    local nearby = candidates(x, y, z - visit.offset)
    local wanted = {}
    local limit = math.min(#nearby, MAX_MODELS)
    for i = 1, limit do wanted[nearby[i].record] = true end
    for record in pairs(loaded) do
        if not wanted[record] then unload(record) end
    end
    local budget = visit.waiting and INITIAL_LOAD_PER_TICK or LOAD_PER_TICK
    local maxInflight = visit.waiting and INITIAL_MAX_INFLIGHT or MAX_INFLIGHT
    local now, attempts = getTickCount(), 0
    local canQueue = true
    for i = 1, limit do
        local record = nearby[i].record
        if not loaded[record] then
            if isRecordReady(record) then
                if attempts < budget and (not retryAt[record] or now >= retryAt[record]) then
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
                end
            elseif canQueue then
                canQueue = queueDownloads(record, now, maxInflight)
            end
        end
        if attempts >= budget and not canQueue then break end
    end
    confirmGround()
end

addEventHandler("onClientFileDownloadComplete", resourceRoot, function(fileName, success)
    if downloading[fileName] then
        downloading[fileName] = nil
        inflightCount = math.max(0, inflightCount - 1)
    end
    if success then
        readyFiles[fileName] = true
        downloadRetryAt[fileName] = nil
        downloadWarned[fileName] = nil
    else
        downloadRetryAt[fileName] = getTickCount() + RETRY_MS
        if not downloadWarned[fileName] then
            outputDebugString(("[Loot Bay] Falha ao baixar %s."):format(fileName), 2)
            downloadWarned[fileName] = true
        end
    end
end)

addEvent("customMap:enter", true)
addEventHandler("customMap:enter", resourceRoot, function(dimension, offset, x, y, ground)
    clear()
    visit = {dimension = dimension, offset = offset, x = x, y = y, ground = ground, waiting = true}
    setLoadingOverlay(true)
    stream()
end)

addEvent("customMap:leave", true)
addEventHandler("customMap:leave", resourceRoot, function()
    visit = nil
    setLoadingOverlay(false)
    clear()
    restoreEnvironment()
end)

addEventHandler("onClientResourceStart", resourceRoot, function()
    setTimer(stream, TICK_MS, 0)
    triggerServerEvent("customMap:clientReady", resourceRoot)
end)

addEventHandler("onClientResourceStop", resourceRoot, function()
    visit = nil
    setLoadingOverlay(false)
    clear()
    restoreEnvironment()
end)
