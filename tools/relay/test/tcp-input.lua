-- SPDX-License-Identifier: MIT
-- Two desktop sessions with a delayed, fragmented TCP stream, using the actual handshake and codec.
local root = assert(arg[1])
package.path = root .. "/scripts/?.lua;" .. package.path
unpack = unpack or table.unpack
local sides, active, blocked = {}, nil, false
local constants = require("base/game/constants")
local random_table = string.rep("x", constants.random_table_size)
engine = {
    network_time = function() return 0 end,
    random_state = function() return random_table end,
    set_random_state = function(bytes) assert(bytes == random_table) end,
    reset_random_sequence = function() end,
    network = function(operation, value)
        local side, peer = sides[active], sides[3 - active]
        if operation == "send" then
            peer.inbox = peer.inbox .. value
        elseif operation == "poll" then
            if blocked then return "" end
            local bytes = side.inbox:sub(1, 17)
            side.inbox = side.inbox:sub(18)
            return bytes
        elseif operation == "status" then return "connected" end
        return true
    end,
}
package.preload["base/ui/controls"] = function()
    return {current = function() return {names = {"A", "B", "C", "D"}} end}
end
local recording = require("base/game/recording")
function recording.data_checksum() return 54321 end
local network = arg[2] and dofile(arg[2]) or require("base/game/network")
for i = 1, 2 do
    active = i
    sides[i] = {state = network.create({network_profile = string.rep("x", 64), recording_version = 1}), inbox = ""}
    assert(network.start(sides[i].state, i == 1, "localhost"))
end
for _ = 1, 300 do
    for i, side in ipairs(sides) do
        active = i
        local _, problem = network.poll(side.state)
        assert(not problem, problem)
    end
    if sides[1].state.phase == "ready" and sides[2].state.phase == "ready" then break end
end
local function sample(i, key, functions, hp, marks)
    active = i
    local input = {[i - 1] = key, functions = functions, unlock_bits = marks}
    local frame, problem = network.exchange(sides[i].state, input, hp)
    assert(not problem, problem)
    return frame
end

blocked = true
local keys = {"f", "", "b", "", "c", "", "c", ""}
for i, side in ipairs(sides) do
    assert(side.state.phase == "ready")
    assert(not sample(i, "", "", 50))
    for n, key in ipairs(keys) do
        for _ = 1, 2 do assert(not sample(i, key, n == 3 and "5" or "", 50)) end
    end
end
blocked = false
for n = 0, 54 do
    local frames = {}
    for _ = 1, 10 do
        for i = 1, 2 do
            if not frames[i] then
                frames[i] = sample(i, "", "", 50+n, n == 2 and i or 0)
            end
        end
        if frames[1] and frames[2] then break end
    end
    for i = 1, 2 do
        local f = assert(frames[i], "missing frame")
        assert(f[0] == (keys[n] or "") and f[5] == f[0], "lost key transition on frame " .. n)
        assert(f.functions == (n == 3 and "5" or ""))
        assert(f.unlock_bits == (n == 2 and 3 or 0))
        assert(sides[i].state.sequence == (n + 1) % 50)
    end
end
