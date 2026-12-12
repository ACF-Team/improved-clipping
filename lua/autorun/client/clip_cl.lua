ImprovedClipping = ImprovedClipping or {}

----------------------------------------
-- Rendering
--
-- The model is drawn whole, but hardware clip planes cut it on the GPU: every stored clip
-- is pushed as a render clip plane before the model draws, so the geometry on each plane's
-- far side is discarded by the rasterizer. 
--
-- Clips with sealing are not natively handled by Improved Clipping. It's up to the entity to handle that.
--
-- If any clip has Inside = true, the model is drawn a second time with backface culling reversed,
-- so the interior of the cut is drawn into the hole. This is purely visual and doesn't affect physics.

local Precise = {}

local POS_TOLERANCE = 1 / 32 + 0.001
local ANG_TOLERANCE = 0.01

local function GetPreciseTransform(Ent)
	local Rest = Precise[Ent:EntIndex()]
	if not Rest then return end

	local Parent = Ent:GetParent()
	local ParentIndex = IsValid(Parent) and Parent:EntIndex() or 0
	if ParentIndex ~= Rest.Parent then return end
	if ParentIndex ~= 0 and Ent:GetParentAttachment() ~= 0 then return end

	local Pos, Ang = Ent:GetLocalPos(), Ent:GetLocalAngles()

	if math.abs(Pos.x - Rest.Pos.x) > POS_TOLERANCE then return end
	if math.abs(Pos.y - Rest.Pos.y) > POS_TOLERANCE then return end
	if math.abs(Pos.z - Rest.Pos.z) > POS_TOLERANCE then return end

	if math.abs(math.AngleDifference(Ang.p, Rest.Ang.p)) > ANG_TOLERANCE then return end
	if math.abs(math.AngleDifference(Ang.y, Rest.Ang.y)) > ANG_TOLERANCE then return end
	if math.abs(math.AngleDifference(Ang.r, Rest.Ang.r)) > ANG_TOLERANCE then return end

	if ParentIndex == 0 then return Rest.Pos, Rest.Ang end

	return LocalToWorld(Rest.Pos, Rest.Ang, Parent:GetPos(), Parent:GetAngles())
end

local function RenderOverride(self)
	local State = self.ImprovedClipping
	if not State then return end

	local Pos, Angles = GetPreciseTransform(self)
	local HasPrecise = Pos ~= nil

	if HasPrecise then
		self:SetRenderOrigin(Pos)
		self:SetRenderAngles(Angles)
		self:SetupBones()
	else
		Pos, Angles = self:GetPos(), self:GetAngles()
	end

	local Was = render.EnableClipping(true)
	local Planes = 0
	local Inside = false

	for i, Clip in ipairs(State.Clips) do
		local Normal = Vector(Clip.Normal)
		Normal:Rotate(Angles)

		local Point = LocalToWorld(Clip.Normal * Clip.Distance, angle_zero, Pos, Angles)
		render.PushCustomClipPlane(Normal, Normal:Dot(Point))

		Planes = i
		if Clip.Inside then Inside = true end
	end

	self:DrawModel()

	if Inside then
		render.CullMode(MATERIAL_CULLMODE_CW)
		self:DrawModel()
		render.CullMode(MATERIAL_CULLMODE_CCW)
	end

	for _ = 1, Planes do
		render.PopCustomClipPlane()
	end

	render.EnableClipping(Was)

	if HasPrecise then
		self:SetRenderOrigin()
		self:SetRenderAngles()
	end
end

local function ExternalRenderOverride(self, Flags)
	local Pos, Angles = GetPreciseTransform(self)

	if Pos then
		self:SetRenderOrigin(Pos)
		self:SetRenderAngles(Angles)
		self:SetupBones()
	end

	local Draw = self.RenderOverridePreClipping or self.Draw
	Draw(self, Flags)

	if Pos then
		self:SetRenderOrigin()
		self:SetRenderAngles()
	end
end

-- Called by SetClips whenever the entity's clips change in any way. The server starts the
-- sync by networking the clips; this completes it by installing or removing the render
-- override. The override reads the live clip list, so changed clips need nothing rebuilt.
function ImprovedClipping.Sync(Ent)
	local Override = Ent.ImprovedClippingExternalMesh and ExternalRenderOverride or RenderOverride

	if Ent.ImprovedClipping then
		if Ent.RenderOverride ~= Override then
			Ent.RenderOverridePreClipping = Ent.RenderOverride
			Ent.RenderOverride = Override
		end
	elseif Ent.RenderOverride == Override then
		Ent.RenderOverride = Ent.RenderOverridePreClipping
		Ent.RenderOverridePreClipping = nil
	end
end

----------------------------------------
-- Receiving clips

-- Cached per entity index so clips survive clientside entity recreation
local Cache = {}

-- Index -> attempts. Clips that erase an entity's collision are refused every time, so retries
-- are capped.
local Pending = {}
local MAX_ATTEMPTS = 50

local function ApplyClips(Index)
	local Ent = Entity(Index)
	if not IsValid(Ent) then return nil end
	-- Wait for the spawn effect to end before clipping the entity
	if Ent.SpawnEffect then return false, "spawn effect still running" end

	local Clips = Cache[Index]
	if ImprovedClipping.SetClips(Ent, Clips) then return true end

	if hook.Run("ImprovedClipping_CanClip", Ent, Clips) == false then
		return false, "ImprovedClipping_CanClip refused it"
	end

	if not Ent.ImprovedClippingExternalMesh and not IsValid(Ent:GetPhysicsObject()) then
		return false, "no clientside physics object for " .. tostring(Ent:GetModel())
	end

	return false, "physics rebuild refused"
end

timer.Create("improved_clipping_pending", 0.1, 0, function()
	for Index, Attempts in pairs(Pending) do
		local Applied, Reason = ApplyClips(Index)

		if Applied ~= false then
			Pending[Index] = nil
		elseif Attempts >= MAX_ATTEMPTS then
			Pending[Index] = nil

			ErrorNoHalt(string.format(
				"Improved Clipping: gave up clipping %s after %d attempts: %s.\n",
				tostring(Entity(Index)), MAX_ATTEMPTS, Reason
			))
		else
			Pending[Index] = Attempts + 1
		end
	end
end)

net.Receive("improved_clipping", function()
	local Index = net.ReadUInt(14)
	local Count = net.ReadUInt(4)

	if Count == 0 then
		Cache[Index] = nil
		Pending[Index] = nil
		Precise[Index] = nil

		local Ent = Entity(Index)
		if IsValid(Ent) then ImprovedClipping.Reset(Ent) end

		return
	end

	local Clips = {}
	for i = 1, Count do
		Clips[i] = {
			ID = net.ReadUInt(32),
			Normal = ImprovedClipping.ReadVector(),
			Distance = net.ReadDouble(),
			Seal = net.ReadBool(),
			Inside = net.ReadBool(),
		}
	end

	Cache[Index] = Clips
	Pending[Index] = 1
end)

net.Receive("improved_clipping_transforms", function()
	for _ = 1, net.ReadUInt(12) do
		local Index = net.ReadUInt(14)

		Precise[Index] = {
			Pos = ImprovedClipping.ReadVector(),
			Ang = ImprovedClipping.ReadAngle(),
			Parent = net.ReadUInt(14),
		}
	end
end)

net.Receive("improved_clipping_notify", function()
	local NotifyType = net.ReadUInt(3)
	local Text = net.ReadString()

	notification.AddLegacy("Impr. Clip: " .. Text, NotifyType, 3)
end)

hook.Add("NetworkEntityCreated", "improved_clipping", function(Ent)
	local Index = Ent:EntIndex()
	if Cache[Index] then
		Pending[Index] = 1
	end
end)

----------------------------------------
-- Clientside physics sync
--
-- If the entity had a client side physics object (re) built, we need to sync it.
hook.Add("PhysgunPickup", "improved_clipping_physics", function(_, Ent)
	if not Ent.ImprovedClippingClientPhys then return end

	hook.Add("Think", "improved_clipping_physics", function()
		if not IsValid(Ent) then
			hook.Remove("Think", "improved_clipping_physics")
			return
		end

		local PhysObj = Ent:GetPhysicsObject()
		if IsValid(PhysObj) then
			PhysObj:SetPos(Ent:GetPos())
			PhysObj:SetAngles(Ent:GetAngles())
		end
	end)

	return false
end)

hook.Add("PhysgunDrop", "improved_clipping_physics", function(_, Ent)
	if not Ent.ImprovedClippingClientPhys then return end

	hook.Remove("Think", "improved_clipping_physics")
end)
