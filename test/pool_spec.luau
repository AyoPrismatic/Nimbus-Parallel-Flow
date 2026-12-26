--!strict
--!optimize 2
-- Pool behavior under the mock runtime in test/mock.luau: settlement, worker ownership, batching and startup.
-- Run from the repo root: lune run test/pool_spec
local H = require("./harness")
local Mock = require("./mock")
local task = H.task
local test = H.test

local function pool(config: {[string]: any}, options: {client: boolean?}?)
	local w = Mock.new(options)
	local p: {[string]: any}?
	task.spawn(function() p = w.Flow.createPool(config) end)
	-- Worker VMs read modules asynchronously. Bound startup by elapsed time, not a fixed number of yields.
	local deadline = os.clock() + 2
	while not p and os.clock() < deadline do task.wait() end
	assert(p, "createPool did not return")
	return w, p
end

-- Upstream bugs reproduced here (reviews: .fork-batch/reviews/Nimbus-sol61.md and -sol62.md) are marked with
-- H.known(id, why) until fixed. P03, P04 and P06-P15 were; all are fixed (see CHANGELOG.md).

local function settled(f) return f:IsCompleted() or f:IsCancelled() end

test("P01", "submit runs every job and returns results in order", function()
	local w, p = pool({size = 3, timeout = 1})
	local double = w.module("Double", function(x: number) return x * 2 end)
	local futures = {}
	for i = 1, 7 do futures[i] = p:submit(double, i) end
	w.flush()
	for i = 1, 7 do assert(futures[i]:IsCompleted() and futures[i].ok and futures[i].result == i * 2, "job " .. i) end
end)

test("P02", "buffer in, buffer out", function()
	local w, p = pool({size = 2, timeout = 1})
	local reverse = w.module("Reverse", function(b)
		local n = buffer.len(b)
		local out = buffer.create(n)
		for i = 0, n - 1 do buffer.writeu8(out, i, buffer.readu8(b, n - 1 - i)) end
		return out
	end)
	local inputs, futures = {}, {}
	for i = 1, 5 do
		local b = buffer.create(1000 + i)
		for j = 0, buffer.len(b) - 1 do buffer.writeu8(b, j, (j * i) % 256) end
		inputs[i], futures[i] = b, p:submit(reverse, b)
	end
	w.flush()
	for i = 1, 5 do
		local r = futures[i].result
		assert(typeof(r) == "buffer" and buffer.len(r) == buffer.len(inputs[i]), "job " .. i)
		assert(buffer.readu8(r, 0) == buffer.readu8(inputs[i], buffer.len(inputs[i]) - 1), "job " .. i .. " bytes")
	end
end)

test("P03", "a job submitted with nil still runs its kernel", function()
	local w, p = pool({size = 1, timeout = 1})
	local seen = w.module("Seen", function(x) return if x == nil then "nil" else "value" end)
	local a, b = p:submit(seen, 4), p:submit(seen, nil)
	w.flush()
	assert(a.result == "value" and b.result == "nil", "got " .. tostring(a.result) .. ", " .. tostring(b.result))
	assert(w.kernelRuns.Seen == 2, "kernel ran " .. tostring(w.kernelRuns.Seen) .. " times")
end)

test("P04", "dispatch returns false when the kernel returns false", function()
	local w, p = pool({size = 1, timeout = 1})
	local no = w.module("No", function() return false end)
	local got
	task.spawn(function() got = table.pack(p:dispatch(no, 1)) end)
	w.flush()
	assert(got and got[1] == false, "got " .. tostring(got and got[1]))
end)

test("P05", "map keeps the other results of a chunk when one result is nil", function()
	local w, p = pool({size = 2, timeout = 1, adaptive = false, smallDatasetThreshold = 1})
	local holes = w.module("Holes", function(x: number) return if x == 3 then nil else x * 10 end)
	local data = {}
	for i = 1, 12 do data[i] = i end
	local got
	task.spawn(function() got = p:map(data, holes) end)
	w.flush()
	assert(got, "map did not return")
	for i = 1, 12 do
		if i == 3 then assert(got[i] == nil) else assert(got[i] == i * 10, "result " .. i .. " = " .. tostring(got[i])) end
	end
end)

test("P06", "a worker that never replies is replaced, so the pool keeps its size", function()
	local w, p = pool({size = 1, timeout = 0.05})
	local slow = w.module("Slow", function(x) return x end)
	rawset(p.workers[1], "hung", true)
	local first = p:submit(slow, 1)
	task.wait(0.15)
	w.flush()
	assert(first:IsCompleted() and not first.ok, "the stuck job did not fail")
	local second = p:submit(slow, 2)
	task.wait(0.1)
	w.flush()
	assert(second:IsCompleted() and second.ok and second.result == 2, "the pool did not recover its worker")
end)

test("P07", "a module that fails to load fails its job at once and leaves the worker usable", function()
	local w, p = pool({size = 1, timeout = 0.5})
	local broken = w.module("Broken", function() return 1 end, true)
	local good = w.module("Good", function(x: number) return x + 1 end)
	local t0 = os.clock()
	local a = p:submit(broken, 1)
	w.flush()
	assert(a:IsCompleted() and not a.ok, "the broken job did not fail")
	assert(os.clock() - t0 < 0.3, "the broken job waited for the timeout")
	local b = p:submit(good, 1)
	w.flush()
	assert(b:IsCompleted() and b.ok and b.result == 2, "the worker was lost")
end)

test("P08", "cancelling a dispatch mid-flight releases its worker exactly once", function()
	local w, p = pool({size = 1, timeout = 1})
	local echo = w.module("Echo", function(x) return x end)
	local parent = w.PFTask.new()
	local returned = false
	task.spawn(function() p:dispatch(echo, 1, parent); returned = true end)
	parent:Cancel()
	w.flush()
	assert(returned, "dispatch never returned after its parent was cancelled")
	assert(#p.free == 1, "free slots: " .. #p.free .. " (pool size 1)")
end)

test("P09", "destroy settles queued and in-flight futures", function()
	local w, p = pool({size = 1, timeout = 5})
	local echo = w.module("Echo", function(x) return x end)
	rawset(p.workers[1], "hung", true)
	local futures = {}
	for i = 1, 3 do futures[i] = p:submit(echo, i) end
	w.flush()
	p:destroy()
	w.flush()
	for i = 1, 3 do assert(settled(futures[i]), "future " .. i .. " never settled") end
end)

test("P10", "FilterAsync settles even when the filter throws", function()
	local w, p = pool({size = 1, timeout = 1, errorMode = "strict", adaptive = false, smallDatasetThreshold = 1})
	local bad = w.module("Bad", function() error("boom") end)
	local f = p:FilterAsync({1, 2, 3}, bad)
	w.flush()
	assert(settled(f), "FilterAsync never settled")
end)

test("P11", "a frame's jobs are spread over every idle worker", function()
	local w, p = pool({size = 3, timeout = 1})
	local echo = w.module("Echo", function(x) return x end)
	for i = 1, 4 do p:submit(echo, i) end
	w.flush()
	assert(w.count("pf_batch") == 3, "4 jobs on 3 idle workers used " .. w.count("pf_batch") .. " batches")
end)

test("P12", "a client pool with the default config starts its workers", function()
	local w, p = pool({size = 2, timeout = 0.5}, {client = true})
	local echo = w.module("Echo", function(x) return x end)
	local f = p:submit(echo, 7)
	task.wait(0.1)
	w.flush()
	assert(f:IsCompleted() and f.ok and f.result == 7, "no client worker ran the job")
end)

test("P13", "a module that fails to prewarm isn't remembered as warm", function()
	local w, p = pool({size = 1, timeout = 0.5})
	local broken = w.module("Broken", function() return 1 end, true)
	task.spawn(function() p:prewarm(broken) end)
	w.flush()
	assert(not p.warmed[broken], "a failed load was recorded as warm")
end)

test("P14", "a first adaptive map runs its kernel once per element", function()
	local w, p = pool({size = 2, timeout = 1})
	local echo = w.module("Echo", function(x) return x end)
	local got
	task.spawn(function() got = p:map({5}, echo) end)
	w.flush()
	assert(got and got[1] == 5, "map did not return its result")
	assert(w.kernelRuns.Echo == 1, "the kernel ran " .. tostring(w.kernelRuns.Echo) .. " times for one element")
end)

test("P15", "dispatch with a module that fails to load returns at once and keeps the worker", function()
	local w, p = pool({size = 1, timeout = 0.5})
	local broken = w.module("Broken", function() return 1 end, true)
	local good = w.module("Good", function(x: number) return x + 1 end)
	local first, t0, elapsed = "unset", os.clock(), nil
	task.spawn(function() first = p:dispatch(broken, 1); elapsed = os.clock() - t0 end)
	w.flush()
	assert(elapsed and elapsed < 0.3 and first == nil, "dispatch of a broken module took " .. tostring(elapsed))
	local second
	task.spawn(function() second = p:dispatch(good, 1) end)
	w.flush()
	assert(second == 2, "the worker was lost: got " .. tostring(second))
end)

test("P16", "jobs cancelled before their batch is sent never run", function()
	local w, p = pool({size = 1, timeout = 1})
	local echo = w.module("Echo", function(x) return x end)
	local keep, drop = p:submit(echo, 1), p:submit(echo, 2)
	drop:Cancel()
	w.flush()
	assert(keep.result == 1 and w.kernelRuns.Echo == 1, "kernel runs: " .. tostring(w.kernelRuns.Echo))
end)

test("P17", "submit traffic updates the round-trip statistics", function()
	local w, p = pool({size = 2, timeout = 1})
	local echo = w.module("Echo", function(x) return x end)
	for i = 1, 4 do p:submit(echo, i) end
	w.flush()
	local s = p:getStats()
	assert(s.completed == 4 and s.avgRoundTripMs > 0, "completed " .. s.completed .. ", rt " .. s.avgRoundTripMs)
end)

test("P18", "mapInto sends each chunk only its own slice of a plain input", function()
	local w, p = pool({size = 2, timeout = 1, maxChunkSize = 5})
	local square = w.module("Square", function(x) return x * x end)
	local data, target = {}, {__sharedTable = true}
	for i = 1, 20 do data[i] = i end
	task.spawn(function() p:mapInto(data, target, square) end)
	w.flush(12)
	for _, s in w.sends do
		if s.topic == "pf_map_into" then
			local chunk = s.args[4]
			assert(#chunk == s.args[3] - s.args[2] + 1, "a chunk carried " .. #chunk .. " elements")
		end
	end
	for i = 1, 20 do assert(target[i] == i * i, "target[" .. i .. "] = " .. tostring(target[i])) end
end)

test("P19", "an argument that can't be encoded fails its job and keeps the worker", function()
	local w, p = pool({size = 1, timeout = 1})
	local echo = w.module("Echo", function(x) return x end)
	local cyclic = {}
	cyclic.self = cyclic
	local deep = cyclic
	for _ = 1, 80 do deep = {deep} end
	local bad = p:submit(echo, deep)
	w.flush()
	assert(bad:IsCompleted() and not bad.ok, "the job with a cyclic argument did not fail")
	local good = p:submit(echo, 5)
	w.flush()
	assert(good.result == 5, "the worker was stranded")
end)

test("P20", "a batch of buffers travels without the serializer, both ways", function()
	local w, p = pool({size = 1, timeout = 1})
	local same = w.module("Same", function(b) return b end)
	local b = buffer.create(64)
	buffer.writeu32(b, 0, 12345)
	local f = p:submit(same, b)
	w.flush()
	local batch
	for _, s in w.sends do if s.topic == "pf_batch" then batch = s end end
	assert(batch and batch.args[4] == true and typeof(batch.args[2][1]) == "buffer", "the batch was serialized")
	assert(typeof(f.result) == "buffer" and buffer.readu32(f.result, 0) == 12345, "wrong result")
end)

test("P21", "mapTablesAsync keeps its per-element errors", function()
	local w, p = pool({size = 1, timeout = 1})
	local picky = w.module("Picky", function(x) if x == 2 then error("no twos") end; return x end)
	local f = p:mapTablesAsync({1, 2, 3}, picky)
	w.flush(12)
	assert(f:IsCompleted() and f.errors and f.errors[1] and f.errors[1].index == 2, "errors: " .. H.show(f.errors))
end)

test("P22", "workers whose runner can't start never take jobs, and those jobs fail after the timeout", function()
	-- force the server runner on a client: it never starts
	local w2 = Mock.new({client = true})
	local p2: {[string]: any}?
	task.spawn(function() p2 = w2.Flow.createPool({size = 1, timeout = 0.2, runner = w2.library.Engine.Runner}) end)
	task.wait(5.3)
	assert(p2 and p2:getFreeCount() == 0, "a worker that never started was marked free")
	local echo = w2.module("Echo", function(x) return x end)
	local f = p2:submit(echo, 1)
	task.wait(0.4)
	assert(f:IsCompleted() and not f.ok, "the job neither ran nor failed")
end)

test("P23", "shared map promotes each row and preserves chunk-local failures at their global index", function()
	local w, p = pool({size = 2, adaptive = false, smallDatasetThreshold = 1, nestedDataThreshold = 1, maxChunkSize = 3})
	local rows = {}
	for i = 1, 8 do rows[i] = {nested = {i}} end
	local worker = w.module("ReadRow", function(row: {nested: {number}})
		local value = row.nested[1]
		row.nested[1] = 0
		if value == 5 then error("bad row") end
		return value * 2
	end)
	local future = p:mapAsync(rows, worker)
	w.flush(12)
	assert(w.count("pf_map_shared") == 3 and future:IsCompleted() and future.ok)
	assert(#future.errors == 1 and future.errors[1].index == 5)
	for i, row in rows do
		assert(row.nested[1] == i, "a worker mutated the original row")
		assert(future.result[i] == (if i == 5 then nil else i * 2))
	end
	p:destroy()
end)

test("P24", "mapInto uses global offsets for shared input and reports a failed chunk", function()
	local failures = {}
	local w, p = pool({size = 2, maxChunkSize = 2, onError = function(message: string)
		table.insert(failures, message)
	end})
	local worker = w.module("Double", function(x: number)
		if x == 4 then error("bad value") end
		return x * 2
	end)
	local input = {1, 2, 3, 4, 5, 6, __sharedTable = true}
	local target = {__sharedTable = true}
	task.spawn(function() p:mapInto(input, target, worker) end)
	w.flush(12)
	assert(w.count("pf_map_into") == 3 and p:getFreeCount() == 2)
	assert(#failures == 1 and failures[1] == "mapInto failed")
	for i = 1, 6 do assert(target[i] == (if i == 4 then nil else i * 2)) end
	p:destroy()
end)

H.finish("test/pool_tests.json")
