--!strict
--!optimize 2
-- Offline spec for the parts of the library that run outside Roblox: Serializer, TypeCodecs and PFTask.
-- Pools, Actors and the Engine need Studio (see the README's testing notes).
local H = require("./harness")
local R = H.roblox
local test, expectSame = H.test, H.expectSame

local Serializer, TypeCodecs = H.fresh()
local PFTask = H.load("PFTask.luau")

-- Upstream bugs found by this spec at 542f0fb are marked here with H.known(id, why) until their fix lands.
-- All nine (S02, S08, S09, S10, S11, S18, R06, T03, F08) are fixed; see CHANGELOG.md.

-- Serializer: Luau values ------------------------------------------------------------------------------------------

test("S01", "numbers keep their exact value", function()
	for _, n in {0, 1, -1, 7, 2^31 - 1, -2^31, 2^31, -2^31 - 1, 0.5, -0.25, 1e300, -1e-300, 2^53, math.huge, -math.huge, 0/0} do
		expectSame(H.roundTrip(Serializer, n), n, tostring(n))
	end
end)

test("S02", "negative zero keeps its sign", function()
	local z = H.roundTrip(Serializer, -0)
	assert(z == 0 and 1 / z == -math.huge, "-0 decoded as +0")
end)

test("S03", "strings, including empty, binary and large ones", function()
	local binary = {}
	for i = 0, 255 do binary[i + 1] = string.char(i) end
	for _, s in {"", "a", "hello world", table.concat(binary), string.rep("xyz", 40000)} do
		expectSame(H.roundTrip(Serializer, s), s, "string of " .. #s)
	end
end)

test("S04", "booleans and nil", function()
	expectSame(H.roundTrip(Serializer, true), true)
	expectSame(H.roundTrip(Serializer, false), false)
	assert(H.roundTrip(Serializer, nil) == nil)
end)

test("S05", "buffers keep their bytes", function()
	for _, n in {0, 1, 4096, 20000} do
		local b = buffer.create(n)
		for i = 0, n - 1 do buffer.writeu8(b, i, (i * 31) % 256) end
		expectSame(H.roundTrip(Serializer, b), b, "buffer of " .. n)
	end
end)

test("S06", "arrays of every size and element type", function()
	local cases = {
		{}, {1}, {1, 2, 3}, {1, 2, 3, 4, 5, 6, 7, 8}, {1, 2, 3, 4, 5, 6, 7, 8, 9},
		{"a", "b", "c", "d", "e", "f", "g", "h", "i", "j"}, {true, false, true}, {{1}, {2, {3}}, {}},
	}
	local big = table.create(10000)
	for i = 1, 10000 do big[i] = i * 0.5 end
	table.insert(cases, big)
	for i, case in cases do expectSame(H.roundTrip(Serializer, case), case, "array case " .. i) end
end)

test("S07", "dictionaries with string, number and boolean keys", function()
	local cases = {
		{a = 1}, {a = {b = {c = "deep"}}}, {[1.5] = "x", [-3] = "y"}, {[true] = 1, [false] = 2},
		{[2] = "two", [5] = "five"}, {name = "n", list = {1, 2, 3}, nested = {x = 1}},
	}
	for i, case in cases do expectSame(H.roundTrip(Serializer, case), case, "dictionary case " .. i) end
end)

test("S08", "mixed tables keep their string keys", function()
	local t = {1, 2, 3, label = "kept", [10] = "far"}
	expectSame(H.roundTrip(Serializer, t), t, "mixed table")
end)

test("S09", "long arrays that start with a number but hold other values", function()
	local t = {1, 2, 3, 4, 5, 6, 7, 8, 9, "ten"}
	expectSame(H.roundTrip(Serializer, t), t, "numbers then a string")
end)

test("S10", "long arrays that start with a Vector3 but hold other values", function()
	local t = {}
	for i = 1, 9 do t[i] = R.Vector3.new(i, 0, 0) end
	t[10] = 5
	expectSame(H.roundTrip(Serializer, t), t, "Vector3s then a number")
end)

test("S11", "random nested values survive a round trip (2000 cases)", function()
	local seed = 12345
	local function rand(n: number)
		seed = (seed * 1103515245 + 12345) % 2147483648
		return seed % n
	end
	local function value(depth: number): any
		local kind = rand(if depth > 3 then 5 else 7)
		if kind == 0 then return rand(2) == 1
		elseif kind == 1 then return rand(2000000) - 1000000
		elseif kind == 2 then return (rand(100000) - 50000) / 64
		elseif kind == 3 then return string.rep(string.char(97 + rand(26)), rand(20))
		elseif kind == 4 then return rand(3) * 2^40 + 0.5
		elseif kind == 5 then
			local t = {}
			for i = 1, rand(12) do t[i] = value(depth + 1) end
			return t
		else
			local t = {}
			for _ = 1, rand(6) do t["k" .. rand(50)] = value(depth + 1) end
			return t
		end
	end
	for i = 1, 2000 do
		local v = value(0)
		expectSame(H.roundTrip(Serializer, v), v, "random case " .. i)
	end
end)

test("S12", "slices of an array", function()
	local t = {10, 20, 30, 40, 50}
	expectSame(Serializer.decode(Serializer.encode(t, 2, 4)), {20, 30, 40}, "slice 2..4")
	expectSame(Serializer.decode(Serializer.encode(t, 5, 5)), {50}, "slice 5..5")
end)

test("S13", "slices of same-shaped records use the record layout and round-trip", function()
	local rows = {}
	for i = 1, 20 do rows[i] = {id = i, name = "n" .. i, alive = i % 2 == 0} end
	local encoded = Serializer.encode(rows, 3, 12)
	assert(buffer.readu8(encoded, 0) == 14, "expected the record (T_SMAP) layout")
	local expected = table.move(rows, 3, 12, 1, {})
	expectSame(Serializer.decode(encoded), expected, "records 3..12")
end)

test("S14", "slices of differently shaped records fall back to an array", function()
	local rows = {{a = 1}, {a = 2, b = 3}, {c = 4}}
	expectSame(Serializer.decode(Serializer.encode(rows, 1, 3)), rows, "mixed records")
end)

test("S15", "values the serializer can't encode are reported and sent as nil", function()
	local v = Serializer.decode(Serializer.encode(function() end))
	assert(v == nil, "a function decoded to a value")
	assert(#H.warnings == 1 and string.find(H.warnings[1], "unsupported type"), "no warning for an unsupported value")
end)

test("S16", "packNumbers and packVector3s lay values out back to back", function()
	local n = Serializer.packNumbers({1.5, -2, 3})
	assert(buffer.len(n) == 24 and buffer.readf64(n, 8) == -2, "packNumbers")
	local v = Serializer.packVector3s({R.Vector3.new(1, 2, 3), R.Vector3.new(4, 5, 6)})
	assert(buffer.len(v) == 24 and buffer.readf32(v, 12) == 4 and buffer.readf32(v, 20) == 6, "packVector3s")
end)

test("S17", "estimateSize never undercounts plain values", function()
	for _, v in {1, 2^40, true, "hello", {1, 2, 3}, {a = {b = "c"}}, {1, 2, 3, 4, 5, 6, 7, 8, 9, 10}, buffer.create(64)} do
		local actual = buffer.len(Serializer.encode(v))
		assert(Serializer.estimateSize(v) >= actual, "estimate below " .. actual .. " for " .. H.show(v))
	end
end)

test("S18", "a table that contains itself is rejected with an error, not a crash", function()
	local t = {}
	t.self = t
	local ok, err = pcall(Serializer.encode, t)
	assert(not ok, "a cyclic table encoded")
	assert(not string.find(tostring(err), "stack overflow"), "cyclic table overflowed the stack: " .. tostring(err))
end)

-- Serializer: Roblox types ------------------------------------------------------------------------------------------

-- Values chosen to be exact in 32-bit floats, so equality is exact.
local roblox: {[string]: any} = {
	Vector2 = R.Vector2.new(1.5, -2.25),
	Vector2int16 = R.Vector2int16.new(-300, 32000),
	Vector3 = R.Vector3.new(1.5, -2.25, 1024),
	Vector3int16 = R.Vector3int16.new(-1, 2, 32767),
	CFrame = R.CFrame.fromMatrix(R.Vector3.new(1, 2, 3), R.Vector3.new(0, 0, -1), R.Vector3.new(0, 1, 0), R.Vector3.new(1, 0, 0)),
	Color3 = R.Color3.new(0.5, 0.25, 1),
	UDim = R.UDim.new(0.5, -12),
	UDim2 = R.UDim2.new(0.5, 10, 0.25, -5),
	Rect = R.Rect.new(1, 2, 3.5, 4.5),
	Ray = R.Ray.new(R.Vector3.new(1, 2, 3), R.Vector3.new(0, -1, 0)),
	Region3int16 = R.Region3int16.new(R.Vector3int16.new(-4, 0, 2), R.Vector3int16.new(8, 16, 32)),
	NumberRange = R.NumberRange.new(1, 2.5),
	BrickColor = R.BrickColor.new("Bright red"),
	Axes = R.Axes.new(R.Enum.Axis.X, R.Enum.Axis.Z),
	Faces = R.Faces.new(R.Enum.NormalId.Top, R.Enum.NormalId.Left, R.Enum.NormalId.Back),
	ColorSequenceKeypoint = R.ColorSequenceKeypoint.new(0.5, R.Color3.new(1, 0.5, 0)),
	NumberSequenceKeypoint = R.NumberSequenceKeypoint.new(0.5, 2, 0.25),
	ColorSequence = R.ColorSequence.new({
		R.ColorSequenceKeypoint.new(0, R.Color3.new(1, 0, 0)), R.ColorSequenceKeypoint.new(0.5, R.Color3.new(0, 1, 0)),
		R.ColorSequenceKeypoint.new(1, R.Color3.new(0, 0, 1)),
	}),
	NumberSequence = R.NumberSequence.new({
		R.NumberSequenceKeypoint.new(0, 1, 0), R.NumberSequenceKeypoint.new(0.5, 2, 0.5), R.NumberSequenceKeypoint.new(1, 3, 0),
	}),
}

test("R01", "every Roblox type Lune can build round-trips exactly", function()
	for name, v in roblox do
		local got = H.roundTrip(Serializer, v)
		assert(typeof(got) == typeof(v) and got == v, name .. ": got " .. tostring(got) .. ", expected " .. tostring(v))
	end
end)

test("R02", "Roblox types nested in tables keep their place", function()
	local t = {pos = roblox.Vector3, frames = {roblox.CFrame, roblox.CFrame}, colors = {roblox.Color3}, ui = roblox.UDim2}
	local got = H.roundTrip(Serializer, t)
	assert(got.pos == t.pos and got.frames[2] == t.frames[2] and got.colors[1] == t.colors[1] and got.ui == t.ui)
end)

test("R03", "long arrays of Vector3 and CFrame round-trip", function()
	local v, c = {}, {}
	for i = 1, 50 do
		v[i] = R.Vector3.new(i, -i, i / 4)
		c[i] = R.CFrame.new(i, 0, -i)
	end
	local gv, gc = H.roundTrip(Serializer, v), H.roundTrip(Serializer, c)
	for i = 1, 50 do assert(gv[i] == v[i] and gc[i] == c[i], "element " .. i) end
end)

test("R04", "a Region3 keeps its CFrame and Size", function()
	local r = R.Region3.new(R.Vector3.new(-2, 0, 4), R.Vector3.new(6, 8, 12))
	local got = H.roundTrip(Serializer, r)
	assert(typeof(got) == typeof(r) and got.CFrame == r.CFrame and got.Size == r.Size, "Region3 changed")
end)

test("R05", "PhysicalProperties keep their five values", function()
	local p = R.PhysicalProperties.new(0.5, 0.25, 0.75, 2, 4)
	local got = H.roundTrip(Serializer, p)
	assert(got.Density == p.Density and got.Friction == p.Friction and got.Elasticity == p.Elasticity
		and got.FrictionWeight == p.FrictionWeight and got.ElasticityWeight == p.ElasticityWeight, "PhysicalProperties changed")
end)

test("R06", "an EnumItem decodes to the same EnumItem", function()
	local e = R.Enum.Material.Grass
	local got = H.roundTrip(Serializer, e)
	assert(got == e, "got " .. H.show(got))
end)

test("R07", "a ColorSequence and NumberSequence with 20 keypoints round-trip", function()
	local c, n = {}, {}
	for i = 0, 19 do
		c[i + 1] = R.ColorSequenceKeypoint.new(i / 19, R.Color3.new(i / 32, 0.5, 1 - i / 32))
		n[i + 1] = R.NumberSequenceKeypoint.new(i / 19, i, 0)
	end
	local cs, ns = R.ColorSequence.new(c), R.NumberSequence.new(n)
	local got = H.roundTrip(Serializer, {cs, ns, "after"})
	assert(#got[1].Keypoints == 20 and #got[2].Keypoints == 20 and got[3] == "after", "sequence lengths or offsets wrong")
end)

-- Serializer: wire format of record slices and nested tables ---------------------------------------------------------

-- Single-key fixtures pin wire bytes without assuming any dictionary iteration order.
local function int(n) return string.pack("<Bi4", 8, n) end
local function str(s: string) return string.pack("<BI4", 3, #s) .. s end
local function arr(n) return string.pack("<BI4", 6, n) end
local function map(n) return string.pack("<BI4", 9, n) end
local function records(n, key) return string.pack("<BI4B", 14, n, 1) .. str(key) end

test("S19", "a record slice shares keys and tags each value independently", function()
	local rows = {"skip", {v = false}, {v = -1}, {v = 0.5}, {v = "ab"}, {}}
	local wire = records(4, "v") .. string.char(2, 0) .. int(-1) .. string.pack("<Bd", 1, 0.5) .. str("ab")
	assert(buffer.tostring(Serializer.encode(rows, 2, 5)) == wire, "record bytes changed")
	expectSame(Serializer.decode(buffer.fromstring(wire)), table.move(rows, 2, 5, 1, {}))
end)

test("S20", "nested records stay ordinary arrays of maps inside a record slice", function()
	local rows = {{kids = {{a = 1}, {a = 2}}}}
	local wire = records(1, "kids") .. arr(2) .. map(1) .. str("a") .. int(1) .. map(1) .. str("a") .. int(2)
	assert(buffer.tostring(Serializer.encode(rows, 1, 1)) == wire, "nested record bytes changed")
	expectSame(Serializer.decode(buffer.fromstring(wire)), rows)
end)

test("S21", "nested numeric arrays switch to packed doubles at nine elements", function()
	local rows = {{n = {1, 2, 3, 4, 5, 6, 7, 8}}, {n = {1, 2, 3, 4, 5, 6, 7, 8, 9}}}
	local wire = records(2, "n") .. arr(8)
	for i = 1, 8 do wire ..= int(i) end
	wire ..= string.pack("<BI4", 10, 9)
	for i = 1, 9 do wire ..= string.pack("<d", i) end
	assert(buffer.tostring(Serializer.encode(rows, 1, 2)) == wire, "numeric array bytes changed")
	expectSame(Serializer.decode(buffer.fromstring(wire)), rows)
end)

test("S22", "sparse nested tables keep their indices and decode independently", function()
	local child = {[1] = "a", [4] = "d"}
	local rows = {{v = child}, {v = child}}
	local got = Serializer.decode(Serializer.encode(rows, 1, 2))
	expectSame(got, rows)
	got[1].v[4] = "changed"
	expectSame(got[2].v, child)
end)

test("S23", "rows of 255 keys use the record layout, 256 keys fall back to an array", function()
	for _, keys in {255, 256} do
		local row = {}
		for i = 1, keys do row["k" .. i] = i end
		local encoded = Serializer.encode({row, row}, 1, 2)
		assert(buffer.readu8(encoded, 0) == (if keys == 255 then 14 else 6), keys .. " keys: wrong layout")
		expectSame(Serializer.decode(encoded), {row, row}, keys .. " keys")
	end
end)

test("S24", "scalar writes preserve the prefix when they cross the initial buffer boundary", function()
	-- The array header and string header take five bytes each. Leave one byte too few for the last value.
	for _, case in {{nil, string.char(7)}, {true, string.char(2, 1)}, {-5, int(-5)}, {0.25, string.pack("<Bd", 1, 0.25)}, {"abc", str("abc")}} do
		local fresh = H.fresh()
		local suffix = case[2] :: string
		local prefix = string.rep("x", 4096 - 10 - #suffix + 1)
		local encoded = fresh.encode({prefix, case[1]}, 1, 2)
		assert(buffer.tostring(encoded) == arr(2) .. str(prefix) .. suffix, "wrong bytes after growth")
	end
end)

test("R08", "Faces use the original bit order for all 64 combinations", function()
	local normal = R.Enum.NormalId
	local order = {normal.Top, normal.Bottom, normal.Left, normal.Right, normal.Front, normal.Back}
	local codec = TypeCodecs.get("Faces")
	local b = buffer.create(1)
	for bits = 0, 63 do
		buffer.writeu8(b, 0, bits)
		local decoded = codec.decode(b, 0)
		for i, face in order do
			local expected = bit32.btest(bits, 2 ^ (i - 1))
			assert(decoded[face.Name] == expected, "wrong " .. face.Name .. " in mask " .. bits)
		end
		codec.encode(b, 0, decoded)
		assert(buffer.readu8(b, 0) == bits)
	end
end)

-- TypeCodecs -------------------------------------------------------------------------------------------------------

test("T01", "register rejects a codec without stride, encode or decode", function()
	assert(not pcall(TypeCodecs.register, "Broken", {stride = 4, encode = function() end}))
	assert(not pcall(TypeCodecs.register, "Broken", {encode = function() end, decode = function() end}))
end)

test("T02", "get and has", function()
	assert(TypeCodecs.has("Vector3") and not TypeCodecs.has("Nope"))
	assert(TypeCodecs.get("CFrame").stride == 48)
	assert(not pcall(TypeCodecs.get, "Nope"))
end)

test("T03", "a codec registered after the serializer loaded is used by it", function()
	local S, C = H.fresh()
	-- Stand-in for a datatype without a built-in codec: overwrite one so typeof() can route to it.
	C.register("NumberRange", {
		stride = 4,
		encode = function(b, o, v) buffer.writef32(b, o, v.Min) end,
		decode = function(b, o) return R.NumberRange.new(buffer.readf32(b, o)) end,
	})
	local encoded = S.encode(R.NumberRange.new(3, 9))
	assert(buffer.len(encoded) == 5, "the new 4-byte codec was not used (" .. buffer.len(encoded) .. " bytes)")
end)

test("T04", "two VMs that load the library assign the same type ids", function()
	local A = H.fresh()
	local B = H.fresh()
	for name, v in roblox do
		assert(buffer.readu8(A.encode(v), 0) == buffer.readu8(B.encode(v), 0), "id differs for " .. name)
	end
end)

-- Font has no built-in codec, so it stands in for a user's own type.
local function fontCodec()
	return {
		stride = 2,
		encode = function(b, o, f) buffer.writeu16(b, o, f.Weight.Value) end,
		decode = function(b, o)
			return R.Font.new("rbxasset://fonts/families/SourceSansPro.json", R.Enum.FontWeight:FromValue(buffer.readu16(b, o)))
		end,
	}
end

test("T05", "a type registered after load travels by name and round-trips, also in a table", function()
	local S, C = H.fresh()
	C.register("Font", fontCodec())
	local f = R.Font.new("rbxasset://fonts/families/SourceSansPro.json", R.Enum.FontWeight.Bold)
	local got = S.decode(S.encode({f, "after"}))
	assert(typeof(got[1]) == typeof(f) and got[1].Weight == R.Enum.FontWeight.Bold and got[2] == "after", H.show(got))
end)

test("T06", "a VM without that codec decodes the value as nil, warns, and keeps reading", function()
	local A, CA = H.fresh()
	CA.register("Font", fontCodec())
	local B = H.fresh()
	local got = B.decode(A.encode({1, R.Font.new("rbxasset://fonts/families/SourceSansPro.json"), 3}))
	assert(got[1] == 1 and got[2] == nil and got[3] == 3, H.show(got))
	assert(#H.warnings == 1 and string.find(H.warnings[1], "Font"), "expected one warning naming Font")
end)

-- PFTask (Future) --------------------------------------------------------------------------------------------------

test("F01", "a new task is pending", function()
	local t = PFTask.new(1)
	assert(t.id == 1 and not t:IsCompleted() and not t:IsCancelled() and t.result == nil)
end)

test("F02", "Await yields until the result arrives, then returns it", function()
	local t, got, resumed = PFTask.new(1), nil, false
	H.task.spawn(function() got = t:Await(); resumed = true end)
	assert(not resumed, "Await returned before the result")
	t:_finish("done", true)
	H.task.wait()
	assert(resumed and got == "done" and t:IsCompleted() and t.ok == true)
end)

test("F03", "every waiter resumes with the result", function()
	local t, got = PFTask.new(1), {}
	for i = 1, 3 do H.task.spawn(function() got[i] = t:Await() end) end
	H.task.spawn(function() t:Wait(); got[4] = "waited" end)
	t:_finish(42, true)
	H.task.wait()
	expectSame(got, {42, 42, 42, "waited"})
end)

test("F04", "Await on a finished task returns at once", function()
	local t = PFTask.new(1)
	t:_finish({1, 2}, true)
	expectSame(t:Await(), {1, 2})
end)

test("F05", "Cancel wakes waiters with nil, and a late result is ignored", function()
	local t, got, resumed = PFTask.new(1), "unset", false
	H.task.spawn(function() got = t:Await(); resumed = true end)
	t:Cancel()
	H.task.wait()
	assert(resumed and got == nil and t:IsCancelled(), "waiter not released by Cancel")
	t:_finish("late", true)
	assert(not t:IsCompleted() and t.result == nil, "a late result was accepted")
end)

test("F06", "Cancel after completion changes nothing", function()
	local t = PFTask.new(1)
	t:_finish("v", true)
	t:Cancel()
	assert(t:IsCompleted() and not t:IsCancelled() and t:Await() == "v")
end)

test("F07", "OnComplete fires once, before or after the result", function()
	local before, after = {}, {}
	local t = PFTask.new(1)
	t:OnComplete(function(r, ok) table.insert(before, {r, ok}) end)
	t:_finish("x", false)
	t:OnComplete(function(r, ok) table.insert(after, {r, ok}) end)
	H.task.wait()
	expectSame(before, {{"x", false}}, "registered before")
	expectSame(after, {{"x", false}}, "registered after")
end)

test("F08", "every OnComplete callback fires", function()
	local t, fired = PFTask.new(1), 0
	t:OnComplete(function() fired += 1 end)
	t:OnComplete(function() fired += 1 end)
	t:_finish(1, true)
	H.task.wait()
	assert(fired == 2, "fired " .. fired .. " of 2 callbacks")
end)

test("F09", "OnComplete returns the task for chaining", function()
	local t = PFTask.new(1)
	assert(t:OnComplete(function() end) == t)
end)

-- Codecs for datatypes Lune doesn't have, checked through stand-ins with the same constructors and fields.
local stubs = {
	DateTime = {fromUnixTimestampMillis = function(ms) return {UnixTimestampMillis = ms} end},
	FloatCurveKey = {new = function(t, v, i) return {Time = t, Value = v, Interpolation = i, LeftTangent = 0, RightTangent = 0} end},
	RotationCurveKey = {new = function(t, cf, i) return {Time = t, Value = cf, Interpolation = i, LeftTangent = 0, RightTangent = 0} end},
	PathWaypoint = {new = function(pos, action, label) return {Position = pos, Action = action, Label = label or ""} end},
}
local _, StubCodecs = H.fresh(stubs)
local function codecRoundTrip(name, value)
	local codec = StubCodecs.get(name)
	local size = if codec.stride > 0 then codec.stride else codec.size(value)
	local b = buffer.create(size)
	codec.encode(b, 0, value)
	local got, used = codec.decode(b, 0)
	if codec.stride == 0 then assert(used == size, name .. " read " .. tostring(used) .. " of " .. size .. " bytes") end
	return got
end

test("C01", "DateTime keeps timestamps before 1970", function()
	for _, ms in {0, -1, 1733700000123, -62135596800000, 253402300799999} do
		local got = codecRoundTrip("DateTime", stubs.DateTime.fromUnixTimestampMillis(ms))
		assert(got.UnixTimestampMillis == ms, ms .. " came back as " .. tostring(got.UnixTimestampMillis))
	end
end)

test("C02", "FloatCurveKey keeps its interpolation mode and tangents", function()
	for _, mode in {R.Enum.KeyInterpolationMode.Constant, R.Enum.KeyInterpolationMode.Linear, R.Enum.KeyInterpolationMode.Cubic} do
		local key = stubs.FloatCurveKey.new(1.5, -2, mode)
		key.LeftTangent, key.RightTangent = 0.25, -0.5
		local got = codecRoundTrip("FloatCurveKey", key)
		assert(got.Interpolation == mode and got.Time == 1.5 and got.Value == -2, "mode " .. tostring(mode))
		assert(got.LeftTangent == 0.25 and got.RightTangent == -0.5, "tangents lost")
	end
end)

test("C03", "RotationCurveKey keeps its rotation (not transposed), mode and tangents", function()
	local rot = R.CFrame.Angles(0.3, 0.7, -0.2)
	local key = stubs.RotationCurveKey.new(2, rot, R.Enum.KeyInterpolationMode.Linear)
	key.LeftTangent, key.RightTangent = 1, 2
	local got = codecRoundTrip("RotationCurveKey", key)
	local a, b = {rot:GetComponents()}, {got.Value:GetComponents()}
	for i = 4, 12 do assert(math.abs(a[i] - b[i]) < 1e-6, "component " .. i .. ": " .. a[i] .. " vs " .. b[i]) end
	assert(got.Interpolation == R.Enum.KeyInterpolationMode.Linear and got.Time == 2, "mode or time lost")
	assert(got.LeftTangent == 1 and got.RightTangent == 2, "tangents lost")
end)

test("C04", "PathWaypoint keeps its Label", function()
	local wp = stubs.PathWaypoint.new(R.Vector3.new(1, 2, 3), R.Enum.PathWaypointAction.Jump, "Ladder")
	local got = codecRoundTrip("PathWaypoint", wp)
	assert(got.Label == "Ladder" and got.Action == R.Enum.PathWaypointAction.Jump and got.Position == wp.Position, H.show(got))
end)

test("C05", "a Region3 is 25 bytes and carries nothing left over from an earlier encode", function()
	Serializer.encode(string.rep("SECRET", 1000))
	local encoded = Serializer.encode(R.Region3.new(R.Vector3.new(0, 0, 0), R.Vector3.new(2, 2, 2)))
	assert(buffer.len(encoded) == 25, "Region3 took " .. buffer.len(encoded) .. " bytes")
	assert(not string.find(buffer.tostring(encoded), "SECRET"), "stale bytes from the previous encode")
end)

test("C06", "a variable-length codec without size() is refused", function()
	local _, C = H.fresh()
	assert(not pcall(C.register, "Broken", {stride = 0, encode = function() end, decode = function() end}))
end)

test("F10", "Cancel drops the callbacks it can never run", function()
	local t = PFTask.new(1)
	t:OnComplete(function() end)
	t:Cancel()
	assert(t._onComplete == nil, "a cancelled task kept its callbacks")
end)

H.finish()
