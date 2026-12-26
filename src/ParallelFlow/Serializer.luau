--!strict
--!optimize 2
local lib = {}
local TypeCodecs = require(script.Parent.TypeCodecs)

-- binary serializer for cross-actor data

local T_NUM   = 1
local T_BOOL  = 2
local T_STR   = 3
local T_V3    = 4
local T_CF    = 5
local T_ARR   = 6
local T_NIL   = 7
local T_INT   = 8
local T_MAP   = 9
local T_ANUM  = 10
local T_AV3   = 11
local T_BUF   = 12
local T_ACF   = 13
local T_SMAP  = 14
local T_CUSTOM = 15 -- a codec outside the built-in set, tagged by type name

-- Tables nested deeper than this are checked for cycles, so ordinary (shallow) data pays nothing for the check.
local CYCLE_CHECK_DEPTH = 64

-- Each encode uses its own state (buf/size/pos) so concurrent or re-entrant
-- encodes never corrupt a shared buffer. States are recycled via a small
-- free-list to keep buffer reuse (no per-call allocation on the hot path).
type EncState = { buf: buffer, size: number, pos: number, seen: {[any]: boolean?} }
local freeStates: {EncState} = {}

local function acquire(): EncState
	local st = table.remove(freeStates)
	if st then
		st.pos = 0
		return st
	end
	return { buf = buffer.create(4096), size = 4096, pos = 0, seen = {} }
end

-- Pooled states keep at most this much scratch, so one large encode doesn't pin its peak in every VM.
local MAX_POOLED_BYTES = 1024 * 1024

local function release(st: EncState)
	if #freeStates < 8 then -- cap pooled buffers
		if st.size > MAX_POOLED_BYTES then
			st.buf, st.size = buffer.create(4096), 4096
		end
		freeStates[#freeStates + 1] = st
	end
end

-- Codecs are looked up in the registry when used, so a codec registered or replaced after this module loaded
-- takes effect. Built-in types keep fixed ids (sorted by name), so every VM agrees on them whatever else it
-- registered; any other type travels with its name.
local registry = TypeCodecs._getRegistry()
local typeMap: {[string]: {id: number, name: string}} = {}
local idToCodec: {[number]: {id: number, name: string}} = {}

local function addBuiltin(name: string, id: number)
	local info = {id = id, name = name}
	typeMap[name] = info
	idToCodec[id] = info
end
addBuiltin("Vector3", T_V3)
addBuiltin("CFrame", T_CF)
local nextId = 50
for _, name in TypeCodecs._builtinNames() do
	if name == "Vector3" or name == "CFrame" then continue end
	addBuiltin(name, nextId)
	nextId += 1
end

-- make sure the encode state has enough space
local function grow(st: EncState, n: number)
	if st.pos + n > st.size then
		local new = math.max(math.floor(st.size * 1.5), st.pos + n)
		local nb = buffer.create(new)
		buffer.copy(nb, 0, st.buf, 0, st.pos)
		st.buf, st.size = nb, new
	end
end

-- Arrays (longer than 8) of only numbers, only Vector3s or only CFrames use a packed layout. Returns false,
-- having written nothing, as soon as an element of another type turns up.
@native
local function writePacked(st: EncState, v: {any}, n: number): boolean
	local first = v[1]
	local start = st.pos
	if type(first) == "number" then
		grow(st, 5 + n * 8)
		local buf, pos = st.buf, start + 5
		for i = 1, n do
			local x = v[i]
			if type(x) ~= "number" then return false end
			buffer.writef64(buf, pos, x)
			pos += 8
		end
		buffer.writeu8(buf, start, T_ANUM)
		buffer.writeu32(buf, start + 1, n)
		st.pos = pos
		return true
	end
	local kind = typeof(first)
	if kind == "Vector3" then
		grow(st, 5 + n * 12)
		local buf, pos = st.buf, start + 5
		for i = 1, n do
			local x = v[i]
			if typeof(x) ~= "Vector3" then return false end
			local vectorValue: Vector3 = x
			buffer.writef32(buf, pos, vectorValue.X)
			buffer.writef32(buf, pos + 4, vectorValue.Y)
			buffer.writef32(buf, pos + 8, vectorValue.Z)
			pos += 12
		end
		buffer.writeu8(buf, start, T_AV3)
		buffer.writeu32(buf, start + 1, n)
		st.pos = pos
		return true
	elseif kind == "CFrame" then
		grow(st, 5 + n * 48)
		local buf, pos = st.buf, start + 5
		for i = 1, n do
			local x = v[i]
			if typeof(x) ~= "CFrame" then return false end
			local px, py, pz, r00, r01, r02, r10, r11, r12, r20, r21, r22 = (x :: CFrame):GetComponents()
			buffer.writef32(buf, pos, px); buffer.writef32(buf, pos + 4, py); buffer.writef32(buf, pos + 8, pz)
			buffer.writef32(buf, pos + 12, r00); buffer.writef32(buf, pos + 16, r01); buffer.writef32(buf, pos + 20, r02)
			buffer.writef32(buf, pos + 24, r10); buffer.writef32(buf, pos + 28, r11); buffer.writef32(buf, pos + 32, r12)
			buffer.writef32(buf, pos + 36, r20); buffer.writef32(buf, pos + 40, r21); buffer.writef32(buf, pos + 44, r22)
			pos += 48
		end
		buffer.writeu8(buf, start, T_ACF)
		buffer.writeu32(buf, start + 1, n)
		st.pos = pos
		return true
	end
	return false
end

-- write any value into the encode state's buffer
local function write(st: EncState, v: any, depth: number)
	local t = type(v)

	-- Scalars check space inline and keep buf/pos in locals: they are most of the values in records.
	local pos = st.pos
	if v == nil then
		if pos + 1 > st.size then grow(st, 1) end
		buffer.writeu8(st.buf, pos, T_NIL)
		st.pos = pos + 1
	elseif t == "boolean" then
		if pos + 2 > st.size then grow(st, 2) end
		local buf = st.buf
		buffer.writeu8(buf, pos, T_BOOL)
		buffer.writeu8(buf, pos + 1, v and 1 or 0)
		st.pos = pos + 2
	elseif t == "number" then
		-- -0 takes the float path: an int32 can't carry its sign.
		if v == math.floor(v) and v >= -2147483648 and v <= 2147483647 and (v ~= 0 or 1 / v > 0) then
			if pos + 5 > st.size then grow(st, 5) end
			local buf = st.buf
			buffer.writeu8(buf, pos, T_INT)
			buffer.writei32(buf, pos + 1, v)
			st.pos = pos + 5
		else
			if pos + 9 > st.size then grow(st, 9) end
			local buf = st.buf
			buffer.writeu8(buf, pos, T_NUM)
			buffer.writef64(buf, pos + 1, v)
			st.pos = pos + 9
		end
	elseif t == "string" then
		local len = #v
		if pos + 5 + len > st.size then grow(st, 5 + len) end
		local buf = st.buf
		buffer.writeu8(buf, pos, T_STR)
		buffer.writeu32(buf, pos + 1, len)
		buffer.writestring(buf, pos + 5, v)
		st.pos = pos + 5 + len
	elseif t == "table" then
		depth += 1
		local seen: {[any]: boolean?}? = nil
		if depth > CYCLE_CHECK_DEPTH then
			seen = st.seen
			if seen[v] then error("Serializer: cannot encode a table that contains itself", 0) end
			seen[v] = true
		end
		-- Only a table whose keys are exactly 1..#v is an array; anything else keeps every key as a map.
		local n = #v
		local count = 0
		for _ in v do count += 1 end
		if count == n then
			if not (n > 8 and writePacked(st, v, n)) then
				grow(st, 5)
				buffer.writeu8(st.buf, st.pos, T_ARR)
				buffer.writeu32(st.buf, st.pos + 1, n)
				st.pos += 5
				for i = 1, n do write(st, v[i], depth) end
			end
		else
			grow(st, 5)
			buffer.writeu8(st.buf, st.pos, T_MAP)
			buffer.writeu32(st.buf, st.pos + 1, count)
			st.pos += 5
			for k, val in v do write(st, k, depth); write(st, val, depth) end
		end
		if seen then seen[v] = nil end
	elseif typeof(v) == "buffer" then
		local len = buffer.len(v)
		grow(st, 5 + len)
		buffer.writeu8(st.buf, st.pos, T_BUF)
		buffer.writeu32(st.buf, st.pos + 1, len)
		buffer.copy(st.buf, st.pos + 5, v, 0, len)
		st.pos += 5 + len
	else
		-- roblox type centralization
		local typeName = typeof(v)
		local codec = registry[typeName]
		local info = typeMap[typeName]
		if info and codec then
			local stride = codec.stride
			if stride > 0 then
				grow(st, 1 + stride)
				buffer.writeu8(st.buf, st.pos, info.id)
				codec.encode(st.buf, st.pos + 1, v)
				st.pos += 1 + stride
			else
				-- variable length: the codec says how many bytes it writes
				local size = (codec.size :: (any) -> number)(v)
				grow(st, 1 + size)
				buffer.writeu8(st.buf, st.pos, info.id)
				codec.encode(st.buf, st.pos + 1, v)
				st.pos += 1 + size
			end
		elseif codec and #typeName < 256 then
			local stride = if codec.stride > 0 then codec.stride else (codec.size :: (any) -> number)(v)
			local len = #typeName
			grow(st, 6 + len + stride)
			buffer.writeu8(st.buf, st.pos, T_CUSTOM)
			buffer.writeu8(st.buf, st.pos + 1, len)
			buffer.writestring(st.buf, st.pos + 2, typeName)
			buffer.writeu32(st.buf, st.pos + 2 + len, stride)
			codec.encode(st.buf, st.pos + 6 + len, v)
			st.pos += 6 + len + stride
		else
			warn("unsupported type: " .. typeName)
			grow(st, 1); buffer.writeu8(st.buf, st.pos, T_NIL); st.pos += 1
		end
	end
end

@native
local function readNumbers(buf: buffer, offset: number, n: number): ({number}, number)
	local res = table.create(n) :: {number}
	for i = 1, n do
		res[i] = buffer.readf64(buf, offset)
		offset += 8
	end
	return res, offset
end

-- read value from buffer
local function read(buf: buffer, offset: number): (any, number)
	local id = buffer.readu8(buf, offset)
	offset += 1

	if id == T_NIL then return nil, offset
	elseif id == T_BOOL then return buffer.readu8(buf, offset) == 1, offset + 1
	elseif id == T_INT then return buffer.readi32(buf, offset), offset + 4
	elseif id == T_NUM then return buffer.readf64(buf, offset), offset + 8
	elseif id == T_STR then
		local len = buffer.readu32(buf, offset)
		return buffer.readstring(buf, offset + 4, len), offset + 4 + len
	elseif id == T_ARR then
		local n = buffer.readu32(buf, offset); offset += 4
		local res = table.create(n)
		for i = 1, n do local v; v, offset = read(buf, offset); res[i] = v end
		return res, offset
	elseif id == T_MAP then
		local n = buffer.readu32(buf, offset); offset += 4
		local res = {}
		for i = 1, n do local k, v; k, offset = read(buf, offset); v, offset = read(buf, offset); res[k] = v end
		return res, offset
	elseif id == T_ANUM then
		local n = buffer.readu32(buf, offset); offset += 4
		return readNumbers(buf, offset, n)
	elseif id == T_BUF then
		local n = buffer.readu32(buf, offset); offset += 4
		local res = buffer.create(n); buffer.copy(res, 0, buf, offset, n)
		return res, offset + n
	elseif id == T_AV3 then
		local n = buffer.readu32(buf, offset); offset += 4
		local res = table.create(n)
		for i = 1, n do
			res[i] = Vector3.new(buffer.readf32(buf, offset), buffer.readf32(buf, offset + 4), buffer.readf32(buf, offset + 8))
			offset += 12
		end
		return res, offset
	elseif id == T_ACF then
		local n = buffer.readu32(buf, offset); offset += 4
		local res = table.create(n)
		for i = 1, n do
			res[i] = CFrame.new(
				buffer.readf32(buf, offset), buffer.readf32(buf, offset + 4), buffer.readf32(buf, offset + 8),
				buffer.readf32(buf, offset + 12), buffer.readf32(buf, offset + 16), buffer.readf32(buf, offset + 20),
				buffer.readf32(buf, offset + 24), buffer.readf32(buf, offset + 28), buffer.readf32(buf, offset + 32),
				buffer.readf32(buf, offset + 36), buffer.readf32(buf, offset + 40), buffer.readf32(buf, offset + 44)
			)
			offset += 48
		end
		return res, offset
	elseif id == T_SMAP then
		local n = buffer.readu32(buf, offset)
		local keyCount = buffer.readu8(buf, offset + 4)
		offset += 5
		local keys = table.create(keyCount)
		for i = 1, keyCount do
			local key; key, offset = read(buf, offset)
			keys[i] = key
		end
		local res = table.create(n)
		for i = 1, n do
			local item = {}
			for j = 1, keyCount do
				local val; val, offset = read(buf, offset)
				item[keys[j]] = val
			end
			res[i] = item
		end
		return res, offset
	elseif id == T_CUSTOM then
		local len = buffer.readu8(buf, offset)
		local name = buffer.readstring(buf, offset + 1, len)
		local stride = buffer.readu32(buf, offset + 1 + len)
		offset += 5 + len
		local codec = registry[name]
		if codec and (codec.stride == stride or codec.stride == 0) then
			return (codec.decode(buf, offset)), offset + stride
		end
		warn("no matching codec for " .. name .. "; register it in every VM that decodes it")
		return nil, offset + stride
	else
		-- centralized numeric ID lookup
		local info = idToCodec[id]
		local codec = info and registry[info.name]
		if codec then
			local res, used = codec.decode(buf, offset)
			local stride = codec.stride
			if stride > 0 then
				offset += stride
			elseif type(used) == "number" then
				offset += used -- variable length: decode says how much it read
			else
				error("Serializer: variable-length codec " .. info.name .. " must return the bytes it read", 0)
			end
			return res, offset
		end
	end

	warn("unknown type id: " .. id)
	return nil, offset
end

function lib.encode(v: any, startIdx: number?, endIdx: number?): buffer
	local st = acquire()
	if startIdx and endIdx and type(v) == "table" then
		local n = endIdx - startIdx + 1

		-- schema compression detection
		local first = v[startIdx]
		if type(first) == "table" and next(first) ~= nil and first[1] == nil then
			local keys = {}
			local keyCount = 0
			for k in first do
				table.insert(keys, k)
				keyCount += 1
			end

			if keyCount < 256 then
				local homogeneous = true
				for i = startIdx + 1, endIdx do
					local item = v[i]
					if type(item) ~= "table" then homogeneous = false; break end
					local count = 0
					for k in item do
						if first[k] == nil then homogeneous = false; break end
						count += 1
					end
					if count ~= keyCount then homogeneous = false; break end
				end

				if homogeneous then
					grow(st, 6)
					buffer.writeu8(st.buf, st.pos, T_SMAP)
					buffer.writeu32(st.buf, st.pos + 1, n)
					buffer.writeu8(st.buf, st.pos + 5, keyCount)
					st.pos += 6
					for _, k in keys do write(st, k, 1) end
					for i = startIdx, endIdx do
						local item = v[i]
						for _, k in keys do write(st, item[k], 1) end
					end
					local res = buffer.create(st.pos); buffer.copy(res, 0, st.buf, 0, st.pos)
					release(st)
					return res
				end
			end
		end

		grow(st, 5); buffer.writeu8(st.buf, st.pos, T_ARR); buffer.writeu32(st.buf, st.pos + 1, n); st.pos += 5
		for i = startIdx, endIdx do write(st, v[i], 1) end
	else
		write(st, v, 0)
	end
	local res = buffer.create(st.pos); buffer.copy(res, 0, st.buf, 0, st.pos)
	release(st)
	return res
end

function lib.decode(buf: buffer): any
	local v = read(buf, 0)
	return v
end

@native
function lib.packNumbers(data: {number}): buffer
	local n = #data
	local res = buffer.create(n * 8)
	for i = 1, n do buffer.writef64(res, (i-1)*8, data[i]) end
	return res
end

@native
function lib.packVector3s(data: {Vector3}): buffer
	local n = #data
	local res = buffer.create(n * 12)
	for i = 1, n do
		local v: Vector3 = data[i]
		local off = (i-1)*12
		buffer.writef32(res, off, v.X); buffer.writef32(res, off + 4, v.Y); buffer.writef32(res, off + 8, v.Z)
	end
	return res
end

function lib.estimateSize(v: any): number
	local t = type(v)
	if t == "number" then return 9
	elseif t == "boolean" then return 2
	elseif t == "string" then return 5 + #v
	elseif t == "table" then
		local s = 5; for k, val in v do s += lib.estimateSize(k) + lib.estimateSize(val) end
		return s
	elseif typeof(v) == "buffer" then return 5 + buffer.len(v)
	else
		local typeName = typeof(v)
		local codec = registry[typeName]
		if codec then
			local size = if codec.stride > 0 then codec.stride else (codec.size :: (any) -> number)(v)
			return (if typeMap[typeName] then 1 else 6 + #typeName) + size
		end
	end
	return 1
end

return lib
