-- Pool behavior under the mock runtime in test/mock.luau: settlement, worker ownership, batching and startup.
-- Run from the repo root: lune run test/pool_spec
local H = require("./harness")
local Mock = require("./mock")
local task = H.task
local test = H.test

local function pool(config, options)
	local w = Mock.new(options)
	local p
	task.spawn(function() p = w.Flow.createPool(config) end)
	w.flush()
	assert(p, "createPool did not return")
	return w, p
end

-- Upstream bugs reproduced here (reviews: .fork-batch/reviews/Nimbus-sol61.md and -sol62.md), marked until fixed.
H.known("P03", "the worker loops over #args, so a nil argument skips the kernel (6.1 R11, 6.2 #06)")
H.known("P04", "dispatch decodes with `enc and decode(enc) or nil`, turning false into nil (R15, #07)")
H.known("P06", "a timed-out worker is never returned or replaced (R04, #01)")
H.known("P08", "a cancelled reply releases the worker twice and never resumes runJob (R01, #02)")
H.known("P09", "destroy cancels only unsent futures; in-flight ones never settle (R02, #03)")
H.known("P10", "FilterAsync has no pcall, so a strict-mode error leaves its future pending (R06, #04)")
H.known("P11", "4 jobs on 3 workers are split 2+2, leaving one worker idle (#11)")
H.known("P12", "client pools clone the server Script runner, which never runs on a client (R08, #08)")
H.known("P13", "prewarm marks a module warm before any worker has loaded it (R14, #09)")
H.known("P14", "calibration runs the kernel locally and again on a worker, then the map runs it (R12, R13, #15)")
H.known("P15", "pf_task returns without replying when its module fails to load (#01)")

local function settled(f) return f:IsCompleted() or f:IsCancelled() end

test("P01", "submit runs every job and returns results in order", function()
	local w, p = pool({size = 3, timeout = 1})
	local double = w.module("Double", function(x) return x * 2 end)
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
	local holes = w.module("Holes", function(x) return if x == 3 then nil else x * 10 end)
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
	local good = w.module("Good", function(x) return x + 1 end)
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
	local good = w.module("Good", function(x) return x + 1 end)
	local first, t0, elapsed = "unset", os.clock(), nil
	task.spawn(function() first = p:dispatch(broken, 1); elapsed = os.clock() - t0 end)
	w.flush()
	assert(elapsed and elapsed < 0.3 and first == nil, "dispatch of a broken module took " .. tostring(elapsed))
	local second
	task.spawn(function() second = p:dispatch(good, 1) end)
	w.flush()
	assert(second == 2, "the worker was lost: got " .. tostring(second))
end)

H.finish("test/pool_tests.json")
