-- Loot Bay 4.4 | MTA:SA 1.6
-- Download once per resource session, prepare all replacements before play.
-- The engine retains control of physical streaming and drawing by distance.
local TICK_MS = 50
local MAX_INFLIGHT, REQUESTS_PER_TICK = 48, 40
local PREPARE_PER_TICK, PREPARE_MS = 10, 8
local RELEASE_PER_TICK, LOD_PER_TICK = 16, 20
local MAX_TRIES, RETRY_MS = 3, 2500
local SPAWN_FLOOR = "obj_0083"
local PRESETS = {
    alto  = {label = "Alto",  distance = 125, texCap = 512},
    medio = {label = "Médio", distance = 88, texCap = 256},
    baixo = {label = "Baixo", distance = 55, texCap = 128},
}
local perfMode, autoDistance = "auto", 88
local function drawDistance()
    return perfMode == "auto" and autoDistance or PRESETS[perfMode].distance
end

local function textureCap()
    return perfMode == "auto" and 256 or PRESETS[perfMode].texCap
end

local schar = string.char
local tconcat = table.concat
local floor = math.floor
local ceil = math.ceil
local sqrt = math.sqrt
local max = math.max
local min = math.min
local abs = math.abs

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

local function readRawFile(path, cap)
    local f = fileOpen(path, true)
    if not f then return nil end
    local chunk = readTexture(f, fileGetSize(f), cap)
    fileClose(f)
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

-- Keep a unique queue for the whole export, including the low-detail sectors.
local files, knownPath, ready, inflight = {}, {}, {}, {}
local fileCount, inProgress = 0, 0
local specs, placements, sectors = {}, {}, {}
local batchFor = {}
local models = {}
local floorPlacement
local function addFile(path)
    if not knownPath[path] then
        files[#files + 1] = path
        knownPath[path] = true
    end
    return path
end

local function register(name, alpha, solid, radius, textureIds, low)
    local spec = {name = name, alpha = alpha, radius = radius, imports = {}, low = low}
    if solid then spec.colPath = addFile("models/" .. name .. ".col") end
    local byBatch = {}
    for _, tid in ipairs(textureIds) do
        local path = addFile(("textures/tex%05d.tx"):format(tid))
        local batch = batchFor[tid] or {paths = {path}}
        if not byBatch[batch] then
            byBatch[batch] = {batch = batch, paths = {}}
            spec.imports[#spec.imports + 1] = byBatch[batch]
        end
        local own = byBatch[batch].paths
        own[#own + 1] = path
    end
    spec.dffPath = addFile("models/" .. name .. ".dff")
    specs[name] = spec
    models[#models + 1] = spec
    return spec
end

local function initRegistry()
    -- Texture batches are disjoint, so the normal path decodes each image once.
    for _, ids in ipairs(customMapTextureBatches or {}) do
        local batch = {paths = {}}
        for _, tid in ipairs(ids) do
            batch.paths[#batch.paths + 1] = addFile(("textures/tex%05d.tx"):format(tid))
            batchFor[tid] = batch
        end
    end
    for i = 1, #customMapData do
        local row = customMapData[i]
        local name, x, y, z = row[1], row[2], row[3], row[4]
        local m = customMapModels[name]
        local spec = specs[name] or register(name, m[1], m[2], m[4], m[3], false)
        local p = {spec = spec, x = x, y = y, z = z, rz = row[5] or 0}
        local b = customMapBounds and customMapBounds[name]
        if b and p.rz == 0 then
            p.minX, p.minY, p.minZ = x + b[1]/10, y + b[2]/10, z + b[3]/10
            p.maxX, p.maxY, p.maxZ = x + b[4]/10, y + b[5]/10, z + b[6]/10
        end
        placements[i] = p
        if name == SPAWN_FLOOR then floorPlacement = p end
    end
    for _, row in ipairs(customMapHLODs) do
        local spec = register(row[1], false, false, row[5], {}, true)
        local h = {spec = spec, x = row[2], y = row[3], z = row[4], rz = 0, members = {}}
        for _, index in ipairs(row[7]) do
            local p = placements[index]
            if p and p.spec.colPath and p.spec.radius >= 20 then
                h.members[#h.members + 1] = p
            end
        end
        placements[#placements + 1] = h
        sectors[#sectors + 1] = h
    end
    customMapData, customMapModels, customMapHLODs = nil, nil, nil
    customMapBounds, customMapTextureBatches, customMapPVS = nil, nil, nil
    knownPath, batchFor = nil, nil
end
initRegistry()

-- One model slot per unique DFF and one object per placement. Never release
-- a slot on movement, camera rotation, profile changes or sector switches.
local built, modelCount, txdCount, txdBytes, sectorCount = 0, 0, 0, 0, 0
local visit, resident, savedOcclusions, savedHeatHaze, disableNoclip
local statsVisible, hudAttached, renderAttached = false, false, false
local screenW, screenH = guiGetScreenSize()
local smoothFPS, frameMs, lastAutoAdjust = 60, 1000 / 60, 0
local framePeak, slowFrames, shownPeak, shownSlow, frameWindow = 0, 0, 0, 0, 0
local hudLines, hudRefresh = {}, 0
local lodCursor, lastSectorX, lastSectorY, lastSectorZ = 1, nil, nil, nil

local function destroy(element)
    if isElement(element) then destroyElement(element) end
end

local function acquireTXD(owner)
    if not owner.txd then
        local data = buildTXD(owner.paths, resident.cap)
        local element = data and engineLoadTXD(data, false)
        if not element then return nil end
        owner.txd = {element = element, users = 0, size = #data, usedIds = {}}
        txdCount, txdBytes = txdCount + 1, txdBytes + #data
    end
    owner.txd.users = owner.txd.users + 1
    return owner.txd.element
end

local function releaseTXD(owner)
    local txd = owner.txd
    txd.users = txd.users - 1
    if txd.users == 0 then
        destroy(txd.element)
        txdCount, txdBytes = txdCount - 1, txdBytes - txd.size
        owner.txd = nil
    end
end

local function importTextures(spec, slot)
    for _, part in ipairs(spec.imports) do
        local batch = part.batch
        local element = acquireTXD(batch)
        local owner = batch
        if element and not batch.txd.usedIds[slot.id] and engineImportTXD(element, slot.id) then
            batch.txd.usedIds[slot.id] = true
        else
            -- An ID may already have used this live TXD after an interrupted
            -- load. Import only this batch's required textures in a fresh TXD.
            if element then releaseTXD(batch) end
            owner = part
            element = acquireTXD(owner)
            if not element then return false end
            if not engineImportTXD(element, slot.id) then
                releaseTXD(owner)
                return false
            end
        end
        slot.owners[#slot.owners + 1] = owner
    end
    return true
end

local function modelDistance(spec)
    if spec.low then return 165 end
    return min(300, max(70, ceil(spec.radius + drawDistance())))
end

local function freeSlot(slot)
    if slot.pinned then engineStreamingReleaseModel(slot.id, true) end
    engineFreeModel(slot.id)
    destroy(slot.dff)
    destroy(slot.col)
    for _, owner in ipairs(slot.owners) do releaseTXD(owner) end
end

local function prepareSlot(spec)
    local id = engineRequestModel("object")
    if not id then return nil, "engineRequestModel" end
    local slot = {id = id, users = 0, owners = {}}
    if spec.colPath then
        slot.col = engineLoadCOL(spec.colPath)
        if not slot.col or not engineReplaceCOL(slot.col, id) then
            freeSlot(slot)
            return nil, "COL"
        end
    end
    if not importTextures(spec, slot) then
        freeSlot(slot)
        return nil, "TXD"
    end
    slot.dff = engineLoadDFF(spec.dffPath)
    if not slot.dff or not engineReplaceModel(slot.dff, id, spec.alpha) then
        freeSlot(slot)
        return nil, "DFF"
    end
    -- Newer clients expose reference counting. Older 1.6 builds keep our
    -- DFF / TXD / COL elements and replacement IDs for this entire visit.
    if engineStreamingRequestModel and engineStreamingReleaseModel then
        slot.pinned = engineStreamingRequestModel(id, true, true)
        if not slot.pinned then
            freeSlot(slot)
            return nil, "engineStreamingRequestModel"
        end
    end
    slot.lod = modelDistance(spec)
    engineSetModelLODDistance(id, slot.lod)
    spec.slot = slot
    modelCount = modelCount + 1
    return slot
end

local function dropUnusedSlot(spec)
    if spec.slot.users == 0 then
        freeSlot(spec.slot)
        spec.slot = nil
        modelCount = modelCount - 1
    end
end

local function buildPlacement(p)
    local spec = p.spec
    local slot, reason = spec.slot, nil
    if not slot then slot, reason = prepareSlot(spec) end
    if not slot then return false, reason end
    local obj = createObject(slot.id, p.x, p.y, p.z + resident.offset, 0, 0, p.rz, spec.low)
    local dim = spec.low and resident.hidden or resident.dimension
    if not isElement(obj) or not setElementDimension(obj, dim) then
        destroy(obj)
        dropUnusedSlot(spec)
        return false, "createObject"
    end
    setElementFrozen(obj, true)
    setObjectBreakable(obj, false)
    setElementCollisionsEnabled(obj, spec.colPath ~= nil)
    slot.users = slot.users + 1
    p.object, p.visible = obj, not spec.low
    return true
end

-- Release in reverse order after leaving. A quick return can reuse the prefix.
local function releaseBatch(immediate)
    local started = getTickCount()
    local limit = immediate and built or min(built, RELEASE_PER_TICK)
    for i = 1, limit do
        local p = placements[built]
        destroy(p.object)
        p.object, p.visible = nil, nil
        p.spec.slot.users = p.spec.slot.users - 1
        dropUnusedSlot(p.spec)
        built = built - 1
        if not immediate and getTickCount() - started >= 6 then break end
    end
    if built == 0 then resident = nil end
end

-- The engine draws nearby HD objects. Only the 26 coarse skyline objects
-- switch dimension, so no file IO, allocation or model replacement is needed.
local function updateSectors(x, y, z, force)
    if not force and lastSectorX then
        local dx, dy, dz = x - lastSectorX, y - lastSectorY, z - lastSectorZ
        if dx*dx + dy*dy + dz*dz < 16 then return end
    end
    lastSectorX, lastSectorY, lastSectorZ = x, y, z
    local count = 0
    for _, h in ipairs(sectors) do
        local dx, dy, dz = x - h.x, y - h.y, z - h.z
        local dist = sqrt(dx*dx + dy*dy + dz*dz) - h.spec.radius
        local visible = dist < (h.visible and 665 or 640)
        if visible and dist < 155 and #h.members > 0 then
            local covered = 0
            local range = drawDistance() + (h.visible and -5 or 10)
            for _, p in ipairs(h.members) do
                local ex, ey, ez
                if p.minX then
                    ex = max(0, p.minX - x, x - p.maxX)
                    ey = max(0, p.minY - y, y - p.maxY)
                    ez = max(0, p.minZ - z, z - p.maxZ)
                else
                    ex, ey, ez = x - p.x, y - p.y, z - p.z
                end
                if ex*ex + ey*ey + ez*ez < range*range then covered = covered + 1 end
            end
            if covered >= #h.members * 0.45 then visible = false end
        end
        if h.visible ~= visible then
            if setElementDimension(h.object, visible and resident.dimension or resident.hidden) then
                h.visible = visible
            end
        end
        if h.visible then count = count + 1 end
    end
    sectorCount = count
end

local function refreshLOD()
    lodCursor, lastSectorX = 1, nil
end

local function tickLOD()
    local last = min(#models, lodCursor + LOD_PER_TICK - 1)
    for i = lodCursor, last do
        local spec = models[i]
        local dist = modelDistance(spec)
        if spec.slot and spec.slot.lod ~= dist and engineSetModelLODDistance(spec.slot.id, dist) then
            spec.slot.lod = dist
        end
    end
    lodCursor = last + 1
end

local function onPreRender(dt)
    if not visit or visit.waiting then return end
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
    if perfMode == "auto" and getTickCount() - lastAutoAdjust >= 2500 then
        lastAutoAdjust = getTickCount()
        local previous = autoDistance
        if smoothFPS < 38 then
            autoDistance = max(55, autoDistance - (smoothFPS < 30 and 12 or 6))
        elseif smoothFPS > 54 then
            autoDistance = min(108, autoDistance + 4)
        end
        if previous ~= autoDistance then refreshLOD() end
    end
end

local function drawLoading()
    local total = #files + #placements + 1
    local done = fileCount + built
    local percent = floor(100 * done / total)
    local width = min(500, screenW - 60)
    local x, y = floor((screenW - width) / 2), floor(screenH * 0.50)
    local label, progress
    if visit.failed then
        label, progress = "Não foi possível preparar o mapa", "Voltando ao ponto de origem..."
    elseif fileCount < #files then
        label, progress = "Baixando e verificando arquivos", fileCount .. " / " .. #files
    elseif built < #placements then
        label, progress = "Preparando o mapa na memória", built .. " / " .. #placements
    else
        label, progress = "Confirmando o piso de entrada", "Aguarde..."
    end
    local white, muted, accent = tocolor(246, 248, 250), tocolor(170, 186, 201), tocolor(106, 227, 207)
    dxDrawRectangle(0, 0, screenW, screenH, tocolor(9, 15, 23, 255))
    dxDrawText("LOOT BAY", x, y - 82, x + width, y - 43, white, 2.1, "default-bold", "left", "center")
    dxDrawText(percent .. "%", x, y - 82, x + width, y - 43, accent, 1.8, "default-bold", "right", "center")
    dxDrawText(label, x, y - 36, x + width, y - 9, white, 1.1, "default-bold", "left", "center")
    dxDrawText(progress, x, y - 36, x + width, y - 9, muted, 1, "default", "right", "center")
    dxDrawRectangle(x, y, width, 6, tocolor(44, 57, 70))
    dxDrawRectangle(x, y, floor(width * done / total), 6, accent)
    dxDrawText("Use /sairlootbay para cancelar", x, y + 18, x + width, y + 44, muted, 1, "default", "left", "center")
end

local function drawHUD()
    if not visit then return end
    if visit.waiting then return drawLoading() end
    if not statsVisible then return end
    local now = getTickCount()
    if now >= hudRefresh then
        hudRefresh = now + 250
        local mode = perfMode == "auto" and "Auto" or PRESETS[perfMode].label
        hudLines[1] = ("Loot Bay 4.4 | FPS: %d | %s | %d px"):format(floor(smoothFPS + 0.5), mode, resident.cap)
        hudLines[2] = ("Quadros (2 s): pico %.0f ms | acima de 50 ms: %d"):format(shownPeak, shownSlow)
        hudLines[3] = ("Modelos: %d/%d | Objetos: %d | HLOD: %d"):format(modelCount, #models, built - #sectors, sectorCount)
        hudLines[4] = ("Texturas: %d TXDs | %.1f MiB | Fila: %d"):format(txdCount, txdBytes / 1048576, inProgress)
    end
    local x, y, w = screenW - 375, 16, 360
    dxDrawRectangle(x, y, w, 86, tocolor(10, 14, 20, 185))
    dxDrawRectangle(x, y, 3, 86, tocolor(145, 230, 240, 230))
    for i = 1, #hudLines do
        local top = y + 7 + (i - 1) * 18
        dxDrawText(hudLines[i], x + 10, top, x + w - 8, top + 18, tocolor(225, 242, 248), 0.95, "default-bold")
    end
end

local function updateRenderHooks()
    local hud = visit ~= nil and (visit.waiting or statsVisible)
    local need = visit ~= nil and not visit.waiting and (statsVisible or perfMode == "auto")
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
    if not savedHeatHaze then
        savedHeatHaze = {getHeatHaze()}
        setHeatHaze(0)
    end
    if savedOcclusions == nil then
        savedOcclusions = getOcclusionsEnabled()
        if savedOcclusions then
            setOcclusionsEnabled(false)
        end
    end
end

local function restoreEnvironment()
    if savedHeatHaze then
        setHeatHaze(unpack(savedHeatHaze))
        savedHeatHaze = nil
    end
    if savedOcclusions ~= nil then
        setOcclusionsEnabled(savedOcclusions)
        savedOcclusions = nil
    end
end

local function failVisit(reason, detail)
    if not visit or visit.failed then return end
    visit.failed = true
    outputDebugString("[Loot Bay] Pré-carga interrompida em " .. detail, 2)
    triggerServerEvent("customMap:loadFailed", resourceRoot, visit.serial, reason)
end

-- A downloaded file stays valid for subsequent visits to this resource.
-- Completion callbacks, including immediate local cache hits, own the counters.
local function fileComplete(path, ok)
    if not inflight[path] then return end
    inflight[path] = nil
    inProgress = inProgress - 1
    if ok then
        ready[path] = true
        fileCount = fileCount + 1
    elseif visit and visit.waiting and not visit.failed then
        local attempts = (visit.failures[path] or 0) + 1
        visit.failures[path] = attempts
        if attempts == 1 then
            outputDebugString("[Loot Bay] Falha ao baixar " .. path .. ". Tentando novamente.", 2)
        end
        if attempts >= MAX_TRIES then
            failVisit("download", path)
        else
            local queue = visit.retries
            queue[#queue + 1] = {path = path, after = getTickCount() + RETRY_MS * attempts}
        end
    end
end
addEventHandler("onClientFileDownloadComplete", resourceRoot, fileComplete)

local function pumpDownloads(started)
    local v = visit
    local queued = 0
    while inProgress < MAX_INFLIGHT and queued < REQUESTS_PER_TICK and not v.failed do
        local path
        local retry = v.retries[v.nextRetry]
        if retry and started >= retry.after then
            path, v.nextRetry = retry.path, v.nextRetry + 1
        elseif v.nextFile <= #files then
            path, v.nextFile = files[v.nextFile], v.nextFile + 1
        else
            break
        end
        if not ready[path] and not inflight[path] then
            inflight[path] = started
            inProgress = inProgress + 1
            queued = queued + 1
            if not downloadFile(path) then fileComplete(path, false) end
        end
        if getTickCount() - started >= PREPARE_MS then break end
    end
end

local function prepareMap(started)
    if started < visit.modelRetry then return end
    for i = 1, PREPARE_PER_TICK do
        local p = placements[built + 1]
        if not p then return end
        local ok, why = buildPlacement(p)
        if not ok then
            visit.attempts = visit.attempts + 1
            if visit.attempts >= MAX_TRIES then
                failVisit("model", p.spec.name .. " (" .. why .. ")")
            else
                visit.modelRetry = started + RETRY_MS
            end
            return
        end
        built, visit.attempts = built + 1, 0
        if getTickCount() - started >= PREPARE_MS then return end
    end
end

local function confirmGround(now)
    local v = visit
    if not v.checkSince then
        v.checkSince = now
        updateSectors(v.x, v.y, v.ground - v.offset, true)
    end
    local hit, _, _, z, obj = processLineOfSight(
        v.x, v.y, v.ground + 2, v.x, v.y, v.ground - 1, false, false, false, true, false,
        false, false, false, localPlayer
    )
    if hit and floorPlacement and obj == floorPlacement.object and abs(z - v.ground) < 0.5 then
        v.waiting = false
        v.retries, v.failures = nil, nil
        lastAutoAdjust = now
        updateRenderHooks()
        triggerServerEvent("customMap:groundReady", resourceRoot, v.serial)
    elseif now - v.checkSince >= 20000 then
        failVisit("ground", SPAWN_FLOOR)
    end
end

local function preload()
    local started = getTickCount()
    if fileCount < #files then
        pumpDownloads(started)
    elseif built < #placements then
        prepareMap(started)
    elseif modelCount == #models then
        confirmGround(started)
        return
    else
        failVisit("model", "registro incompleto")
        return
    end
    if not visit or visit.failed then return end
    local progress = fileCount + built
    if progress > visit.lastProgress and started - visit.lastReport >= 3000 then
        visit.lastProgress, visit.lastReport = progress, started
        triggerServerEvent("customMap:loadingProgress", resourceRoot, visit.serial, progress)
    end
end

local function endVisit()
    visit = nil
    updateRenderHooks()
    restoreEnvironment()
    lastSectorX, sectorCount = nil, 0
end

local function stream()
    if not visit then
        if resident then releaseBatch(false) end
        return
    end
    if getElementDimension(localPlayer) ~= visit.dimension then
        if visit.active then
            disableNoclip(true)
            endVisit()
            triggerServerEvent("customMap:leftDimension", resourceRoot)
        end
        return
    end
    if not visit.active then
        visit.active = true
        applyEnvironment()
    end
    if visit.failed then return end
    if visit.waiting then return preload() end
    if lodCursor <= #models then tickLOD() end
    local x, y, z = getElementPosition(localPlayer)
    updateSectors(x, y, z - visit.offset, false)
end

addEvent("customMap:enter", true)
addEventHandler("customMap:enter", resourceRoot, function(dimension, offset, x, y, ground, serial)
    disableNoclip(false)
    -- Keep valid outstanding requests across a quick cancellation. If an
    -- earlier visit timed out, a missing completion must not block re-entry.
    local now = getTickCount()
    for path, requestedAt in pairs(inflight) do
        if now - requestedAt >= 90000 or now < requestedAt then
            inflight[path] = nil
            inProgress = inProgress - 1
        end
    end
    if resident and (resident.dimension ~= dimension or resident.offset ~= offset
        or (not visit and resident.cap ~= textureCap())) then
        releaseBatch(true)
    end
    if not resident then
        resident = {dimension = dimension, offset = offset, cap = textureCap(),
            hidden = dimension == 65534 and 65533 or 65534}
    end
    visit = {
        dimension = dimension, offset = offset, x = x, y = y, ground = ground, serial = serial,
        waiting = true, nextFile = 1, nextRetry = 1, retries = {}, failures = {},
        attempts = 0, modelRetry = 0, lastProgress = 0, lastReport = getTickCount(),
    }
    refreshLOD()
    updateRenderHooks()
    stream()
end)

addEvent("customMap:leave", true)
addEventHandler("customMap:leave", resourceRoot, function()
    disableNoclip(false)
    endVisit()
end)

addCommandHandler("lootbayperf", function(_, mode)
    local m = type(mode) == "string" and mode:lower() or ""
    if m ~= "auto" and not PRESETS[m] then return end
    perfMode = m
    if m == "auto" then autoDistance = 88 end
    refreshLOD()
    if visit and resident.cap ~= textureCap() then
        outputChatBox("[Loot Bay] Alcance atualizado. A resolução das texturas muda ao sair e entrar novamente.", 180, 230, 240)
    end
    updateRenderHooks()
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
    releaseBatch(true)
    restoreEnvironment()
end)
