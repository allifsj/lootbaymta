-- Loot Bay v4.0 — HLOD, PVS, Occlusion/Frustum Culling, Object Pooling,
-- Adaptive LOD, Adaptive Streaming, Time Slicing & Invisible Noclip (MTA:SA 1.6.0+)

local GRID_CELL = 128
local TICK_MS = 50
local RETRY_MS = 5000

local MAX_INFLIGHT_NET = 16
local INITIAL_MAX_INFLIGHT_NET = 14
local MAX_INFLIGHT_CACHED = 64

local INITIAL_LOAD_PER_TICK = 8
local INITIAL_MAX_TICK_CPU_MS = 28
local UNLOAD_PER_TICK = 8

local MIN_LOD_DISTANCE = 95
local MAX_LOD_DISTANCE = 300
local LOD_MARGIN = 115

local HLOD_MAX_DIST = 640
local HLOD_HIDE_DIST = 155
local HLOD_COVERAGE_HIDE = 0.72
local HLOD_MAX_PER_TICK = 2

local POOL_DIM = 65534
local MAX_HIGH_POOL = 64
local MAX_LOD_POOL = 16

local SAFETY_COLLISION_DIST = 72
local MOVE_DIRTY_SQ = 2.5 * 2.5
local CAM_DIRTY_DOT = 0.965 -- ~15 deg

local PRESETS = {
    alto  = {label = "Alto",  radiusScale = 1.08, lodScale = 1.08, maxModels = 220, loadPerTick = 3, cpuMs = 6},
    medio = {label = "Médio", radiusScale = 0.88, lodScale = 0.90, maxModels = 165, loadPerTick = 2, cpuMs = 4},
    baixo = {label = "Baixo", radiusScale = 0.68, lodScale = 0.72, maxModels = 120, loadPerTick = 1, cpuMs = 3},
}

local schar = string.char
local tconcat = table.concat
local floor = math.floor
local ceil = math.ceil
local sqrt = math.sqrt
local max = math.max
local min = math.min
local abs = math.abs
local tsort = table.sort

-- RenderWare TXD builder (zero decompression, raw DXT1/DXT5 chunks)
local function u32le(v)
    local b1 = v % 256
    v = floor(v / 256)
    local b2 = v % 256
    v = floor(v / 256)
    local b3 = v % 256
    v = floor(v / 256)
    local b4 = v % 256
    return schar(b1, b2, b3, b4)
end

local function u16le(v)
    return schar(v % 256, floor(v / 256) % 256)
end

local RW_VER = schar(0xFF, 0xFF, 0x03, 0x18)
local TXD_EXT = u32le(0x03) .. u32le(0) .. RW_VER
local txdParts = {}

local function readRawFile(path)
    local f = fileOpen(path, true)
    if not f then return nil end
    local sz = fileGetSize(f)
    local data = sz > 0 and fileRead(f, sz) or nil
    fileClose(f)
    return data
end

local function buildTXD(texPaths)
    local count = #texPaths
    if count == 0 then return nil end
    local bodyLen = 16 + 12
    txdParts[2] = u32le(0x01) .. u32le(4) .. RW_VER .. u16le(count) .. u16le(2)
    for i = 1, count do
        local chunk = readRawFile(texPaths[i])
        if not chunk then return nil end
        txdParts[i + 2] = chunk
        bodyLen = bodyLen + #chunk
    end
    txdParts[count + 3] = TXD_EXT
    txdParts[1] = u32le(0x16) .. u32le(bodyLen) .. RW_VER
    local out = tconcat(txdParts, "", 1, count + 3)
    for i = 1, count + 3 do txdParts[i] = nil end
    return out
end

-- Size-adaptive base load/keep/LOD distances
local function computeModelRadii(radius)
    local loadR
    if radius < 12 then
        loadR = 92
    elseif radius < 45 then
        loadR = 92 + (radius - 12) * (113 / 33)
    else
        loadR = 210
    end
    local keepR = loadR + 34
    local lodDist = max(MIN_LOD_DISTANCE, min(MAX_LOD_DISTANCE, ceil(radius + LOD_MARGIN)))
    if radius < 15 then
        lodDist = min(lodDist, 125)
    elseif radius < 35 then
        lodDist = min(lodDist, 185)
    end
    return loadR, keepR, lodDist
end

-- Build model registry, 2D spatial hash grid, HLOD sectors, and PVS table once at start
local modelSpecs = {}
local placements = {}
local spatialGrid = {}
local hlods = {}
local pvsTable = {}
local maxModelRadius = 0

local function gridKey(cx, cy)
    return cx * 4096 + cy
end

if type(customMapModels) == "table" and type(customMapData) == "table" then
    for name, m in pairs(customMapModels) do
        local alpha, solid, tids, radius, tris, texKB = m[1], m[2], m[3], m[4], m[5] or 0, m[6] or 0
        local files = {}
        if solid then files[#files + 1] = "models/" .. name .. ".col" end
        local texPaths = {}
        local texSet = {}
        local txdKey = ""
        local texCount = (type(tids) == "table") and #tids or 0
        if texCount > 0 then
            local keyParts = {}
            for i = 1, texCount do
                local tid = tids[i]
                local tpath = ("textures/tex%05d.tx"):format(tid)
                texPaths[i] = tpath
                texSet[tid] = true
                files[#files + 1] = tpath
                keyParts[i] = tostring(tid)
            end
            txdKey = tconcat(keyParts, ",")
        end
        files[#files + 1] = "models/" .. name .. ".dff"
        local loadR, keepR, lodDist = computeModelRadii(radius)
        if radius > maxModelRadius then maxModelRadius = radius end
        modelSpecs[name] = {
            name = name, alpha = alpha, solid = solid,
            texIds = tids or {}, texSet = texSet, texCount = texCount,
            texPaths = texPaths, txdKey = txdKey,
            radius = radius, tris = tris, texKB = texKB,
            loadR = loadR, keepR = keepR, lodDist = lodDist,
            files = files, fileCount = #files,
        }
    end

    for i = 1, #customMapData do
        local row = customMapData[i]
        local spec = modelSpecs[row[1]]
        if spec then
            local x, y, z, rz = row[2], row[3], row[4], row[5] or 0
            local cellKey = gridKey(floor(x / GRID_CELL), floor(y / GRID_CELL))
            local p = {
                id = i, spec = spec,
                x = x, y = y, z = z, rz = rz,
                cellKey = cellKey,
                lastStamp = 0, priority = 0,
            }
            placements[i] = p
            local r = spec.radius
            local minCX = floor((x - r) / GRID_CELL)
            local maxCX = floor((x + r) / GRID_CELL)
            local minCY = floor((y - r) / GRID_CELL)
            local maxCY = floor((y + r) / GRID_CELL)
            for cx = minCX, maxCX do
                for cy = minCY, maxCY do
                    local gk = gridKey(cx, cy)
                    local cell = spatialGrid[gk]
                    if not cell then
                        cell = {}
                        spatialGrid[gk] = cell
                    end
                    cell[#cell + 1] = p
                end
            end
        end
    end

    if type(customMapHLODs) == "table" then
        for i = 1, #customMapHLODs do
            local row = customMapHLODs[i]
            local name, x, y, z, radius, tris, memIds = row[1], row[2], row[3], row[4], row[5], row[6] or 0, row[7]
            local majorMembers = {}
            if type(memIds) == "table" then
                for j = 1, #memIds do
                    local mp = placements[memIds[j]]
                    if mp and mp.spec.solid and mp.spec.radius >= 20 then
                        majorMembers[#majorMembers + 1] = mp
                    end
                end
            end
            hlods[#hlods + 1] = {
                name = name,
                dffPath = "models/" .. name .. ".dff",
                x = x, y = y, z = z,
                radius = radius, tris = tris,
                majorMembers = majorMembers,
                majorCount = #majorMembers,
            }
        end
    end

    if type(customMapPVS) == "table" then
        pvsTable = customMapPVS
    end

    customMapModels = nil
    customMapData = nil
    customMapHLODs = nil
    customMapPVS = nil
end

-- Runtime state
local loadedModels = {}     -- [spec] = {id, dff, col, txdEntry, users, appliedLod}
local loadedPlacements = {} -- [placement] = {object, spec}
local loadedHLODs = {}      -- [hlod] = {id, dff, object}
local dictionaries = {}     -- [txdKey] = {key, element, texSet, texCount, texKB, users}
local dictList = {}         -- array of active TXD entries for fast superset scan
local objects = {}          -- [objectElement] = placement
local retryAt, warned = {}, {}
local readyFiles, downloading, downloadRetryAt, downloadWarned = {}, {}, {}, {}

-- Object Pools (eliminates createObject/destroyElement spikes while moving!)
local highPool = {}
local lodPool = {}
local poolReuseHits = 0

local loadedPlacementCount = 0
local loadedModelCount = 0
local loadedHLODCount = 0
local activeTris = 0
local activeVramKB = 0
local txdSupersetHits = 0
local pvsCulledCount = 0
local inflightNet = 0
local inflightCached = 0

local visit
local savedOcclusions
local renderAttached = false
local statsVisible = false
local screenW, screenH = guiGetScreenSize()

-- Adaptive FPS, Adaptive LOD & preset state
local perfMode = "auto"
local autoScale = 1.0
local autoLodScale = 1.0
local appliedLodScale = 1.0
local autoMaxModels = 200
local smoothFPS = 60
local lastAutoAdjust = 0

-- Spatial query scratch tables (reused every tick -> zero GC churn!)
local queryStamp = 0
local nearby = {}
local nearbyCount = 0
local wanted = {}
local lastQX, lastQY, lastQZ = 1e9, 1e9, 1e9
local lastCamFX, lastCamFY = 0, 1
local dirtyWork = true
local pendingDownloads = false

local function destroy(element)
    if isElement(element) then destroyElement(element) end
end

local function acquirePooledObject(modelId, x, y, z, rz, dim, solid, isLowLOD)
    local pool = isLowLOD and lodPool or highPool
    local obj
    while #pool > 0 do
        local cand = pool[#pool]
        pool[#pool] = nil
        if isElement(cand) then
            obj = cand
            break
        end
    end
    if obj then
        poolReuseHits = poolReuseHits + 1
        setElementModel(obj, modelId)
        setElementDimension(obj, dim)
        setElementPosition(obj, x, y, z)
        setElementRotation(obj, 0, 0, rz)
    else
        obj = createObject(modelId, x, y, z, 0, 0, rz, isLowLOD == true)
        if not isElement(obj) or not setElementDimension(obj, dim) then
            destroy(obj)
            return nil
        end
    end
    setElementFrozen(obj, true)
    setObjectBreakable(obj, false)
    setElementCollisionsEnabled(obj, solid == true)
    return obj
end

local function releasePooledObject(obj, isLowLOD)
    if not isElement(obj) then return end
    local pool = isLowLOD and lodPool or highPool
    local cap = isLowLOD and MAX_LOD_POOL or MAX_HIGH_POOL
    if visit and #pool < cap then
        setElementCollisionsEnabled(obj, false)
        setElementDimension(obj, POOL_DIM)
        setElementPosition(obj, 0, 0, -500)
        pool[#pool + 1] = obj
    else
        destroyElement(obj)
    end
end

local function drainPools()
    for i = 1, #highPool do
        destroy(highPool[i])
        highPool[i] = nil
    end
    for i = 1, #lodPool do
        destroy(lodPool[i])
        lodPool[i] = nil
    end
end

local function getActiveSettings()
    if perfMode ~= "auto" and PRESETS[perfMode] then
        local pr = PRESETS[perfMode]
        return pr.radiusScale, pr.lodScale, pr.maxModels, pr.loadPerTick, pr.cpuMs
    end
    local loadPerTick = smoothFPS >= 48 and 3 or (smoothFPS >= 34 and 2 or 1)
    local cpuMs = smoothFPS >= 48 and 6 or (smoothFPS >= 34 and 4 or 3)
    return autoScale, autoLodScale, autoMaxModels, loadPerTick, cpuMs
end

-- Adaptive LOD update (time-sliced when lodScale changes!)
local function applyAdaptiveLOD(targetLodScale)
    if abs(targetLodScale - appliedLodScale) < 0.04 then return end
    appliedLodScale = targetLodScale
    for spec, slot in pairs(loadedModels) do
        if slot.id then
            local dist = max(75, min(MAX_LOD_DISTANCE, floor(spec.lodDist * targetLodScale + 0.5)))
            if slot.appliedLod ~= dist then
                engineSetModelLODDistance(slot.id, dist)
                slot.appliedLod = dist
            end
        end
    end
end

local function onPreRender(dt)
    if dt > 0 and dt < 500 then
        local instFPS = 1000 / dt
        smoothFPS = smoothFPS * 0.92 + instFPS * 0.08
    end
    if perfMode == "auto" and visit and not visit.waiting then
        local now = getTickCount()
        if now - lastAutoAdjust >= 2000 then
            lastAutoAdjust = now
            local prevScale, prevMax, prevLod = autoScale, autoMaxModels, autoLodScale
            if smoothFPS < 30 then
                autoScale = max(0.70, autoScale - 0.06)
                autoLodScale = max(0.68, autoLodScale - 0.07)
                autoMaxModels = max(125, autoMaxModels - 15)
            elseif smoothFPS < 38 then
                autoScale = max(0.78, autoScale - 0.03)
                autoLodScale = max(0.76, autoLodScale - 0.04)
                autoMaxModels = max(145, autoMaxModels - 8)
            elseif smoothFPS > 54 then
                autoScale = min(1.06, autoScale + 0.03)
                autoLodScale = min(1.08, autoLodScale + 0.04)
                autoMaxModels = min(215, autoMaxModels + 8)
            end
            if autoLodScale ~= prevLod then
                applyAdaptiveLOD(autoLodScale)
            end
            if autoScale ~= prevScale or autoMaxModels ~= prevMax then
                dirtyWork = true
            end
        end
    end
end

local function drawHUD()
    if not visit or not statsVisible then return end
    local rScale, lScale, maxM = getActiveSettings()
    local modeLabel = perfMode == "auto" and ("Auto (%.0f%% / LOD %.0f%%)"):format(rScale * 100, lScale * 100) or PRESETS[perfMode].label
    local lines = {
        ("Loot Bay v4.0 | FPS: %d | %s"):format(floor(smoothFPS + 0.5), modeLabel),
        ("Objs: %d/%d (Mdl: %d) | HLOD: %d | Pool: %d"):format(loadedPlacementCount, maxM, loadedModelCount, loadedHLODCount, poolReuseHits),
        ("Tris: %.1fK | TXDs: %d (Reuso: %d) | VRAM: %.1fMB"):format(activeTris / 1000, #dictList, txdSupersetHits, activeVramKB / 1024),
        ("PVS Culled: %d | DL: %d rede / %d cache"):format(pvsCulledCount, inflightNet, inflightCached),
    }
    local bx, by, bw, bh = screenW - 365, 16, 350, 86
    dxDrawRectangle(bx, by, bw, bh, tocolor(10, 14, 20, 185))
    dxDrawRectangle(bx, by, 3, bh, tocolor(145, 230, 240, 230))
    local ty = by + 7
    for i = 1, #lines do
        dxDrawText(lines[i], bx + 10, ty, bx + bw - 8, ty + 18, tocolor(225, 242, 248, 255), 0.95, "default-bold", "left", "top")
        ty = ty + 18
    end
end

local function updateRenderHooks()
    local need = visit ~= nil and (statsVisible or perfMode == "auto")
    if need and not renderAttached then
        addEventHandler("onClientPreRender", root, onPreRender)
        addEventHandler("onClientRender", root, drawHUD)
        renderAttached = true
    elseif not need and renderAttached then
        removeEventHandler("onClientPreRender", root, onPreRender)
        removeEventHandler("onClientRender", root, drawHUD)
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

-- TXD Texture Streaming with exact lookup + zero-VRAM superset reuse
local function isSubset(subIds, superSet)
    for i = 1, #subIds do
        if not superSet[subIds[i]] then return false end
    end
    return true
end

local function acquireTXD(spec)
    if spec.texCount == 0 then return nil, true end
    local exact = dictionaries[spec.txdKey]
    if exact then
        exact.users = exact.users + 1
        return exact, true
    end
    local bestEntry
    local bestCount = 1e9
    local needCount = spec.texCount
    local subIds = spec.texIds
    for i = 1, #dictList do
        local entry = dictList[i]
        if entry.texCount >= needCount and entry.texCount < bestCount then
            if isSubset(subIds, entry.texSet) then
                bestEntry = entry
                bestCount = entry.texCount
                if bestCount == needCount then break end
            end
        end
    end
    if bestEntry then
        bestEntry.users = bestEntry.users + 1
        txdSupersetHits = txdSupersetHits + 1
        return bestEntry, true
    end
    local txdRaw = buildTXD(spec.texPaths)
    local element = txdRaw and engineLoadTXD(txdRaw, false) or false
    if not element then return nil, false end
    local entry = {
        key = spec.txdKey, element = element,
        texSet = spec.texSet, texCount = spec.texCount,
        texKB = spec.texKB, users = 1,
    }
    dictionaries[spec.txdKey] = entry
    dictList[#dictList + 1] = entry
    activeVramKB = activeVramKB + entry.texKB
    return entry, true
end

local function releaseTXD(entry)
    if not entry then return end
    entry.users = entry.users - 1
    if entry.users <= 0 then
        destroy(entry.element)
        dictionaries[entry.key] = nil
        activeVramKB = max(0, activeVramKB - entry.texKB)
        for i = 1, #dictList do
            if dictList[i] == entry then
                dictList[i] = dictList[#dictList]
                dictList[#dictList] = nil
                break
            end
        end
    end
end

-- Ref-counted model slot management
local function destroyModelSlot(spec, slot)
    if slot.id then engineFreeModel(slot.id) end
    destroy(slot.dff)
    destroy(slot.col)
    if slot.txdEntry then releaseTXD(slot.txdEntry) end
    if loadedModels[spec] == slot then
        loadedModels[spec] = nil
        loadedModelCount = max(0, loadedModelCount - 1)
    end
end

local function acquireModelSlot(spec)
    local slot = loadedModels[spec]
    if slot then
        slot.users = slot.users + 1
        return slot, nil
    end
    local id = engineRequestModel("object")
    if not id then return nil, "engineRequestModel" end
    slot = {id = id, users = 1}
    local stem = "models/" .. spec.name
    if spec.solid then
        slot.col = engineLoadCOL(stem .. ".col")
        if not slot.col or not engineReplaceCOL(slot.col, id) then
            destroyModelSlot(spec, slot)
            return nil, "COL"
        end
    end
    if spec.texCount > 0 then
        local txdEntry, ok = acquireTXD(spec)
        if not ok or not txdEntry then
            destroyModelSlot(spec, slot)
            return nil, "TXD"
        end
        slot.txdEntry = txdEntry
        if not engineImportTXD(txdEntry.element, id) then
            destroyModelSlot(spec, slot)
            return nil, "engineImportTXD"
        end
    end
    slot.dff = engineLoadDFF(stem .. ".dff")
    if not slot.dff or not engineReplaceModel(slot.dff, id, spec.alpha) then
        destroyModelSlot(spec, slot)
        return nil, "DFF"
    end
    local _, lScale = getActiveSettings()
    local effLod = max(75, min(MAX_LOD_DISTANCE, floor(spec.lodDist * lScale + 0.5)))
    engineSetModelLODDistance(id, effLod)
    slot.appliedLod = effLod
    loadedModels[spec] = slot
    loadedModelCount = loadedModelCount + 1
    return slot, nil
end

local function releaseModelSlot(spec)
    local slot = loadedModels[spec]
    if not slot then return end
    slot.users = slot.users - 1
    if slot.users <= 0 then
        destroyModelSlot(spec, slot)
    end
end

local function loadPlacement(p)
    local spec = p.spec
    local slot, step = acquireModelSlot(spec)
    if not slot then return false, step end
    local obj = acquirePooledObject(slot.id, p.x, p.y, p.z + visit.offset, p.rz, visit.dimension, spec.solid, false)
    if not obj then
        releaseModelSlot(spec)
        return false, "pool/createObject"
    end
    loadedPlacements[p] = {object = obj, spec = spec}
    loadedPlacementCount = loadedPlacementCount + 1
    activeTris = activeTris + spec.tris
    objects[obj] = p
    return true
end

local function unloadPlacement(p)
    local st = loadedPlacements[p]
    if not st then return end
    if st.object then
        objects[st.object] = nil
        releasePooledObject(st.object, false)
    end
    releaseModelSlot(st.spec)
    loadedPlacements[p] = nil
    loadedPlacementCount = max(0, loadedPlacementCount - 1)
    activeTris = max(0, activeTris - st.spec.tris)
end

-- Sector HLOD load/unload (zero textures, untextured vertex-colored distant silhouettes!)
local function unloadHLOD(h)
    local st = loadedHLODs[h]
    if not st then return end
    if st.object then releasePooledObject(st.object, true) end
    if st.id then engineFreeModel(st.id) end
    destroy(st.dff)
    loadedHLODs[h] = nil
    loadedHLODCount = max(0, loadedHLODCount - 1)
    activeTris = max(0, activeTris - h.tris)
end

local function loadHLOD(h)
    local id = engineRequestModel("object")
    if not id then return false end
    local dff = engineLoadDFF(h.dffPath)
    if not dff or not engineReplaceModel(dff, id, false) then
        destroy(dff)
        engineFreeModel(id)
        return false
    end
    engineSetModelLODDistance(id, MAX_LOD_DISTANCE)
    local obj = acquirePooledObject(id, h.x, h.y, h.z + visit.offset, 0, visit.dimension, false, true)
    if not obj then
        destroy(dff)
        engineFreeModel(id)
        return false
    end
    loadedHLODs[h] = {id = id, dff = dff, object = obj}
    loadedHLODCount = loadedHLODCount + 1
    activeTris = activeTris + h.tris
    return true
end

local function clear()
    for p in pairs(loadedPlacements) do
        unloadPlacement(p)
    end
    for h in pairs(loadedHLODs) do
        unloadHLOD(h)
    end
    for spec, slot in pairs(loadedModels) do
        destroyModelSlot(spec, slot)
    end
    drainPools()
    loadedPlacementCount = 0
    loadedModelCount = 0
    loadedHLODCount = 0
    activeTris = 0
    activeVramKB = 0
    txdSupersetHits = 0
    pvsCulledCount = 0
    retryAt, warned = {}, {}
    lastQX, lastQY, lastQZ = 1e9, 1e9, 1e9
    dirtyWork = true
end

local function isModelReady(spec)
    local files = spec.files
    for i = 1, spec.fileCount do
        if not readyFiles[files[i]] then return false end
    end
    return true
end

local function queueFileDownload(path, now, maxNet)
    if readyFiles[path] or downloading[path] then return true, false end
    if downloadRetryAt[path] and now < downloadRetryAt[path] then return true, false end
    local isCached = fileExists(path)
    if isCached then
        if inflightCached >= MAX_INFLIGHT_CACHED then return false, false end
        downloading[path] = "cached"
        inflightCached = inflightCached + 1
    else
        if inflightNet >= maxNet then return false, false end
        downloading[path] = "net"
        inflightNet = inflightNet + 1
    end
    if downloadFile(path) then
        return true, true
    end
    local kind = downloading[path]
    if kind then
        downloading[path] = nil
        if kind == "cached" then
            inflightCached = max(0, inflightCached - 1)
        else
            inflightNet = max(0, inflightNet - 1)
        end
    end
    downloadRetryAt[path] = now + RETRY_MS
    if not downloadWarned[path] then
        outputDebugString(("[Loot Bay] Falha ao solicitar download de %s."):format(path), 2)
        downloadWarned[path] = true
    end
    return true, false
end

local function queueDownloads(spec, now, maxNet)
    local files = spec.files
    local queuedAny = false
    for i = 1, spec.fileCount do
        local ok, q = queueFileDownload(files[i], now, maxNet)
        if q then queuedAny = true end
        if not ok then return false, queuedAny end
    end
    return true, queuedAny
end

local function sortByPriority(a, b)
    if a.priority ~= b.priority then return a.priority < b.priority end
    return a.id < b.id
end

local function collectNearby(px, py, pz, qx, qy, camFX, camFY, radiusScale)
    queryStamp = queryStamp + 1
    local stamp = queryStamp
    local searchR = max(95, 250 * radiusScale)
    local minX = (px < qx and px or qx) - searchR
    local maxX = (px > qx and px or qx) + searchR
    local minY = (py < qy and py or qy) - searchR
    local maxY = (py > qy and py or qy) + searchR
    local minCX = floor(minX / GRID_CELL)
    local maxCX = floor(maxX / GRID_CELL)
    local minCY = floor(minY / GRID_CELL)
    local maxCY = floor(maxY / GRID_CELL)

    -- PVS occlusion lookup (only when player is near ground level < 45m so aerial views stay complete)
    local pvsBlocked = (pz < 45.0) and pvsTable[gridKey(floor(px / GRID_CELL), floor(py / GRID_CELL))] or nil
    local culled = 0

    local count = 0
    for cx = minCX, maxCX do
        local baseKey = cx * 4096
        for cy = minCY, maxCY do
            local cell = spatialGrid[baseKey + cy]
            if cell then
                for i = 1, #cell do
                    local p = cell[i]
                    if p.lastStamp ~= stamp then
                        p.lastStamp = stamp
                        local spec = p.spec
                        local isLoaded = loadedPlacements[p] ~= nil
                        local dx, dy, dz = p.x - px, p.y - py, p.z - pz
                        local centerDist = sqrt(dx * dx + dy * dy + dz * dz)
                        local surfDist = max(0, centerDist - spec.radius)

                        -- Conservative PVS check (never cull within safety bubble!)
                        if pvsBlocked and surfDist > SAFETY_COLLISION_DIST and pvsBlocked[p.cellKey] then
                            culled = culled + 1
                        else
                            local qdx, qdy = p.x - qx, p.y - qy
                            local qSurf = max(0, sqrt(qdx * qdx + qdy * qdy + dz * dz) - spec.radius)
                            local effDist = qSurf < surfDist and qSurf or surfDist

                            local threshold = (isLoaded and spec.keepR or spec.loadR) * radiusScale
                            if spec.solid and threshold < 85 then threshold = 85 end

                            -- Behind-camera occlusion/frustum tightening outside safety collision bubble
                            local dot = 0.0
                            if centerDist > 8 then
                                local invLen = 1 / sqrt(dx * dx + dy * dy + 1e-4)
                                dot = (dx * camFX + dy * camFY) * invLen
                                if dot < -0.35 and surfDist > SAFETY_COLLISION_DIST then
                                    threshold = min(threshold, max(SAFETY_COLLISION_DIST + 20, threshold * 0.65))
                                end
                            end

                            if effDist <= threshold then
                                local prio = effDist + centerDist * 0.001
                                if spec.solid and surfDist < 55 then
                                    prio = prio - 130
                                end
                                if spec.radius >= 55 then
                                    prio = prio - 22
                                end
                                if dot > 0.25 then
                                    prio = prio - 34 * dot
                                elseif dot < -0.25 and surfDist > 35 then
                                    prio = prio + 32
                                end
                                if isLoaded then
                                    prio = prio - 14
                                end
                                p.priority = prio
                                count = count + 1
                                nearby[count] = p
                            end
                        end
                    end
                end
            end
        end
    end

    pvsCulledCount = culled
    for i = count + 1, nearbyCount do
        nearby[i] = nil
    end
    nearbyCount = count
    if count > 1 then
        tsort(nearby, sortByPriority)
    end
end

-- Stream & switch Sector HLODs (distant full-island skyline, auto-hidden when close sector loads!)
local function updateHLODs(px, py, pz, now, tickStart, cpuBudget, maxNet)
    if #hlods == 0 or (visit and visit.waiting) then return end
    local loadedThisTick = 0
    for i = 1, #hlods do
        local h = hlods[i]
        local dx, dy = h.x - px, h.y - py
        local dist = sqrt(dx * dx + dy * dy)
        local surfDist = max(0, dist - h.radius)

        -- Decide if this Sector HLOD should be visible:
        -- Visible up to HLOD_MAX_DIST, hidden once player is close AND >= 72% of its major buildings are loaded!
        local wantHLOD = surfDist <= HLOD_MAX_DIST
        if wantHLOD and surfDist < HLOD_HIDE_DIST and h.majorCount > 0 then
            local loadedMajor = 0
            local members = h.majorMembers
            for j = 1, h.majorCount do
                if loadedPlacements[members[j]] then
                    loadedMajor = loadedMajor + 1
                end
            end
            if (loadedMajor / h.majorCount) >= HLOD_COVERAGE_HIDE then
                wantHLOD = false
            end
        end

        local active = loadedHLODs[h] ~= nil
        if wantHLOD and not active then
            if readyFiles[h.dffPath] then
                if loadedThisTick < HLOD_MAX_PER_TICK and (getTickCount() - tickStart < cpuBudget + 2) then
                    if loadHLOD(h) then
                        loadedThisTick = loadedThisTick + 1
                    end
                else
                    dirtyWork = true
                end
            else
                queueFileDownload(h.dffPath, now, maxNet)
                pendingDownloads = true
            end
        elseif not wantHLOD and active then
            unloadHLOD(h)
        end
    end
end

local function confirmGround()
    if not visit or not visit.waiting then return end
    local x, y, z = visit.x, visit.y, visit.ground
    local hit, _, _, ground, object = processLineOfSight(
        x, y, z + 2, x, y, z - 1, false, false, false, true, false,
        false, false, false, localPlayer
    )
    if hit and objects[object] and abs(ground - z) < 0.5 then
        visit.waiting = false
        dirtyWork = true
        updateRenderHooks()
        triggerServerEvent("customMap:groundReady", resourceRoot)
    end
end

local function stream()
    if not visit then return end
    if getElementDimension(localPlayer) ~= visit.dimension then
        if visit.active then
            visit = nil
            updateRenderHooks()
            clear()
            restoreEnvironment()
            triggerServerEvent("customMap:leftDimension", resourceRoot)
        end
        return
    end
    visit.active = true
    applyEnvironment()

    local px, py, pz = getElementPosition(localPlayer)
    local localZ = pz - visit.offset

    local cx, cy, _, lx, ly = getCameraMatrix()
    local camFX, camFY = 0, 1
    if cx and lx then
        local fdx, fdy = lx - cx, ly - cy
        local flen = sqrt(fdx * fdx + fdy * fdy)
        if flen > 0.001 then
            camFX, camFY = fdx / flen, fdy / flen
        end
    end

    local mover = getPedOccupiedVehicle(localPlayer) or localPlayer
    local vx, vy = getElementVelocity(mover)
    local lookX, lookY = 0, 0
    if vx and vy then
        local vmag = sqrt(vx * vx + vy * vy)
        if vmag > 0.08 then
            local lead = min(70, vmag * 45)
            lookX = (vx / vmag) * lead
            lookY = (vy / vmag) * lead
        end
    end
    local qx, qy = px + lookX, py + lookY

    local mdx, mdy, mdz = qx - lastQX, qy - lastQY, localZ - lastQZ
    local movedSq = mdx * mdx + mdy * mdy + mdz * mdz
    local camDot = camFX * lastCamFX + camFY * lastCamFY
    local needRescan = visit.waiting or movedSq >= MOVE_DIRTY_SQ or camDot < CAM_DIRTY_DOT

    if not needRescan and not dirtyWork and not pendingDownloads then
        return
    end

    local tickStart = getTickCount()
    local radiusScale, lodScale, maxModels, steadyLoads, steadyCpuMs = getActiveSettings()
    applyAdaptiveLOD(lodScale)

    if needRescan or dirtyWork then
        lastQX, lastQY, lastQZ = qx, qy, localZ
        lastCamFX, lastCamFY = camFX, camFY
        collectNearby(px, py, localZ, qx, qy, camFX, camFY, radiusScale)
    end

    for k in pairs(wanted) do wanted[k] = nil end
    local limit = min(nearbyCount, maxModels)
    for i = 1, limit do
        wanted[nearby[i]] = true
    end

    -- Time-sliced unloading (recycles objects into Object Pool!)
    local unloaded = 0
    local moreToUnload = false
    for p in pairs(loadedPlacements) do
        if not wanted[p] then
            if not visit.waiting and unloaded >= UNLOAD_PER_TICK then
                moreToUnload = true
                break
            end
            unloadPlacement(p)
            unloaded = unloaded + 1
        end
    end

    -- Time-sliced loading & texture/model streaming
    local budget = visit.waiting and INITIAL_LOAD_PER_TICK or steadyLoads
    local cpuBudget = visit.waiting and INITIAL_MAX_TICK_CPU_MS or steadyCpuMs
    local maxNet = visit.waiting and INITIAL_MAX_INFLIGHT_NET or MAX_INFLIGHT_NET
    local now, attempts = tickStart, 0
    local canQueueNet = true
    local canLoad = (loadedPlacementCount < maxModels) and (getTickCount() - tickStart < cpuBudget)
    local moreToLoad = false
    local anyNotReady = false

    for i = 1, limit do
        local p = nearby[i]
        if not loadedPlacements[p] then
            local spec = p.spec
            if isModelReady(spec) then
                if canLoad and attempts < budget and (not retryAt[spec] or now >= retryAt[spec]) then
                    local ok, step = loadPlacement(p)
                    attempts = attempts + 1
                    if ok then
                        retryAt[spec], warned[spec] = nil, nil
                    else
                        retryAt[spec] = now + RETRY_MS
                        if not warned[spec] then
                            outputDebugString(("[Loot Bay] Falha ao carregar %s (%s)."):format(spec.name, tostring(step)), 2)
                            warned[spec] = true
                        end
                    end
                    if loadedPlacementCount >= maxModels or getTickCount() - tickStart >= cpuBudget then
                        canLoad = false
                    end
                else
                    moreToLoad = true
                end
            else
                anyNotReady = true
                if canQueueNet then
                    local okQ = queueDownloads(spec, now, maxNet)
                    if not okQ then canQueueNet = false end
                end
            end
        end
        if (not canLoad or attempts >= budget) and not canQueueNet and anyNotReady and moreToLoad then
            break
        end
    end

    dirtyWork = moreToUnload or moreToLoad
    pendingDownloads = anyNotReady
    updateHLODs(px, py, localZ, now, tickStart, cpuBudget, maxNet)
    confirmGround()
end

addEventHandler("onClientFileDownloadComplete", resourceRoot, function(fileName, success)
    local kind = downloading[fileName]
    if kind then
        downloading[fileName] = nil
        if kind == "cached" then
            inflightCached = max(0, inflightCached - 1)
        else
            inflightNet = max(0, inflightNet - 1)
        end
    end
    if success then
        readyFiles[fileName] = true
        downloadRetryAt[fileName] = nil
        downloadWarned[fileName] = nil
        dirtyWork = true
    else
        downloadRetryAt[fileName] = getTickCount() + RETRY_MS
        if not downloadWarned[fileName] then
            outputDebugString(("[Loot Bay] Falha ao baixar %s."):format(fileName), 2)
            downloadWarned[fileName] = true
        end
        pendingDownloads = true
    end
end)

addEvent("customMap:enter", true)
addEventHandler("customMap:enter", resourceRoot, function(dimension, offset, x, y, ground)
    clear()
    visit = {dimension = dimension, offset = offset, x = x, y = y, ground = ground, waiting = true}
    updateRenderHooks()
    stream()
end)

addEvent("customMap:leave", true)
addEventHandler("customMap:leave", resourceRoot, function()
    visit = nil
    updateRenderHooks()
    clear()
    restoreEnvironment()
end)

addCommandHandler("lootbayperf", function(_, mode)
    local m = type(mode) == "string" and mode:lower() or ""
    if m == "auto" or PRESETS[m] then
        perfMode = m
        if m == "auto" then
            autoScale = 1.0
            autoLodScale = 1.0
            autoMaxModels = 200
            applyAdaptiveLOD(1.0)
        else
            applyAdaptiveLOD(PRESETS[m].lodScale)
        end
        dirtyWork = true
        lastQX = 1e9
        updateRenderHooks()
    end
end, false, false)

addCommandHandler("lootbaystats", function()
    statsVisible = not statsVisible
    updateRenderHooks()
end, false, false)

-- Noclip (/nc e /noclip) liberado para qualquer jogador, 100% invisível e silencioso
local noclipEnabled = false
local noclipTarget = nil
local noclipSavedAlpha = 255
local noclipSavedTargetAlpha = 255
local noclipSpeed = 1.0

local function onNoclipDamage()
    if noclipEnabled then
        cancelEvent()
    end
end

local function onNoclipPreRender(dt)
    if not noclipEnabled then return end
    local target = getPedOccupiedVehicle(localPlayer) or localPlayer
    if target ~= noclipTarget then
        if isElement(noclipTarget) then
            setElementCollisionsEnabled(noclipTarget, true)
            setElementAlpha(noclipTarget, noclipTarget == localPlayer and noclipSavedAlpha or noclipSavedTargetAlpha)
        end
        noclipTarget = target
        local ta = getElementAlpha(target) or 255
        if target ~= localPlayer then
            noclipSavedTargetAlpha = ta > 0 and ta or 255
        end
        setElementCollisionsEnabled(target, false)
        setElementAlpha(localPlayer, 0)
        setElementAlpha(target, 0)
        triggerServerEvent("customMap:setNoclip", resourceRoot, true)
    end

    if getElementAlpha(localPlayer) ~= 0 then
        setElementAlpha(localPlayer, 0)
    end
    if target ~= localPlayer and getElementAlpha(target) ~= 0 then
        setElementAlpha(target, 0)
    end

    local cx, cy, cz, lx, ly, lz = getCameraMatrix()
    if not cx or not lx then return end

    local fx, fy, fz = lx - cx, ly - cy, lz - cz
    local flen = sqrt(fx * fx + fy * fy + fz * fz)
    if flen > 0.0001 then
        fx, fy, fz = fx / flen, fy / flen, fz / flen
    end

    local rx, ry = fy, -fx
    local rlen = sqrt(rx * rx + ry * ry)
    if rlen > 0.0001 then
        rx, ry = rx / rlen, ry / rlen
    end

    local speed = 35 * noclipSpeed
    if getKeyState("lshift") or getKeyState("rshift") then
        speed = speed * 3.0
    elseif getKeyState("lalt") or getKeyState("ralt") then
        speed = speed * 0.25
    end

    local step = speed * (min(dt, 100) / 1000)
    local mx, my, mz = 0, 0, 0

    if getKeyState("w") then mx, my, mz = mx + fx, my + fy, mz + fz end
    if getKeyState("s") then mx, my, mz = mx - fx, my - fy, mz - fz end
    if getKeyState("d") then mx, my = mx + rx, my + ry end
    if getKeyState("a") then mx, my = mx - rx, my - ry end
    if getKeyState("space") then mz = mz + 1 end
    if getKeyState("lctrl") or getKeyState("c") then mz = mz - 1 end

    local x, y, z = getElementPosition(target)
    if mx ~= 0 or my ~= 0 or mz ~= 0 then
        local mlen = sqrt(mx * mx + my * my + mz * mz)
        x = x + (mx / mlen) * step
        y = y + (my / mlen) * step
        z = z + (mz / mlen) * step
        setElementPosition(target, x, y, z, false)
    end
    setElementVelocity(target, 0, 0, 0)
end

local function disableNoclip(syncServer)
    if not noclipEnabled then return end
    noclipEnabled = false
    removeEventHandler("onClientPreRender", root, onNoclipPreRender)
    removeEventHandler("onClientPlayerDamage", localPlayer, onNoclipDamage)
    if isElement(noclipTarget) then
        setElementCollisionsEnabled(noclipTarget, true)
        setElementVelocity(noclipTarget, 0, 0, 0)
        if noclipTarget ~= localPlayer then
            setElementAlpha(noclipTarget, noclipSavedTargetAlpha or 255)
        end
    end
    setElementAlpha(localPlayer, noclipSavedAlpha or 255)
    setElementFrozen(localPlayer, false)
    noclipTarget = nil
    if syncServer then
        triggerServerEvent("customMap:setNoclip", resourceRoot, false)
    end
end

local function toggleNoclip()
    if noclipEnabled then
        disableNoclip(true)
    else
        noclipEnabled = true
        local pa = getElementAlpha(localPlayer) or 255
        noclipSavedAlpha = pa > 0 and pa or 255
        noclipTarget = getPedOccupiedVehicle(localPlayer) or localPlayer
        if noclipTarget ~= localPlayer then
            local ta = getElementAlpha(noclipTarget) or 255
            noclipSavedTargetAlpha = ta > 0 and ta or 255
        end
        setElementFrozen(localPlayer, false)
        setElementAlpha(localPlayer, 0)
        if isElement(noclipTarget) then
            setElementCollisionsEnabled(noclipTarget, false)
            setElementAlpha(noclipTarget, 0)
            setElementVelocity(noclipTarget, 0, 0, 0)
        end
        addEventHandler("onClientPreRender", root, onNoclipPreRender)
        addEventHandler("onClientPlayerDamage", localPlayer, onNoclipDamage)
        triggerServerEvent("customMap:setNoclip", resourceRoot, true)
    end
end

addCommandHandler("nc", toggleNoclip, false, false)
addCommandHandler("noclip", toggleNoclip, false, false)

addEventHandler("onClientResourceStart", resourceRoot, function()
    setTimer(stream, TICK_MS, 0)
    triggerServerEvent("customMap:clientReady", resourceRoot)
end)

addEventHandler("onClientResourceStop", resourceRoot, function()
    disableNoclip(false)
    visit = nil
    statsVisible = false
    updateRenderHooks()
    clear()
    restoreEnvironment()
end)
