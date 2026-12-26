--!strict
--!optimize 2
-- Loads the library's ModuleScripts outside Roblox and records results by test id in test/tests.json.
-- Run from the repo root: lune run test/spec
local fs = require("@lune/fs")
-- Lune exposes Roblox constructors dynamically, outside its generated module type.
local roblox = require("@lune/roblox") :: {[string]: any}
local serde = require("@lune/serde")
local taskLib = require("@lune/task")
local luau = require("@lune/luau")

local H = {}
local SRC = "src/ParallelFlow/"
local ROBLOX_TYPES = {
	"Axes", "BrickColor", "CFrame", "Color3", "ColorSequence", "ColorSequenceKeypoint", "Enum", "Faces",
	"NumberRange", "NumberSequence", "NumberSequenceKeypoint", "PhysicalProperties", "Ray", "Rect", "Region3",
	"Region3int16", "UDim", "UDim2", "Vector2", "Vector2int16", "Vector3", "Vector3int16",
}

H.warnings = {}

local INJECTED = {"script", "require", "task", "warn"}
for _, name in ROBLOX_TYPES do table.insert(INJECTED, name) end
local HEADER = "local " .. table.concat(INJECTED, ", ") .. " = "
for i, name in INJECTED do HEADER ..= (if i > 1 then ", " else "") .. "_G.__PF_CTX." .. name end
HEADER ..= "; "

-- Inject after the compiler directives so tests exercise the same optimization level as the package.
function H.loadSource(file: string, source: string, header: string): any
	local directives = assert(source:match("^(%-%-!strict\r?\n%-%-!optimize 2\r?\n)"), file .. ": missing directives")
	return luau.load(directives .. header .. source:sub(#directives + 1), {debugName = file})()
end

-- Loads one module file as a ModuleScript would run: `script.Parent.<Name>` resolves to the given siblings.
function H.load(file: string, siblings: {[string]: any}?, extra: {[string]: any}?)
	local source = fs.readFile(SRC .. file)
	local ctx: {[string]: any} = {
		script = {Parent = siblings or {}},
		require = function(module) return module end,
		task = taskLib,
		warn = function(...) table.insert(H.warnings, table.concat({...}, " ")) end,
	}
	for _, name in ROBLOX_TYPES do ctx[name] = roblox[name] end
	local header = HEADER
	if extra then
		header = "local " .. table.concat(INJECTED, ", ")
		for name, value in extra do ctx[name] = value; header ..= ", " .. name end
		header ..= " = "
		local i = 0
		for _, name in INJECTED do i += 1; header ..= (if i > 1 then ", " else "") .. "_G.__PF_CTX." .. name end
		for name in extra do header ..= ", _G.__PF_CTX." .. name end
		header ..= "; "
	end
	-- Any custom environment (setfenv or luau.load's) turns off builtin fastcalls, which would make benchmarks
	-- several times slower than Roblox. So the Roblox globals arrive as locals after the directives and the default
	-- environment stays in place.
	_G.__PF_CTX = ctx
	return H.loadSource(file, source, header)
end

-- A fresh TypeCodecs + Serializer pair, like one VM requiring the library.
function H.fresh(extra: {[string]: any}?)
	local TypeCodecs = H.load("TypeCodecs.luau", nil, extra)
	local Serializer = H.load("Serializer.luau", {TypeCodecs = TypeCodecs})
	return Serializer, TypeCodecs
end

local results, order = {}, {}
local known: {[string]: string} = {}

-- Marks a test that exposes a recorded upstream bug; it stays until the bug is fixed.
function H.known(id: string, why: string) known[id] = why end

function H.test(id: string, name: string, fn: () -> ())
	table.clear(H.warnings)
	local ok, err = pcall(fn)
	local status = if ok then "pass" elseif known[id] then "known_failure" else "fail"
	if ok and known[id] then status = "pass (was known: " .. known[id] .. ")" end
	results[id] = {name = name, status = status, error = if ok then nil else tostring(err), known = known[id]}
	table.insert(order, id)
end

function H.finish(path: string?)
	local counts: {[string]: number} = {pass = 0, fail = 0, known_failure = 0}
	for _, id in order do
		local r = results[id]
		local key = if r.status == "pass" or string.find(r.status, "^pass") then "pass" else r.status
		counts[key] += 1
		if r.status ~= "pass" then print(string.format("%-6s %-14s %s%s", id, r.status, r.name, if r.error then "\n       " .. r.error else "")) end
	end
	fs.writeFile(path or "test/tests.json", serde.encode("json", {counts = counts, results = results}, true))
	print(string.format("%d passed, %d known failures, %d failed (of %d)", counts.pass, counts.known_failure, counts.fail, #order))
	if counts.fail > 0 then error("unexpected failures") end
end

-- Deep equality: NaN equals NaN, buffers compare by bytes, -0 is not +0.
function H.same(a: any, b: any): boolean
	if type(a) == "number" and type(b) == "number" then
		if a ~= a then return b ~= b end
		return a == b and (a ~= 0 or 1 / a == 1 / b)
	end
	if typeof(a) == "buffer" and typeof(b) == "buffer" then return buffer.tostring(a) == buffer.tostring(b) end
	if type(a) ~= "table" or type(b) ~= "table" then return typeof(a) == typeof(b) and a == b end
	for k, v in a do if not H.same(v, b[k]) then return false end end
	for k in b do if a[k] == nil then return false end end
	return true
end

function H.roundTrip(Serializer, value: any): any
	return Serializer.decode(Serializer.encode(value))
end

function H.expectSame(actual: any, expected: any, what: string?)
	if not H.same(actual, expected) then
		error(string.format("%s: got %s, expected %s", what or "value", H.show(actual), H.show(expected)), 2)
	end
end

function H.show(v: any): string
	if type(v) == "table" then
		local parts = {}
		for k, x in v do
			table.insert(parts, tostring(k) .. "=" .. H.show(x))
			if #parts > 12 then table.insert(parts, "..."); break end
		end
		return "{" .. table.concat(parts, ", ") .. "}"
	end
	if typeof(v) == "buffer" then return "buffer(" .. buffer.len(v) .. ")" end
	return typeof(v) .. ":" .. tostring(v)
end

H.roblox = roblox
H.task = taskLib
return H
