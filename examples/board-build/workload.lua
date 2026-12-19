-- SPDX-License-Identifier: Apache-2.0
-- Parse a stream of CSV readings, aggregate by sensor, sort and render.
local rows = {}
for i = 1, 12000 do
    local sensor = (i * 37 + i // 100) % 257
    local value = (i * 293 + sensor * 163) % 1024
    rows[i] = string.format("sensor-%03d,%d,%d", sensor, i, value)
end
local data = table.concat(rows, "\n") .. "\n"
local stats, names = {}, {}
for sensor, tick, reading in data:gmatch("([%w%-]+),(%d+),(%d+)\n") do
    local s = stats[sensor]
    if not s then
        s = {0, 0, 0, 0}
        stats[sensor] = s
        names[#names + 1] = sensor
    end
    local value = tonumber(reading)
    s[1] = s[1] + value
    s[2] = s[2] + 1
    if value > s[3] then s[3], s[4] = value, tonumber(tick) end
end
table.sort(names, function(a, b)
    if stats[a][1] == stats[b][1] then return a < b end
    return stats[a][1] > stats[b][1]
end)
local total = 0
for _, sensor in ipairs(names) do
    local s = stats[sensor]
    total = total + s[2]
    print(sensor, s[1] // s[2], s[1] % s[2], s[3], s[4])
end
assert(total == #rows and #names == 257)
