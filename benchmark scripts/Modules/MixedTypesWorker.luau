--!strict
--!optimize 2
return @native function(v: unknown): number
	if typeof(v) == "NumberRange" then
		local acc = 0
		local low, span = v.Min, v.Max - v.Min
		for i = 1, 500 do
			acc += math.sin(low + span * (i/500))
		end
		return acc
	elseif typeof(v) == "Region3" then
		local acc = 0
		local size = v.Size
		local length = math.sqrt(size.X^2 + size.Y^2 + size.Z^2)
		for i = 1, 300 do
			acc += length * math.sin(i)
		end
		return acc
	elseif typeof(v) == "UDim2" then
		local acc = 0
		local x, y = v.X.Scale, v.Y.Offset
		for i = 1, 500 do
			acc += math.tan(x * i) + math.atan(y * i)
		end
		return acc
	elseif typeof(v) == "Color3" then
		local r, g, b = v.R, v.G, v.B
		for i = 1, 1000 do
			r = math.sin(r * i) 
			g = math.cos(g * i) 
			b = math.tan(b * i)
		end
		return r + g + b
	elseif typeof(v) == "Rect" then
		local acc = 0
		local width, height = v.Width, v.Height
		for i = 1, 500 do
			acc += (width * i) % 7 + (height * i) % 11
		end
		return acc
	elseif typeof(v) == "Ray" then
		local acc = 0
		local dot = v.Direction.Unit:Dot(v.Origin.Unit)
		for i = 1, 500 do
			acc += dot * math.sin(i)
		end
		return acc
	elseif typeof(v) == "ColorSequence" then
		local acc = 0
		for _, kp in v.Keypoints do
			local r, time = kp.Value.R, kp.Time
			for i = 1, 100 do
				acc += r * i + time
			end
		end
		return acc
	elseif typeof(v) == "DateTime" then
		local ts = v.UnixTimestampMillis
		for i = 1, 1000 do
			ts = (ts * 1103515245 + 12345) % 2^31
		end
		return ts
	end
	return 0
end
