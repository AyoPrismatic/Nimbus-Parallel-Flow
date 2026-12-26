--!strict
--!optimize 2
local Runtime = {}

type Kernel = (...any) -> any
type Codec = {
	encode: (any, number?, number?) -> buffer,
	decode: (buffer) -> any,
}
type Errors = {{index: number, message: string}}

local cache: {[ModuleScript]: Kernel?} = {}
local history: {ModuleScript} = {}
local warmedUp: {[ModuleScript]: boolean?} = {}
local MAX_CACHE = 50

-- caches modules
local function loadModule(mod: ModuleScript, idx: number): Kernel?
	local c = cache[mod]
	if c then return c end

	-- sync for require
	task.synchronize()
	local ok, fn = pcall(require, mod)
	if ok then
		if #history >= MAX_CACHE then
			local old = table.remove(history, 1)
			if old then
				cache[old] = nil
				warmedUp[old] = nil
			end
		end
		cache[mod] = fn
		table.insert(history, mod)
	else
		warn("worker " .. idx .. " couldn't load module: " .. tostring(fn))
	end
	task.desynchronize()

	return cache[mod]
end

-- promotes sharedtables
local function promote(val: any): any
	if typeof(val) == "SharedTable" or type(val) == "table" then
		local t = {}
		for k, v in val :: {[any]: any} do t[k] = promote(v) end
		return t
	end
	return val
end

-- Keep the lookup and promotion inside pcall without allocating a closure per element.
local function runShared(fn: Kernel, shared: SharedTable, index: number)
	return fn(promote(shared[index]))
end

local function failure(message: unknown): Errors
	return { { index = 0, message = tostring(message) } }
end

-- Every message gets exactly one reply on the result event, whatever happens, so the pool never has to wait
-- for a timeout to learn that a job failed. Replies name the Actor, so the pool can ignore a worker it has
-- replaced.
function Runtime.start(actor: Actor, Lib: Codec)
	local wid = (actor:GetAttribute("PF_Index") or 0) :: number
	local ref = actor:WaitForChild("PF_ResultEvent", 5)
	local event = if ref and ref:IsA("ObjectValue") then ref.Value else nil
	if not event or not event:IsA("BindableEvent") then
		warn("worker " .. actor.Name .. " is missing the result event")
		return
	end

	local Serializer = Lib -- using the injected serializer

	local function finish(elapsed: number, payload: any, ok: boolean, errs: Errors?, raw: boolean?)
		task.synchronize()
		actor:SetAttribute("PF_LastRunMs", elapsed)
		event:Fire(actor, "result", payload, ok, errs, raw, elapsed)
	end

	-- Encodes in the parallel phase, so workers copy their output side by side. A custom codec that only works
	-- in the serial phase gets a second try there.
	local function encode(v: any, i: number?, j: number?): (buffer?, unknown?)
		local ok, res = pcall(Serializer.encode, v, i, j)
		if ok then return res, nil end
		task.synchronize()
		ok, res = pcall(Serializer.encode, v, i, j)
		if ok then return res, nil end
		return nil, res
	end

	-- standard dispatch
	actor:BindToMessageParallel("pf_task", function(mod: ModuleScript, args: buffer)
		local t0 = os.clock()
		local fn = loadModule(mod, wid)
		if not fn then return finish((os.clock() - t0) * 1000, nil, false, failure("module load failed")) end

		local decoded, raw = pcall(Serializer.decode, args)
		if not decoded then return finish((os.clock() - t0) * 1000, nil, false, failure(raw)) end

		task.synchronize()
		actor:SetAttribute("PF_Busy", true)
		task.desynchronize()

		local ok, res = pcall(fn, raw)
		local payload, err
		if ok then payload, err = encode(res) else err = res end

		local elapsed = (os.clock() - t0) * 1000
		task.synchronize()
		actor:SetAttribute("PF_Busy", false)
		if payload then finish(elapsed, payload, true) else finish(elapsed, nil, false, failure(err)) end
	end)

	-- explicit warmup (eliminates load/sync cost from first real run); the reply says whether the module loaded
	actor:BindToMessageParallel("pf_warmup", function(mod: ModuleScript)
		local ok = warmedUp[mod] == true or loadModule(mod, wid) ~= nil
		if ok then warmedUp[mod] = true end
		task.synchronize()
		event:Fire(actor, "warm", mod, ok)
	end)

	-- a bare round trip, for measuring transport latency without running anyone's kernel
	actor:BindToMessageParallel("pf_ping", function()
		task.synchronize()
		event:Fire(actor, "pong")
	end)

	-- coalesced submit: `count` jobs; `raw` means `payload` is a table of buffers sent as they are
	actor:BindToMessageParallel("pf_batch", function(mods: {ModuleScript}, payload: any, count: number?, raw: boolean?)
		local t0 = os.clock()
		local args = payload
		if not raw then
			local decoded, res = pcall(Serializer.decode, payload)
			if not decoded or type(res) ~= "table" then
				return finish((os.clock() - t0) * 1000, nil, false, failure(if decoded then "bad batch" else res))
			end
			args = res
		end

		local n = count or #mods
		local out = table.create(n)
		local errs: Errors? = nil
		local allBuffers = true

		for i = 1, n do
			local fn = loadModule(mods[i], wid)
			if fn then
				local ok, res = pcall(fn, args[i])
				if ok then
					out[i] = res
					if typeof(res) ~= "buffer" then allBuffers = false end
				else
					allBuffers = false
					errs = errs or {}
					errs[#errs + 1] = { index = i, message = tostring(res) }
				end
			else
				allBuffers = false
				errs = errs or {}
				errs[#errs + 1] = { index = i, message = "module load failed" }
			end
		end

		-- buffers go back as they are; anything else is encoded with its count, so nil results keep their place
		if allBuffers then
			return finish((os.clock() - t0) * 1000, out, true, nil, true)
		end
		local encoded, err = encode(out, 1, n)
		local elapsed = (os.clock() - t0) * 1000
		if encoded then finish(elapsed, encoded, errs == nil, errs) else finish(elapsed, nil, false, failure(err)) end
	end)

	-- basic parallel map
	actor:BindToMessageParallel("pf_map", function(mod: ModuleScript, buf: buffer)
		local t0 = os.clock()
		local fn = loadModule(mod, wid)
		if not fn then return finish((os.clock() - t0) * 1000, nil, false, failure("module load failed")) end

		local decoded, data = pcall(Serializer.decode, buf)
		if not decoded or type(data) ~= "table" then
			return finish((os.clock() - t0) * 1000, nil, false, failure(if decoded then "bad chunk" else data))
		end

		local n = #data
		local out = table.create(n)
		local errs: Errors? = nil

		-- per-element isolation
		for i = 1, n do
			local ok, res = pcall(fn, data[i])
			if ok then
				out[i] = res
			else
				errs = errs or {}
				errs[#errs + 1] = { index = i, message = tostring(res) }
			end
		end

		local encoded, err = encode(out, 1, n)
		local elapsed = (os.clock() - t0) * 1000
		if encoded then finish(elapsed, encoded, errs == nil, errs) else finish(elapsed, nil, false, failure(err)) end
	end)

	-- sharedtable map
	actor:BindToMessageParallel("pf_map_shared", function(mod: ModuleScript, start: number, finishAt: number, shared: SharedTable)
		local t0 = os.clock()
		local fn = loadModule(mod, wid)
		if not fn then return finish((os.clock() - t0) * 1000, nil, false, failure("module load failed")) end

		local n = finishAt - start + 1
		local out = table.create(n)
		local errs: Errors? = nil

		for i = 1, n do
			local ok, res = pcall(runShared, fn, shared, start + i - 1)
			if ok then
				out[i] = res
			else
				errs = errs or {}
				errs[#errs + 1] = { index = i, message = tostring(res) }
			end
		end

		local encoded, err = encode(out, 1, n)
		local elapsed = (os.clock() - t0) * 1000
		if encoded then finish(elapsed, encoded, errs == nil, errs) else finish(elapsed, nil, false, failure(err)) end
	end)

	-- binary buffer map
	actor:BindToMessageParallel("pf_map_buffer", function(mod: ModuleScript, buf: buffer, stride: number)
		local t0 = os.clock()
		local fn = loadModule(mod, wid)
		if not fn then return finish((os.clock() - t0) * 1000, nil, false, failure("module load failed")) end

		local n = buffer.len(buf) // stride
		local out = table.create(n)
		local err = nil

		for i = 1, n do
			local ok, res = pcall(fn, buf, (i - 1) * stride)
			if ok then out[i] = res else err = res; break end
		end

		local encoded, encErr
		if err == nil then encoded, encErr = encode(out, 1, n) end
		local elapsed = (os.clock() - t0) * 1000
		if encoded then finish(elapsed, encoded, true) else finish(elapsed, nil, false, failure(err or encErr)) end
	end)

	-- map directly into a target table; `sliced` means `data` holds only start..finish
	actor:BindToMessageParallel("pf_map_into", function(mod: ModuleScript, start: number, finishAt: number, data: any, target: SharedTable, sliced: boolean?)
		local t0 = os.clock()
		local fn = loadModule(mod, wid)
		if not fn then return finish((os.clock() - t0) * 1000, nil, false, failure("module load failed")) end

		local n = finishAt - start + 1
		local isShared = typeof(data) == "SharedTable"
		local err = nil

		local function writeOne(i: number)
			local index = start + i - 1
			local val = if isShared then promote(data[index]) elseif sliced then data[i] else data[index]
			target[index] = fn(val)
		end
		for i = 1, n do
			local ok, res = pcall(writeOne, i)
			if not ok then err = res; break end
		end

		finish((os.clock() - t0) * 1000, nil, err == nil, if err then failure(err) else nil)
	end)

	-- binary in, binary out
	actor:BindToMessageParallel("pf_map_buffer_out", function(mod: ModuleScript, buf: buffer, stride: number, outStride: number)
		local t0 = os.clock()
		local fn = loadModule(mod, wid)
		if not fn then return finish((os.clock() - t0) * 1000, nil, false, failure("module load failed")) end

		local n = buffer.len(buf) // stride
		local res = buffer.create(n * outStride)
		local err = nil

		for i = 1, n do
			local success, e = pcall(fn, buf, (i - 1) * stride, res, (i - 1) * outStride)
			if not success then err = e; break end
		end

		local elapsed = (os.clock() - t0) * 1000
		if err == nil then finish(elapsed, res, true, nil, true) else finish(elapsed, nil, false, failure(err)) end
	end)

	-- handshake, only once every topic above is bound
	task.synchronize()
	event:Fire(actor, "ready")
end

return Runtime
