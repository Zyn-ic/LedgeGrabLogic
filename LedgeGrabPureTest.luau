--!strict
--@author: yyumchi
--@date: 2026-07-01
--[[@description:
	Pure Luau/Lune-friendly ledge detection math test.
	No Roblox types - uses custom Vec3 library for command-line validation.
]]
-----------------------------
-- DEPENDENCIES --
-----------------------------

local EPS = 1e-6

-----------------------------
-- VARIABLES --
-----------------------------

local Vec3 = {}
Vec3.__index = Vec3

type Vec3 = typeof(setmetatable({ x = 0, y = 0, z = 0 }, Vec3))

function Vec3.new(x: number, y: number, z: number): Vec3
	return setmetatable({ x = x, y = y, z = z }, Vec3)
end

Vec3.Zero = Vec3.new(0, 0, 0)

function Vec3.__add(a: Vec3, b: Vec3): Vec3
	return Vec3.new(a.x + b.x, a.y + b.y, a.z + b.z)
end

function Vec3.__sub(a: Vec3, b: Vec3): Vec3
	return Vec3.new(a.x - b.x, a.y - b.y, a.z - b.z)
end

function Vec3.__mul(a: any, b: any): Vec3
	if type(a) == "number" then
		return Vec3.new(a * b.x, a * b.y, a * b.z)
	elseif type(b) == "number" then
		return Vec3.new(a.x * b, a.y * b, a.z * b)
	end
	error("Vec3 multiplication only supports scalar * vector or vector * scalar")
end

function Vec3.__div(a: Vec3, b: number): Vec3
	return Vec3.new(a.x / b, a.y / b, a.z / b)
end

function Vec3.__unm(a: Vec3): Vec3
	return Vec3.new(-a.x, -a.y, -a.z)
end

function Vec3.dot(self:Vec3, b: Vec3): number
	return self.x * b.x + self.y * b.y + self.z * b.z
end

function Vec3.mag(self:Vec3): number
	return math.sqrt(self:dot(self))
end

function Vec3.unit(self:Vec3): Vec3
	local m = self:mag()
	if m < EPS then
		return Vec3.new(0, 0, 0)
	end
	return self / m
end

function Vec3.flatUnit(self:Vec3): Vec3
	return Vec3.new(self.x, 0, self.z):unit()
end

function Vec3.fmt(self:Vec3): string
	return string.format("(%.3f, %.3f, %.3f)", self.x, self.y, self.z)
end

-----------------------------
-- HANDLERS --
-----------------------------

local function yawForward(degrees: number): Vec3
	local r = math.rad(degrees)
	return Vec3.new(math.sin(r), 0, -math.cos(r)):unit()
end

local function yawRight(degrees: number): Vec3
	local f = yawForward(degrees)
	return Vec3.new(-f.z, 0, f.x):unit()
end

type Box = {
	name: string,
	center: Vec3,
	size: Vec3,
}

type Hit = {
	box: Box,
	position: Vec3,
	normal: Vec3,
	distance: number,
}

local function rayAabb(origin: Vec3, dir: Vec3, box: Box): Hit?
	local half = box.size * 0.5
	local minB = box.center - half
	local maxB = box.center + half

	local tMin = -math.huge
	local tMax = math.huge
	local hitNormal = Vec3.new(0, 0, 0)

	local axes = {
		{ o = origin.x, d = dir.x, min = minB.x, max = maxB.x, nNeg = Vec3.new(-1, 0, 0), nPos = Vec3.new(1, 0, 0) },
		{ o = origin.y, d = dir.y, min = minB.y, max = maxB.y, nNeg = Vec3.new(0, -1, 0), nPos = Vec3.new(0, 1, 0) },
		{ o = origin.z, d = dir.z, min = minB.z, max = maxB.z, nNeg = Vec3.new(0, 0, -1), nPos = Vec3.new(0, 0, 1) },
	}

	for _, axis in ipairs(axes) do
		if math.abs(axis.d) < EPS then
			if axis.o < axis.min or axis.o > axis.max then
				return nil
			end
		else
			local invD = 1 / axis.d
			local t1 = (axis.min - axis.o) * invD
			local t2 = (axis.max - axis.o) * invD
			local nearNormal = axis.nNeg
			local farNormal = axis.nPos

			if t1 > t2 then
				t1, t2 = t2, t1
				nearNormal, farNormal = farNormal, nearNormal
			end

			if t1 > tMin then
				tMin = t1
				hitNormal = nearNormal
			end

			tMax = math.min(tMax, t2)
			if tMin > tMax then
				return nil
			end
		end
	end

	if tMax < 0 then
		return nil
	end

	local tHit = if tMin >= 0 then tMin else tMax
	if tHit < 0 or tHit > 1 then
		return nil
	end

	return {
		box = box,
		position = origin + dir * tHit,
		normal = hitNormal,
		distance = dir:mag() * tHit,
	}
end

local function raycast(origin: Vec3, direction: Vec3, boxes: { Box }): Hit?
	local best: Hit? = nil
	for _, box in ipairs(boxes) do
		local hit = rayAabb(origin, direction, box)
		if hit and (not best or hit.distance < best.distance) then
			best = hit
		end
	end
	return best
end

local Config = {
	RaycastDistance = 5,
	DetectorHeightFromRoot = 2.25,
	DetectorForwardOffset = 0.15,
	DetectorSideOffsets = { 0 },
	MaxWallNormalY = 0.35,
	MinTopNormalY = 0.72,
	MaxApproachAngleDegrees = 45,
	TopProbeInset = 0.35,
	TopProbeUp = 3.0,
	TopProbeDown = 6.0,
	RootSizeZ = 1.0,
	WallOffset = 0.35,
	RootToHeadY = 2.0,
	HeadBelowLedge = 0.35,
	MaxHeadBelowLedge = 3.5,
	MaxHeadAboveLedge = 0.35,
}

local function approachAngleValid(forward: Vec3, wallNormal: Vec3): (boolean, number)
	local dot = forward:dot(-wallNormal)
	local angle = math.deg(math.acos(math.clamp(dot, -1, 1)))
	return angle <= Config.MaxApproachAngleDegrees, angle
end

local function heightValid(headY: number, ledgeTopY: number): boolean
	return headY >= ledgeTopY - Config.MaxHeadBelowLedge and headY <= ledgeTopY + Config.MaxHeadAboveLedge
end

local function detectAndSnap(rootPos: Vec3, rootYawDeg: number, headY: number, boxes: { Box })
	local forward = yawForward(rootYawDeg)
	local right = yawRight(rootYawDeg)

	for _, side in ipairs(Config.DetectorSideOffsets) do
		local origin = rootPos
			+ Vec3.new(0, Config.DetectorHeightFromRoot, 0)
			+ forward * Config.DetectorForwardOffset
			+ right * side

		local wallDir = forward * Config.RaycastDistance
		local wallHit = raycast(origin, wallDir, boxes)

		print("\nDetector origin", origin:fmt(), "forward", forward:fmt())

		if not wallHit then
			print("  REJECT: no wall hit")
			continue
		end

		print("  Wall hit", wallHit.box.name, "pos", wallHit.position:fmt(), "normal", wallHit.normal:fmt())

		if math.abs(wallHit.normal.y) > Config.MaxWallNormalY then
			print("  REJECT: wall hit normal is not vertical enough")
			continue
		end

		local wallNormal = wallHit.normal:flatUnit()
		local angleOk, angle = approachAngleValid(forward, wallNormal)
		print(string.format("  Approach angle %.2f degrees <= %.2f? %s", angle, Config.MaxApproachAngleDegrees, tostring(angleOk)))
		if not angleOk then
			print("  REJECT: approach angle too wide")
			continue
		end

		local topOrigin = wallHit.position - wallNormal * Config.TopProbeInset + Vec3.new(0, Config.TopProbeUp, 0)
		local topHit = raycast(topOrigin, Vec3.new(0, -Config.TopProbeDown, 0), boxes)
		if not topHit then
			print("  REJECT: no top surface found")
			continue
		end

		print("  Top hit", topHit.box.name, "pos", topHit.position:fmt(), "normal", topHit.normal:fmt())
		if topHit.normal.y < Config.MinTopNormalY then
			print("  REJECT: top surface is not flat/upward enough")
			continue
		end

		local ledgeTopY = topHit.position.y
		if not heightValid(headY, ledgeTopY) then
			print(string.format("  REJECT: headY %.2f outside ledge top %.2f valid window", headY, ledgeTopY))
			continue
		end

		local hangDistance = Config.RootSizeZ / 2 + Config.WallOffset
		local targetXZ = Vec3.new(wallHit.position.x, 0, wallHit.position.z) + wallNormal * hangDistance
		local targetRootY = ledgeTopY - Config.HeadBelowLedge - Config.RootToHeadY
		local targetRootPos = Vec3.new(targetXZ.x, targetRootY, targetXZ.z)

		print("  ACCEPT")
		print("  Snap root to", targetRootPos:fmt(), "face direction", (-wallNormal):fmt())
		return true, targetRootPos
	end

	return false, Vec3.Zero
end

-----------------------------
-- MAIN --
-----------------------------

local boxes: { Box } = {
	-- A 2x3x2 ledge centered at y=1.5, z=-4. Top is y=3.
	{ name = "Small 2x3x2 wall", center = Vec3.new(0, 1.5, -4), size = Vec3.new(2, 3, 2) },

	-- A taller wall to compare.
	{ name = "Tall wall", center = Vec3.new(5, 3, -4), size = Vec3.new(2, 6, 2) },
}

local scenarios = {
	{ name = "straight-on small ledge", root = Vec3.new(0, 0, 0), yaw = 0, headY = 2.25 },
	{ name = "45-degree allowed", root = Vec3.new(-2.2, 0, -1.8), yaw = 45, headY = 2.25 },
	{ name = "too angled / rejected", root = Vec3.new(-3.0, 0, -3.0), yaw = 80, headY = 2.25 },
	{ name = "head high but still within configured above tolerance", root = Vec3.new(0, 0, 0), yaw = 0, headY = 3.20 },
	{ name = "head too high / rejected", root = Vec3.new(0, 0, 0), yaw = 0, headY = 3.80 },
}

print("=== Pure Luau LedgeGrab Detection/Snap Test ===")
print("This is not Roblox physics. This is a math/raycast simulation for command-line validation.")

for _, s in ipairs(scenarios) do
	print("\n--- Scenario:", s.name, "---")
	detectAndSnap(s.root, s.yaw, s.headY, boxes)
end
