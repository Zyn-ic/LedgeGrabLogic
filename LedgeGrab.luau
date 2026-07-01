--!strict
--@author: yyumchi
--@date: 2026-07-01
--[[@description:
	Robust ledge detection + wall-normal snapping for Roblox.
	Core ideas:
	1. Use a stable virtual detector based on HumanoidRootPart facing, not Head.LookVector.
	2. Forward ray finds a mostly vertical wall face.
	3. Downward probe finds the actual top surface of the ledge.
	4. Snap position is computed from wall normal, not from "move toward hit point".
	5. Optional angle limit allows 45-degree-ish grabs but rejects extreme side grabs.
	6. Grab distance/tolerance remains configurable for branches/small ledges.
]]
-----------------------------
-- SERVICES --
-----------------------------

local Debris = game:GetService("Debris")
local Terrain = workspace.Terrain

-----------------------------
-- CONSTANTS --
-----------------------------

local Config = {
	Raycast = {
		Distance = 5,
		Interval = 1 / 60,
		DebugEnabled = true,
		DebugLifetime = 0.1,
		DebugColor = Color3.fromRGB(255, 170, 0),
		HitColor = Color3.fromRGB(0, 255, 100),
		TopProbeColor = Color3.fromRGB(80, 170, 255),
		RejectColor = Color3.fromRGB(255, 60, 60),
	},

	Detector = {
		-- Stable detector origin relative to root. Tune per rig.
		-- Y ~= chest/head ledge sensor height. Keeping this root-relative avoids head sway issues.
		HeightFromRoot = 2.25,
		ForwardOffset = 0.15,

		-- Optional additional side offsets. Useful when grabbing at an angle or near shoulders.
		-- 0 only = center detector. Add +/-0.45 to allow shoulder rays.
		SideOffsets = { 0 },
		-- Example:
		-- SideOffsets = { 0, -0.45, 0.45 },
	},

	Ledge = {
		MinLedgeSizeY = 1,

		-- Keep this configurable because you want branches/small ledges and larger grab windows.
		-- This is not the old “blind” tolerance. It is used after finding a real wall + real top.
		MaxHeadBelowLedge = 3.5,
		MaxHeadAboveLedge = 0.35,

		-- Reject top-face/slope wall hits. A valid starter wall should be mostly vertical.
		MaxWallNormalY = 0.35,

		-- Top surface should be mostly upward-facing.
		MinTopNormalY = 0.72,

		-- Allows grabbing when approaching a wall from an angle.
		-- 45 means root forward may be up to 45 degrees away from directly facing the wall.
		MaxApproachAngleDegrees = 45,

		-- Distance away from wall after considering root size.
		WallOffset = 0.35,

		-- Visual/body alignment. Head center hangs this far below ledge top.
		HeadBelowLedge = 0.35,

		-- Top probe settings.
		TopProbeUp = 3.0,
		TopProbeDown = 6.0,
		TopProbeInset = 0.35,
	},

	Climb = {
		Duration = 0.45,
		ForwardVelocity = 15,
		UpwardVelocity = 35,
	},

	Animations = {
		Hold = "rbxassetid://117700055045377",
		Climb = "rbxassetid://125898473924521",
	},
}

type MovementController = {
	StateMachine: {
		CurrentState: string,
		Goto: (self: any, stateName: string) -> (),
	},
	StartJumpCooldown: (self: any) -> (),
	ResetJumpRequest: (self: any, humanoid: Humanoid?) -> (),
}

type CharacterContext = {
	controller: MovementController,
	char: Model,
	root: BasePart,
	humanoid: Humanoid,
	animator: Animator,
}

type LedgeCandidate = {
	wallResult: RaycastResult,
	topResult: RaycastResult,
	wallNormal: Vector3,
	forward: Vector3,
	ledgeTopY: number,
	targetRootCFrame: CFrame,
}

local LedgeGrab = {}
LedgeGrab.Config = Config

-----------------------------
-- VARIABLES --
-----------------------------

local currentContext: CharacterContext? = nil
local ledgeParams = RaycastParams.new()
local lastRaycastTime = 0
local previousHeadY: number? = nil

-----------------------------
-- PRIVATE FUNCTIONS --
-----------------------------

local function visualizeRay(origin: Vector3, direction: Vector3, color: Color3)
	if not Config.Raycast.DebugEnabled then
		return
	end

	local distance = direction.Magnitude
	if distance <= 0.001 then
		return
	end

	local rayPart = Instance.new("Part")
	rayPart.Anchored = true
	rayPart.CanCollide = false
	rayPart.CanQuery = false
	rayPart.CastShadow = false
	rayPart.Material = Enum.Material.Neon
	rayPart.Color = color
	rayPart.Size = Vector3.new(0.05, 0.05, distance)

	local endPos = origin + direction
	local midPoint = (origin + endPos) / 2
	rayPart.CFrame = CFrame.lookAt(midPoint, endPos)
	rayPart.Parent = Terrain
	Debris:AddItem(rayPart, Config.Raycast.DebugLifetime)
end

local function getFlatLook(root: BasePart): Vector3?
	local look = root.CFrame.LookVector
	local flatLook = Vector3.new(look.X, 0, look.Z)
	if flatLook.Magnitude < 0.001 then
		return nil
	end
	return flatLook.Unit
end

local function getDetectorOrigins(root: BasePart): { Vector3 }
	local forward = getFlatLook(root)
	if not forward then
		return {}
	end

	local right = root.CFrame.RightVector
	local flatRight = Vector3.new(right.X, 0, right.Z)
	if flatRight.Magnitude < 0.001 then
		flatRight = Vector3.new(-forward.Z, 0, forward.X)
	else
		flatRight = flatRight.Unit
	end

	local origins = {}
	for _, sideOffset in ipairs(Config.Detector.SideOffsets) do
		local origin = root.Position
			+ Vector3.new(0, Config.Detector.HeightFromRoot, 0)
			+ forward * Config.Detector.ForwardOffset
			+ flatRight * sideOffset
		table.insert(origins, origin)
	end

	--[[
	-- OPTIONAL REAL TEMP DETECTOR PART IDEA FOR DEBUGGING ONLY:
	-- Your idea was to create a block/sphere locked to the character so head sway does not matter.
	-- That idea is valid for visualization, but the real detector does not need to physically exist.
	-- If you want to see it in Studio, uncomment this block and parent it somewhere safe.
	local debugDetector = Instance.new("Part")
	debugDetector.Name = "LedgeDetector_Debug"
	debugDetector.Shape = Enum.PartType.Ball
	debugDetector.Size = Vector3.new(0.35, 0.35, 0.35)
	debugDetector.Anchored = true
	debugDetector.CanCollide = false
	debugDetector.CanQuery = false
	debugDetector.Material = Enum.Material.Neon
	debugDetector.Color = Color3.fromRGB(180, 80, 255)
	debugDetector.CFrame = CFrame.lookAt(origins[1], origins[1] + forward)
	debugDetector.Parent = Terrain
	Debris:AddItem(debugDetector, Config.Raycast.DebugLifetime)
	]]

	return origins
end

local function isApproachAngleValid(forward: Vector3, wallNormal: Vector3): boolean
	-- If directly facing the wall, forward ~= -wallNormal.
	-- dot(forward, -wallNormal) = 1 means perfect approach.
	local requiredDot = math.cos(math.rad(Config.Ledge.MaxApproachAngleDegrees))
	local dot = forward:Dot(-wallNormal)
	return dot >= requiredDot
end

local function isHeightValid(currentHeadY: number, prevHeadY: number, ledgeTopY: number): boolean
	local minY = ledgeTopY - Config.Ledge.MaxHeadBelowLedge
	local maxY = ledgeTopY + Config.Ledge.MaxHeadAboveLedge

	if currentHeadY >= minY and currentHeadY <= maxY then
		return true
	end

	-- High velocity safety: if the head crossed the valid window in one frame, still allow.
	local crossedDown = prevHeadY > maxY and currentHeadY < minY
	local crossedUp = prevHeadY < minY and currentHeadY > maxY
	return crossedDown or crossedUp
end

local function computeTargetRootCFrame(root: BasePart, head: BasePart, wallResult: RaycastResult, ledgeTopY: number): CFrame?
	local wallNormal = Vector3.new(wallResult.Normal.X, 0, wallResult.Normal.Z)
	if wallNormal.Magnitude < 0.001 then
		return nil
	end
	wallNormal = wallNormal.Unit

	local rootToHeadY = head.Position.Y - root.Position.Y
	local targetRootY = ledgeTopY - Config.Ledge.HeadBelowLedge - rootToHeadY

	local hangDistance = (root.Size.Z / 2) + Config.Ledge.WallOffset
	local wallPoint = wallResult.Position
	local targetXZ = Vector3.new(wallPoint.X, 0, wallPoint.Z) + wallNormal * hangDistance
	local targetRootPos = Vector3.new(targetXZ.X, targetRootY, targetXZ.Z)

	-- Face into the wall. Since normal points out of wall, look toward -normal.
	return CFrame.lookAt(targetRootPos, targetRootPos - wallNormal)
end

-----------------------------
-- PUBLIC FUNCTIONS --
-----------------------------

local function findLedgeCandidate(context: CharacterContext): LedgeCandidate?
	local root = context.root
	local head = context.char:FindFirstChild("Head") :: BasePart?
	if not root or not head then
		return nil
	end

	local forward = getFlatLook(root)
	if not forward then
		return nil
	end

	local origins = getDetectorOrigins(root)
	for _, origin in ipairs(origins) do
		local wallDirection = forward * Config.Raycast.Distance
		local wallResult = workspace:Raycast(origin, wallDirection, ledgeParams)
		visualizeRay(origin, wallDirection, wallResult and Config.Raycast.HitColor or Config.Raycast.DebugColor)

		if wallResult and wallResult.Instance and wallResult.Instance:IsA("BasePart") then
			local part = wallResult.Instance :: BasePart

			if part.Size.Y >= Config.Ledge.MinLedgeSizeY then
				-- Must begin from a mostly vertical face, not a top face.
				if math.abs(wallResult.Normal.Y) <= Config.Ledge.MaxWallNormalY then
					local wallNormal = Vector3.new(wallResult.Normal.X, 0, wallResult.Normal.Z).Unit

					-- Allows 45-degree approach, rejects extreme side/back approaches.
					if isApproachAngleValid(forward, wallNormal) then
						-- Top probe: move slightly into the object from the wall surface, then cast downward.
						-- wallNormal points out; -wallNormal moves inward/across the lip.
						local topProbeOrigin = wallResult.Position
							- wallNormal * Config.Ledge.TopProbeInset
							+ Vector3.new(0, Config.Ledge.TopProbeUp, 0)

						local topProbeDirection = Vector3.new(0, -Config.Ledge.TopProbeDown, 0)
						local topResult = workspace:Raycast(topProbeOrigin, topProbeDirection, ledgeParams)
						visualizeRay(topProbeOrigin, topProbeDirection, topResult and Config.Raycast.TopProbeColor or Config.Raycast.RejectColor)

						if topResult and topResult.Instance and topResult.Normal.Y >= Config.Ledge.MinTopNormalY then
							local ledgeTopY = topResult.Position.Y
							local currentHeadY = head.Position.Y
							local prevHeadY = previousHeadY or currentHeadY

							if isHeightValid(currentHeadY, prevHeadY, ledgeTopY) then
								local targetCFrame = computeTargetRootCFrame(root, head, wallResult, ledgeTopY)
								if targetCFrame then
									return {
										wallResult = wallResult,
										topResult = topResult,
										wallNormal = wallNormal,
										forward = forward,
										ledgeTopY = ledgeTopY,
										targetRootCFrame = targetCFrame,
									}
								end
							end
						end
					end
				end
			end
		end
	end

	return nil
end

local function snapToCandidate(context: CharacterContext, candidate: LedgeCandidate)
	local root = context.root
	root.CFrame = candidate.targetRootCFrame
	root.AssemblyLinearVelocity = Vector3.zero
	root.AssemblyAngularVelocity = Vector3.zero
end

function LedgeGrab.Update(deltaTime: number, context: CharacterContext)
	if not context then
		return
	end

	if not currentContext then
		currentContext = context
		ledgeParams.FilterDescendantsInstances = { context.char }
		ledgeParams.FilterType = Enum.RaycastFilterType.Exclude
	end

	if context.controller.StateMachine.CurrentState == "Slide" then
		LedgeGrab.Reset()
		return
	end

	lastRaycastTime += deltaTime
	if lastRaycastTime < Config.Raycast.Interval then
		return
	end
	lastRaycastTime = 0

	local head = context.char:FindFirstChild("Head") :: BasePart?
	if not head then
		return
	end

	local candidate = findLedgeCandidate(context)
	if candidate then
		snapToCandidate(context, candidate)
		LedgeGrab.Reset()
		context.controller.StateMachine:Goto("LedgeGrab")
		return
	end

	previousHeadY = head.Position.Y
end

function LedgeGrab.Reset()
	currentContext = nil
	lastRaycastTime = 0
	previousHeadY = nil
end

function LedgeGrab.ClimbUp(context: CharacterContext)
	local controller = context.controller
	local char = context.char
	local root = char:FindFirstChild("HumanoidRootPart") :: BasePart?
	local humanoid = char:FindFirstChild("Humanoid") :: Humanoid?
	local animator = humanoid and humanoid:FindFirstChild("Animator") :: Animator?

	if not root then
		return
	end

	if controller then
		controller:StartJumpCooldown()
	end

	root.Anchored = false

	local climbAttachment = Instance.new("Attachment")
	climbAttachment.Name = "ClimbAttachment"
	climbAttachment.Parent = root

	local linearVel = Instance.new("LinearVelocity")
	linearVel.Attachment0 = climbAttachment
	linearVel.RelativeTo = Enum.ActuatorRelativeTo.World
	linearVel.VelocityConstraintMode = Enum.VelocityConstraintMode.Vector
	linearVel.VectorVelocity = root.CFrame.LookVector * Config.Climb.ForwardVelocity + Vector3.new(0, Config.Climb.UpwardVelocity, 0)
	linearVel.MaxForce = 100000
	linearVel.Parent = root

	Debris:AddItem(linearVel, 0.25)
	Debris:AddItem(climbAttachment, 0.25)

	if animator then
		for _, track in ipairs(animator:GetPlayingAnimationTracks()) do
			if track.Animation.AnimationId == Config.Animations.Hold then
				track:Stop()
			end
		end

		local climbAnim = Instance.new("Animation")
		climbAnim.AnimationId = Config.Animations.Climb
		local climbTrack = animator:LoadAnimation(climbAnim)
		climbTrack:Play()
		if climbTrack.Length > 0 then
			climbTrack:AdjustSpeed(climbTrack.Length / Config.Climb.Duration)
		end
	end

	task.delay(Config.Climb.Duration, function()
		if controller.StateMachine.CurrentState == "LedgeGrab" then
			controller.StateMachine:Goto("OtherState")
		end
	end)
end

function LedgeGrab.GetCallbacks(context: CharacterContext)
	local char = context.char
	local root = char:FindFirstChild("HumanoidRootPart") :: BasePart?
	local humanoid = char:FindFirstChild("Humanoid") :: Humanoid?
	local animator = humanoid and humanoid:FindFirstChild("Animator") :: Animator?

	return {
		Enter = function(_from: string): boolean
			return true
		end,

		Started = function()
			if not root then
				root = char.PrimaryPart :: BasePart?
				if not root then
					return
				end
			end

			if context.controller then
				context.controller:ResetJumpRequest(humanoid)
			end

			if root then root.Anchored = true end

			if animator then
				local holdAnim = Instance.new("Animation")
				holdAnim.AnimationId = Config.Animations.Hold
				local track = animator:LoadAnimation(holdAnim)
				track:Play()
			end
		end,

		Completed = function()
			if root then
				root.Anchored = false
			end
			LedgeGrab.Reset()
		end,
	}
end

-----------------------------
-- MAIN --
-----------------------------

return LedgeGrab
