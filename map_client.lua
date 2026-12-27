-- Loot Bay 4.3 | MTA:SA 1.6
local GRID_CELL, TICK_MS, RETRY_MS = 128, 50, 5000
local MAX_INFLIGHT, REQUESTS_PER_TICK = 24, 18
local UNLOAD_PER_TICK, LOD_PER_TICK = 4, 10
local MAX_LOD_DISTANCE = 300
local HLOD_MAX_DIST, HLOD_HIDE_DIST = 640, 155
local HLOD_COVERAGE_HIDE, HLOD_MAX_PER_TICK = 0.72, 1
local POOL_DIM, MAX_HIGH_POOL, MAX_LOD_POOL = 65534, 56, 8
local SAFETY_COLLISION_DIST = 55
local MOVE_DIRTY_SQ, CAM_DIRTY_DOT = 3 * 3, 0.965
-- Floor intersecting (25, -110, 3.45), checked against COL3 in test_streaming.py.
local SPAWN_FLOOR = "obj_0083"
local PRESETS = {
    alto  = {label = "Alto",  radiusScale = 1.23, lodScale = 1.08, maxModels = 210, loadPerTick = 3, cpuMs = 5, texCap = 512},
    medio = {label = "Médio", radiusScale = 0.88, lodScale = 0.90, maxModels = 132, loadPerTick = 2, cpuMs = 4, texCap = 256},
    baixo = {label = "Baixo", radiusScale = 0.66, lodScale = 0.72, maxModels = 96, loadPerTick = 2, cpuMs = 3, texCap = 128},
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

-- Native D3D9 chunks already contain filtered DXT mipmaps. Seek straight to the
-- chosen level and keep the remaining levels, alpha and addressing unchanged.
local function readTexture(f, size, cap)
    if size < 124 then return nil end
    -- Fast path for the small, full mip chains in this export.
    if cap >= 512 or (cap >= 256 and size <= 43864) or size <= 11092 then
        local raw = fileRead(f, size)
        if raw and #raw == size then return raw end
        return nil
    end
    local hdr = fileRead(f, 112)
    if not hdr or #hdr ~= 112 then return nil end
    local fmt = hdr:sub(101, 104)
    local w, hiW, h, hiH, depth, levels = hdr:byte(105, 110)
    w, h = w + hiW * 256, h + hiH * 256
    local skip = 0
    if hdr:byte(25) == 9 and (fmt == "DXT1" or fmt == "DXT5") then
        local block = fmt == "DXT1" and 8 or 16
        while levels > 1 and (w > cap or h > cap) do
            skip = skip + 4 + ceil(w / 4) * ceil(h / 4) * block
            w, h, levels = max(1, floor(w / 2)), max(1, floor(h / 2)), levels - 1
        end
    end
    if skip > 0 then
        size = size - skip
        if size < 124 or fileSetPos(f, 112 + skip) ~= 112 + skip then return nil end
        -- Rewrite native texture and nested struct lengths, size and mip count.
        hdr = hdr:sub(1, 4) .. u32le(size - 12) .. hdr:sub(9, 16) .. u32le(size - 36)
            .. hdr:sub(21, 104) .. u16le(w) .. u16le(h) .. schar(depth, levels) .. hdr:sub(111)
    end
    local data = fileRead(f, size - 112)
    if data and #data == size - 112 then return hdr .. data end
end

-- Count references while registering models. Rare textures bypass the cache
-- so a large one-off model never evicts the textures used across the city.
local textureUses = {}
local CACHE_BYTES = 6 * 1024 * 1024
local textureCache, cachedBytes, cachedCap = {}, 0, nil

local function clearTextureCache()
    textureCache, cachedBytes, cachedCap = {}, 0, nil
end

local function readRawFile(path, cap)
    if cachedCap ~= cap then
        clearTextureCache()
        cachedCap = cap
    end
    local cached = textureCache[path]
    if cached then return cached end
    local f = fileOpen(path, true)
    if not f then return nil end
    local chunk = readTexture(f, fileGetSize(f), cap)
    fileClose(f)
    -- Thresholds fit the most shared textures at each mip level in 6 MiB.
    local minUses = cap >= 512 and 26 or (cap >= 256 and 15 or 4)
    if chunk and (textureUses[path] or 0) >= minUses and cachedBytes + #chunk <= CACHE_BYTES then
        textureCache[path] = chunk
        cachedBytes = cachedBytes + #chunk
    end
    return chunk
end

local function buildTXD(texPaths, cap)
    local count = #texPaths
    if count == 0 then return nil end
    local bodyLen = 16 + 12
    txdParts[2] = u32le(0x01) .. u32le(4) .. RW_VER .. u16le(count) .. u16le(2)
    for i = 1, count do
        local chunk = readRawFile(texPaths[i], cap)
        if not chunk then
            for j = 2, i + 1 do txdParts[j] = nil end
            return nil
        end
        txdParts[i + 2] = chunk
        bodyLen = bodyLen + #chunk
    end
    txdParts[count + 3] = TXD_EXT
    txdParts[1] = u32le(0x16) .. u32le(bodyLen) .. RW_VER
    local out = tconcat(txdParts, "", 1, count + 3)
    for i = 1, count + 3 do txdParts[i] = nil end
    return out
end

-- Distance is measured from the nearest edge of the model, including its COL.
local function computeModelRadii(radius)
    local loadR = min(138, 58 + radius * 0.95)
    return loadR, loadR + 25, min(MAX_LOD_DISTANCE, ceil(radius + 110))
end

-- Build model registry, 2D spatial hash grid, HLOD sectors, and PVS table once at start
local modelSpecs = {}
local placements = {}
local spatialGrid = {}
local hlods = {}
local pvsTable = {}
local dependents = {}

local function gridKey(cx, cy)
    return cx * 4096 + cy
end

if type(customMapModels) == "table" and type(customMapData) == "table" then
    for name, m in pairs(customMapModels) do
        local alpha, solid, tids, radius, tris = m[1], m[2], m[3], m[4], m[5] or 0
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
                textureUses[tpath] = (textureUses[tpath] or 0) + 1
                texPaths[i] = tpath
                texSet[tid] = true
                files[#files + 1] = tpath
                keyParts[i] = tostring(tid)
            end
            txdKey = tconcat(keyParts, ",")
        end
        files[#files + 1] = "models/" .. name .. ".dff"
        local loadR, keepR, lodDist = computeModelRadii(radius)
        modelSpecs[name] = {
            name = name, alpha = alpha, solid = solid,
            texIds = tids or {}, texSet = texSet, texCount = texCount,
            texPaths = texPaths, txdKey = txdKey,
            radius = radius, tris = tris,
            loadR = loadR, keepR = keepR, lodDist = lodDist,
            files = files, fileCount = #files, missing = #files,
        }
        for i = 1, #files do
            local path = files[i]
            local list = dependents[path] or {}
            list[#list + 1] = modelSpecs[name]
            dependents[path] = list
        end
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
            local box = customMapBounds and customMapBounds[spec.name]
            if box and rz == 0 then
                p.minX, p.minY, p.minZ = x + box[1]/10, y + box[2]/10, z + box[3]/10
                p.maxX, p.maxY, p.maxZ = x + box[4]/10, y + box[5]/10, z + box[6]/10
            else
                local r = spec.radius
                p.minX, p.minY, p.minZ = x-r, y-r, z-r
                p.maxX, p.maxY, p.maxZ = x+r, y+r, z+r
            end
            local minCX, maxCX = floor(p.minX / GRID_CELL), floor(p.maxX / GRID_CELL)
            local minCY, maxCY = floor(p.minY / GRID_CELL), floor(p.maxY / GRID_CELL)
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

    customMapBounds = nil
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

-- Reuse a small number of streamed-out object elements during a visit.
local highPool = {}
local lodPool = {}
local poolReuseHits = 0

local loadedPlacementCount = 0
local loadedHLODCount = 0
local activeTris = 0
local activeTxdKB = 0
local txdSupersetHits = 0
local pvsCulledCount = 0
local inflight = 0
local lastStreamMs, peakStreamMs = 0, 0

local visit
local savedOcclusions
local renderAttached, hudAttached = false, false
local statsVisible = false
local screenW = guiGetScreenSize()
local hudLines, hudRefresh = {}, 0
local framePeak, slowFrames, shownPeak, shownSlow, frameWindow = 0, 0, 0, 0, 0

-- Adaptive FPS, Adaptive LOD & preset state
local perfMode = "auto"
local autoScale = 0.92
local autoLodScale = 1.0
local appliedLodScale = 1.0
local autoMaxModels = 140
local smoothFPS, frameMs = 60, 1000 / 60
local lastAutoAdjust = 0

-- Spatial queries are independent of download and load progress.
local queryStamp = 0
local nearby = {}
local nearbyCount = 0
local wanted = {}
local lastQX, lastQY, lastQZ = 1e9, 1e9, 1e9
local lastCamFX, lastCamFY = 0, 1
local lastPX, lastPY = 1e9, 1e9
local dirtyQuery, dirtyWork = true, true
local nextRetry, selectedCount, modelLimit = nil, 0, 0
local lodQueue = {}
local disableNoclip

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
        if setElementModel(obj, modelId) and setElementPosition(obj, x, y, z)
            and setElementRotation(obj, 0, 0, rz) and setElementDimension(obj, dim) then
            poolReuseHits = poolReuseHits + 1
        else
            destroyElement(obj)
            obj = nil
        end
    end
    if not obj then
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
        -- A pooled object must no longer own the dynamic ID when we free it.
        if setElementDimension(obj, POOL_DIM) and setElementPosition(obj, 0, 0, -500)
            and setElementModel(obj, 1337) then
            pool[#pool + 1] = obj
        else
            destroyElement(obj)
        end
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
    local cpuMs = smoothFPS >= 48 and 4 or (smoothFPS >= 34 and 3 or 2)
    return autoScale, autoLodScale, autoMaxModels, loadPerTick, cpuMs
end

local function lodFor(spec, scale)
    -- A large ground mesh must still be visible when standing on its edge.
    return min(MAX_LOD_DISTANCE, max(75, ceil(spec.radius + 40), floor(spec.lodDist * scale + 0.5)))
end

local function applyAdaptiveLOD(scale)
    if abs(scale - appliedLodScale) < 0.01 then return end
    appliedLodScale = scale
    lodQueue = {}
    for spec in pairs(loadedModels) do lodQueue[#lodQueue + 1] = spec end
end

local function flushLOD(start, budget)
    for i = 1, min(LOD_PER_TICK, #lodQueue) do
        if getTickCount() - start >= budget then return end
        local spec = lodQueue[#lodQueue]
        lodQueue[#lodQueue] = nil
        local slot = loadedModels[spec]
        if slot then
            local dist = lodFor(spec, appliedLodScale)
            if slot.appliedLod ~= dist and engineSetModelLODDistance(slot.id, dist) then
                slot.appliedLod = dist
            end
        end
    end
end

local function onPreRender(dt)
    if dt > 0 and dt < 500 then
        frameMs = frameMs * 0.96 + dt * 0.04
        smoothFPS = 1000 / frameMs
    end
    if statsVisible and dt > 0 then
        frameWindow = frameWindow + dt
        framePeak = max(framePeak, dt)
        if dt > 50 then slowFrames = slowFrames + 1 end
        if frameWindow >= 2000 then
            shownPeak, shownSlow = framePeak, slowFrames
            frameWindow, framePeak, slowFrames = 0, 0, 0
        end
    end
    if perfMode == "auto" and visit and not visit.waiting then
        local now = getTickCount()
        if now - lastAutoAdjust >= 2000 then
            lastAutoAdjust = now
            local prevScale, prevMax = autoScale, autoMaxModels
            if smoothFPS < 38 then
                local step = smoothFPS < 30 and 2 or 1
                autoScale = max(0.66, autoScale - 0.04 * step)
                autoLodScale = max(0.72, autoLodScale - 0.04 * step)
                autoMaxModels = max(96, autoMaxModels - 8 * step)
            elseif smoothFPS > 54 then
                autoScale = min(1.0, autoScale + 0.02)
                autoLodScale = min(1.0, autoLodScale + 0.02)
                autoMaxModels = min(155, autoMaxModels + 4)
            end
            applyAdaptiveLOD(autoLodScale)
            if autoScale ~= prevScale or autoMaxModels ~= prevMax then dirtyQuery = true end
        end
    end
end

local function drawHUD()
    if not visit or not statsVisible then return end
    local now = getTickCount()
    if now >= hudRefresh then
        hudRefresh = now + 250
        local rScale, lScale, maxM = getActiveSettings()
        local mode = perfMode == "auto" and ("Auto %.0f%% / LOD %.0f%%"):format(rScale * 100, lScale * 100) or PRESETS[perfMode].label
        hudLines[1] = ("Loot Bay 4.3 | FPS: %d | %s"):format(floor(smoothFPS + 0.5), mode)
        hudLines[2] = ("Quadros (2 s): pico %.0f ms | acima de 50 ms: %d"):format(shownPeak, shownSlow)
        hudLines[3] = ("Objetos: %d/%d | HLOD: %d | Pool: %d"):format(loadedPlacementCount, maxM, loadedHLODCount, poolReuseHits)
        hudLines[4] = ("Tris: %.1fK | TXDs: %d (reuso: %d) | %.1f MiB"):format(activeTris / 1000, #dictList, txdSupersetHits, activeTxdKB / 1024)
        hudLines[5] = ("PVS: %d | Fila: %d | Streaming: %d ms (pico %d)"):format(pvsCulledCount, inflight, lastStreamMs, peakStreamMs)
    end
    local bx, by, bw, bh = screenW - 375, 16, 360, 104
    dxDrawRectangle(bx, by, bw, bh, tocolor(10, 14, 20, 185))
    dxDrawRectangle(bx, by, 3, bh, tocolor(145, 230, 240, 230))
    local ty = by + 7
    for i = 1, #hudLines do
        dxDrawText(hudLines[i], bx + 10, ty, bx + bw - 8, ty + 18, tocolor(225, 242, 248, 255), 0.95, "default-bold", "left", "top")
        ty = ty + 18
    end
end

local function updateRenderHooks()
    local hud = visit ~= nil and statsVisible
    local need = hud or (visit ~= nil and perfMode == "auto")
    if need ~= renderAttached then
        local hook = need and addEventHandler or removeEventHandler
        hook("onClientPreRender", root, onPreRender)
        renderAttached = need
    end
    if hud ~= hudAttached then
        local hook = hud and addEventHandler or removeEventHandler
        hook("onClientRender", root, drawHUD)
        hudAttached = hud
        hudRefresh = 0
        framePeak, slowFrames, shownPeak, shownSlow, frameWindow = 0, 0, 0, 0, 0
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

-- TXDs may be shared across models while their elements are alive.
local function isSubset(subIds, superSet)
    for i = 1, #subIds do
        if not superSet[subIds[i]] then return false end
    end
    return true
end

local function acquireTXD(spec, id, private)
    local cap = perfMode == "auto" and 256 or PRESETS[perfMode].texCap
    local key = cap .. ":" .. spec.txdKey
    -- MTA can recycle a model ID before the last user of a shared TXD leaves.
    -- Re-importing the same TXD element into that ID can then fail.
    if not private then
        local best = dictionaries[key]
        if not best or best.usedIds[id] then
            best = nil
            for i = 1, #dictList do
                local entry = dictList[i]
                if entry.cap == cap and not entry.usedIds[id] and entry.texCount >= spec.texCount
                    and (not best or entry.texCount < best.texCount) and isSubset(spec.texIds, entry.texSet) then
                    best = entry
                    if best.texCount == spec.texCount then break end
                end
            end
        end
        if best then
            best.users = best.users + 1
            best.usedIds[id] = true
            txdSupersetHits = txdSupersetHits + 1
            return best
        end
    end
    local txdRaw = buildTXD(spec.texPaths, cap)
    local element = txdRaw and engineLoadTXD(txdRaw, false)
    if not element then return nil end
    local entry = {
        key = key, element = element, cap = cap, usedIds = {[id] = true},
        texSet = spec.texSet, texCount = spec.texCount,
        texKB = #txdRaw / 1024, users = 1,
    }
    dictionaries[key] = entry
    dictList[#dictList + 1] = entry
    activeTxdKB = activeTxdKB + entry.texKB
    return entry
end

local function releaseTXD(entry)
    if not entry then return end
    entry.users = entry.users - 1
    if entry.users <= 0 then
        destroy(entry.element)
        if dictionaries[entry.key] == entry then dictionaries[entry.key] = nil end
        activeTxdKB = max(0, activeTxdKB - entry.texKB)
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
        local txd = acquireTXD(spec, id)
        if not txd then
            destroyModelSlot(spec, slot)
            return nil, "TXD"
        end
        slot.txdEntry = txd
        if not engineImportTXD(txd.element, id) then
            if txd.users > 1 then
                releaseTXD(txd)
                slot.txdEntry = acquireTXD(spec, id, true)
            else
                destroyModelSlot(spec, slot)
                return nil, "engineImportTXD"
            end
            if not slot.txdEntry or not engineImportTXD(slot.txdEntry.element, id) then
                destroyModelSlot(spec, slot)
                return nil, "engineImportTXD"
            end
        end
    end
    slot.dff = engineLoadDFF(stem .. ".dff")
    if not slot.dff or not engineReplaceModel(slot.dff, id, spec.alpha) then
        destroyModelSlot(spec, slot)
        return nil, "DFF"
    end
    local _, lScale = getActiveSettings()
    local effLod = lodFor(spec, lScale)
    engineSetModelLODDistance(id, effLod)
    slot.appliedLod = effLod
    loadedModels[spec] = slot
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

-- Vertex-colored, untextured sector silhouettes.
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
    clearTextureCache()
    lodQueue = {}
    poolReuseHits, lastStreamMs, peakStreamMs = 0, 0, 0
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
    loadedHLODCount = 0
    activeTris = 0
    activeTxdKB = 0
    txdSupersetHits = 0
    pvsCulledCount = 0
    retryAt, warned = {}, {}
    lastQX, lastQY, lastQZ = 1e9, 1e9, 1e9
    dirtyQuery, dirtyWork, nextRetry = true, true, nil
end

local function retryLater(deadline)
    if not nextRetry or deadline < nextRetry then nextRetry = deadline end
end

local function downloadFailed(path, now)
    downloadRetryAt[path] = now + RETRY_MS
    retryLater(downloadRetryAt[path])
    if not downloadWarned[path] then
        outputDebugString(("[Loot Bay] Falha ao baixar %s."):format(path), 2)
        downloadWarned[path] = true
    end
end

-- downloadFile also validates cached files. Only the completion event marks
-- them ready. Reserve the slot before requesting, even for immediate callbacks.
local requestsLeft
local function queueFileDownload(path, now)
    if readyFiles[path] or downloading[path] then return true end
    if downloadRetryAt[path] and now < downloadRetryAt[path] then
        retryLater(downloadRetryAt[path])
        return true
    end
    if inflight >= MAX_INFLIGHT then return false end
    if requestsLeft <= 0 then
        dirtyWork = true
        return false
    end
    requestsLeft = requestsLeft - 1
    downloading[path] = true
    inflight = inflight + 1
    if not downloadFile(path) and downloading[path] then
        downloading[path] = nil
        inflight = inflight - 1
        downloadFailed(path, now)
    end
    return true
end

local function queueDownloads(spec, now)
    for i = 1, spec.fileCount do
        if not queueFileDownload(spec.files[i], now) then return false end
    end
    return true
end

local function sortByPriority(a, b)
    if a.priority ~= b.priority then return a.priority < b.priority end
    return a.id < b.id
end

local function collectNearby(px, py, pz, qx, qy, camFX, camFY, radiusScale)
    queryStamp = queryStamp + 1
    local stamp = queryStamp
    local searchR = max(SAFETY_COLLISION_DIST, 163 * radiusScale)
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
                        local loaded = loadedPlacements[p]
                        local threshold = (loaded and spec.keepR or spec.loadR) * radiusScale
                        if spec.solid then threshold = max(threshold, SAFETY_COLLISION_DIST) end

                        -- Clip against the combined mesh/COL box before any roots or sorting.
                        local dz = max(0, p.minZ - pz, pz - p.maxZ)
                        local dx, dy = max(0, p.minX - px, px - p.maxX), max(0, p.minY - py, py - p.maxY)
                        local distSq = dx*dx + dy*dy + dz*dz
                        local aheadSq = distSq
                        if px ~= qx or py ~= qy then
                            local ax, ay = max(0, p.minX - qx, qx - p.maxX), max(0, p.minY - qy, qy - p.maxY)
                            aheadSq = ax*ax + ay*ay + dz*dz
                        end
                        local bestSq = min(distSq, aheadSq)
                        if bestSq <= threshold * threshold then
                            local near = bestSq <= SAFETY_COLLISION_DIST * SAFETY_COLLISION_DIST
                            if not near and pvsBlocked and pvsBlocked[p.cellKey] then
                                culled = culled + 1
                            else
                                local vx, vy = p.x - px, p.y - py
                                local center = sqrt(vx*vx + vy*vy + 0.001)
                                local dot = (vx*camFX + vy*camFY) / center
                                if not near and dot < -0.35 then
                                    threshold = max(SAFETY_COLLISION_DIST, threshold * 0.72)
                                end
                                if bestSq <= threshold * threshold then
                                    local dist = sqrt(distSq)
                                    local urgent = spec.solid and dist <= 32
                                    local priority = sqrt(bestSq) + dist * 0.20 + center * 0.025
                                    if visit.waiting and spec.name == SPAWN_FLOOR then
                                        priority = -1000
                                    elseif urgent then
                                        priority = -200 + dist + center * 0.02
                                    elseif spec.solid and near then
                                        priority = priority - 70
                                    else
                                        priority = priority - dot * 16 - min(14, spec.radius * 0.18)
                                    end
                                    p.urgent = urgent
                                    p.priority = priority - (loaded and 10 or 0)
                                    count = count + 1
                                    nearby[count] = p
                                end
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

local function selectPlacements(maxModels)
    for p in pairs(wanted) do wanted[p] = nil end
    selectedCount = min(nearbyCount, maxModels)
    -- Keep every immediate collision even at the expense of the cosmetic cap.
    while selectedCount < nearbyCount and nearby[selectedCount + 1].urgent do
        selectedCount = selectedCount + 1
    end
    for i = 1, selectedCount do wanted[nearby[i]] = true end
    modelLimit = max(selectedCount, maxModels)
end

-- Use the nearby detailed buildings to decide when the silhouette can go.
-- Distant buildings intentionally outside the quality profile must not keep
-- a low-detail mesh superimposed on a fully loaded street.
local function updateHLODs(px, py, tickStart, cpuBudget)
    local changes = 0
    for i = 1, #hlods do
        local h = hlods[i]
        local dx, dy = h.x - px, h.y - py
        local surfDist = sqrt(dx * dx + dy * dy) - h.radius
        local active = loadedHLODs[h] ~= nil
        local want = surfDist <= HLOD_MAX_DIST + (active and 35 or 0)
        if want and surfDist < HLOD_HIDE_DIST and h.majorCount > 0 then
            local loaded, target = 0, 0
            for j = 1, h.majorCount do
                local member = h.majorMembers[j]
                if wanted[member] then
                    target = target + 1
                    if loadedPlacements[member] then loaded = loaded + 1 end
                end
            end
            if target >= max(1, ceil(h.majorCount * 0.35))
                and loaded >= target * (active and HLOD_COVERAGE_HIDE or 0.55) then
                want = false
            end
        end
        if want ~= active then
            if want and not readyFiles[h.dffPath] then
                queueFileDownload(h.dffPath, tickStart)
            elseif retryAt[h] and tickStart < retryAt[h] then
                retryLater(retryAt[h])
            elseif changes >= HLOD_MAX_PER_TICK or getTickCount() - tickStart >= cpuBudget then
                dirtyWork = true
            else
                if active then
                    unloadHLOD(h)
                elseif not loadHLOD(h) then
                    retryAt[h] = tickStart + RETRY_MS
                    retryLater(retryAt[h])
                else
                    retryAt[h] = nil
                end
                changes = changes + 1
            end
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
        dirtyQuery = true
        updateRenderHooks()
        triggerServerEvent("customMap:groundReady", resourceRoot)
    end
end

local function stream()
    if not visit then return end
    if getElementDimension(localPlayer) ~= visit.dimension then
        if visit.active then
            disableNoclip(true)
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
    if visit.waiting then
        -- The entry event can reach the client before the position sync.
        px, py, localZ = visit.x, visit.y, visit.ground - visit.offset + 1.2
    end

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
    if vx and vy and not visit.waiting then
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
    local dx, dy = px - lastPX, py - lastPY
    local scan = dirtyQuery or movedSq >= MOVE_DIRTY_SQ or dx*dx + dy*dy >= MOVE_DIRTY_SQ
        or camDot < CAM_DIRTY_DOT
    local tickStart = getTickCount()
    if nextRetry and tickStart >= nextRetry then
        dirtyWork, nextRetry = true, nil
    end
    if not scan and not dirtyWork and #lodQueue == 0 then
        if visit.waiting and loadedModels[modelSpecs[SPAWN_FLOOR]] then confirmGround() end
        return
    end

    local radiusScale, _, maxModels, steadyLoads, steadyCpuMs = getActiveSettings()
    local budget = visit.waiting and 3 or steadyLoads
    local cpuBudget = visit.waiting and 6 or steadyCpuMs
    dirtyWork, requestsLeft = false, REQUESTS_PER_TICK
    if scan then
        dirtyQuery = false
        lastPX, lastPY = px, py
        lastQX, lastQY, lastQZ = qx, qy, localZ
        lastCamFX, lastCamFY = camFX, camFY
        collectNearby(px, py, localZ, qx, qy, camFX, camFY, radiusScale)
        selectPlacements(maxModels)
    end

    -- Release a bounded number of slots. Leave time for incoming geometry.
    local unloaded = 0
    for p in pairs(loadedPlacements) do
        if not wanted[p] then
            if unloaded >= UNLOAD_PER_TICK or (unloaded > 0 and getTickCount() - tickStart >= cpuBudget / 2) then
                dirtyWork = true
                break
            end
            unloadPlacement(p)
            unloaded = unloaded + 1
        end
    end

    local canQueue, attempts = true, 0
    for i = 1, selectedCount do
        local p = nearby[i]
        if not loadedPlacements[p] then
            local spec = p.spec
            if spec.missing > 0 then
                if canQueue then canQueue = queueDownloads(spec, tickStart) end
            elseif retryAt[spec] and tickStart < retryAt[spec] then
                retryLater(retryAt[spec])
            elseif attempts >= budget or loadedPlacementCount >= modelLimit
                or (getTickCount() - tickStart >= cpuBudget and not (p.urgent and attempts == 0)) then
                dirtyWork = true
                if not canQueue then break end
            else
                local ok, step = loadPlacement(p)
                attempts = attempts + 1
                if ok then
                    retryAt[spec], warned[spec] = nil, nil
                else
                    retryAt[spec] = tickStart + RETRY_MS
                    retryLater(retryAt[spec])
                    if not warned[spec] then
                        outputDebugString(("[Loot Bay] Falha ao carregar %s (%s)."):format(spec.name, tostring(step)), 2)
                        warned[spec] = true
                    end
                end
            end
        end
    end

    if visit.waiting then
        if loadedModels[modelSpecs[SPAWN_FLOOR]] then confirmGround() end
    else
        updateHLODs(px, py, tickStart, cpuBudget)
    end
    flushLOD(tickStart, cpuBudget)
    lastStreamMs = getTickCount() - tickStart
    peakStreamMs = max(peakStreamMs, lastStreamMs)
end

addEventHandler("onClientFileDownloadComplete", resourceRoot, function(path, success)
    if not downloading[path] then return end
    downloading[path] = nil
    inflight = inflight - 1
    dirtyWork = true
    if success then
        readyFiles[path] = true
        downloadRetryAt[path], downloadWarned[path] = nil, nil
        local list = dependents[path]
        if list then
            for i = 1, #list do
                list[i].missing = list[i].missing - 1
            end
            dependents[path] = nil
        end
    else
        downloadFailed(path, getTickCount())
    end
end)

addEvent("customMap:enter", true)
addEventHandler("customMap:enter", resourceRoot, function(dimension, offset, x, y, ground)
    disableNoclip(false)
    if visit and visit.dimension == dimension and visit.offset == offset then
        -- A repeat /tp only changes the target. Retain shared models and the file cache.
        dirtyQuery = true
    else
        clear()
    end
    lastAutoAdjust = getTickCount()
    visit = {dimension = dimension, offset = offset, x = x, y = y, ground = ground, waiting = true}
    updateRenderHooks()
    stream()
end)

addEvent("customMap:leave", true)
addEventHandler("customMap:leave", resourceRoot, function()
    disableNoclip(false)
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
            autoScale = 0.92
            autoLodScale = 1.0
            autoMaxModels = 140
            applyAdaptiveLOD(1.0)
        else
            applyAdaptiveLOD(PRESETS[m].lodScale)
        end
        dirtyQuery = true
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

disableNoclip = function(syncServer)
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
    if visit and visit.waiting then return end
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
