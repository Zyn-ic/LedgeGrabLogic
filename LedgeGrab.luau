--!strict
local Debris = game:GetService("Debris")
local Terrain = workspace.Terrain

local Config = {
	Raycast = {
		Distance = 5,           -- Forward distance to check for walls
		Interval = 1/60,        -- Frequency of checks (60Hz)
		DebugEnabled = true,    -- Toggles visual rays for debugging
		DebugColor = Color3.fromRGB(255, 170, 0), -- Orange for search
		HitColor = Color3.fromRGB(0, 255, 100),   -- Green for valid hit
	},

	Ledge = {
		MinLedgeSizeY = 1,      -- The wall must be at least this tall to be valid
		GrabTolerance = 3.5,    -- Vertical window (studs) where a grab is valid
		WallOffset = 0.5,       -- Distance to hang from the wall Z position
	},

	Climb = {
		Duration = 0.45,        -- How long it takes to climb up fully
		ForwardVelocity = 15,   -- Horizontal force when vaulting
		UpwardVelocity = 35,    -- Vertical force when vaulting
	},

	Animations = {
		Hold = "rbxassetid://117700055045377", -- Placeholder ID for hanging anim
		Climb = "rbxassetid://125898473924521", -- Placeholder ID for vault anim
	}
}

type MovementController = {
	StateMachine: {
		CurrentState: string,
		Goto: (self: any, stateName: string) -> ()
	},
	StartJumpCooldown: (self: any) -> (),
	ResetJumpRequest: (self: any, humanoid: Humanoid?) -> ()
}

type CharacterContext = {
	controller: MovementController,
	char: Model,
	root: BasePart,
	humanoid: Humanoid,
	animator: Animator,
}

local LedgeGrab = {}
local currentContext: CharacterContext? = nil
local ledgeParams = RaycastParams.new()

local lastRaycastTime: number = 0
local previousHeadY: number? = nil

local function visualizeRay(origin: Vector3, direction: Vector3, hit: boolean)
	if not Config.Raycast.DebugEnabled then return end

	local distance = direction.Magnitude
	local rayPart = Instance.new("Part")

	rayPart.Anchored = true
	rayPart.CanCollide = false
	rayPart.CastShadow = false
	rayPart.Material = Enum.Material.Neon
	rayPart.Color = hit and Config.Raycast.HitColor or Config.Raycast.DebugColor
	rayPart.Size = Vector3.new(0.05, 0.05, distance)

	-- place the part at the midpoint, looking at the end point
	local endPos = origin + direction
	local midPoint = (origin + endPos) / 2
	rayPart.CFrame = CFrame.lookAt(midPoint, endPos)

	rayPart.Parent = Terrain
	Debris:AddItem(rayPart, 0.1)
end

--[[
	Determines if the player's vertical position and the ledge's position is valid for a grab.
	Handles cases where the player might fall *past* the ledge upwards or downwards in a single frame due to high velocity.
]]
local function checkHeightValidity(currentHeadY: number, prevHeadY: number, ledgeTopY: number): boolean
	local minValid = ledgeTopY - Config.Ledge.GrabTolerance
	local maxValid = ledgeTopY + 1 -- Allow slightly above the ledge

	-- the head currently inside the window?
	if currentHeadY >= minValid and currentHeadY <= maxValid then
		return true
	end

	-- did we pass through the window this frame?
	local passedThroughDown = (prevHeadY > maxValid and currentHeadY < minValid)
	local passedThroughUp = (prevHeadY < minValid and currentHeadY > maxValid) -- Rare, but possible

	return passedThroughDown or passedThroughUp
end

--[[
	Aligns the character to the wall surface.
	Calculates the correct position and rotation to make the character look like they are hanging.
]]
local function snapToLedge(char: Model, head: BasePart, result: RaycastResult, targetLedgeY: number)
	local root = char:FindFirstChild("HumanoidRootPart") :: BasePart?
	if not root then return end

	local hitPos = result.Position
	local currentHeadPos = head.CFrame.Position

	-- Calculate how much we need to move vertically to align head with ledge top
	local yDelta = targetLedgeY - currentHeadPos.Y

	-- Vector Math: Project the hit position onto the X/Z plane (ignore Y)
	local horizontalHitPos = Vector3.new(hitPos.X, currentHeadPos.Y, hitPos.Z)
	local horizontalDistance = (horizontalHitPos - currentHeadPos).Magnitude

	local currentRootPos = root.CFrame.Position
	local targetRootPos = currentRootPos

	-- If we are far from the wall, move closer
	if horizontalDistance > 0.1 then
		local direction = (horizontalHitPos - currentHeadPos).Unit

		-- Subtract offset so we don't clip INSIDE the wall
		local moveDistance = math.max(0, horizontalDistance - Config.Ledge.WallOffset)
		local moveVector = Vector3.new(direction.X * moveDistance, 0, direction.Z * moveDistance)

		targetRootPos = currentRootPos + moveVector
	end

	-- Apply the vertical correction
	targetRootPos = Vector3.new(targetRootPos.X, currentRootPos.Y + yDelta, targetRootPos.Z)

	-- Calculate Rotation: if you were looking at the wall from an angle when the grab was triggered
	local wallNormal = result.Normal

	-- Edge case: If normal is vertical (standing on top), assume forward direction
	if math.abs(wallNormal.Y) > 0.5 then
		wallNormal = -root.CFrame.LookVector
		wallNormal = Vector3.new(wallNormal.X, 0, wallNormal.Z).Unit
	end

	-- Construct final CFrame to lookat the wall
	root.CFrame = CFrame.lookAt(targetRootPos, targetRootPos - wallNormal)

	-- Zero out physics so we don't slide off
	root.AssemblyLinearVelocity = Vector3.zero
end

--[[
	Main update loop calls LedgeGrab.Update every frame while falling by the controller.
	Performs raycasts to detect ledges.
]]
function LedgeGrab.Update(deltaTime: number, context: CharacterContext)
	if not context then return end

	if not currentContext then
		currentContext = context
		ledgeParams.FilterDescendantsInstances = {context.char}
		ledgeParams.FilterType = Enum.RaycastFilterType.Exclude
	end

	-- State Guard: If we are already doing something else (like sliding), don't grab
	if context.controller.StateMachine.CurrentState == "Slide" then
		LedgeGrab.Reset()
		return
	end

	-- Throttling: Optimization to prevent raycasting 200+ times a second on high FPS
	lastRaycastTime += deltaTime
	if lastRaycastTime < Config.Raycast.Interval then
		return
	end
	lastRaycastTime = 0

	local head = context.char:FindFirstChild("Head") :: BasePart?
	if not head then return end

	local origin = head.CFrame.Position
	local direction = head.CFrame.LookVector * Config.Raycast.Distance

	local result = workspace:Raycast(origin, direction, ledgeParams)
	local currentHeadY = head.Position.Y

	visualizeRay(origin, direction, result ~= nil)

	-- Process Result
	if result and result.Instance then
		local part = result.Instance

		-- Ensure the part is suitable for climbing
		-- In a real game, you might check for a specific CollectionService tag here
		if part:IsA("BasePart") and part.Size.Y >= Config.Ledge.MinLedgeSizeY then

			local partTopY = part.Position.Y + (part.Size.Y / 2)

			-- Validate Height
			local isValid = checkHeightValidity(
				currentHeadY,
				previousHeadY or currentHeadY,
				partTopY
			)

			if isValid then
				visualizeRay(origin, (result.Position - origin), true) -- Debug hit

				-- you could move this into the started but i rather have it here
				snapToLedge(context.char, head, result, partTopY)

				-- Reset local state before transition
				LedgeGrab.Reset()
				context.controller.StateMachine:Goto("LedgeGrab")
				return
			end
		end
	end

	-- Track head Y for next frame's velocity check
	previousHeadY = currentHeadY
end


function LedgeGrab.Reset()
	currentContext = nil
	lastRaycastTime = 0
	previousHeadY = nil
end

--[[
	Performs the Vault/Climb action.
	Uses physics constraints (LinearVelocity) for robust movement.
]]
function LedgeGrab.ClimbUp(context: CharacterContext)
	local controller = context.controller
	local char = context.char
	local root = char:FindFirstChild("HumanoidRootPart") :: BasePart
	local humanoid = char:FindFirstChild("Humanoid") :: Humanoid
	local animator = humanoid and humanoid:FindFirstChild("Animator") :: Animator

	if not root then return end

	-- Reset Jump so we don't double-jump immediately
	if controller then
		controller:StartJumpCooldown()
	end

	-- Enable physics
	root.Anchored = false

	-- This can be done with ApplyImpulse as well but I need linearVelocity
  --for continuous force in that short duration for smoothening with animations
  local climbAttachment = Instance.new("Attachment")
	climbAttachment.Name = "ClimbAttachment"
	climbAttachment.Parent = root

	local linearVel = Instance.new("LinearVelocity")
	linearVel.Attachment0 = climbAttachment
	linearVel.RelativeTo = Enum.ActuatorRelativeTo.World
	linearVel.VelocityConstraintMode = Enum.VelocityConstraintMode.Vector

	-- Calculate Vault Vector: Forward + Up
	local vaultDir = root.CFrame.LookVector * Config.Climb.ForwardVelocity
	local upDir = Vector3.new(0, Config.Climb.UpwardVelocity, 0)

	linearVel.VectorVelocity = vaultDir + upDir
	linearVel.MaxForce = 100000
	linearVel.Parent = root

	-- Garbage Collection: Clean up physics objects automatically
	Debris:AddItem(linearVel, 0.25)
	Debris:AddItem(climbAttachment, 0.25)

	-- Animation Handling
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
		climbTrack:AdjustSpeed(climbTrack.Length / Config.Climb.Duration)
	end

	-- Finish the action
	-- Understand ledgegrab can go on infinitely so that's why you have this
	-- function you can all from outside to transition and clean up (usually when you jump while in ledge grab)
	task.delay(Config.Climb.Duration, function()
		if controller.StateMachine.CurrentState == "LedgeGrab" then
			controller.StateMachine:Goto("OtherState") -- Return to normal movement
		end
	end)
end

--[[
    CallBack for the statemachine to define the functions for the ledgeGrab state
]]
function LedgeGrab.GetCallbacks(context: CharacterContext)
	local char = context.char
	local root = char:FindFirstChild("HumanoidRootPart") :: BasePart
	local humanoid = char:FindFirstChild("Humanoid") :: Humanoid
	local animator = humanoid:FindFirstChild("Animator") :: Animator

	return {
		Enter = function(from: string): boolean
			-- We can always enter this state if the Update loop triggered it
			return true
		end,

		Started = function()
			if not root then
				root = char.PrimaryPart :: BasePart
				if not root then return end
			end

			-- This just resets the jump delay so you dont have to wait while in ledge grab to transition out
			if context.controller then
				context.controller:ResetJumpRequest(humanoid)
			end

			root.Anchored = true

			if animator then
				local holdAnim = Instance.new("Animation")
				holdAnim.AnimationId = Config.Animations.Hold
				local track = animator:LoadAnimation(holdAnim)
				track:Play()
			end
		end,

		Completed = function()
			-- Cleanup when leaving state
			if root then
				root.Anchored = false
			end
			LedgeGrab.Reset()
		end,
	}
end

return LedgeGrab
