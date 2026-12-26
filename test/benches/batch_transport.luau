--!strict
--!optimize 2
-- Serializer work a submit batch of buffers used to do per round trip, which the raw path skips:
-- main thread encode(args) + decode(results), worker decode(args) + encode(results).
-- The engine's own message copy happens either way and isn't measured here.
-- Run from the repo root: lune run test/benches/batch_transport
local H = require("../harness")
local Serializer = H.fresh()

local function median(t) table.sort(t); return t[(#t + 1) // 2] end
local function time(fn)
	local t0, reps = os.clock(), 0
	repeat fn(); reps += 1 until os.clock() - t0 > 0.02
	local samples = {}
	for s = 1, 11 do
		local start = os.clock()
		for _ = 1, reps do fn() end
		samples[s] = (os.clock() - start) / reps * 1e6
	end
	return median(samples)
end

print(string.format("%-22s %14s %14s", "batch (3 jobs)", "main us/trip", "worker us/trip"))
for _, kb in {10, 64, 200} do
	local args = {}
	for i = 1, 3 do
		local b = buffer.create(kb * 1024)
		for j = 0, kb * 1024 - 4, 4 do buffer.writeu32(b, j, j * i) end
		args[i] = b
	end
	local encodedArgs = Serializer.encode(args, 1, 3)
	local encodedOut = Serializer.encode(args, 1, 3)
	local main = time(function() Serializer.encode(args, 1, 3); Serializer.decode(encodedOut) end)
	local worker = time(function() Serializer.decode(encodedArgs); Serializer.encode(args, 1, 3) end)
	print(string.format("%-22s %14.1f %14.1f", "3 x " .. kb .. " KB", main, worker))
end
