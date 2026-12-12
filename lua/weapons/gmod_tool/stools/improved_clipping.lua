-- https://wiki.facepunch.com/gmod/Structures/TOOL
-- https://wiki.facepunch.com/gmod/Tool_Information_Display
TOOL.Category = "Construction"
TOOL.Name = "#tool.improved_clipping.name"
TOOL.Command = nil
TOOL.ConfigName = ""
TOOL.Information = {
	{ name = "left0", stage = 0, op = 0 },
	{ name = "left1", stage = 0, op = 1 },
	{ name = "left2", stage = 0, op = 2 },
	{ name = "right0", stage = 0 },
	{ name = "reload0", stage = 0 },
	{ name = "alt", stage = 0 },
	{ name = "shift", stage = 0 },
}

local ConVarDefaults = {
	["seal_holes"]        = "0",
	["show_inside"]       = "0",
	["add_undo"]          = "1",
	["mode"]              = "1",
	["offset"]            = "0",
	["pitch"]             = "0",
	["yaw"]               = "0",
}

for Name, Default in pairs(ConVarDefaults) do TOOL.ClientConVar[Name] = Default end

AddCSLuaFile("modules/visualizations.lua")
AddCSLuaFile("modules/profiler.lua")

local function WritePlane(Normal, Pos)
	ImprovedClipping.WriteVector(Normal)
	ImprovedClipping.WriteVector(Pos)
end

local function ReadPlane()
	return ImprovedClipping.ReadVector(), ImprovedClipping.ReadVector()
end

-- Returns the entity hit by Trace if Player has the improved clipping tool equipped and active.
local function GetClippingTarget(Player, Trace)
	if not IsValid(Player) then return end

	local Weapon = Player:GetActiveWeapon()
	if not IsValid(Weapon) or Weapon:GetClass() ~= "gmod_tool" then return end

	local Tool = Player:GetTool()
	if not Tool or Tool ~= Player:GetTool("improved_clipping") then return end

	local Entity = Trace and Trace.Entity
	if not IsValid(Entity) or Entity:IsWorld() then return end

	return Entity
end

-- Traces stop DIST_EPSILON short of whatever they hit, so a hit position sits that far off the
-- surface along the hit normal. Planes are built from the surface itself, not the backed off hit.
-- https://developer.valvesoftware.com/wiki/Team_Fortress_2/Scripting/Script_Functions/Constants
local DIST_EPSILON = 0.03125

-- Line where two planes cross, as a direction and the point nearest Plane1.Origin, or nil if parallel
local function LineOfIntersection(Plane1, Plane2)
	local Dir = Plane1.Normal:Cross(Plane2.Normal)
	local LenSqr = Dir:LengthSqr()
	if LenSqr <= 1e-10 then return nil end

	local Point = Plane1.Origin + Dir:Cross(Plane1.Normal) * Plane2.Normal:Dot(Plane2.Origin - Plane1.Origin) / LenSqr
	return Dir, Point
end

-- Shared by both realms to compute the clip plane
local function ComputeClipPlane(Tool, Trace)
	local op = Tool:GetOperation()
	local HitPos = Trace.HitPos - Trace.HitNormal * DIST_EPSILON

	if op == 0 then
		local Plane1 = { Origin = HitPos, Normal = Trace.HitNormal }
		local Plane2 = Tool.LastPlane or Plane1
		Tool.LastPlane = Plane1

		local Dir, Point = LineOfIntersection(Plane1, Plane2)
		if Dir then
			return Dir:Cross(Plane1.Normal + Plane2.Normal):GetNormalized(), Point
		end

		return Trace.HitNormal, HitPos
	elseif op == 1 then
		return Trace.HitNormal, HitPos
	elseif op == 3 then
		local Plane = { Origin = HitPos, Normal = Trace.HitNormal }
		local Queue = Tool.FourPlaneQueue or {}
		Queue[#Queue + 1] = Plane
		while #Queue > 4 do table.remove(Queue, 1) end
		Tool.FourPlaneQueue = Queue

		if #Queue == 4 then
			-- L1 from P1 and P2, L2 from P3 and P4, Plane from L1 and L2.
			local Dir1, Point1 = LineOfIntersection(Queue[1], Queue[2])
			local Dir2, Point2 = LineOfIntersection(Queue[3], Queue[4])

			if Dir1 and Dir2 then
				local AvgDir = Dir1:GetNormalized() + Dir2:GetNormalized()
				if AvgDir:LengthSqr() <= 1e-10 then AvgDir = Dir1 end

				local Normal = AvgDir:Cross(Point2 - Point1)
				if Normal:LengthSqr() > 1e-10 then
					Normal:Normalize()
					return Normal, Point1
				end
			end
		end

		return Trace.HitNormal, HitPos
	end
end

-- World-space plane for the angle-driven Pitch and Yaw mode: origin at the aimed entity, no clicks needed
local function GetAnglePlane(Tool, Entity)
	local Ang = Angle(Tool:GetClientNumber("pitch"), Tool:GetClientNumber("yaw"), 0)
	return Ang:Forward(), Entity:GetPos()
end

if CLIENT then
	language.Add("tool.improved_clipping.name", "Improved Clipping")
	language.Add("tool.improved_clipping.desc", "Applies physical clips to props, changing their visuals/geometry")

	language.Add("tool.improved_clipping.left0", "Define clipping planes. Last 2 planes used.")
	language.Add("tool.improved_clipping.left1", "Define clipping plane")
	language.Add("tool.improved_clipping.left2", "Adjust the Pitch/Yaw sliders in the tool panel to aim the plane")

	language.Add("tool.improved_clipping.right0", "Add clip to selected entity")
	language.Add("tool.improved_clipping.reload0", "Clear all clips on selected entity")
	language.Add("tool.improved_clipping.alt", "Hold Alt to invert the clipping plane (cut the other side)")
	language.Add("tool.improved_clipping.shift", "Hold Shift to preview clipped physics convexes and existing clip planes")

	local BuildPanel_Profiler = include("modules/profiler.lua")

	function TOOL.BuildCPanel(Panel)
		local SealHoles = Panel:CheckBox("Seal holes (expensive?)", "improved_clipping_seal_holes")
		SealHoles:SetTooltip("Cap surface after clip. Only works with deferred entities like primitives. Purely visual, doesn't affect physics.")
		SealHoles:SetTextColor(Color(200, 0, 0))

		local ShowInside = Panel:CheckBox("Show inside", "improved_clipping_show_inside")
		ShowInside:SetTooltip("Draws the model's interior within a clip. Does not work with deferred entities. Purely visual, doesn't affect physics.")

		local AddUndo = Panel:CheckBox("Add clips to undo list", "improved_clipping_add_undo")
		AddUndo:SetTooltip("Allow clips made with this tool to be reverted with the undo command (Z)")

		local Mode = Panel:ComboBox("Plane Mode", "improved_clipping_mode")
		Mode:SetTooltip("How the clipping plane is determined from your hits")
		Mode:SetSortItems(false) -- DComboBox alphabetizes by default, which would scramble this list
		Mode:AddChoice("Single Hitplane", 1)
		Mode:AddChoice("Dual Hitplane Intersection", 0)
		Mode:AddChoice("Pitch and Yaw", 2)
		Mode:AddChoice("4 Plane Intersection", 3)

		local Offset = Panel:NumSlider("Plane Offset", "improved_clipping_offset", -100, 100, 2)
		Offset:SetTooltip("Shifts the clipping plane along its normal by this many units")

		Panel:NumSlider("Pitch", "improved_clipping_pitch", -180, 180, 2)
		local PitchRow = Panel.Items[#Panel.Items]

		Panel:NumSlider("Yaw", "improved_clipping_yaw", -180, 180, 2)
		local YawRow = Panel.Items[#Panel.Items]

		-- Hide the row DForm wraps each item in, not just the slider, or its padding leaves a gap
		local CallbackID = "ImprovedClipping_AngleSliders" .. tostring(Panel)

		local function UpdateAngleSliders(_, _, NewMode)
			if not IsValid(PitchRow) or not IsValid(YawRow) then return timer.Simple(0, function() cvars.RemoveChangeCallback("improved_clipping_mode", CallbackID) end) end -- Not while cvars is still calling the callbacks

			local Show = tonumber(NewMode) == 2
			PitchRow:SetVisible(Show)
			YawRow:SetVisible(Show)
			Panel:InvalidateLayout()
		end

		UpdateAngleSliders(nil, nil, GetConVar("improved_clipping_mode"):GetInt())
		cvars.AddChangeCallback("improved_clipping_mode", UpdateAngleSliders, CallbackID)

		local ResetButton = Panel:Button("Reset Values")
		ResetButton:SetTooltip("Reset all of the above options to their default values")
		function ResetButton:DoClick()
			for Name, Default in pairs(ConVarDefaults) do
				RunConsoleCommand("improved_clipping_" .. Name, Default)
			end
		end

		Panel:AddPanel(BuildPanel_Profiler())

		local QuickstartLabel = vgui.Create("DLabel", Panel)
		QuickstartLabel:SetWrap(true)
		QuickstartLabel:SetAutoStretchVertical(true)
		QuickstartLabel:SetDark(true)
		QuickstartLabel:SetText(
			"Quick Start Instructions\n\n" ..
			"1. Left click twice on a prop to define a clipping plane (two hits set the plane; hold Shift to preview it).\n\n" ..
			"2. Right click the prop to apply the clip."
		)
		Panel:AddItem(QuickstartLabel)

		local HasPonder = Ponder ~= nil
		local Tutorials = Panel:Button(HasPonder and "Open Tutorials" or "Tutorials need Ponder (click to get it)")
		Tutorials:SetTooltip("Step by step tutorials on how to use this tool")

		function Tutorials:DoClick()
			if not HasPonder then return gui.OpenURL("https://steamcommunity.com/sharedfiles/filedetails/?id=3404950276") end

			if not IsValid(Ponder.UIWindow) then
				Ponder.UIWindow = vgui.Create("Ponder.UI")
			else
				Ponder.UIWindow:PonderShow()
			end

			Ponder.UIWindow:LoadAddonCategoriesIndex("improved_clipping", "tutorials")
		end
	end

	local DrawOverlay = include("modules/visualizations.lua")()

	hook.Add("PostDrawTranslucentRenderables", "ImprovedClipping_Overlay", function(bDrawingDepth, bDrawingSkybox)
		if bDrawingDepth or bDrawingSkybox then return end

		local Player = LocalPlayer()
		local Trace = Player:GetEyeTrace()
		local Entity = GetClippingTarget(Player, Trace)

		local Target = Entity

		local Shift = Player:KeyDown(IN_SPEED)

		local Tool = Player:GetTool("improved_clipping")

		local Normal, Pos
		if Tool and Tool:GetClientNumber("mode", 0) == 2 then
			if Entity then Normal, Pos = GetAnglePlane(Tool, Entity) end
		elseif Tool then
			Normal, Pos = Tool.Normal, Tool.Pos
		end

		local Invert = Player:KeyDown(IN_WALK) and -1 or 1
		local Offset = Tool and Tool:GetClientNumber("offset") * Invert or 0

		DrawOverlay(Entity, Target, Shift, Normal and Normal * Invert, Pos, Offset)
	end)
end

if SERVER then
	util.AddNetworkString("improved_clipping_plane_sp")
	util.AddNetworkString("improved_clipping_hit")
end

-- SV -> CL on single player, for the preview
net.Receive("improved_clipping_plane_sp", function()
	local Tool = LocalPlayer():GetTool("improved_clipping")
	if not Tool then return end

	Tool.Normal, Tool.Pos = ReadPlane()
end)

-- CL -> SV on multiplayer. The client only sees entities to 1/32 of a unit, so hits come in
-- entity-local and the server rebuilds the plane from its own exact transforms.
net.Receive("improved_clipping_hit", function(_, Player)
	local Entity = net.ReadEntity()
	local LocalPos = ImprovedClipping.ReadVector()
	local LocalNormal = ImprovedClipping.ReadVector()

	local Tool = Player:GetTool("improved_clipping")
	if not Tool or not IsValid(Entity) or Entity:IsWorld() then return end
	if LocalNormal:LengthSqr() < 0.25 then return end

	local HitNormal = LocalNormal:GetNormalized()
	HitNormal:Rotate(Entity:GetAngles())

	local Normal, Pos = ComputeClipPlane(Tool, { HitPos = Entity:LocalToWorld(LocalPos), HitNormal = HitNormal })
	if not Normal or not Pos then return end

	Tool.Normal, Tool.Pos = Normal, Pos
end)

function TOOL:LeftClick(Trace)
	local Entity = GetClippingTarget(self:GetOwner(), Trace)
	if not Entity then return false end

	-- Prediction runs this more than once per click, which would advance LastPlane each time
	if CLIENT and not IsFirstTimePredicted() then return true end

	-- Server has nothing to compute here in multiplayer; it waits for the client's net message instead.
	if SERVER and not game.SinglePlayer() then return true end

	if CLIENT then
		net.Start("improved_clipping_hit")
		net.WriteEntity(Entity)
		ImprovedClipping.WriteVector(Entity:WorldToLocal(Trace.HitPos))
		ImprovedClipping.WriteVector(WorldToLocal(Trace.HitNormal, angle_zero, vector_origin, Entity:GetAngles()))
		net.SendToServer()
	end

	-- Clientside this is only the preview
	local Normal, Pos = ComputeClipPlane(self, Trace)
	if not Normal or not Pos then return true end

	self.Normal = Normal
	self.Pos = Pos

	if SERVER then
		net.Start("improved_clipping_plane_sp")
		WritePlane(Normal, Pos)
		net.Send(self:GetOwner())
	end

	return true
end

function TOOL:RightClick(Trace)
	if CLIENT then return true end

	local Entity = GetClippingTarget(self:GetOwner(), Trace)
	if not Entity then return false end

	local PlaneNormal, PlanePos
	if self:GetClientNumber("mode", 0) == 2 then
		PlaneNormal, PlanePos = GetAnglePlane(self, Entity)
	else
		PlaneNormal, PlanePos = self.Normal, self.Pos
	end

	if not PlaneNormal or not PlanePos then return false end

	local Owner = self:GetOwner()
	local Invert = Owner:KeyDown(IN_WALK) and -1 or 1

	-- The preview plane in entity-local space, normal facing the kept (green) half
	local WorldNormal = PlaneNormal * -Invert
	local WorldPoint = PlanePos - PlaneNormal * self:GetClientNumber("offset")
	local Normal, Distance = ImprovedClipping.WorldToLocalPlane(Entity, WorldNormal, WorldPoint)

	-- Sealing must be explicitly opted into via ImprovedClippingAllowSeal, e.g. by a deferred
	-- (external-mesh) entity like a primitive, on a case by case basis (it may not currently
	-- support capping, such as while multi-convex). Unset for normal entities, so they never seal.
	local Seal = self:GetClientNumber("seal_holes", 0) ~= 0 and Entity.ImprovedClippingAllowSeal == true

	if SERVER and self:GetClientNumber("seal_holes", 0) ~= 0 and not Seal then
		ImprovedClipping.Notify(Owner, "this entity doesn't currently support sealing, clip added unsealed.")
	end

	local Inside = self:GetClientNumber("show_inside", 0) ~= 0
	local IDs = ImprovedClipping.AddClips(Entity, { Normal }, { Distance }, { Seal }, { Inside }, Owner)

	-- Add this clip to the undo list if valid and the option is enabled.
	if next(IDs) and self:GetClientNumber("add_undo", 1) ~= 0 then
		undo.Create("Improved Clipping")
		undo.AddFunction(function(_, UndoEntity, UndoIDs)
			if IsValid(UndoEntity) then ImprovedClipping.RemoveClips(UndoEntity, UndoIDs) end
		end, Entity, IDs)
		undo.SetPlayer(Owner)
		undo.Finish()
	end

	return true
end

function TOOL:Reload(Trace)
	if CLIENT then return true end

	local Entity = GetClippingTarget(self:GetOwner(), Trace)
	if not Entity then return false end

	ImprovedClipping.Reset(Entity)

	return true
end

function TOOL:Think()
	self:SetOperation(self:GetClientNumber("mode", 0))

	if CLIENT then return true end
end