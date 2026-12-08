-- A small stand-in for the Roblox runtime that ParallelFlow needs (Actors, BindableEvents, ObjectValues,
-- RunService, Players), so pools can be tested in Lune. Each Actor loads fresh copies of the worker-side
-- modules, like its own VM, and messages and events copy their arguments the way the engine does.
-- "Parallel" code runs serially here: this checks scheduling and bookkeeping, not speed or thread safety.
local fs = require("@lune/fs")
local luau = require("@lune/luau")
local roblox = require("@lune/roblox")
local taskLib = require("@lune/task")

local M = {}
local SRC = "src/ParallelFlow/"
local builtinTypeof = typeof

local Methods = {}
local InstanceMT = {}
InstanceMT.__index = function(t, k)
	if k == "Parent" then return rawget(t, "_parent") end
	local m = Methods[k]
	if m ~= nil then return m end
	return rawget(t, "_children")[k]
end
InstanceMT.__newindex = function(t, k, v)
	if k == "Parent" then t:_setParent(v) else rawset(t, k, v) end
end

local created = {}
local function make(className: string, name: string?)
	created[className] = (created[className] or 0) + 1
	return setmetatable({__mockInstance = true, ClassName = className, Name = name or className,
		_children = {}, _attributes = {}}, InstanceMT) :: any
end

function Methods:IsA(c)
	return self.ClassName == c or (c == "BaseScript" and (self.ClassName == "Script" or self.ClassName == "LocalScript"))
end
function Methods:FindFirstChild(n) return rawget(self, "_children")[n] end
function Methods:WaitForChild(n) return rawget(self, "_children")[n] end
function Methods:SetAttribute(k, v) rawget(self, "_attributes")[k] = v end
function Methods:GetAttribute(k) return rawget(self, "_attributes")[k] end
function Methods:GetChildren()
	local out = {}
	for _, c in rawget(self, "_children") do table.insert(out, c) end
	return out
end
function Methods:Destroy()
	rawset(self, "_destroyed", true)
	self.Parent = nil
end
function Methods:_setParent(p)
	local old = rawget(self, "_parent")
	if old then rawget(old, "_children")[self.Name] = nil end
	rawset(self, "_parent", p)
	if p then rawget(p, "_children")[self.Name] = self end
	local onParent = rawget(self, "_onParent")
	if onParent and p then onParent(self) end
end
function Methods:Clone()
	local c = make(self.ClassName, self.Name)
	for k, v in self do if k ~= "_children" and k ~= "_attributes" and k ~= "_parent" then rawset(c, k, v) end end
	rawset(c, "_children", {})
	rawset(c, "_attributes", {})
	rawset(c, "_parent", nil)
	return c
end

local function deepCopy(v, seen)
	local t = builtinTypeof(v)
	if t == "buffer" then
		local b = buffer.create(buffer.len(v))
		buffer.copy(b, 0, v, 0)
		return b
	elseif t == "table" and not rawget(v, "__mockInstance") and not rawget(v, "__sharedTable") then
		seen = seen or {}
		if seen[v] then error("cyclic table in a message") end
		seen[v] = true
		local out = {}
		for k, x in v do out[deepCopy(k, seen)] = deepCopy(x, seen) end
		seen[v] = nil
		return out
	end
	return v
end

local function mockTypeof(v)
	if type(v) == "table" and rawget(v, "__mockInstance") then return "Instance" end
	if type(v) == "table" and rawget(v, "__sharedTable") then return "SharedTable" end
	return builtinTypeof(v)
end

function M.new(options: {client: boolean?}?)
	local opts = options or {}
	local world = {log = {}, sends = {}, kernelRuns = {}, created = created}
	local scheduler = table.clone(taskLib)
	scheduler.synchronize = function() end
	scheduler.desynchronize = function() end

	local Instance = {}
	local load

	local function requireModule(module)
		if type(module) ~= "table" then error("mock require: not a module") end
		if rawget(module, "__kernel") ~= nil then
			if rawget(module, "__broken") then error("module failed to load: " .. module.Name) end
			return rawget(module, "__kernel")
		end
		local loaded = rawget(module, "__module")
		if loaded ~= nil then return loaded end
		if rawget(module, "__mockInstance") then error("mock require: no module behind " .. module.Name) end
		return module -- already a module value (a sibling table passed straight in)
	end

	local libraryRef
	local game = {
		GetService = function(_, name)
			if name == "RunService" then
				return {IsClient = function() return opts.client == true end, IsServer = function() return opts.client ~= true end}
			elseif name == "Players" then
				return {LocalPlayer = world.localPlayer}
			elseif name == "ServerScriptService" then
				return world.serverScriptService
			end
			error("mock game: no service " .. name)
		end,
	}

	load = function(file: string, scriptObj: any)
		local ctx = {
			script = scriptObj, require = requireModule, task = scheduler, typeof = mockTypeof, game = game,
			Instance = Instance, Enum = roblox.Enum, Vector3 = roblox.Vector3, CFrame = roblox.CFrame,
			warn = function(...) table.insert(world.log, "warn: " .. table.concat({...}, " ")) end,
		}
		local names = {}
		for k in ctx do table.insert(names, k) end
		local header = "local " .. table.concat(names, ", ") .. " = "
		for i, k in names do header ..= (if i > 1 then ", " else "") .. "_G.__PF_MOCK." .. k end
		-- readFile yields, so read before publishing ctx: another Actor may load in between.
		local source = fs.readFile(SRC .. file)
		_G.__PF_MOCK = ctx
		return luau.load(header .. "; " .. source, {debugName = file})()
	end

	local function workerVM()
		local codecs = load("TypeCodecs.luau", {Parent = {}})
		local serializer = load("Serializer.luau", {Parent = {TypeCodecs = codecs}})
		local runtime = load("Engine/Runtime.luau", {Parent = {}})
		return serializer, runtime
	end

	function Instance.new(className: string)
		local inst = make(className)
		if className == "Actor" then
			local handlers = {}
			rawset(inst, "BindToMessageParallel", function(_, topic, fn) handlers[topic] = fn end)
			rawset(inst, "SendMessage", function(self, topic, ...)
				local args = table.pack(...)
				for i = 1, args.n do args[i] = deepCopy(args[i]) end
				table.insert(world.sends, {actor = self, topic = topic, args = args})
				taskLib.defer(function()
					if rawget(self, "_destroyed") or rawget(self, "hung") then return end
					local fn = handlers[topic]
					if fn then fn(table.unpack(args, 1, args.n)) end
				end)
			end)
			rawset(inst, "_onParent", function(self)
				if rawget(self, "_started") then return end
				rawset(self, "_started", true)
				local runner
				for _, child in rawget(self, "_children") do
					if child.ClassName == "Script" or child.ClassName == "LocalScript" then runner = child end
				end
				-- A Script never runs on the client, and a LocalScript never runs on the server.
				if not runner or (opts.client == true) ~= (runner.ClassName == "LocalScript") then
					table.insert(world.log, "runner did not start in " .. self.Name)
					return
				end
				taskLib.defer(function()
					local serializer, runtime = workerVM()
					runtime.start(self, serializer)
				end)
			end)
		elseif className == "BindableEvent" then
			local connections = {}
			rawset(inst, "Event", {
				Connect = function(_, fn)
					table.insert(connections, fn)
					return {Disconnect = function() local i = table.find(connections, fn); if i then table.remove(connections, i) end end}
				end,
				Wait = function()
					local thread = coroutine.running()
					local fn
					fn = function(...)
						local i = table.find(connections, fn); if i then table.remove(connections, i) end
						taskLib.spawn(thread, ...)
					end
					table.insert(connections, fn)
					return coroutine.yield()
				end,
			})
			rawset(inst, "Fire", function(self, ...)
				if rawget(self, "_destroyed") then return end
				local args = table.pack(...)
				for i = 1, args.n do args[i] = deepCopy(args[i]) end
				for _, fn in table.clone(connections) do
					taskLib.defer(fn, table.unpack(args, 1, args.n))
				end
			end)
		end
		return inst
	end

	world.localPlayer = make("Player", "LocalPlayer")
	make("PlayerScripts", "PlayerScripts").Parent = world.localPlayer
	world.serverScriptService = make("ServerScriptService", "ServerScriptService")

	-- The library as Rojo builds it: a ModuleScript with Engine, PFTask, Serializer and TypeCodecs children.
	local codecs = load("TypeCodecs.luau", {Parent = {}})
	local serializer = load("Serializer.luau", {Parent = {TypeCodecs = codecs}})
	local pftask = load("PFTask.luau", {Parent = {}})
	local library = make("ModuleScript", "ParallelFlow")
	for name, module in {Serializer = serializer, PFTask = pftask, TypeCodecs = codecs} do
		local m = make("ModuleScript", name)
		rawset(m, "__module", module)
		m.Parent = library
	end
	local engine = make("Folder", "Engine")
	engine.Parent = library
	make("Script", "Runner").Parent = engine
	make("LocalScript", "ClientRunner").Parent = engine
	make("ModuleScript", "Runtime").Parent = engine
	libraryRef = library
	world.library = library
	world.Flow = load("../ParallelFlow.luau", library)
	world.Serializer = serializer
	world.PFTask = pftask

	-- A worker module whose require returns `fn` (and counts the call); `broken` makes require fail.
	function world.module(name: string, fn: any, broken: boolean?)
		local m = make("ModuleScript", name)
		rawset(m, "__kernel", function(...)
			world.kernelRuns[name] = (world.kernelRuns[name] or 0) + 1
			return fn(...)
		end)
		rawset(m, "__broken", broken)
		return m
	end

	-- Sends of `topic` so far (all topics when nil).
	function world.count(topic: string?): number
		local n = 0
		for _, s in world.sends do if topic == nil or s.topic == topic then n += 1 end end
		return n
	end

	function world.flush(n: number?)
		for _ = 1, n or 8 do taskLib.wait() end
	end

	return world
end

return M
