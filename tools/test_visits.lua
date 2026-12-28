-- From the resource directory, run with Lua 5.1.
local commands, events, timers = {}, {}, {}
local lastEvent, message, serial
root, resourceRoot = {}, {}
client = {x = 123, y = 321, z = 10, dimension = 12, interior = 2, frozen = false}
source = resourceRoot

function addCommandHandler(name, fn) commands[name] = fn end
function addEventHandler(name, _, fn) events[name] = fn end
function addEvent() end
function get() return "7300" end
function isElement(e) return e ~= nil end
function getElementPosition(e) return e.x, e.y, e.z end
function setElementPosition(e, x, y, z) e.x, e.y, e.z = x, y, z end
function getElementRotation() return 0, 0, 0 end
function setElementRotation() end
function getElementDimension(e) return e.dimension end
function setElementDimension(e, d) e.dimension = d end
function getElementInterior(e) return e.interior end
function setElementInterior(e, i) e.interior = i end
function isElementFrozen(e) return e.frozen end
function setElementFrozen(e, frozen) e.frozen = frozen end
function setElementVelocity() end
function getPedOccupiedVehicle() return false end
function isPedDead() return false end
function triggerClientEvent(_, name, _, _, _, _, _, _, id)
    lastEvent = name
    if name == "customMap:enter" then serial = assert(id) end
end
function outputChatBox(text) message = text end
function setTimer(fn) timers[fn] = true return fn end
function isTimer(fn) return timers[fn] end
function killTimer(fn) timers[fn] = nil end

dofile("map_server.lua")
local function atOrigin()
    assert(client.x == 123 and client.y == 321 and client.z == 10)
    assert(client.dimension == 12 and client.interior == 2)
end

commands.tp(client)
atOrigin()
commands.sairlootbay(client)
events["customMap:clientReady"]()
atOrigin()
assert(not lastEvent)

commands.lootbay(client)
assert(client.frozen and client.dimension == 7300 and lastEvent == "customMap:enter")
local first = serial
local originalTimer = next(timers)
events["customMap:loadingProgress"](serial, 300)
assert(not timers[originalTimer] and client.frozen)
local timeout = next(timers)
events["customMap:loadingProgress"](serial, 300)
assert(next(timers) == timeout)
timers[timeout] = nil
timeout()
atOrigin()
assert(not client.frozen and lastEvent == "customMap:leave" and message)

commands.tp(client)
commands.tp(client)
events["customMap:groundReady"](first)
assert(client.frozen and serial ~= first)
events["customMap:groundReady"](serial)
assert(not next(timers) and not client.frozen and client.dimension == 7300)
commands.sairlootbay(client)
atOrigin()
commands.tp(client)
events["customMap:loadFailed"](serial, "download")
assert(not client.frozen and not next(timers))
atOrigin()
client.frozen = true
commands.tp(client)
events["customMap:groundReady"](serial)
commands.sairlootbay(client)
assert(client.frozen)
atOrigin()

client.frozen = false
commands.tp(client)
client.dimension = 33
events["customMap:leftDimension"]()
assert(client.dimension == 33 and not client.frozen and not next(timers))
print("OK: entry, cancellation, timeout, repeated teleport, ground, return and dimension change")
