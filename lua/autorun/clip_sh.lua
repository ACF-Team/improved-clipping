ImprovedClipping = ImprovedClipping or {}
ImprovedClipping.ClippedEntities = ImprovedClipping.ClippedEntities or {}

-- Props render through the GPU clip-plane pipeline, so their cap is bounded by what that
-- pipeline can draw. Deferred entities (primitives and other external-mesh addons) rebuild
-- their own mesh instead, so they can afford more clips. Both caps are enforced when clips
-- are added, never at render time, so what gets clipped and what gets drawn always agree.
local MaxClips = CreateConVar("improved_clipping_max_clips", "8", bit.bor(FCVAR_ARCHIVE, FCVAR_REPLICATED), "Max clips a prop can have", 0, 12)
local MaxClipsDeferred = CreateConVar("improved_clipping_max_clips_deferred", "8", bit.bor(FCVAR_ARCHIVE, FCVAR_REPLICATED), "Max clips a deferred (external-mesh) entity can have", 0, 12)

-- Clips are stored in entity-local space on Ent.ImprovedClipping:
--   Clips = { { ID, Normal, Distance, Seal, Inside }, ... } -- geometry on the Normal side is kept
--   OriginalConvexes                                -- captured before the first clip
--   OriginalOBBCenter                               -- ditto, since rebuilding physics moves OBBCenter
--
-- Inside is purely a rendering hint (see clip_cl.lua RenderOverride): unlike Seal it never
-- touches physics or requires ImprovedClippingAllowSeal, so any entity can use it.
--
-- Ent.ImprovedClippingAllowSeal: must be set to exactly true for SetClips/AddClips to honor a
-- clip's Seal flag at all; anything else (including unset) forces Seal = false. Deferred
-- (external-mesh) entities like primitives opt in case by case, e.g. a primitive sets this
-- false while its current shape is multi-convex and can't cap a concave cross-section.

function ImprovedClipping.WriteVector(V)
	net.WriteDouble(V.x)
	net.WriteDouble(V.y)
	net.WriteDouble(V.z)
end

function ImprovedClipping.ReadVector()
	return Vector(net.ReadDouble(), net.ReadDouble(), net.ReadDouble())
end

function ImprovedClipping.WriteAngle(A)
	net.WriteDouble(A.p)
	net.WriteDouble(A.y)
	net.WriteDouble(A.r)
end

function ImprovedClipping.ReadAngle()
	return Angle(net.ReadDouble(), net.ReadDouble(), net.ReadDouble())
end

----------------------------------------
-- Plane clipping math

local function IsAbovePlane(Point, Normal, Distance)
	return Normal:Dot(Point) > Distance
end

-- Where the segment crosses the plane, and the fraction along A -> B it does so at
local function IntersectLinePlane(A, B, Normal, Distance)
	local Direction = B - A
	local Dot = Normal:Dot(Direction)

	if math.abs(Dot) < 1e-6 then return end

	local Fraction = math.Clamp((Distance - Normal:Dot(A)) / Dot, 0, 1)

	return A + Direction * Fraction, Fraction
end

local function PushTriangle(Result, A, B, C)
	local i = #Result + 1
	Result[i] = A
	Result[i + 1] = B
	Result[i + 2] = C
end

-- Clips a triangle soup (flat vertex array of Vectors, 3 per triangle) against a plane,
-- keeping the geometry on the side the normal points toward.
--
-- Leaves the cut open; capping has moved elsewhere.
local function ClipTriangles(Vertices, Normal, Distance)
	local Result = {}

	for i = 1, #Vertices - 2, 3 do
		local P1, P2, P3 = Vertices[i], Vertices[i + 1], Vertices[i + 2]

		local A1 = IsAbovePlane(P1, Normal, Distance)
		local A2 = IsAbovePlane(P2, Normal, Distance)
		local A3 = IsAbovePlane(P3, Normal, Distance)
		local AboveCount = (A1 and 1 or 0) + (A2 and 1 or 0) + (A3 and 1 or 0)

		if AboveCount == 3 then
			PushTriangle(Result, P1, P2, P3)
		elseif AboveCount == 2 then
			-- Clips to a quad, split into two triangles. PC is the vertex below the plane.
			local PA, PB, PC
			if not A1 then PA, PB, PC = P2, P3, P1
			elseif not A2 then PA, PB, PC = P3, P1, P2
			else PA, PB, PC = P1, P2, P3 end

			local PosCA = IntersectLinePlane(PC, PA, Normal, Distance)
			local PosCB = IntersectLinePlane(PC, PB, Normal, Distance)

			if PosCA and PosCB then
				PushTriangle(Result, PA, PB, PosCB)
				PushTriangle(Result, PA, PosCB, PosCA)
			end
		elseif AboveCount == 1 then
			-- Clips to a smaller triangle. PA is the vertex above the plane.
			local PA, PB, PC
			if A1 then PA, PB, PC = P1, P2, P3
			elseif A2 then PA, PB, PC = P2, P3, P1
			else PA, PB, PC = P3, P1, P2 end

			local PosAB = IntersectLinePlane(PA, PB, Normal, Distance)
			local PosAC = IntersectLinePlane(PA, PC, Normal, Distance)

			if PosAB and PosAC then
				PushTriangle(Result, PA, PosAB, PosAC)
			end
		end
	end

	return Result
end

ImprovedClipping.ClipTriangles = ClipTriangles

----------------------------------------
-- Physics rebuilding

local function GetConvexes(PhysObj)
	local Convexes = {}

	for i, Convex in ipairs(PhysObj:GetMeshConvexes()) do
		local Vertices = {}
		for j, Vertex in ipairs(Convex) do
			Vertices[j] = Vertex.pos
		end

		Convexes[i] = Vertices
	end

	return Convexes
end

local ConstraintTimers = {}

-- Rebuilding destroys constraints; recreate them a tick later, deduplicated across entities
local function QueueConstraints(Constraints)
	for _, Data in ipairs(Constraints) do
		local Type = duplicator.ConstraintType[Data.Type]

		if Type then
			local Args, Key = {}, ""
			for i, Arg in ipairs(Type.Args) do
				Args[i] = Data[Arg]
				Key = Key .. tostring(Data[Arg]) .. "\0"
			end

			if not ConstraintTimers[Key] then
				ConstraintTimers[Key] = true

				timer.Simple(0, function()
					ConstraintTimers[Key] = nil
					Type.Func(unpack(Args))
				end)
			end
		end
	end
end

local function CapturePhysData(Ent, PhysObj)
	local Data = {
		Damping = { PhysObj:GetDamping() },
		Material = PhysObj:GetMaterial(),
		Contents = PhysObj:GetContents(),
		Motion = PhysObj:IsMotionEnabled(),
	}

	if SERVER then
		Data.Constraints = constraint.GetTable(Ent)
		constraint.RemoveAll(Ent)
	end

	return Data
end

local function ApplyPhysData(PhysObj, Data)
	PhysObj:SetDamping(unpack(Data.Damping))
	PhysObj:SetMaterial(Data.Material)
	PhysObj:SetContents(Data.Contents)

	if SERVER then
		PhysObj:EnableMotion(Data.Motion)
		if Data.Motion then PhysObj:Wake() end

		QueueConstraints(Data.Constraints)
	else
		PhysObj:EnableMotion(false)
		PhysObj:Sleep()
	end
end

-- Rebuilds the physics object once from the original mesh with every stored clip applied.
-- Player, if given, is warned when the rebuild is refused.
local function RebuildPhysics(Ent, Player)
	local PhysObj = Ent:GetPhysicsObject()

	if CLIENT and not IsValid(PhysObj) then
		Ent:PhysicsInit(SOLID_VPHYSICS)
		PhysObj = Ent:GetPhysicsObject()
	end

	if not IsValid(PhysObj) then return false end

	local State = Ent.ImprovedClipping
	local Convexes = State.OriginalConvexes
	local PreviousMass = SERVER and PhysObj:GetMass() or nil

	for _, Clip in ipairs(State.Clips) do
		local Clipped = {}
		for _, Vertices in ipairs(Convexes) do
			local Result = ClipTriangles(Vertices, Clip.Normal, Clip.Distance)
			if Result[1] then
				Clipped[#Clipped + 1] = Result
			end
		end

		Convexes = Clipped
	end

	-- Refuse to clip the entire mesh away
	if not Convexes[1] then
		if SERVER then ImprovedClipping.Warn(Player, "that clip would remove the entire entity, couldn't add clip.") end
		return false
	end

	local Data = CapturePhysData(Ent, PhysObj)

	-- Unparent for the rebuild and reparent after (adapted from empirical primitive fix)
	local Parent = SERVER and Ent:GetParent() or nil
	if IsValid(Parent) then Ent:SetParent(nil) end

	-- Can crash without this
	-- https://github.com/Facepunch/garrysmod/blob/master/garrysmod/lua/entities/sent_ball.lua#L75
	Ent.ConstraintSystem = nil

	if not Ent:PhysicsInitMultiConvex(Convexes) then
		if IsValid(Parent) then Ent:SetParent(Parent) end
		if SERVER then QueueConstraints(Data.Constraints) end
		return false
	end

	Ent:SetMoveType(MOVETYPE_VPHYSICS)
	Ent:SetSolid(SOLID_VPHYSICS)
	Ent:EnableCustomCollisions(true)

	PhysObj = Ent:GetPhysicsObject()
	if not IsValid(PhysObj) then
		if IsValid(Parent) then Ent:SetParent(Parent) end
		return false
	end

	ApplyPhysData(PhysObj, Data)

	if SERVER then
		PhysObj:SetMass(PreviousMass)
	else
		Ent.ImprovedClippingClientPhys = true
	end

	if IsValid(Parent) then Ent:SetParent(Parent) end

	return true
end

ImprovedClipping.RebuildPhysics = RebuildPhysics

-- Converts a world-space plane (a direction and a point on the plane) into the
-- entity-local Normal/Distance pair Clips are stored as
function ImprovedClipping.WorldToLocalPlane(Ent, WorldNormal, WorldPoint)
	local Normal = WorldToLocal(WorldNormal, angle_zero, vector_origin, Ent:GetAngles())
	Normal:Normalize()

	local Distance = Normal:Dot(Ent:WorldToLocal(WorldPoint))

	return Normal, Distance
end

----------------------------------------
-- Public API

-- Returns how many more clips the entity can have in the current realm
function ImprovedClipping.ClipsLeft(Ent)
	if not IsValid(Ent) then return 0 end

	local Max = (Ent.ImprovedClippingExternalMesh and MaxClipsDeferred or MaxClips):GetInt()
	local State = Ent.ImprovedClipping

	return math.max(0, Max - (State and #State.Clips or 0))
end

-- Returns a copy of the entity's clips: { { ID, Normal, Distance, Seal, Inside }, ... }
function ImprovedClipping.GetClips(Ent)
	local Clips = {}
	local State = IsValid(Ent) and Ent.ImprovedClipping
	if not State then return Clips end

	for i, Clip in ipairs(State.Clips) do
		Clips[i] = {
			ID = Clip.ID,
			Normal = Vector(Clip.Normal),
			Distance = Clip.Distance,
			Seal = Clip.Seal,
			Inside = Clip.Inside,
		}
	end

	return Clips
end

-- Replaces the entity's entire clip list, rebuilding the physics object once. An empty list
-- fully resets the entity. Entities owning their own mesh skip the rebuild, so nothing can fail
-- for them and this always succeeds; for everyone else a failed rebuild reverts and returns false.
-- Player, if given, is warned/notified as problems come up.
function ImprovedClipping.SetClips(Ent, Clips, Player)
	if not IsValid(Ent) then return false end

	if hook.Run("ImprovedClipping_CanClip", Ent, Clips) == false then return false end

	local State = Ent.ImprovedClipping
	local External = Ent.ImprovedClippingExternalMesh

	if not Clips[1] then
		if not State then return true end

		State.Clips = {}
		if not External then RebuildPhysics(Ent) end

		Ent.ImprovedClipping = nil
		ImprovedClipping.ClippedEntities[Ent] = nil
		Ent:RemoveCallOnRemove("improved_clipping")

		if SERVER then
			duplicator.ClearEntityModifier(Ent, "improved_clipping")

			-- The compat copies Sync writes for other clipping addons (see clip_sv.lua)
			duplicator.ClearEntityModifier(Ent, "proper_clipping")
			duplicator.ClearEntityModifier(Ent, "clips")
		end
		ImprovedClipping.Sync(Ent)
		hook.Run("ImprovedClipping_ClipsChanged", Ent)

		return true
	end

	if not State then
		if External then
			-- Only RebuildPhysics reads the mesh, mass and volume, and it never runs for these
			State = {
				Clips = {},
				NextID = 1,
				OriginalConvexes = {},
				OriginalOBBCenter = Ent.OBBCenterOrg or Ent:OBBCenter(),
			}
		else
			local PhysObj = Ent:GetPhysicsObject()

			if CLIENT and not IsValid(PhysObj) then
				Ent:PhysicsInit(SOLID_VPHYSICS)
				PhysObj = Ent:GetPhysicsObject()
			end

			if not IsValid(PhysObj) then return false end

			State = {
				Clips = {},
				NextID = 1,
				OriginalConvexes = GetConvexes(PhysObj),
				OriginalOBBCenter = Ent.OBBCenterOrg or Ent:OBBCenter(),
			}
		end

		Ent.ImprovedClipping = State
		ImprovedClipping.ClippedEntities[Ent] = true

		Ent:CallOnRemove("improved_clipping", function(Removed)
			ImprovedClipping.ClippedEntities[Removed] = nil
			if SERVER then ImprovedClipping.SyncRemoval(Removed:EntIndex()) end
		end)
	end

	local Old = State.Clips
	State.Clips = Clips

	if not External and not RebuildPhysics(Ent, Player) then
		State.Clips = Old
		return false
	end

	local NextID = 1
	for _, Clip in ipairs(Clips) do
		NextID = math.max(NextID, Clip.ID + 1)
	end
	State.NextID = NextID

	ImprovedClipping.Sync(Ent)
	hook.Run("ImprovedClipping_ClipsChanged", Ent)

	return true
end

-- Adds clips (entity-local planes), rebuilding the physics object once. Returns the added IDs.
-- Player, if given, is warned/notified as problems come up.
function ImprovedClipping.AddClips(Ent, Normals, Distances, Seals, Insides, Player)
	local IDs = {}
	if not IsValid(Ent) then return IDs end

	local Count = math.min(#Normals, ImprovedClipping.ClipsLeft(Ent))
	if Count < 1 then
		if SERVER then ImprovedClipping.Warn(Player, "clip limit reached, couldn't add clip.") end
		return IDs
	end

	local State = Ent.ImprovedClipping
	local NextID = State and State.NextID or 1

	local Clips = {}
	if State then
		for i, Clip in ipairs(State.Clips) do
			Clips[i] = Clip
		end
	end

	for i = 1, Count do
		local Clip = {
			ID = NextID,
			Normal = Normals[i],
			Distance = Distances[i],
			Seal = Seals ~= nil and Seals[i] == true,
			Inside = Insides ~= nil and Insides[i] == true,
		}

		NextID = NextID + 1
		Clips[#Clips + 1] = Clip
		IDs[#IDs + 1] = Clip.ID
	end

	if not ImprovedClipping.SetClips(Ent, Clips, Player) then return {} end

	return IDs
end

-- Removes clips by ID, rebuilding the physics object once
function ImprovedClipping.RemoveClips(Ent, IDs)
	if not IsValid(Ent) then return false end

	local State = Ent.ImprovedClipping
	if not State then return false end

	local Remove = {}
	for _, ID in ipairs(IDs) do
		Remove[ID] = true
	end

	local Clips = {}
	for _, Clip in ipairs(State.Clips) do
		if not Remove[Clip.ID] then
			Clips[#Clips + 1] = Clip
		end
	end

	if #Clips == #State.Clips then return false end

	return ImprovedClipping.SetClips(Ent, Clips)
end

-- Removes all clips, resetting the physics mesh and properties
function ImprovedClipping.Reset(Ent)
	return ImprovedClipping.SetClips(Ent, {})
end
