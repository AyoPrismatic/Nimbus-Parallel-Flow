--!strict
--!optimize 2
-- Serializer encode+decode medians. Run from a repo root: lune run test/benches/serializer
-- It loads that root's src/, so running it from two checkouts compares them.
local H = require("../harness")
local R = H.roblox
local Serializer = H.fresh()

local function payloads()
	local p: {[string]: {any}} = {}
	local function buf(n)
		local b = buffer.create(n)
		for i = 0, n - 1, 4 do buffer.writeu32(b, i, i * 2654435761 % 4294967296) end
		return b
	end
	p["buffer 100 KB"] = {buf(100 * 1024)}
	p["3 buffers x 64 KB (a batch)"] = {{buf(65536), buf(65536), buf(65536)}}
	local nums = table.create(10000)
	for i = 1, 10000 do nums[i] = i * 0.37 end
	p["10k numbers"] = {nums}
	local v3 = table.create(2000)
	for i = 1, 2000 do v3[i] = R.Vector3.new(i, i * 0.5, -i) end
	p["2k Vector3"] = {v3}
	local cf = table.create(500)
	for i = 1, 500 do cf[i] = R.CFrame.new(i, 2, 3) * R.CFrame.Angles(0, i * 0.01, 0) end
	p["500 CFrame"] = {cf}
	local rows = table.create(1000)
	for i = 1, 1000 do rows[i] = {id = i, name = "row" .. i, hp = i * 1.5, alive = i % 3 ~= 0} end
	p["1000 records (slice)"] = {rows, 1, 1000}
	local dict = {}
	for i = 1, 200 do dict["key" .. i] = {x = i, y = {i, i + 1}, tag = "t" .. (i % 7)} end
	p["200-entry nested dict"] = {dict}
	local small = table.create(200)
	for i = 1, 200 do small[i] = {i, i * 2, "s"} end
	p["200 small arrays"] = {small}
	return p
end

local function median(t)
	table.sort(t)
	return t[(#t + 1) // 2]
end

local results = {}
for name, args in payloads() do
	-- warm up, then size each sample to roughly 20 ms
	local t0, reps = os.clock(), 0
	repeat
		Serializer.decode(Serializer.encode(table.unpack(args)))
		reps += 1
	until os.clock() - t0 > 0.02
	local samples = {}
	for s = 1, 11 do
		local start = os.clock()
		for _ = 1, reps do Serializer.decode(Serializer.encode(table.unpack(args))) end
		samples[s] = (os.clock() - start) / reps * 1e6
	end
	results[name] = median(samples)
end
local names = {}
for name in results do table.insert(names, name) end
table.sort(names)
for _, name in names do print(string.format("%-30s %10.1f us", name, results[name])) end
