--!strict
--!optimize 2
local Serializer = require(script.Serializer)
local PFTask = require(script.PFTask)

type Config = {
	[string]: unknown,
	size: number?, timeout: number?, smallDatasetThreshold: number?,
	sharedTableThreshold: number?, nestedDataThreshold: number?, maxFrameMs: number?,
	loadBalanceFactor: number?, adaptive: boolean?, seedRoundTripMs: number?,
	calibrationSamples: number?, errorMode: string?, maxChunkSize: number?,
	runner: BaseScript?, container: Instance?, onError: ((string) -> ())?,
}

local DEFAULT_CONFIG: Config = {
	size = 4,
	timeout = 10,
	smallDatasetThreshold = 50,
	sharedTableThreshold = 1000,
	nestedDataThreshold = 10000,
	maxFrameMs = 6, -- ~6ms budget
	loadBalanceFactor = 1, -- >1 improves balance, adds overhead
	adaptive = true, -- auto picks sequential or parallel
	seedRoundTripMs = 7, -- initial round-trip estimate (ms)
	calibrationSamples = 16, -- samples for cost estimation
	errorMode = "continue", -- continue = collect errors, strict = throw
}

local Flow = {}
local Pool = {}
Pool.__index = Pool

type Errors = {{index: number, message: string}}
type Entry = {mod: ModuleScript, arg: any, future: PFTask.Future}
type Waiter = {thread: thread, done: boolean, timer: thread?}
type Warmup = {
	threads: {thread}, remaining: number, ok: boolean, done: boolean,
	ack: (boolean) -> (), complete: (boolean) -> (),
}
type Settle = (boolean, any, Errors?, boolean?, boolean?) -> ()
type Job = {
	idx: number, kind: string, count: number, settled: boolean, sent: number,
	timer: thread?, onSettle: Settle,
}
type Stats = {
	dispatched: number, completed: number, failed: number, timedOut: number, replaced: number,
	samples: number, avgRoundTripMs: number, latencyFloorMs: number,
	perWorker: {number}, lastRunMs: {number},
}
type PoolState = {
	workers: {Actor}, free: {number}, busy: {[number]: Job?}, index: {[Actor]: number?},
	ready: {[number]: boolean?}, readyCount: number, onAllReady: (() -> ())?,
	waiters: {[number]: Waiter?}, waitHead: number, waitTail: number,
	size: number, timeout: number, event: BindableEvent, runner: BaseScript,
	container: Instance, ownedContainer: Folder?, dead: boolean, config: Config,
	warmed: {[ModuleScript]: boolean}, warmups: {[ModuleScript]: Warmup?},
	stats: Stats, cost: {[ModuleScript]: {w: number, n: number}},
	pending: {Entry}, flushScheduled: boolean,
}
export type WorkerPool = typeof(setmetatable({} :: PoolState, Pool))

-- Worker modules are selected by the caller at runtime.
local requireKernel: (ModuleScript) -> (any) -> any = require

-- onError is the user's code: it must not be able to break the pool's bookkeeping.
local function reportError(p: PoolState, message: string)
	local onError = p.config.onError
	if onError then
		local ok, err = pcall(onError, message)
		if not ok then warn("ParallelFlow onError failed: " .. tostring(err)) end
	end
end

local function failureList(message: string)
	return { { index = 0, message = message } }
end

-- helper to create actors; a worker joins the free list only once its runner says it is ready
local function spawnActor(p: PoolState, index: number): Actor
	local actor = Instance.new("Actor")
	actor.Name = "PF_" .. index
	p.runner:Clone().Parent = actor
	actor:SetAttribute("PF_Index", index)

	local ref = Instance.new("ObjectValue")
	ref.Name = "PF_ResultEvent"
	ref.Value = p.event
	ref.Parent = actor
	local library = Instance.new("ObjectValue")
	library.Name = "PF_Library"
	library.Value = script
	library.Parent = actor

	p.workers[index] = actor
	p.index[actor] = index
	actor.Parent = p.container
	return actor
end

-- Hand a free worker to the oldest live waiter, or put it back in the free list.
local function releaseWorker(p: PoolState, idx: number)
	if p.dead then return end
	while p.waitHead <= p.waitTail do
		local entry = p.waiters[p.waitHead]
		p.waiters[p.waitHead] = nil
		p.waitHead += 1
		if entry and not entry.done then
			entry.done = true
			if entry.timer then pcall(task.cancel, entry.timer) end
			task.spawn(entry.thread, idx)
			return
		end
	end
	table.insert(p.free, idx)
end

-- Take a free worker, or wait for one for at most `timeout` seconds. Nil means none came or the pool died.
local function getWorker(p: PoolState, timeout: number): number?
	if p.dead then return nil end
	local free = p.free
	local idx = free[#free]
	if idx then
		free[#free] = nil
		return idx
	end

	local entry = { thread = coroutine.running(), done = false, timer = nil :: thread? }
	p.waitTail += 1
	p.waiters[p.waitTail] = entry
	entry.timer = task.delay(timeout, function()
		if entry.done then return end
		entry.done = true
		task.spawn(entry.thread, nil)
	end)
	return coroutine.yield()
end

-- A job owns its worker from the send until it settles. The reply, the timeout and destroy() can each settle
-- it; only the first one counts.
local function settleJob(job: Job, ok: boolean, payload: any, errs: Errors?, raw: boolean?, replied: boolean?)
	if job.settled then return end
	job.settled = true
	if job.timer then pcall(task.cancel, job.timer) end
	job.onSettle(ok, payload, errs, raw, replied)
end

local function replaceWorker(p: PoolState, idx: number)
	local old = p.workers[idx]
	if old then
		p.index[old] = nil
		pcall(old.Destroy, old)
	end
	p.ready[idx] = nil
	p.stats.replaced += 1
	if not p.dead then spawnActor(p, idx) end
end

local function startJob(p: PoolState, idx: number, kind: string, count: number, onSettle: Settle)
	local job = { idx = idx, kind = kind, count = count, settled = false, sent = os.clock(), onSettle = onSettle, timer = nil :: thread? }
	p.busy[idx] = job
	job.timer = task.delay(p.timeout, function()
		job.timer = nil
		if job.settled or p.dead then return end
		if p.busy[idx] == job then p.busy[idx] = nil end
		p.stats.timedOut += count
		-- The worker may still be running this job, so it is never reused: a fresh Actor takes its place.
		replaceWorker(p, idx)
		settleJob(job, false, nil, failureList("timed out"))
		reportError(p, "worker " .. idx .. " timed out on " .. kind)
	end)
	return job
end

-- Send `kind` to the job's worker; an Actor that can't take messages any more is replaced at once.
local function send(p: PoolState, job: Job, ...)
	local actor = p.workers[job.idx]
	local ok, err = pcall(actor.SendMessage, actor, ...)
	if not ok then
		if p.busy[job.idx] == job then p.busy[job.idx] = nil end
		replaceWorker(p, job.idx)
		settleJob(job, false, nil, failureList(tostring(err)))
	end
end

-- Wait for the job to settle unless the reply already arrived.
local function await(outcome: {read done: boolean, thread: thread?})
	if not outcome.done then
		outcome.thread = coroutine.running()
		coroutine.yield()
	end
end

local function newOutcome()
	local outcome = {
		done = false, thread = nil :: thread?, ok = false, payload = nil :: any,
		errs = nil :: Errors?, raw = nil :: boolean?, replied = nil :: boolean?,
	}
	outcome.settle = function(ok: boolean, payload: any, errs: Errors?, raw: boolean?, replied: boolean?)
		outcome.ok, outcome.payload, outcome.errs, outcome.raw, outcome.replied = ok, payload, errs, raw, replied
		outcome.done = true
		local thread = outcome.thread
		if thread and coroutine.status(thread) == "suspended" then task.spawn(thread) end
	end
	return outcome
end

local function recordRoundTrip(stats: Stats, job: Job)
	local rt = (os.clock() - job.sent) * 1000
	if stats.samples == 0 then
		stats.avgRoundTripMs = rt
	else
		stats.avgRoundTripMs += 0.15 * (rt - stats.avgRoundTripMs)
	end
	stats.samples += 1
end

-- internal worker job runner
local function runJob(p: PoolState, kind: string, mod: ModuleScript, parentTask: PFTask.Future?, ...): (boolean, any, Errors?)
	if parentTask and parentTask:IsCancelled() then return false, nil end
	local idx = getWorker(p, p.timeout)
	if not idx then return false, nil end
	if p.dead or (parentTask and parentTask:IsCancelled()) then
		releaseWorker(p, idx)
		return false, nil
	end

	-- telemetry: feeds getStats and stats model
	local stats = p.stats
	stats.dispatched += 1
	stats.perWorker[idx] += 1

	local outcome = newOutcome()
	local job = startJob(p, idx, kind, 1, outcome.settle)
	send(p, job, kind, mod, ...)
	await(outcome)

	if outcome.replied then recordRoundTrip(stats, job) end
	local ok, errs = outcome.ok, outcome.errs
	if ok then stats.completed += 1 else stats.failed += 1 end

	-- a cancelled caller gets nothing, but always gets to return
	if parentTask and parentTask:IsCancelled() then return false, nil end

	local decoded = nil
	if outcome.payload ~= nil then
		if outcome.raw then
			decoded = outcome.payload
		else
			local decodedOk, value = pcall(Serializer.decode, outcome.payload)
			if decodedOk then
				decoded = value
			else
				ok, errs = false, failureList(tostring(value))
			end
		end
	end
	return ok, decoded, errs
end

function Flow.createPool(config: Config?): WorkerPool
	local cfg = table.clone(DEFAULT_CONFIG)
	if config then
		for k, v in config do cfg[k] = v end
	end

	local RunService = game:GetService("RunService")
	local isClient = RunService:IsClient()
	local maxThreadsForPlatform = isClient and 3 or 64
	local size = math.clamp(cfg.size or (isClient and 3 or 4), 1, maxThreadsForPlatform)

	-- Defaults that can run: a LocalScript runner under PlayerScripts on a client, a Script runner under
	-- ServerScriptService on a server. Legacy Scripts don't run in ReplicatedStorage, where packages live.
	local runner = cfg.runner or (if isClient then script.Engine.ClientRunner else script.Engine.Runner)
	local container = cfg.container
	local ownedContainer = nil
	if not container then
		if isClient then
			local player = game:GetService("Players").LocalPlayer
			container = player and (player:FindFirstChild("PlayerScripts") or player:WaitForChild("PlayerScripts", 5))
		else
			ownedContainer = Instance.new("Folder")
			ownedContainer.Name = "ParallelFlowWorkers"
			ownedContainer.Parent = game:GetService("ServerScriptService")
			container = ownedContainer
		end
	end

	local event = Instance.new("BindableEvent")
	local p = setmetatable({} :: PoolState, Pool)
	p.workers = table.create(size) :: {Actor}
	p.free = table.create(size) :: {number}
	p.busy = {} -- worker index -> the job it is running
	p.index = {} -- Actor -> worker index; replaced Actors drop out, so their late replies are ignored
	p.ready = {}
	p.readyCount = 0
	p.waiters = {}
	p.waitHead = 1
	p.waitTail = 0
	p.size = size
	p.timeout = cfg.timeout or 10
	p.event = event
	p.runner = runner
	p.container = container or script.Engine
	p.ownedContainer = ownedContainer
	p.dead = false
	p.config = cfg
	p.warmed = {} -- track warmed modules
	p.warmups = {} -- module -> prewarm in progress
	p.stats = {
		dispatched = 0,
		completed = 0,
		failed = 0,
		timedOut = 0,
		replaced = 0,
		samples = 0,
		avgRoundTripMs = 0,
		latencyFloorMs = 0, -- measured pure round-trip floor
		perWorker = table.create(size, 0),
		lastRunMs = table.create(size, 0),
	}
	p.cost = {} -- per-module learned cost
	p.pending = {} -- submit() requests for current frame
	p.flushScheduled = false

	event.Event:Connect(function(actor, kind, a, b, c, d, e)
		if p.dead then return end
		local idx = p.index[actor]
		if not idx then return end

		if kind == "result" then
			local job = p.busy[idx]
			if not job then return end
			p.busy[idx] = nil
			if type(e) == "number" then p.stats.lastRunMs[idx] = e end
			releaseWorker(p, idx)
			settleJob(job, b == true, a, c, d, true)
		elseif kind == "pong" then
			local job = p.busy[idx]
			if not job or job.kind ~= "pf_ping" then return end
			p.busy[idx] = nil
			releaseWorker(p, idx)
			settleJob(job, true, nil, nil, nil, true)
		elseif kind == "warm" then
			local warmup = p.warmups[a]
			if warmup then warmup.ack(b == true) end
		elseif kind == "ready" then
			if p.ready[idx] then return end
			p.ready[idx] = true
			p.readyCount += 1
			releaseWorker(p, idx)
			if p.onAllReady and p.readyCount >= size then p.onAllReady() end
		end
	end)

	for i = 1, size do spawnActor(p, i) end

	-- Wait until every worker has bound its handlers and sent its handshake. A worker that never does stays
	-- out of the free list instead of swallowing jobs; it joins whenever its handshake arrives.
	if p.readyCount < size then
		local thread = coroutine.running()
		local done = false
		local function wake()
			if done then return end
			done = true
			task.spawn(thread)
		end
		p.onAllReady = wake
		local guard = task.delay(5, wake)
		coroutine.yield()
		pcall(task.cancel, guard)
		p.onAllReady = nil
	end

	return p
end

function Pool.dispatch(self: WorkerPool, mod: ModuleScript, data: any, parentTask: PFTask.Future?): any?
	if typeof(mod) ~= "Instance" or not mod:IsA("ModuleScript") then
		error("dispatch needs a modulescript", 2)
	end

	if not self.warmed[mod] then self:prewarm(mod) end
	local encoded, args = pcall(Serializer.encode, data)
	if not encoded then
		reportError(self, "dispatch failed: " .. tostring(args))
		return nil
	end
	local ok, res = runJob(self, "pf_task", mod, parentTask, args)
	if not ok then
		reportError(self, "dispatch failed")
		return nil
	end
	return res
end

-- submit() + transparent coalescing

local function failFuture(stats: Stats, future: any, message: string)
	if future:IsCancelled() or future:IsCompleted() then return end
	stats.failed += 1
	future.errors = { { index = 0, message = message } }
	future:_finish(nil, false)
end

-- Run one batch of buffered jobs (start..finish of `batch`) in a single
-- round-trip and resolve each job's future with its result.
function Pool._runBatch(self: WorkerPool, batch: {Entry}, start: number, finish: number)
	local stats = self.stats

	-- Jobs cancelled before they are sent are dropped, not run.
	local jobs = table.create(finish - start + 1) :: {Entry}
	for i = start, finish do
		local entry = batch[i]
		if not entry.future:IsCancelled() then jobs[#jobs + 1] = entry end
	end
	local count = #jobs
	if count == 0 then return end

	-- Buffers travel as they are (the engine copies each once); anything else is encoded, before a worker
	-- is taken, so a codec error can't strand one.
	local mods = table.create(count)
	local args = table.create(count)
	local raw = true
	for j, entry in jobs do
		mods[j] = entry.mod
		args[j] = entry.arg
		if typeof(entry.arg) ~= "buffer" then raw = false end
	end
	local payload: any = args
	if not raw then
		local encoded, value = pcall(Serializer.encode, args, 1, count)
		if not encoded then
			for _, entry in jobs do failFuture(stats, entry.future, tostring(value)) end
			reportError(self, "submit failed: " .. tostring(value))
			return
		end
		payload = value
	end

	local idx = getWorker(self, self.timeout)
	if not idx then
		local reason = if self.dead then "pool is destroyed" else "no worker became free in time"
		for _, entry in jobs do failFuture(stats, entry.future, reason) end
		return
	end

	stats.dispatched += count
	stats.perWorker[idx] += count

	local outcome = newOutcome()
	local job = startJob(self, idx, "pf_batch", count, outcome.settle)
	send(self, job, "pf_batch", mods, payload, count, raw)
	await(outcome)
	if outcome.replied then recordRoundTrip(stats, job) end

	local results: {any}? = nil
	local failure = "worker failed"
	if outcome.payload ~= nil then
		if outcome.raw then
			results = outcome.payload
		else
			local decoded, value = pcall(Serializer.decode, outcome.payload)
			if decoded then results = value else failure = tostring(value) end
		end
	elseif outcome.errs and outcome.errs[1] then
		failure = outcome.errs[1].message
	end

	-- per-job failures keyed by local index so each future resolves independently
	local errSet = nil
	if outcome.errs then
		errSet = {}
		for _, e in outcome.errs do errSet[e.index] = e.message end
	end

	for j, entry in jobs do
		local future = entry.future
		if not future:IsCancelled() then
			if not results then
				failFuture(stats, future, failure)
			elseif errSet and errSet[j] then
				failFuture(stats, future, errSet[j])
			else
				stats.completed += 1
				future:_finish(results[j], true)
			end
		end
	end
end

-- drain per-frame buffer
function Pool._flush(self: WorkerPool)
	self.flushScheduled = false
	if self.dead then return end

	local batch = self.pending
	self.pending = {}

	local n = #batch
	if n == 0 then return end

	-- One contiguous range per worker (at most), with sizes that differ by at most one, so no worker idles
	-- while another runs two jobs more.
	local k = math.min(n, math.max(1, #self.workers))
	local base, extra = n // k, n % k
	local first = 1
	for b = 1, k do
		local last = first + base - 1 + (if b <= extra then 1 else 0)
		local from, to = first, last
		task.spawn(function()
			local ok, err = pcall(self._runBatch, self, batch, from, to)
			if not ok then
				for i = from, to do failFuture(self.stats, batch[i].future, tostring(err)) end
				reportError(self, "submit failed: " .. tostring(err))
			end
		end)
		first = last + 1
	end
end

-- queue one job (returns Future immediately)
function Pool.submit(self: WorkerPool, mod: ModuleScript, arg: any): PFTask.Future
	if self.dead then error("pool is destroyed", 2) end
	if typeof(mod) ~= "Instance" or not mod:IsA("ModuleScript") then
		error("submit needs a modulescript", 2)
	end

	local future = PFTask.new()
	table.insert(self.pending, { mod = mod, arg = arg, future = future })

	if not self.flushScheduled then
		self.flushScheduled = true
		task.defer(function() self:_flush() end)
	end
	return future
end

-- await list of futures
function Pool.awaitAll(self: WorkerPool, futures: {any}): {any}
	local results = table.create(#futures)
	for i, f in futures do
		results[i] = f:Await()
	end
	return results
end

-- Learn the per-element cost by running the first few elements here. Their results are returned, so the
-- caller doesn't run those elements again.
function Pool._perElemCost(self: WorkerPool, mod: ModuleScript, data: {any}, n: number): (number, any)
	local rec = self.cost[mod]
	if rec then return rec.w, nil end

	local fn = requireKernel(mod)
	local k = math.min(n, self.config.calibrationSamples or 16)
	if k < 1 then return 0, nil end

	local sample = { count = k, results = table.create(k), errors = nil :: any }
	local t0 = os.clock()
	for i = 1, k do
		local ok, r = pcall(fn, data[i]) -- pcall: a faulty sample element must not crash calibration
		if ok then
			sample.results[i] = r
		else
			sample.errors = sample.errors or {}
			table.insert(sample.errors, { index = i, message = tostring(r) })
		end
	end
	local w = ((os.clock() - t0) * 1000) / k -- ms per element

	self.cost[mod] = { w = w, n = k }
	return w, sample
end

-- measure the pure round-trip floor L with a ping that runs no kernel
function Pool._calibrateLatency(self: WorkerPool)
	if self.dead then return end
	local idx = getWorker(self, self.timeout)
	if not idx then return end
	if self.dead then return end

	local outcome = newOutcome()
	local job = startJob(self, idx, "pf_ping", 1, outcome.settle)
	send(self, job, "pf_ping")
	await(outcome)

	local rt = if outcome.replied then (os.clock() - job.sent) * 1000 else (self.config.seedRoundTripMs or 7)
	self.stats.latencyFloorMs = math.max(rt, 0.1)
end

-- decide sequential vs parallel via cost; also returns the calibration sample, if one was taken
function Pool._shouldRunSequential(self: WorkerPool, mod: ModuleScript, data: {any}, n: number): (boolean, any)
	local w, sample = self:_perElemCost(mod, data, n)
	local P = #self.workers

	if self.stats.latencyFloorMs <= 0 then
		self:_calibrateLatency()
	end
	local L = self.stats.latencyFloorMs
	if L <= 0 then L = self.config.seedRoundTripMs or 7 end

	-- parallel time ~ max(L, compute/P): for light chunks the per-worker compute
	-- hides under the round-trip floor, so the two overlap rather than add.
	local tSeq = n * w
	local tPar = math.max(L, (n * w) / P)
	return tSeq <= tPar, sample
end

-- surface task errors
function Pool._reportErrors(self: WorkerPool, label: string, errors: any)
	if not errors then return end
	reportError(self, string.format("%s: %d element(s) failed; first @ index %d: %s",
		label, #errors, errors[1].index, errors[1].message))
	if self.config.errorMode == "strict" then
		local f = errors[1]
		error(string.format("%s: element %d failed: %s", label, f.index, f.message), 3)
	end
end

-- Runs `chunk(start, finish)` for each range on its own thread and waits for all of them. A chunk that
-- throws still counts as finished, so the caller always returns.
local function runChunks(self: PoolState, first: number, n: number, chunkSize: number, parentTask: PFTask.Future?, chunk: (number, number) -> ())
	local pending = 0
	local thread = coroutine.running()
	local loopFinished = false
	local frameStart = os.clock()
	local budget = (self.config.maxFrameMs or 6) / 1000

	for start = first, n, chunkSize do
		if parentTask and parentTask:IsCancelled() then break end
		local finish = math.min(start + chunkSize - 1, n)

		if os.clock() - frameStart > budget then
			task.wait()
			frameStart = os.clock()
		end

		pending += 1
		task.spawn(function()
			local ok, err = pcall(chunk, start, finish)
			if not ok then reportError(self, "chunk " .. start .. ".." .. finish .. " failed: " .. tostring(err)) end
			pending -= 1
			if pending == 0 and loopFinished and coroutine.status(thread) == "suspended" then
				task.spawn(thread)
			end
		end)
	end

	loopFinished = true
	if pending > 0 then coroutine.yield() end
end

-- worker errors carry chunk-local indexes; index 0 means the whole chunk failed
local function mergeErrors(into: Errors?, errs: Errors?, start: number): Errors?
	if not errs then return into end
	for _, e in errs do
		if e.index > 0 then
			into = into or {}
			into[#into + 1] = { index = start + e.index - 1, message = e.message }
		end
	end
	return into
end

function Pool.map(self: WorkerPool, data: {any}, mod: ModuleScript, parentTask: PFTask.Future?): ({any}, ...Errors?)
	if typeof(mod) ~= "Instance" or not mod:IsA("ModuleScript") then
		error("map needs a modulescript", 2)
	end

	local n = #data
	if n == 0 then return {} end

	if not self.warmed[mod] then self:prewarm(mod) end

	local results = table.create(n) :: {any}
	local mapErrors: Errors? = nil
	local first = 1

	-- decide sequential vs parallel: cost model (adaptive) or static threshold
	local runSequential, sample
	if self.config.adaptive then
		runSequential, sample = self:_shouldRunSequential(mod, data, n)
	else
		runSequential = n < (self.config.smallDatasetThreshold or 50)
	end
	-- elements the calibration already ran keep their results
	if sample then
		table.move(sample.results, 1, sample.count, 1, results)
		mapErrors = mergeErrors(mapErrors, sample.errors, 1)
		first = sample.count + 1
	end

	if runSequential then
		local fn = requireKernel(mod)
		for i = first, n do
			local ok, r = pcall(fn, data[i])
			if ok then
				results[i] = r
			else
				local errors: Errors = mapErrors or {}
				errors[#errors + 1] = { index = i, message = tostring(r) }
				mapErrors = errors
			end
		end
		self:_reportErrors("map", mapErrors)
		return results, mapErrors
	end

	local remaining = n - first + 1
	if remaining <= 0 then
		self:_reportErrors("map", mapErrors)
		return results, mapErrors
	end

	local workersCount = #self.workers
	local targetChunks = workersCount * (self.config.loadBalanceFactor or 1)
	local chunkSize = math.ceil(remaining / targetChunks)

	-- binary pipeline preference
	local sample1 = data[first]
	local elemSize = Serializer.estimateSize(sample1)
	if remaining > (self.config.smallDatasetThreshold or 50) and elemSize > 100 then
		local targetBytes = 1024 * 1024 -- 1MB target
		if elemSize > 1000 then targetBytes = 512 * 1024 end -- 512KB for heavy data

		local adaptiveSize = math.floor(targetBytes / elemSize)
		-- cap so we keep at least targetChunks pieces (load balancing) on massive payloads
		chunkSize = math.clamp(adaptiveSize, 1, math.max(1, math.floor(remaining / targetChunks)))
	end

	if self.config.maxChunkSize and chunkSize > self.config.maxChunkSize then
		chunkSize = self.config.maxChunkSize
	end

	-- check for sharedtable use: nested data has its own threshold
	local shared
	local okShared, ST = pcall(function() return SharedTable end)
	if okShared and ST then
		local threshold = if type(data[1]) == "table"
			then (self.config.nestedDataThreshold or 10000)
			else (self.config.sharedTableThreshold or 1000)
		if n >= threshold then
			pcall(function()
				shared = ST.new(data)
			end)
		end
	end

	local failed = false
	runChunks(self, first, n, chunkSize, parentTask, function(start, finish)
		local ok, res, errs
		if shared then
			ok, res, errs = runJob(self, "pf_map_shared", mod, parentTask, start, finish, shared)
		else
			ok, res, errs = runJob(self, "pf_map", mod, parentTask, Serializer.encode(data, start, finish))
		end

		if res then
			-- recover partial results even if some elements errored
			table.move(res, 1, finish - start + 1, start, results)
		elseif not ok then
			failed = true -- total chunk failure (timeout / worker crash)
		end
		mapErrors = mergeErrors(mapErrors, errs, start)
	end)

	if failed then reportError(self, "map: one or more chunks failed (timeout or worker crash)") end
	self:_reportErrors("map", mapErrors)
	return results, mapErrors
end

-- Runs `work` for an async wrapper; an error rejects the future instead of leaving it pending.
local function settleAsync(t: PFTask.Future, work: () -> (any, Errors?))
	task.spawn(function()
		local pok, res, errs = pcall(work)
		if pok then
			t.errors = errs
			t:_finish(res, true)
		else
			t.errors = { { index = 0, message = tostring(res) } }
			t:_finish(nil, false)
		end
	end)
	return t
end

function Pool.mapAsync(self: WorkerPool, data: {any}, mod: ModuleScript): PFTask.Future
	local t = PFTask.new()
	return settleAsync(t, function() return self:map(data, mod, t) end)
end

function Pool.Map(self: WorkerPool, data: any, mod: ModuleScript, parentTask: PFTask.Future?): any
	if typeof(data) == "buffer" then
		return self:mapBuffer(data, 8, mod, parentTask) -- default stride 8
	elseif type(data) == "table" then
		if typeof(data[1]) == "Vector3" then
			return self:mapVector3(data, mod, parentTask)
		else
			return self:map(data, mod, parentTask)
		end
	end
	error("Unsupported data type for Map", 2)
end

function Pool.filter(self: WorkerPool, data: {any}, mod: ModuleScript, parentTask: PFTask.Future?): {any}
	local mask = self:map(data, mod, parentTask)
	local out = {}
	for i, v in data do
		if mask[i] then table.insert(out, v) end
	end
	return out
end

function Pool.FilterAsync(self: WorkerPool, data: {any}, mod: ModuleScript): PFTask.Future
	local t = PFTask.new()
	return settleAsync(t, function() return self:filter(data, mod, t) end)
end

function Pool.Pipeline(self: WorkerPool, data: any, steps: {ModuleScript}, parentTask: PFTask.Future?): any
	local current = data
	for _, mod in steps do
		if parentTask and parentTask:IsCancelled() then break end
		current = self:Map(current, mod, parentTask)
	end
	return current
end

function Pool.PipelineAsync(self: WorkerPool, data: any, steps: {ModuleScript}): PFTask.Future
	local t = PFTask.new()
	return settleAsync(t, function() return self:Pipeline(data, steps, t) end)
end

function Pool.mapTables(self: WorkerPool, data: {any}, mod: ModuleScript, parentTask: PFTask.Future?): ({any}, ...Errors?)
	if typeof(mod) ~= "Instance" or not mod:IsA("ModuleScript") then
		error("mapTables needs a modulescript", 2)
	end

	local n = #data
	if n == 0 then return {} end
	if not self.warmed[mod] then self:prewarm(mod) end

	local workersCount = #self.workers
	local targetChunks = workersCount * (self.config.loadBalanceFactor or 1)
	local chunkSize = math.ceil(n / targetChunks)
	if self.config.maxChunkSize and chunkSize > self.config.maxChunkSize then
		chunkSize = self.config.maxChunkSize
	end

	local results = table.create(n) :: {any}
	local mapErrors: Errors? = nil
	runChunks(self, 1, n, chunkSize, parentTask, function(start, finish)
		local ok, res, errs = runJob(self, "pf_map", mod, parentTask, Serializer.encode(data, start, finish))
		if res then
			table.move(res, 1, finish - start + 1, start, results)
		elseif not ok then
			reportError(self, "mapTables: chunk " .. start .. ".." .. finish .. " failed")
		end
		mapErrors = mergeErrors(mapErrors, errs, start)
	end)

	self:_reportErrors("mapTables", mapErrors)
	return results, mapErrors
end

function Pool.mapTablesAsync(self: WorkerPool, data: {any}, mod: ModuleScript): PFTask.Future
	local t = PFTask.new()
	return settleAsync(t, function() return self:mapTables(data, mod, t) end)
end

-- Only compile the numeric loop. Scheduling and waiting for a worker stay in Luau.
@native
local function packVector3Chunk(data: {Vector3}, start: number, finish: number): buffer
	local chunk = buffer.create((finish - start + 1) * 12)
	for i = start, finish do
		local v: Vector3 = data[i]
		local off = (i - start) * 12
		buffer.writef32(chunk, off,     v.X)
		buffer.writef32(chunk, off + 4, v.Y)
		buffer.writef32(chunk, off + 8, v.Z)
	end
	return chunk
end

function Pool.mapVector3(self: WorkerPool, data: {Vector3}, mod: ModuleScript, parentTask: PFTask.Future?): {any}
	if typeof(mod) ~= "Instance" or not mod:IsA("ModuleScript") then
		error("mapVector3 needs a modulescript", 2)
	end

	local n = #data
	if n == 0 then return {} end
	if not self.warmed[mod] then self:prewarm(mod) end

	local workersCount = #self.workers
	local chunkSize = math.ceil(n / workersCount)
	if self.config.maxChunkSize and chunkSize > self.config.maxChunkSize then
		chunkSize = self.config.maxChunkSize
	end

	local results = table.create(n) :: {any}
	runChunks(self, 1, n, chunkSize, parentTask, function(start, finish)
		local chunk = packVector3Chunk(data, start, finish)

		local ok, res = runJob(self, "pf_map_buffer", mod, parentTask, chunk, 12)
		if ok and res then
			table.move(res, 1, finish - start + 1, start, results)
		end
	end)
	return results
end

function Pool.mapInto(self: WorkerPool, data: {any}, target: any, mod: ModuleScript, parentTask: PFTask.Future?)
	if typeof(target) ~= "SharedTable" then
		error("mapInto requires a SharedTable target; writes to a plain table do not cross the actor boundary and are silently lost", 2)
	end

	local n = #data
	if n == 0 then return end

	if not self.warmed[mod] then self:prewarm(mod) end

	local workersCount = #self.workers
	local chunkSize = math.ceil(n / workersCount)
	if self.config.maxChunkSize and chunkSize > self.config.maxChunkSize then
		chunkSize = self.config.maxChunkSize
	end

	-- a plain input travels one slice per chunk, not whole for every chunk
	local isShared = typeof(data) == "SharedTable"
	local failed = false
	runChunks(self, 1, n, chunkSize, parentTask, function(start, finish)
		local input = if isShared then data else table.move(data, start, finish, 1, table.create(finish - start + 1))
		local ok = runJob(self, "pf_map_into", mod, parentTask, start, finish, input, target, not isShared)
		if not ok then failed = true end
	end)
	if failed then reportError(self, "mapInto failed") end
end

function Pool.mapBuffer(self: WorkerPool, data: buffer, stride: number, mod: ModuleScript, parentTask: PFTask.Future?): {any}
	local n = buffer.len(data) // stride
	if n == 0 then return {} end

	if not self.warmed[mod] then self:prewarm(mod) end

	local workersCount = #self.workers
	local chunkSize = math.ceil(n / workersCount)
	if self.config.maxChunkSize and chunkSize > self.config.maxChunkSize then
		chunkSize = self.config.maxChunkSize
	end

	local results = table.create(n) :: {any}
	runChunks(self, 1, n, chunkSize, parentTask, function(start, finish)
		local offset = (start - 1) * stride
		local byteSize = (finish - start + 1) * stride
		local chunk = buffer.create(byteSize)
		buffer.copy(chunk, 0, data, offset, byteSize)

		local ok, res = runJob(self, "pf_map_buffer", mod, parentTask, chunk, stride)
		if ok and res then
			table.move(res, 1, finish - start + 1, start, results)
		end
	end)
	return results
end

function Pool.mapBufferOut(self: WorkerPool, data: buffer, stride: number, outStride: number, mod: ModuleScript, parentTask: PFTask.Future?): buffer
	local n = buffer.len(data) // stride
	if n == 0 then return buffer.create(0) end

	if not self.warmed[mod] then self:prewarm(mod) end

	local workersCount = #self.workers
	local chunkSize = math.ceil(n / workersCount)
	if self.config.maxChunkSize and chunkSize > self.config.maxChunkSize then
		chunkSize = self.config.maxChunkSize
	end

	local resultBuf = buffer.create(n * outStride)
	runChunks(self, 1, n, chunkSize, parentTask, function(start, finish)
		local offset = (start - 1) * stride
		local byteSize = (finish - start + 1) * stride
		local chunk = buffer.create(byteSize)
		buffer.copy(chunk, 0, data, offset, byteSize)

		local ok, res = runJob(self, "pf_map_buffer_out", mod, parentTask, chunk, stride, outStride)
		if ok and typeof(res) == "buffer" then
			buffer.copy(resultBuf, (start - 1) * outStride, res, 0, buffer.len(res))
		end
	end)
	return resultBuf
end

-- Loads `mod` on every ready worker and waits (at most 5 s) for each to confirm. Only a module every worker
-- loaded counts as warm.
function Pool.prewarm(self: WorkerPool, mod: ModuleScript)
	if self.warmed[mod] or self.dead then return end

	local existing = self.warmups[mod]
	if existing then
		-- another caller is already warming this module: wait for it
		table.insert(existing.threads, coroutine.running())
		coroutine.yield()
		return
	end

	local actors: {Actor} = {}
	for idx, actor in self.workers do
		if self.ready[idx] then table.insert(actors, actor) end
	end
	if #actors == 0 then return end

	local inflight = { threads = { coroutine.running() }, remaining = #actors, ok = true, done = false }
	local function complete(ok: boolean)
		if inflight.done then return end
		inflight.done = true
		self.warmups[mod] = nil
		if ok and not self.dead then self.warmed[mod] = true end
		for _, thread in inflight.threads do
			if coroutine.status(thread) == "suspended" then task.spawn(thread) end
		end
	end
	inflight.ack = function(ok: boolean)
		if not ok then inflight.ok = false end
		inflight.remaining -= 1
		if inflight.remaining <= 0 then complete(inflight.ok) end
	end
	inflight.complete = complete
	self.warmups[mod] = inflight

	for _, actor in actors do
		local sent = pcall(actor.SendMessage, actor, "pf_warmup", mod)
		if not sent then inflight.ack(false) end
	end
	local guard = task.delay(5, function() complete(false) end)
	if not inflight.done then coroutine.yield() end
	pcall(task.cancel, guard)
end

function Pool.destroy(self: WorkerPool)
	if self.dead then return end
	self.dead = true

	-- settle any futures still waiting in the submit buffer
	for _, job in self.pending do
		job.future:Cancel()
	end
	table.clear(self.pending)

	-- in-flight jobs fail, which wakes the calls that sent them
	for idx, job in self.busy do
		self.busy[idx] = nil
		settleJob(job, false, nil, failureList("pool is destroyed"))
	end

	-- everyone waiting for a worker or a prewarm wakes up
	while self.waitHead <= self.waitTail do
		local entry = self.waiters[self.waitHead]
		self.waiters[self.waitHead] = nil
		self.waitHead += 1
		if entry and not entry.done then
			entry.done = true
			if entry.timer then pcall(task.cancel, entry.timer) end
			task.spawn(entry.thread, nil)
		end
	end
	for _, warmup in self.warmups do if warmup then warmup.complete(false) end end

	self.event:Destroy()
	for _, a in self.workers do pcall(a.Destroy, a) end
	if self.ownedContainer then pcall(self.ownedContainer.Destroy, self.ownedContainer) end
	table.clear(self.workers)
	table.clear(self.free)
	table.clear(self.index)
	table.clear(self.waiters)
end

function Pool.getSize(self: WorkerPool) return self.size end
function Pool.getFreeCount(self: WorkerPool) return #self.free end
function Pool.isClientPool(self: WorkerPool) return game:GetService("RunService"):IsClient() end

-- live pool telemetry
function Pool.getStats(self: WorkerPool)
	local s = self.stats
	local free = #self.free
	local queued = 0
	for i = self.waitHead, self.waitTail do
		local entry = self.waiters[i]
		if entry and not entry.done then queued += 1 end
	end

	-- per-worker last measured compute time, as each worker's last reply reported it
	local lastRunMs = table.create(self.size)
	for i = 1, self.size do
		local a = self.workers[i]
		lastRunMs[i] = s.lastRunMs[i] or (a and a:GetAttribute("PF_LastRunMs")) or 0
	end

	-- learned per-element cost (ms) keyed by module name
	local costModel = {}
	for mod, rec in self.cost do
		costModel[mod.Name] = rec.w
	end

	return {
		size = self.size,
		free = free,
		busy = self.size - free,
		queued = queued,
		dispatched = s.dispatched,
		completed = s.completed,
		failed = s.failed,
		timedOut = s.timedOut,
		replaced = s.replaced,
		avgRoundTripMs = s.avgRoundTripMs,
		latencyFloorMs = s.latencyFloorMs,
		perWorker = table.clone(s.perWorker),
		lastRunMs = lastRunMs,
		costModel = costModel,
	}
end

return Flow
