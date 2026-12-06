local windOk, WindUI = pcall(function()
	return loadstring(game:HttpGet("https://github.com/Footagesus/WindUI/releases/latest/download/main.lua"))()
end)

if not windOk or type(WindUI) ~= "table" then
	warn("[MeowAuto] WindUI failed to load: " .. tostring(WindUI))
	return
end

local G = getgenv()
local STATE = G.__MeowFishingAuto

if type(STATE) == "table" and type(STATE.cleanup) == "function" then
	pcall(STATE.cleanup)
end

STATE = {
	enabled = false,
	autoSell = false,
	autoQuest = false,
	autoQuestMain = false,
	autoQuestSide = false,
	farmArea = nil,
	questTarget = nil,
	questSource = nil,
	antiLag = false,
	jesus = false,
	walkSpeed = 8,
	walkSpeedTouched = false,
	fly = false,
	flySpeed = 80,
	noclip = false,
	no3D = false,
	antiAfk = false,
	forceMove = false,
	useOpenWater = false,
	dbg = "init",
	loopN = 0,
	casts = 0,
	hooked = 0,
	landed = 0,
	escaped = 0,
	sold = 0,
	quests = 0,
	last = ("idle" :: string),
	gateWasEnabled = nil,
	rootWasAnchored = nil,
	connections = {},
	antiLagBackup = {},
}

G.__MeowFishingAuto = STATE

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local LocalPlayer = Players.LocalPlayer

if not LocalPlayer then
	warn("[MeowAuto] No LocalPlayer.")
	return
end

local Shared = ReplicatedStorage:WaitForChild("Shared")

local function requireModule(module)
	return require(module)
end

local Items = requireModule(Shared:WaitForChild("Items"))
local PerfectCast = requireModule(Shared:WaitForChild("PerfectCast"))
local FishingFight = requireModule(Shared:WaitForChild("FishingFight"))
local FishingRemote = ReplicatedStorage:WaitForChild("FishingRemote")
local HoldRemote = ReplicatedStorage:WaitForChild("Inventory"):WaitForChild("Hold")
local CrateRemote = ReplicatedStorage:WaitForChild("CrateRemote")
local CrateConfig = requireModule(Shared:WaitForChild("CrateConfig"))
local ReelState = requireModule(LocalPlayer:WaitForChild("PlayerScripts"):WaitForChild("Client"):WaitForChild("ReelState"))

local CrateClient = nil
pcall(function()
	CrateClient = requireModule(LocalPlayer:WaitForChild("PlayerScripts"):WaitForChild("Client"):WaitForChild("CrateClient"))
end)

local FishingConfigInstance = Shared:FindFirstChild("FishingConfig")
local FishingConfig = FishingConfigInstance and requireModule(FishingConfigInstance) or nil

-- Crescent / CrescentPlan map a world position to the current named area
-- ("marsh", "creek", "ice", ...). Water parts in the map carry the same Area
-- attribute, which lets us ignore neighbouring water while fishing.
local Crescent = nil
pcall(function()
	Crescent = requireModule(Shared:WaitForChild("Crescent"))
end)
local CrescentPlan = nil
pcall(function()
	CrescentPlan = requireModule(Shared:WaitForChild("CrescentPlan"))
end)
local IceLakeContent = nil
pcall(function()
	IceLakeContent = requireModule(Shared:WaitForChild("IceLakeContent"))
end)

local HttpService = game:GetService("HttpService")

-- The autofarm no longer drives FishingClient's press()/release() closures.
-- It talks to FishingRemote directly (charge -> cast -> hook -> landed -> done),
-- which is both faster and immune to the client state machine wedging.

-- Water in this game is made of parts, not terrain. Surface parts carry a
-- "Water" attribute (marsh/bay/sea/...) or use the Water material. NextWater is
-- only set for some areas (it is nil in the marsh), so we fall back to a local
-- part scan and a downward raycast to find the actual waterline.
local function isWaterSurfacePart(part)
	if not part or not part:IsA("BasePart") then
		return false
	end
	local w = part:GetAttribute("Water")
	if type(w) == "string" then
		return w ~= "seabed" and w ~= "fall"
	end
	if part.Material == Enum.Material.Water then
		return true
	end
	-- Last resort: named water parts. Skip obvious floors under the water.
	local lower = string.lower(part.Name)
	if string.find(lower, "water", 1, true) then
		return string.find(lower, "floor", 1, true) == nil
	end
	return false
end

local function currentArea(pos)
	if Crescent and type(Crescent.areaAt) == "function" then
		local ok, area = pcall(Crescent.areaAt, pos)
		if ok and type(area) == "string" and area ~= "" then
			return area
		end
	end
	if IceLakeContent and type(IceLakeContent.at) == "function" then
		local okOn, isOn = pcall(function()
			return type(IceLakeContent.on) ~= "function" or IceLakeContent.on() == true
		end)
		if okOn and isOn then
			local okIce, inIce = pcall(IceLakeContent.at, pos)
			if okIce and inIce == true then
				return IceLakeContent.AREA or "ice"
			end
		end
	end
	if CrescentPlan and type(CrescentPlan.areaAt) == "function" then
		local ok, area = pcall(CrescentPlan.areaAt, pos)
		if ok and type(area) == "string" and area ~= "" then
			return area
		end
	end
	local stamp = LocalPlayer:GetAttribute("StampCard")
	if type(stamp) == "string" then
		local ok, parsed = pcall(function()
			return HttpService:JSONDecode(stamp)
		end)
		if ok and type(parsed) == "table" and type(parsed.here) == "string" then
			return parsed.here
		end
	end
	return nil
end

local function partArea(part)
	local a = part:GetAttribute("Area")
	if type(a) == "string" then
		return a
	end
	local parent = part.Parent
	if parent then
		a = parent:GetAttribute("Area")
		if type(a) == "string" then
			return a
		end
	end
	return nil
end

-- Deterministic version of the game's own EventLook waterPoints(): collect the
-- water parts in the current area, clamp the player into each footprint, then
-- raycast down onto the real waterline. This is what makes the marsh work even
-- though NextWater is not set there.
local function findWaterSurface()
	local c = LocalPlayer.Character
	local hrp = c and c:FindFirstChild("HumanoidRootPart")
	if not hrp then
		return nil, nil
	end
	local origin = hrp.Position
	local area = currentArea(origin)

	local params = OverlapParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = { c }
	local parts = workspace:GetPartBoundsInRadius(origin, 200, params)

	local function collect(areaFilter)
		local list = {}
		local maxTop = -math.huge
		for _, p in ipairs(parts) do
			if p.CanQuery and isWaterSurfacePart(p) then
				if areaFilter == nil or partArea(p) == areaFilter then
					local cf = p.CFrame
					local half = p.Size / 2
					local ey = math.abs(cf.RightVector.Y) * half.X
						+ math.abs(cf.UpVector.Y) * half.Y
						+ math.abs(cf.LookVector.Y) * half.Z
					local top = cf.Position.Y + ey
					-- Distance from the player to the part footprint, in object space.
					local localPos = cf:PointToObjectSpace(origin)
					local nx = math.clamp(localPos.X, -half.X, half.X)
					local nz = math.clamp(localPos.Z, -half.Z, half.Z)
					local d = math.sqrt((localPos.X - nx) ^ 2 + (localPos.Z - nz) ^ 2)
					list[#list + 1] = {
						part = p,
						cf = cf,
						half = half,
						d = d,
						nx = nx,
						nz = nz,
						top = top,
					}
					if top > maxTop then
						maxTop = top
					end
				end
			end
		end
		table.sort(list, function(a, b)
			return a.d < b.d
		end)
		return list, maxTop
	end

	local candidates, maxTop = collect(area)
	if #candidates == 0 then
		candidates, maxTop = collect(nil)
	end
	if #candidates == 0 then
		return nil, nil
	end

	local ray = RaycastParams.new()
	ray.FilterType = Enum.RaycastFilterType.Exclude
	ray.FilterDescendantsInstances = { c }
	ray.IgnoreWater = false

	-- Reference waterline directly under the player, used to reject a nearby
	-- but much lower part (for example the bay next to the marsh).
	local refHit = workspace:Raycast(origin + Vector3.new(0, 4, 0), Vector3.new(0, -40, 0), ray)
	local refY = nil
	if refHit and isWaterSurfacePart(refHit.Instance) then
		refY = refHit.Position.Y
	end

	local rayLen = maxTop + 160 - (origin.Y - 80)
	local bestPos, bestPart, bestScore = nil, nil, math.huge
	local seen = {}

	local function testPoint(x, z)
		if not x or not z or x ~= x or z ~= z then
			return
		end
		local key = math.floor(x * 0.5) .. ":" .. math.floor(z * 0.5)
		if seen[key] then
			return
		end
		seen[key] = true
		local rp = RaycastParams.new()
		rp.FilterType = ray.FilterType
		rp.FilterDescendantsInstances = { unpack(ray.FilterDescendantsInstances) }
		rp.IgnoreWater = ray.IgnoreWater
		local startY = maxTop + 60
		local hit = nil
		for _ = 1, 8 do
			local h = workspace:Raycast(
				Vector3.new(x, startY, z),
				Vector3.new(0, -(startY - (origin.Y - 80)), 0),
				rp
			)
			if not h then
				hit = nil
				break
			end
			if isWaterSurfacePart(h.Instance) then
				hit = h
				break
			end
			-- Hit a roof/ledge above the water; skip it and keep raycasting down.
			local ex = rp.FilterDescendantsInstances
			ex[#ex + 1] = h.Instance
			rp.FilterDescendantsInstances = ex
			startY = h.Position.Y - 0.5
		end
		if not hit or hit.Normal.Y < 0.9 or not isWaterSurfacePart(hit.Instance) then
			return
		end
		if refY ~= nil and math.abs(hit.Position.Y - refY) > 4 then
			return
		end
		local flat = (Vector3.new(hit.Position.X, 0, hit.Position.Z) - Vector3.new(origin.X, 0, origin.Z)).Magnitude
		local score = flat + math.abs(hit.Position.Y - (refY or origin.Y)) * 3
		if score < bestScore then
			bestScore = score
			bestPos = hit.Position
			bestPart = hit.Instance
		end
	end

	local limit = math.min(#candidates, 24)
	for i = 1, limit do
		local cand = candidates[i]
		local cf, half = cand.cf, cand.half
		local cx = cf.Position
		-- Nearest point, then a few points pulled toward the part centre so a
		-- stall or rock covering the edge does not hide the water behind it.
		local blends = { 0, 0.3, 0.65 }
		for _, b in ipairs(blends) do
			local ox = cand.nx * (1 - b)
			local oz = cand.nz * (1 - b)
			local w = cf * Vector3.new(ox, half.Y, oz)
			testPoint(w.X, w.Z)
		end
		-- Also probe the part centre (parts are large; centres can be far).
		testPoint(cx.X, cx.Z)
		-- And a small fan around the nearest point.
		local base = cf * Vector3.new(cand.nx, half.Y, cand.nz)
		for _, off in ipairs({
			Vector3.new(3, 0, 0),
			Vector3.new(-3, 0, 0),
			Vector3.new(0, 0, 3),
			Vector3.new(0, 0, -3),
		}) do
			testPoint(base.X + off.X, base.Z + off.Z)
		end
		if bestPos and bestScore < 10 then
			break
		end
	end

	if bestPos then
		return bestPos, bestPart
	end
	return nil, nil
end

-- Finds water the game will actually accept a cast into: within cast reach,
-- not hidden under a bridge/boardwalk, and with a clear line from the player.
-- This is the piece that makes the marsh bridge bank behave like every other
-- area instead of rejecting every cast and then warping the player.
local function findCastableWater(kind, radii)
	local c = LocalPlayer.Character
	local hrp = c and c:FindFirstChild("HumanoidRootPart")
	if not hrp then
		return nil
	end
	local wantKind = type(kind) == "string" and string.lower(kind) or nil
	local origin = hrp.Position
	local ray = RaycastParams.new()
	ray.FilterType = Enum.RaycastFilterType.Exclude
	ray.FilterDescendantsInstances = { c }
	ray.IgnoreWater = false

	local function openWaterAt(x, z)
		local h = workspace:Raycast(
			Vector3.new(x, origin.Y + 8, z),
			Vector3.new(0, -50, 0),
			ray
		)
		if not (h and isWaterSurfacePart(h.Instance) and h.Normal.Y > 0.9) then
			return nil
		end
		-- A quest can ask for a specific water ("bay", "lagoon", ...). Water
		-- parts carry that name in their Water attribute; CrescentPlan spots do
		-- not always line up with it, and their area fallback can point at a
		-- completely different lake (that is why bay quests fished the lagoon).
		if wantKind then
			local w = h.Instance:GetAttribute("Water")
			local matches = (type(w) == "string" and string.lower(w) == wantKind)
				or string.find(string.lower(h.Instance.Name), "water_" .. wantKind, 1, true) ~= nil
			if not matches then
				return nil
			end
		end
		local pt = h.Position
		-- Water directly under a bridge/dock/boardwalk is not castable: the
		-- lure hits the deck. Look up from the waterline so fully transparent
		-- but solid decks are caught too.
		local up = RaycastParams.new()
		up.FilterType = Enum.RaycastFilterType.Exclude
		up.FilterDescendantsInstances = { c }
		up.IgnoreWater = true
		local over = workspace:Raycast(
			Vector3.new(x, pt.Y + 0.05, z),
			Vector3.new(0, 8, 0),
			up
		)
		if over and over.Instance.CanCollide then
			return nil
		end
		-- Clear line from the chest to the water surface.
		local from = origin + Vector3.new(0, 1.5, 0)
		local to = Vector3.new(pt.X, pt.Y + 0.25, pt.Z)
		local dir = to - from
		local los = workspace:Raycast(from, dir, ray)
		if los and not isWaterSurfacePart(los.Instance) then
			if (los.Position - from).Magnitude < dir.Magnitude - 0.5 then
				return nil
			end
		end
		return pt
	end

	local best, bestScore = nil, math.huge
	for _, radius in ipairs(radii or { 6, 8, 10, 12, 14 }) do
		for i = 0, 23 do
			local ang = i * (math.pi / 12)
			local pt = openWaterAt(
				origin.X + math.cos(ang) * radius,
				origin.Z + math.sin(ang) * radius
			)
			if pt and radius < bestScore then
				bestScore = radius
				best = pt
			end
		end
		if best then
			break
		end
	end
	return best
end

local function spotPoint(spot)
	local at = type(spot) == "table" and spot.at or nil
	if typeof(at) == "CFrame" then
		return at.Position
	end
	if typeof(at) == "Vector3" then
		return at
	end
	return nil
end

local function waterSpotFor(waterId, area)
	if not CrescentPlan or type(CrescentPlan.spots) ~= "table" then
		return nil
	end
	local want = waterId
	-- Cave quests often say "crystal lake"; the actual water name is "cave".
	if area == "cave" and (want == "lake" or want == "crystal_lake" or want == "crystal lake") then
		want = "cave"
	end
	for _, spot in ipairs(CrescentPlan.spots) do
		if type(spot) == "table" and spot.water == want then
			local pos = spotPoint(spot)
			if pos and (area == nil or spot.area == area) then
				return pos
			end
		end
	end
	-- Fallback: any named spot in the same area.
	if type(area) == "string" and area ~= "" then
		for _, spot in ipairs(CrescentPlan.spots) do
			if type(spot) == "table" and spot.area == area then
				local pos = spotPoint(spot)
				if pos then
					return pos
				end
			end
		end
	end
	return nil
end

-- FishingClient's live onServer closure carries the client fight state
-- (state, fight object, tension, mouse-held, progress, fray, stand, fight clock,
-- presses table, canLose right before ReelState).
-- Upvalue indices shifted in updates (e.g. canLose moved from 29 to 30), so we
-- locate canLose dynamically relative to ReelState rather than hardcoding 29.
local function isFishingClientServerFn(fn, ups)
	if type(fn) ~= "function" or type(ups) ~= "table" or #ups < 30 then
		return false
	end
	local okInfo, info = pcall(debug.getinfo, fn)
	if okInfo and type(info) == "table" and type(info.short_src) == "string" then
		if string.find(info.short_src, "FishingClient", 1, true) then
			return true
		end
	end
	for _, v in ipairs(ups) do
		if v == FishingFight then
			return true
		end
	end
	return type(ups[14]) == "table"
end

local function liveServerClosure()
	local ok, connections = pcall(getconnections, FishingRemote.OnClientEvent)
	if ok and type(connections) == "table" then
		for _, connection in ipairs(connections) do
			if connection.Enabled and type(connection.Function) == "function" then
				local okUps, ups = pcall(debug.getupvalues, connection.Function)
				if okUps and isFishingClientServerFn(connection.Function, ups) then
					return connection.Function, ups
				end
			end
		end
	end

	for _, fn in ipairs(filtergc("function", { Name = "onServer" }, false) or {}) do
		local okUps, ups = pcall(debug.getupvalues, fn)
		if okUps and isFishingClientServerFn(fn, ups) and #ups >= 40 then
			return fn, ups
		end
	end

	return nil, nil
end

local function disableClientCanLose(serverFn, ups)
	if not serverFn then
		return false
	end
	if type(ups) ~= "table" then
		local okUps, fetched = pcall(debug.getupvalues, serverFn)
		if not okUps or type(fetched) ~= "table" then
			return false
		end
		ups = fetched
	end

	-- Locate ReelState in onServer's upvalues; canLose (u154) is immediately before it.
	for i = 2, #ups do
		local v = ups[i]
		if v == ReelState or (type(v) == "table" and rawget(v, "phase") ~= nil and rawget(v, "canLose") ~= nil) then
			if type(ups[i - 1]) == "boolean" then
				if ups[i - 1] == true then
					pcall(debug.setupvalue, serverFn, i - 1, false)
				end
				pcall(function()
					v.canLose = false
				end)
				return true
			end
		end
	end

	-- Fallback indices if ReelState lookup did not match.
	for _, idx in ipairs({ 30, 29 }) do
		local okUp, val = pcall(debug.getupvalue, serverFn, idx)
		if okUp and type(val) == "boolean" then
			if val == true then
				pcall(debug.setupvalue, serverFn, idx, false)
			end
			return true
		end
	end
	return false
end

local StatusParagraph = nil
local StatsParagraph = nil
local MainToggle = nil
local SellToggle = nil
local QuestToggle = nil
local QuestMainToggle = nil
local QuestSideToggle = nil
local AntiLagToggle = nil
local JesusToggle = nil
local WalkSpeedSlider = nil
local FlyToggle = nil
local FlySpeedSlider = nil
local NoclipToggle = nil
local Disable3DToggle = nil

-- TalkUI / CatchCard are the same module instances FishingClient requires,
-- so their controls work without touching the client's closures at all.
local TalkUIMod = nil
pcall(function()
	TalkUIMod = require(LocalPlayer.PlayerScripts.Client:WaitForChild("TalkUI"))
end)
local CatchCardMod = nil
pcall(function()
	CatchCardMod = require(LocalPlayer.PlayerScripts.Client:WaitForChild("CatchCard"))
end)

local function character()
	return LocalPlayer.Character
end

local function actionName()
	local c = character()
	if not c then
		return ""
	end
	return tostring(c:GetAttribute("Action") or "")
end

-- The server drives Action for the whole fishing cycle:
-- cast -> wait -> bite -> reel -> hold. That is the only state we need.
local function fishingState(): string
	return actionName()
end

local function catchCard()
	return CatchCardMod
end

local function hasRod()
	local c = character()
	if not c then
		return false
	end
	local ok, result = pcall(function()
		return Items.holdingKind(c, "rod") == true or Items.carrying(c) ~= nil
	end)
	return ok and result == true
end

local function notify(title, content, duration)
	pcall(function()
		WindUI:Notify({
			Title = title,
			Content = content,
			Duration = duration or 3,
			Icon = "fish",
		})
	end)
end

local function setStatus(text)
	if StatusParagraph then
		pcall(function()
			StatusParagraph:SetDesc(text)
		end)
	end
end

-- Remote functions can stall (a dialogue waiting on the server, a sell that
-- lands outside its ring). A stalled InvokeServer blocks this whole thread, so
-- every game call that is not guaranteed to return is wrapped: the call runs
-- in its own thread and we walk away after `secs` instead of freezing the farm.
local function invokeTimed(fn, secs)
	local box = { done = false, ok = false, value = nil }
	task.spawn(function()
		local ok, value = pcall(fn)
		box.ok = ok
		box.value = value
		box.done = true
	end)
	local deadline = os.clock() + (tonumber(secs) or 5)
	while not box.done and os.clock() < deadline do
		task.wait(0.05)
	end
	if not box.done then
		return false, nil
	end
	return box.ok, box.value
end

local function refreshStats()
	if StatsParagraph then
		pcall(function()
			local area = LocalPlayer:GetAttribute("Area") or STATE.farmArea or "?"
			StatsParagraph:SetDesc(string.format(
				"Casts: %d  Hooked: %d  Landed: %d  Failed: %d\nSold: %d  QuestSteps: %d\nState: %s  Action: %s  Area: %s",
				STATE.casts, STATE.hooked, STATE.landed, STATE.escaped,
				STATE.sold or 0, STATE.quests or 0,
				STATE.last, actionName(), tostring(area)
			))
		end)
	end
end

local function snapshotClientState()
	local c = character()
	local root = c and c:FindFirstChild("HumanoidRootPart")
	if root then
		STATE.rootWasAnchored = root.Anchored and true or false
	end
end

local function prep()
	local c = character()
	if not c then
		return false
	end

	local root = c:FindFirstChild("HumanoidRootPart")
	if root and root.Anchored then
		root.Anchored = false
	end

	c:SetAttribute("InMenu", false)
	return true
end

local function getWaterPos()
	local found = findWaterSurface()
	if typeof(found) == "Vector3" then
		return found
	end
	local water = LocalPlayer:GetAttribute("NextWater")
	if typeof(water) == "Vector3" then
		return water
	end
	return nil
end

local function teleportToWater()
	if STATE.selling then
		return false
	end
	local c = character()
	local root = c and c:FindFirstChild("HumanoidRootPart")
	if not root then
		return false
	end

	local water = nil
	-- If the active quest names a specific water ("bay", "lagoon", ...), fish
	-- actual water parts with that name. CrescentPlan spots are only a fallback:
	-- their area filter can return a spot in a different lake entirely.
	local target = STATE.questTarget
	if type(target) == "table" and type(target.water) == "string" and not STATE.useOpenWater then
		water = findCastableWater(target.water, { 6, 8, 10, 12, 14, 18, 24, 32, 45, 60 })
		if typeof(water) ~= "Vector3" then
			local here = currentArea(root.Position)
			local spot = waterSpotFor(target.water, target.area or here)
			if typeof(spot) == "Vector3" then
				local spotArea = currentArea(spot)
				local spotFlat = Vector3.new(spot.X - root.Position.X, 0, spot.Z - root.Position.Z).Magnitude
				if (target.area == nil or spotArea == nil or spotArea == here or here == target.area)
					and spotFlat >= 6
				then
					water = spot
				end
			end
		end
	end
	if typeof(water) ~= "Vector3" then
		water = findCastableWater()
	end
	if typeof(water) ~= "Vector3" then
		water = findWaterSurface()
	end
	if typeof(water) ~= "Vector3" then
		local nextWater = LocalPlayer:GetAttribute("NextWater")
		if typeof(nextWater) == "Vector3" then
			water = nextWater
		end
	end
	if typeof(water) ~= "Vector3" then
		return false
	end

	-- Resolve actual water surface Y near the target point so we never stand below it.
	do
		local ray = RaycastParams.new()
		ray.FilterType = Enum.RaycastFilterType.Exclude
		ray.FilterDescendantsInstances = { c }
		ray.IgnoreWater = false
		local scanTop = math.max(water.Y + 60, root.Position.Y + 80)
		local scanBottom = water.Y - 120
		local startY = scanTop
		for _ = 1, 10 do
			local h = workspace:Raycast(
				Vector3.new(water.X, startY, water.Z),
				Vector3.new(0, -(startY - scanBottom), 0),
				ray
			)
			if not h then
				break
			end
			if isWaterSurfacePart(h.Instance) then
				water = Vector3.new(water.X, h.Position.Y, water.Z)
				break
			end
			local ex = ray.FilterDescendantsInstances
			ex[#ex + 1] = h.Instance
			ray.FilterDescendantsInstances = ex
			startY = h.Position.Y - 0.5
		end
	end

	-- Remember the exact waterline for the aim override. Cast direction then
	-- ignores the mouse cursor entirely.
	STATE.aimTarget = water

	local flat = Vector3.new(water.X - root.Position.X, 0, water.Z - root.Position.Z)
	local dist = flat.Magnitude

	-- If we are already near the water there is no need to move at all.
	-- The aim override is what points the cast at water.
	local hum = c and c:FindFirstChildOfClass("Humanoid")
	local floorMat = hum and hum.FloorMaterial
	local humanoidState = hum and hum:GetState()
	local ragdolled = humanoidState == Enum.HumanoidStateType.FallingDown
		or humanoidState == Enum.HumanoidStateType.Ragdoll
		or humanoidState == Enum.HumanoidStateType.Physics
		or humanoidState == Enum.HumanoidStateType.PlatformStanding
		or humanoidState == Enum.HumanoidStateType.GettingUp

	-- Old, known-good behavior: stay put when already close. After a rejected
	-- cast, forceMove skips this once so we step back onto a dry shore.
	if dist < 10 and not STATE.forceMove then
		return true
	end
	-- Never warp a ragdolled, swimming or falling character.
	if ragdolled or floorMat == Enum.Material.Air or floorMat == Enum.Material.Water then
		STATE.forceMove = false
		return true
	end
	-- Prevent teleport spam loops (can cause ragdoll/fall oscillation).
	local now = os.clock()
	if STATE.lastWaterTeleportAt and (now - STATE.lastWaterTeleportAt) < 1.5 then
		STATE.forceMove = false
		return true
	end
	STATE.forceMove = false

	local dir
	if dist > 0.5 then
		dir = -flat.Unit
	else
		dir = Vector3.new(1, 0, 0)
	end

	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = { c }
	params.IgnoreWater = false

	-- Look for a dry spot on the player's side of the water, trying a few
	-- distances and angles so a rock or stall does not block the only option.
	-- Prefer stable shore (not right on the water edge) to avoid sliding/ragdoll loops.
	local best = nil
	local function consider(sx, sz, back)
		-- Keep warps sane: no cross-map jumps, but allow the normal "walk up
		-- to the water" reposition the other areas have always used.
		local playerFlat = Vector3.new(sx - root.Position.X, 0, sz - root.Position.Z).Magnitude
		if playerFlat > 60 then
			return
		end
		local rp = RaycastParams.new()
		rp.FilterType = params.FilterType
		rp.FilterDescendantsInstances = { unpack(params.FilterDescendantsInstances) }
		rp.IgnoreWater = params.IgnoreWater
		local startY = water.Y + 60
		local hit = nil
		for _ = 1, 8 do
			local h = workspace:Raycast(
				Vector3.new(sx, startY, sz),
				Vector3.new(0, -(startY - (water.Y - 80)), 0),
				rp
			)
			if not h then
				break
			end
			-- Skip roof/ceiling surfaces far above the waterline.
			if h.Normal.Y > 0.6 and not isWaterSurfacePart(h.Instance) and h.Instance.Transparency <= 0.5 then
				if h.Position.Y <= water.Y + 6 then
					hit = h
					break
				end
				-- High up-facing surface (likely roof/overhang above water) — skip it.
			end
			local ex = rp.FilterDescendantsInstances
			ex[#ex + 1] = h.Instance
			rp.FilterDescendantsInstances = ex
			startY = h.Position.Y - 0.5
		end
		if not (hit and hit.Normal.Y > 0.6 and not isWaterSurfacePart(hit.Instance)) then
			return
		end
		-- Decorative props look like ground to a downward ray but the character
		-- falls straight through them (the marsh Shrub did exactly that and
		-- ragdolled the player). Only real ground is a valid landing spot.
		local nm = string.lower(hit.Instance.Name)
		for _, bad in ipairs({
			"shrub", "bush", "tree", "cattail", "cypress", "plant", "flower",
			"reed", "grass", "leaf", "walk", "rail", "fence", "sign", "crate",
			"barrel", "lily", "moss", "vine",
		}) do
			if string.find(nm, bad, 1, true) then
				return
			end
		end
		-- Don't stand on seabed/underwater floor or in-water slopes.
		if hit.Position.Y < water.Y + 0.05 then
			return
		end
		-- Sanity check: if the topmost real surface at this XZ is water, this point is in the lake.
		do
			local sy = water.Y + 60
			local rp2 = RaycastParams.new()
			rp2.FilterType = params.FilterType
			rp2.FilterDescendantsInstances = { unpack(params.FilterDescendantsInstances) }
			rp2.IgnoreWater = false
			for _ = 1, 8 do
				local top = workspace:Raycast(Vector3.new(sx, sy, sz), Vector3.new(0, -(sy - (water.Y - 80)), 0), rp2)
				if not top then break end
				if isWaterSurfacePart(top.Instance) then
					return
				end
				-- If we hit a visible solid ground, it's fine.
				if top.Instance.Transparency <= 0.5 and top.Instance.CanCollide then
					break
				end
				local ex = rp2.FilterDescendantsInstances
				ex[#ex + 1] = top.Instance
				rp2.FilterDescendantsInstances = ex
				sy = top.Position.Y - 0.5
			end
		end
		-- Avoid placing on the exact water-edge lip where character slides in.
		local standY = math.max(hit.Position.Y + 3.2, water.Y + 3.2)
		-- Reject decks/bridges/docks built over water: the top looks dry but
		-- stepping off drops straight into the lake. If water is just below the
		-- candidate surface, it is not a real bank.
		do
			local rp3 = RaycastParams.new()
			rp3.FilterType = params.FilterType
			local ex3 = { unpack(params.FilterDescendantsInstances) }
			ex3[#ex3 + 1] = hit.Instance
			rp3.FilterDescendantsInstances = ex3
			rp3.IgnoreWater = false
			local below = workspace:Raycast(
				Vector3.new(sx, hit.Position.Y - 0.6, sz),
				Vector3.new(0, -10, 0),
				rp3
			)
			if below and isWaterSurfacePart(below.Instance) then
				return
			end
		end
		-- Score: prefer 6-9 studs back, above-water ground, and not too far.
		local backPenalty = math.abs(back - 7)
		local heightBonus = math.clamp(hit.Position.Y - water.Y, -1, 6)
		local score = backPenalty - (heightBonus * 0.4)
		-- Penalize very low/edge-like spots.
		if hit.Position.Y < water.Y + 0.5 then
			score = score + 2
		end
		if not best or score < best.score then
			best = {
				sx = sx, sz = sz, standY = standY, score = score,
				hitY = hit.Position.Y, hitName = hit.Instance.Name,
				hitPos = hit.Position, hitTop = hit.Instance.Position.Y + hit.Instance.Size.Y / 2,
			}
		end
	end

	for _, back in ipairs({ 6, 8, 10, 5, 12, 4 }) do
		for _, angle in ipairs({ 0, 0.5, -0.5, 1.0, -1.0, 1.6, -1.6 }) do
			local d = CFrame.Angles(0, angle, 0) * dir
			consider(water.X + d.X * back, water.Z + d.Z * back, back)
		end
	end

	if best then
		local saved = root.CFrame
		root.CFrame = CFrame.lookAt(
			Vector3.new(best.sx, best.standY, best.sz),
			Vector3.new(water.X, water.Y, water.Z)
		)
		STATE.lastWaterTeleportAt = os.clock()
		-- Stabilize after teleport (avoid physics flinging).
		pcall(function()
			root.AssemblyLinearVelocity = Vector3.zero
			root.AssemblyAngularVelocity = Vector3.zero
		end)
		-- Never let the cast code run while the character is still falling.
		-- If the spot was not really solid, go back and just aim from there.
		local grounded = false
		for _ = 1, 12 do
			if not hum then
				grounded = true
				break
			end
			if hum.FloorMaterial ~= Enum.Material.Air and hum.FloorMaterial ~= Enum.Material.Water then
				grounded = true
				break
			end
			local st = hum:GetState()
			if st == Enum.HumanoidStateType.FallingDown
				or st == Enum.HumanoidStateType.Ragdoll
				or st == Enum.HumanoidStateType.Physics
			then
				break
			end
			task.wait(0.1)
		end
		if not grounded then
			root.CFrame = saved
			pcall(function()
				root.AssemblyLinearVelocity = Vector3.zero
				root.AssemblyAngularVelocity = Vector3.zero
			end)
			-- Don't keep trying this bad spot.
			STATE.lastWaterTeleportAt = os.clock() + 5
			return true
		end
		task.wait(0.2)
		return true
	end

	-- No clean shore spot found: stay put and just aim at the water.
	return true
end

-- Exposed for live testing; harmless to leave in.
STATE.findWaterSurface = findWaterSurface
STATE.findCastableWater = findCastableWater
STATE.waterSpotFor = waterSpotFor
STATE.teleportToWater = teleportToWater

local function catchPromptOpen()
	if TalkUIMod and type(TalkUIMod.catchIsOpen) == "function" then
		local ok, value = pcall(TalkUIMod.catchIsOpen)
		return ok and value == true
	end
	return false
end

local function anyTalkOpen()
	if TalkUIMod and type(TalkUIMod.isOpen) == "function" then
		local ok, value = pcall(TalkUIMod.isOpen)
		return ok and value == true
	end
	return false
end

-- Closes the catch card and any open TalkUI prompt. The card's own close
-- callback can send a second "done"; the server treats that as a no-op.
local function closeCatchPrompt()
	local card = catchCard()
	if card and type(card.hide) == "function" then
		pcall(card.hide)
	end

	local closed = false
	if catchPromptOpen() and TalkUIMod and type(TalkUIMod.catchClose) == "function" then
		closed = pcall(TalkUIMod.catchClose)
	end
	if anyTalkOpen() and TalkUIMod and type(TalkUIMod.close) == "function" then
		pcall(TalkUIMod.close)
	end
	return closed
end

local function clearPrompts()
	closeCatchPrompt()

	-- A visible Journal book blocks the game's own canFish(); hide it so a
	-- manual catch card close never fights the UI.
	local gui = LocalPlayer.PlayerGui:FindFirstChild("Journal")
	local book = gui and gui:FindFirstChild("Book")
	if book and book:IsA("GuiObject") and book.Visible then
		book.Visible = false
	end
end

local function fishingActive()
	return STATE.enabled == true or STATE.questFishing == true
end

-- The catch is committed by FishingRemote("done"); the server has already
-- rolled the fish by the time "caught" arrives. Send done the moment it does,
-- then clean the card up in the background.
local function finishCatch()
	pcall(function()
		FishingRemote:FireServer("done")
	end)
	task.spawn(function()
		for _ = 1, 12 do
			closeCatchPrompt()
			task.wait(0.25)
		end
	end)
end

local function isCrateId(id)
	if type(id) ~= "string" or id == "" then
		return false
	end
	local ok, tier = pcall(function()
		return CrateConfig.tierOfId(id)
	end)
	return ok and tier ~= nil
end

local function currentCrateId()
	local c = character()
	if not c then
		return nil
	end
	local crateOpen = c:GetAttribute("CrateOpen")
	if isCrateId(crateOpen) then
		return crateOpen
	end
	local catchAttr = c:GetAttribute("Catch")
	if isCrateId(catchAttr) then
		return catchAttr
	end
	return nil
end

local function waitForRod(timeout)
	local started = os.clock()
	local limit = timeout or 8
	while fishingActive() and os.clock() - started < limit do
		if hasRod() then
			return true
		end
		task.wait(0.2)
	end
	return hasRod()
end

local function equipRod()
	if hasRod() then
		return true
	end

	local rodId = Items.FIRST_ROD or "rod_basic"
	local okBest, best = pcall(function()
		local profile = nil
		local profFolder = ReplicatedStorage:FindFirstChild("Profile")
		local get = profFolder and profFolder:FindFirstChild("Get")
		if get and get:IsA("RemoteFunction") then
			local okP, p = invokeTimed(function()
				return get:InvokeServer()
			end, 4)
			if okP and type(p) == "table" then
				profile = p
			end
		end
		local arg = profile or LocalPlayer
		if Items.mainRod then
			return Items.mainRod(arg)
		end
		return Items.bestRod and Items.bestRod(arg)
	end)
	if okBest then
		if type(best) == "string" and best ~= "" then
			rodId = best
		elseif type(best) == "table" and type(best.id) == "string" and best.id ~= "" then
			rodId = best.id
		end
	end

	for _ = 1, 4 do
		if not fishingActive() then
			return false
		end
		pcall(function()
			HoldRemote:FireServer(rodId)
		end)
		if waitForRod(1.5) then
			return true
		end
	end

	return hasRod()
end

-- Crates come out of the water like a fish but are opened with CrateRemote.
-- The server hands the prize over on "open"; done is only sent if the open is
-- ignored for a few seconds (the card's own close path).
local function openCrateIfAny()
	local crateId = currentCrateId()
	if not crateId then
		return false
	end

	setStatus("Opening crate: " .. tostring(crateId) .. "...")
	local started = os.clock()
	local sentDone = false

	while fishingActive() and os.clock() - started < 20 do
		local c = character()
		local openId = c and c:GetAttribute("CrateOpen")
		local catchId = c and c:GetAttribute("Catch")
		if not isCrateId(openId) and not isCrateId(catchId) then
			break
		end

		local did = false
		if CrateClient and type(CrateClient.requestOpen) == "function" then
			did = select(1, pcall(CrateClient.requestOpen))
		end
		if not did then
			pcall(function()
				CrateRemote:FireServer("open")
			end)
		end

		closeCatchPrompt()

		if not sentDone and os.clock() - started > 3 then
			pcall(function()
				FishingRemote:FireServer("done")
			end)
			sentDone = true
		end

		task.wait(0.25)
	end

	clearPrompts()
	task.wait(0.4)

	if not hasRod() then
		setStatus("Re-equipping rod after crate...")
		equipRod()
	end
	return currentCrateId() == nil
end

local function softReset()
	pcall(function()
		FishingRemote:FireServer("stop")
	end)
	clearPrompts()
	pcall(function()
		ReelState.on = false
		ReelState.phase = ""
	end)
end

local function recoverCharacter()
	local c = character()
	local root = c and c:FindFirstChild("HumanoidRootPart")
	local hum = c and c:FindFirstChildOfClass("Humanoid")
	if not root or not hum then
		return
	end
	pcall(function()
		if STATE.rootWasAnchored ~= true then
			root.Anchored = false
		end
		hum.PlatformStand = false
		hum.Sit = false
		root.AssemblyLinearVelocity = Vector3.zero
		root.AssemblyAngularVelocity = Vector3.zero
		c:SetAttribute("InMenu", false)
		c:SetAttribute("Action", "")
	end)
	-- A ragdoll/fall can still be running when the toggle is switched off.
	-- Wait for the landing, then force the humanoid back into a movable state.
	task.spawn(function()
		for _ = 1, 25 do
			if not hum.Parent then
				return
			end
			local st = hum:GetState()
			local stuck = st == Enum.HumanoidStateType.FallingDown
				or st == Enum.HumanoidStateType.Ragdoll
				or st == Enum.HumanoidStateType.Physics
				or st == Enum.HumanoidStateType.PlatformStanding
				or st == Enum.HumanoidStateType.Seated
			if stuck then
				pcall(function()
					hum:ChangeState(Enum.HumanoidStateType.GettingUp)
					task.wait(0.12)
					hum:ChangeState(Enum.HumanoidStateType.Running)
				end)
				return
			end
			if hum.FloorMaterial ~= Enum.Material.Air and hum.FloorMaterial ~= Enum.Material.Water then
				return
			end
			task.wait(0.1)
		end
	end)
end

STATE.recoverCharacter = recoverCharacter

local function cleanupFishing()
	softReset()

	local c = character()
	local root = c and c:FindFirstChild("HumanoidRootPart")
	if root and STATE.rootWasAnchored ~= nil then
		root.Anchored = STATE.rootWasAnchored
	end
	recoverCharacter()
	STATE.castSpot = nil

	STATE.last = "idle"
	setStatus("Disabled")
	refreshStats()
end

-- =========================
-- Automation / QoL helpers
-- =========================

local function disconnectAll()
	for k, conn in pairs(STATE.connections or {}) do
		pcall(function()
			if conn and conn.Disconnect then
				conn:Disconnect()
			end
		end)
		STATE.connections[k] = nil
	end
end

local function setAntiLag(enabled)
	enabled = enabled and true or false
	STATE.antiLag = enabled
	local Lighting = game:GetService("Lighting")
	local Terrain = workspace:FindFirstChildOfClass("Terrain") or workspace.Terrain

	if enabled then
		if not STATE.antiLagBackup.lighting then
			STATE.antiLagBackup.lighting = {
				GlobalShadows = Lighting.GlobalShadows,
				FogEnd = Lighting.FogEnd,
				Brightness = Lighting.Brightness,
				EnvironmentDiffuseScale = Lighting.EnvironmentDiffuseScale,
				EnvironmentSpecularScale = Lighting.EnvironmentSpecularScale,
			}
		end
		if not STATE.antiLagBackup.terrain then
			STATE.antiLagBackup.terrain = {
				WaterWaveSize = Terrain.WaterWaveSize,
				WaterWaveSpeed = Terrain.WaterWaveSpeed,
				WaterReflectance = Terrain.WaterReflectance,
				WaterTransparency = Terrain.WaterTransparency,
			}
		end
		Lighting.GlobalShadows = false
		Lighting.FogEnd = 9e9
		Lighting.Brightness = 1
		pcall(function() Lighting.EnvironmentDiffuseScale = 0 end)
		pcall(function() Lighting.EnvironmentSpecularScale = 0 end)
		pcall(function() Terrain.WaterWaveSize = 0 end)
		pcall(function() Terrain.WaterWaveSpeed = 0 end)
		pcall(function() Terrain.WaterReflectance = 0 end)
		pcall(function() Terrain.WaterTransparency = 1 end)
		for _, d in ipairs(workspace:GetDescendants()) do
			if d:IsA("BasePart") then
				if STATE.antiLagBackup[d] == nil then
					STATE.antiLagBackup[d] = {Material = d.Material, CastShadow = d.CastShadow}
				end
				d.CastShadow = false
				if d.Material == Enum.Material.Grass or d.Material == Enum.Material.LeafyGrass or d.Material == Enum.Material.Ground then
					d.Material = Enum.Material.SmoothPlastic
				end
			elseif d:IsA("Decal") or d:IsA("Texture") then
				if STATE.antiLagBackup[d] == nil then
					local tr = (d :: any).Transparency
					STATE.antiLagBackup[d] = {Transparency = tr}
				end
				(d :: any).Transparency = 1
			elseif d:IsA("ParticleEmitter") or d:IsA("Trail") or d:IsA("Beam") or d:IsA("Fire") or d:IsA("Smoke") or d:IsA("Sparkles") then
				if STATE.antiLagBackup[d] == nil then
					local en = (d :: any).Enabled
					STATE.antiLagBackup[d] = {Enabled = en}
				end
				(d :: any).Enabled = false
			end
		end
	else
		local lb = STATE.antiLagBackup.lighting
		if lb then
			Lighting.GlobalShadows = lb.GlobalShadows
			Lighting.FogEnd = lb.FogEnd
			Lighting.Brightness = lb.Brightness
			pcall(function() Lighting.EnvironmentDiffuseScale = lb.EnvironmentDiffuseScale end)
			pcall(function() Lighting.EnvironmentSpecularScale = lb.EnvironmentSpecularScale end)
		end
		local tb = STATE.antiLagBackup.terrain
		if tb then
			pcall(function() Terrain.WaterWaveSize = tb.WaterWaveSize end)
			pcall(function() Terrain.WaterWaveSpeed = tb.WaterWaveSpeed end)
			pcall(function() Terrain.WaterReflectance = tb.WaterReflectance end)
			pcall(function() Terrain.WaterTransparency = tb.WaterTransparency end)
		end
		for obj, b in pairs(STATE.antiLagBackup) do
			if typeof(obj) == "Instance" and obj.Parent then
				pcall(function()
					if obj:IsA("BasePart") then
						obj.Material = b.Material
						obj.CastShadow = b.CastShadow
					elseif obj:IsA("Decal") or obj:IsA("Texture") then
						(obj :: any).Transparency = b.Transparency
					elseif obj:IsA("ParticleEmitter") or obj:IsA("Trail") or obj:IsA("Beam") or obj:IsA("Fire") or obj:IsA("Smoke") or obj:IsA("Sparkles") then
						(obj :: any).Enabled = b.Enabled
					end
				end)
			end
			if typeof(obj) == "Instance" then
				STATE.antiLagBackup[obj] = nil
			end
		end
		STATE.antiLagBackup.lighting = nil
		STATE.antiLagBackup.terrain = nil
	end
end

-- Exposed for live testing; harmless to leave in.
STATE.setAntiLag = setAntiLag

local function setJesus(enabled)
	enabled = enabled and true or false
	STATE.jesus = enabled
	local connKey = "jesus"
	if STATE.connections[connKey] then
		pcall(function() STATE.connections[connKey]:Disconnect() end)
		STATE.connections[connKey] = nil
	end
	if STATE.jesusPlate then
		pcall(function() STATE.jesusPlate:Destroy() end)
		STATE.jesusPlate = nil
	end
	local ch0 = character()
	local hum0 = ch0 and ch0:FindFirstChildOfClass("Humanoid")
	if hum0 then
		pcall(function() hum0:SetStateEnabled(Enum.HumanoidStateType.Swimming, true) end)
	end
	if not enabled then
		return
	end

	-- A local anchored plate is kept under the feet while over water. The old
	-- version moved the HumanoidRootPart every frame; that registers as a huge
	-- velocity and VictimGuard "flings" the player back. Letting the character
	-- stand on a plate never moves the character directly, so the guard stays
	-- quiet while you visibly walk on the waterline.
	local function ensurePlate()
		local plate = STATE.jesusPlate
		if plate and plate.Parent then
			return plate
		end
		plate = Instance.new("Part")
		plate.Name = "MeowJesusPlate"
		plate.Size = Vector3.new(26, 1, 26)
		plate.Anchored = true
		plate.CanCollide = true
		plate.CanQuery = true
		plate.CanTouch = true
		plate.CastShadow = false
		plate.Transparency = 0.72
		plate.Color = Color3.fromRGB(110, 195, 255)
		plate.Material = Enum.Material.SmoothPlastic
		plate.TopSurface = Enum.SurfaceType.Smooth
		plate.BottomSurface = Enum.SurfaceType.Smooth
		plate.Parent = workspace
		STATE.jesusPlate = plate
		return plate
	end

	local ray = RaycastParams.new()
	ray.FilterType = Enum.RaycastFilterType.Exclude
	ray.IgnoreWater = false

	local lastScan = 0

	STATE.connections[connKey] = game:GetService("RunService").Stepped:Connect(function()
		local ch = character()
		local hrp = ch and ch:FindFirstChild("HumanoidRootPart")
		local hum = ch and ch:FindFirstChildOfClass("Humanoid")
		if not hrp then
			return
		end
		ray.FilterDescendantsInstances = { ch }

		-- Short downward probe: is the player directly over water right now?
		local waterY = nil
		local overWater = false
		local hit = workspace:Raycast(
			Vector3.new(hrp.Position.X, hrp.Position.Y + 4, hrp.Position.Z),
			Vector3.new(0, -30, 0),
			ray
		)
		if hit and isWaterSurfacePart(hit.Instance) then
			waterY = hit.Position.Y
			overWater = true
		end

		local plate = STATE.jesusPlate

		-- Keep using the last known waterline while the plate carries us, so a
		-- wave or a railing above the water cannot make the plate flicker away.
		if not waterY and STATE.jesusWaterY and plate and plate.Parent then
			local dy = math.abs(hrp.Position.Y - STATE.jesusWaterY)
			local d = (
				Vector3.new(hrp.Position.X, 0, hrp.Position.Z)
				- Vector3.new(plate.Position.X, 0, plate.Position.Z)
			).Magnitude
			if dy < 12 and d < 24 then
				waterY = STATE.jesusWaterY
			end
		end

		-- Near the water but over the lip/dock? Look a little further out. This
		-- is what lets the plate be waiting when you walk off the shore.
		if not waterY then
			local now = os.clock()
			if now - lastScan > 0.35 then
				lastScan = now
				local near = findWaterSurface()
				if typeof(near) == "Vector3" then
					local flat = (
						Vector3.new(near.X, 0, near.Z)
						- Vector3.new(hrp.Position.X, 0, hrp.Position.Z)
					).Magnitude
					if flat < 14 and math.abs(near.Y - hrp.Position.Y) < 10 then
						waterY = near.Y
					end
				end
			end
		end

		if waterY then
			STATE.jesusWaterY = waterY
			plate = ensurePlate()
			local targetY = waterY - 0.4
			local footY = hrp.Position.Y - 3.1

			-- At the shore the plate acts as a step: keep its top near the bank
			-- so there is no lip to catch on. As soon as the player is actually
			-- over water it settles to the waterline and carries them down.
			if not overWater and footY > targetY + 0.5 then
				targetY = math.min(footY - 0.55, waterY + 1.5)
			end

			local currentY = plate.Position.Y
			if currentY < -100 then
				currentY = targetY
			end
			local yDiff = targetY - currentY
			local newY = if math.abs(yDiff) < 0.08 then targetY else currentY + yDiff * 0.18
			-- Only move the anchored plate when needed; moving it every Stepped causes
			-- Humanoid contact jitter/hops on top of the platform.
			local dx = hrp.Position.X - plate.Position.X
			local dz = hrp.Position.Z - plate.Position.Z
			if (dx * dx + dz * dz) > 0.25 or math.abs(newY - currentY) > 0.03 then
				plate.CFrame = CFrame.new(hrp.Position.X, newY, hrp.Position.Z)
			end
			if hum then
				pcall(function() hum:SetStateEnabled(Enum.HumanoidStateType.Swimming, false) end)
				local st = hum:GetState()
				if st == Enum.HumanoidStateType.Swimming then
					pcall(function() hum:ChangeState(Enum.HumanoidStateType.Running) end)
				end
			end

			-- Recovery: only lift when genuinely stuck below the plate. Frequent lifts
			-- cause visible hops; keep this rare and gentle.
			local plateTop = newY + 0.5
			local now = os.clock()
			if overWater and footY < plateTop - 0.6 and now - (STATE.jesusLiftAt or 0) > 0.35 then
				STATE.jesusLiftAt = now
				local lift = math.min(plateTop - footY - 0.2, 0.25)
				if lift > 0.05 then
					hrp.CFrame = hrp.CFrame + Vector3.new(0, lift, 0)
					local v = hrp.AssemblyLinearVelocity
					hrp.AssemblyLinearVelocity = Vector3.new(v.X, math.max(v.Y, 0), v.Z)
				end
			end
		else
			STATE.jesusWaterY = nil
			if plate then
				-- Park it out of the way when standing on dry land.
				plate.CFrame = CFrame.new(hrp.Position.X, -600, hrp.Position.Z)
			end
		end
	end)
end

-- Exposed for live testing; harmless to leave in.
STATE.setJesus = setJesus

local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")

local function applyWalkSpeed()
	local ch = character()
	local hum = ch and ch:FindFirstChildOfClass("Humanoid")
	if hum then
		pcall(function()
			hum.WalkSpeed = tonumber(STATE.walkSpeed) or 16
		end)
	end
end

local function setWalkSpeed(value)
	local n = tonumber(value)
	if not n then return end
	n = math.clamp(n, 8, 200)
	STATE.walkSpeed = n
	STATE.walkSpeedTouched = true
	applyWalkSpeed()
end

local function destroyFlyBody()
	for _, key in ipairs({ "flyBV", "flyBG" }) do
		local obj = STATE[key]
		if obj then
			pcall(function() obj:Destroy() end)
			STATE[key] = nil
		end
	end
end

local function setFly(enabled)
	enabled = enabled and true or false
	STATE.fly = enabled
	local connKey = "fly"
	if STATE.connections[connKey] then
		pcall(function() STATE.connections[connKey]:Disconnect() end)
		STATE.connections[connKey] = nil
	end
	if not enabled then
		destroyFlyBody()
		local ch = character()
		local hum = ch and ch:FindFirstChildOfClass("Humanoid")
		if hum then
			pcall(function() hum.PlatformStand = false end)
		end
		return
	end

	STATE.connections[connKey] = RunService.RenderStepped:Connect(function()
		if not STATE.fly then return end
		local ch = character()
		local hrp = ch and ch:FindFirstChild("HumanoidRootPart")
		local hum = ch and ch:FindFirstChildOfClass("Humanoid")
		if not hrp or not hum then return end

		local bv = STATE.flyBV
		if not (bv and bv.Parent) then
			bv = Instance.new("BodyVelocity")
			bv.Name = "MeowFlyBV"
			bv.MaxForce = Vector3.new(1e9, 1e9, 1e9)
			bv.Velocity = Vector3.zero
			bv.Parent = hrp
			STATE.flyBV = bv
		end
		local bg = STATE.flyBG
		if not (bg and bg.Parent) then
			bg = Instance.new("BodyGyro")
			bg.Name = "MeowFlyBG"
			bg.MaxTorque = Vector3.new(1e9, 1e9, 1e9)
			bg.P = 9e4
			bg.CFrame = hrp.CFrame
			bg.Parent = hrp
			STATE.flyBG = bg
		end

		hum.PlatformStand = true
		local cam = workspace.CurrentCamera
		local move = hum.MoveDirection
		local speed = tonumber(STATE.flySpeed) or 80
		local vertical = 0
		if UserInputService:IsKeyDown(Enum.KeyCode.Space) then
			vertical = speed
		elseif UserInputService:IsKeyDown(Enum.KeyCode.LeftControl) or UserInputService:IsKeyDown(Enum.KeyCode.LeftShift) then
			vertical = -speed
		end
		local vel = move * speed
		if cam and move.Magnitude > 0 then
			-- Keep movement relative to camera for intuitive flying.
			local flat = cam.CFrame:VectorToWorldSpace(cam.CFrame:PointToObjectSpace(cam.CFrame.Position + move))
			-- Fallback to move direction if conversion is odd.
			vel = move * speed
		end
		bv.Velocity = Vector3.new(vel.X, vertical, vel.Z)
		if cam then
			bg.CFrame = cam.CFrame
		end
	end)
end

local function setFlySpeed(value)
	local n = tonumber(value)
	if not n then return end
	STATE.flySpeed = math.clamp(n, 10, 400)
end

local function setNoclip(enabled)
	enabled = enabled and true or false
	STATE.noclip = enabled
	local connKey = "noclip"
	if STATE.connections[connKey] then
		pcall(function() STATE.connections[connKey]:Disconnect() end)
		STATE.connections[connKey] = nil
	end

	if not enabled then
		-- Restore exact original collision states. Blindly forcing CanCollide=true
		-- breaks R15 character physics (self-collision, flinging, broken climbing).
		local originals = STATE.noclipOriginals
		if type(originals) == "table" then
			for part, canCollide in pairs(originals) do
				if typeof(part) == "Instance" and part:IsA("BasePart") and part.Parent then
					pcall(function()
						part.CanCollide = canCollide
					end)
				end
			end
		end
		STATE.noclipOriginals = nil
		return
	end

	STATE.noclipOriginals = STATE.noclipOriginals or {}
	STATE.connections[connKey] = RunService.Stepped:Connect(function()
		if not STATE.noclip then return end
		local c = character()
		if not c then return end
		local originals = STATE.noclipOriginals
		if type(originals) ~= "table" then
			originals = {}
			STATE.noclipOriginals = originals
		end
		for _, d in ipairs(c:GetDescendants()) do
			if d:IsA("BasePart") then
				if originals[d] == nil then
					originals[d] = d.CanCollide
				end
				if d.CanCollide then
					d.CanCollide = false
				end
			end
		end
	end)
end

local function set3DRenderingDisabled(enabled)
	enabled = enabled and true or false
	STATE.no3D = enabled
	pcall(function()
		RunService:Set3dRenderingEnabled(not enabled)
	end)
	local gui = STATE.no3DGui
	if enabled then
		if not (gui and gui.Parent) then
			gui = Instance.new("ScreenGui")
			gui.Name = "MeowNo3D"
			gui.IgnoreGuiInset = true
			gui.DisplayOrder = 0
			gui.ResetOnSpawn = false
			local label = Instance.new("TextLabel")
			label.BackgroundTransparency = 0.35
			label.BackgroundColor3 = Color3.new(0, 0, 0)
			label.BorderSizePixel = 0
			label.Size = UDim2.new(0, 320, 0, 28)
			label.Position = UDim2.new(0.5, -160, 0, 8)
			label.Font = Enum.Font.GothamBold
			label.TextSize = 14
			label.TextColor3 = Color3.fromRGB(220, 220, 220)
			label.Text = "3D Rendering Disabled (MeowFishing)"
			label.Parent = gui
			pcall(function()
				gui.Parent = game:GetService("CoreGui")
			end)
			if not gui.Parent then
				pcall(function()
					gui.Parent = LocalPlayer:FindFirstChildOfClass("PlayerGui")
				end)
			end
			STATE.no3DGui = gui
		end
		if gui and gui.Parent then
			gui.Enabled = true
		end
	else
		if gui then
			gui.Enabled = false
		end
	end
end

-- Reapply player mods on respawn / keep WalkSpeed enforced.
do
	local connKey = "playerModsChar"
	local humConnKey = "playerModsHum"
	if STATE.connections[connKey] then
		pcall(function() STATE.connections[connKey]:Disconnect() end)
	end
	local function hookCharacter(ch)
		if not ch then return end
		task.wait(0.2)
		if not ch.Parent then return end
		if STATE.walkSpeedTouched then
			applyWalkSpeed()
		else
			local hum0 = ch:FindFirstChildOfClass("Humanoid")
			if hum0 then
				STATE.walkSpeed = hum0.WalkSpeed
			end
		end
		if STATE.connections[humConnKey] then
			pcall(function() STATE.connections[humConnKey]:Disconnect() end)
			STATE.connections[humConnKey] = nil
		end
		local hum = ch:FindFirstChildOfClass("Humanoid")
		if hum then
			STATE.connections[humConnKey] = hum:GetPropertyChangedSignal("WalkSpeed"):Connect(function()
				if not STATE.walkSpeedTouched then return end
				local want = tonumber(STATE.walkSpeed) or 8
				if hum.Parent and hum.WalkSpeed ~= want then
					pcall(function() hum.WalkSpeed = want end)
				end
			end)
		end
		if STATE.fly then
			destroyFlyBody()
			setFly(true)
		end
	end
	STATE.connections[connKey] = LocalPlayer.CharacterAdded:Connect(hookCharacter)
	if LocalPlayer.Character then
		task.spawn(hookCharacter, LocalPlayer.Character)
	end
end

STATE.setWalkSpeed = setWalkSpeed
STATE.setFly = setFly
STATE.setFlySpeed = setFlySpeed
STATE.setNoclip = setNoclip
STATE.set3DRenderingDisabled = set3DRenderingDisabled

local function setAntiAfk(enabled)
	enabled = enabled and true or false
	STATE.antiAfk = enabled
	if not enabled then
		return
	end
	if STATE.antiAfkThread then
		return
	end
	STATE.antiAfkThread = task.spawn(function()
		while STATE.antiAfk do
			-- Press a harmless key periodically to reset Roblox idle timer.
			pcall(function()
				local vim = game:GetService("VirtualInputManager")
				vim:SendKeyEvent(true, Enum.KeyCode.F13, false, game)
				task.wait(0.05)
				vim:SendKeyEvent(false, Enum.KeyCode.F13, false, game)
			end)
			for _ = 1, 120 do
				if not STATE.antiAfk then break end
				task.wait(1)
			end
		end
		STATE.antiAfkThread = nil
	end)
end

STATE.setAntiAfk = setAntiAfk

local function decodeAttrJson(name)
	local raw = LocalPlayer:GetAttribute(name)
	if type(raw) ~= "string" or raw == "" then
		return nil
	end
	local ok, decoded = pcall(function()
		return HttpService:JSONDecode(raw)
	end)
	if ok and type(decoded) == "table" then
		return decoded
	end
	return nil
end

local function stampCard()
	return decodeAttrJson("StampCard")
end

local function getFishByNameIndex()
	if type(STATE.fishByName) == "table" then
		return STATE.fishByName
	end
	local byName = {}
	local ok, fishMod = pcall(function()
		return requireModule(Shared:WaitForChild("Fish"))
	end)
	if ok and type(fishMod) == "table" and type(fishMod.catches) == "table" then
		for _, fish in ipairs(fishMod.catches) do
			if type(fish) == "table" and type(fish.name) == "string" and type(fish.id) == "string" then
				byName[string.lower(fish.name)] = fish.id
			end
		end
	end
	STATE.fishByName = byName
	return byName
end

local function questNeed(quest)
	if type(quest) ~= "table" then
		return 0
	end
	local have = tonumber(quest.have) or 0
	local n = tonumber(quest.n) or 1
	return math.max(0, n - have)
end

local function normalizeQuestId(id)
	if type(id) ~= "string" then
		return nil
	end
	id = string.lower(id)
	id = id:gsub("[%s%-]+", "_")
	return id
end

local function resolveQuestFishId(quest)
	if type(quest) ~= "table" then
		return nil
	end
	local byName = getFishByNameIndex()
	local title = tostring(quest.title or "")
	local ask = tostring(quest.ask or "")
	local text = string.lower(title .. "\n" .. ask)

	-- Direct name match from known fish names.
	local bestId, bestLen = nil, 0
	for name, id in pairs(byName) do
		local n1 = string.lower(name)
		if string.find(text, n1, 1, true) and #n1 > bestLen then
			bestId, bestLen = id, #n1
		end
	end
	if bestId then
		return bestId
	end

	-- Token fallback: significant words from fish name/id appear in quest text.
	-- Handles "frogs' teacup" -> Muddy Teacup, etc.
	local bestTokId, bestTokScore = nil, 0
	for name, id in pairs(byName) do
		local score = 0
		for token in string.gmatch(string.lower(name .. " " .. id:gsub("_", " ")), "[a-z0-9]+") do
			if #token >= 5 and token ~= "catch" and token ~= "fish" and token ~= "obtain" then
				if string.find(text, token, 1, true) then
					score = score + #token
				end
			end
		end
		if score > bestTokScore and score >= 5 then
			bestTokId, bestTokScore = id, score
		end
	end
	if bestTokId then
		return bestTokId
	end

	-- Common bring/fish-up patterns.
	local pat = string.match(text, "catch%s+an?%s+([a-z0-9 '%-]+)")
		or string.match(text, "obtain%s+an?%s+([a-z0-9 '%-]+)")
		or string.match(text, "fish%s+up%s+an?%s+([a-z0-9 '%-]+)")
		or string.match(text, "bring%s+me%s+an?%s+([a-z0-9 '%-]+)")
	if type(pat) == "string" then
		pat = pat:gsub("^the%s+", "")
		pat = pat:gsub("%s+from.*$", "")
		pat = pat:gsub("%s+in.*$", "")
		pat = pat:gsub("%s+at.*$", "")
		pat = pat:gsub("[%p]+$", "")
		pat = pat:gsub("^%s+", ""):gsub("%s+$", "")
		local id = byName[pat]
		if id then
			return id
		end
		local norm = normalizeQuestId(pat)
		if norm and byName[norm:gsub("_", " ")] then
			return byName[norm:gsub("_", " ")]
		end
	end
	return nil
end

local function crescentCats()
	if type(STATE.cats) == "table" then
		return STATE.cats
	end
	local ok, cats = pcall(function()
		return requireModule(Shared:WaitForChild("CrescentCats"))
	end)
	if ok and type(cats) == "table" then
		STATE.cats = cats
		return cats
	end
	return nil
end

-- Turns a display name from StampCard.list ("Moss", "Old Fig", "Captain
-- Brine") into the matching NpcId used by the Talk remote.
local function npcIdForName(who)
	if type(who) ~= "string" or who == "" then
		return nil
	end
	local cats = crescentCats()
	local target = string.lower(who)
	if cats and type(cats.byId) == "table" then
		for id, cat in pairs(cats.byId) do
			if type(cat) == "table" and type(cat.name) == "string" and string.lower(cat.name) == target then
				return id
			end
		end
	end
	local slug = string.lower(string.gsub(who, "%s+", ""))
	if cats and type(cats.byId) == "table" and cats.byId["c_" .. slug] then
		return "c_" .. slug
	end
	return nil
end

-- Every mainline/side quest carries a step index into that cat's task chain.
-- Reading the raw ask is the only reliable way to know "3 different pond fish"
-- from a plain bring/size objective.
local function questAsk(quest)
	if type(quest) ~= "table" then
		return nil
	end
	local cats = crescentCats()
	if not cats or type(cats.byId) ~= "table" then
		return nil
	end
	local raw = tostring(quest.npc or quest.id or "")
	raw = string.gsub(raw, "^side:", "")
	local cat = cats.byId[raw] or cats.byId["c_" .. raw]
	if type(cat) ~= "table" or type(cat.tasks) ~= "table" then
		return nil
	end
	local step = tonumber(quest.step) or 1
	local title = string.lower(tostring(quest.title or ""))
	local askText = string.lower(tostring(quest.ask or ""))

	local function scoreTask(task)
		if type(task) ~= "table" then return -1 end
		local note = string.lower(tostring(task.note or ""))
		local score = 0
		if title ~= "" and note ~= "" then
			if note == title then score += 100
			elseif string.find(title, note, 1, true) or string.find(note, title, 1, true) then score += 60 end
		end
		-- Fuzzy keyword overlap
		if askText ~= "" and note ~= "" then
			local hits = 0
			for token in string.gmatch(note, "[%a_]+") do
				if #token >= 3 and string.find(askText, token, 1, true) then
					hits += 1
				end
			end
			score += hits
		end
		return score
	end

	local candidates = { step, step + 1, step - 1 }
	local bestTask, bestScore = nil, -1
	for _, idx in ipairs(candidates) do
		local task = cat.tasks[idx]
		local sc = scoreTask(task)
		if sc > bestScore then
			bestScore = sc
			bestTask = task
		end
	end

	-- If nothing matched by text, prefer step+1 when available (common stamp offset), else step.
	if bestScore <= 0 then
		bestTask = cat.tasks[step + 1] or cat.tasks[step] or bestTask
	end

	if type(bestTask) == "table" and type(bestTask.ask) == "table" then
		return bestTask.ask
	end
	return nil
end

local function activeQuests()
	local stamp = stampCard()
	local out = {}
	if type(stamp) ~= "table" then
		return out
	end
	if type(stamp.quests) == "table" then
		for _, q in ipairs(stamp.quests) do
			if type(q) == "table" then
				local have = tonumber(q.have) or 0
				local n = tonumber(q.n) or 1
				if q.ready == true or have < n then
					out[#out + 1] = q
				end
			end
		end
	end
	return out
end

-- Auto-sell must never eat a quest fish: bring/size quests read the bag, so
-- selling one flips the quest back to unfinished.
local function protectedFishIds()
	local set = {}
	for _, q in ipairs(activeQuests()) do
		if type(q) == "table" and q.ready == true then
			-- Ready quests are turn-in state; don't block selling on guessed fish ids.
		else
			local ask = questAsk(q)
			if type(ask) == "table" then
				local kind = tostring(ask.kind or "")
				local needsItem = kind == "bring" or kind == "bringSet" or kind == "size" or kind == "deliver" or kind == "give"
				if needsItem then
					if type(ask.id) == "string" then
						set[ask.id] = true
					end
					if type(ask.ids) == "table" then
						for _, id in ipairs(ask.ids) do
							if type(id) == "string" then
								set[id] = true
							end
						end
					end
					if type(ask.set) == "table" then
						for _, id in ipairs(ask.set) do
							if type(id) == "string" then
								set[id] = true
							end
						end
					end
				end
			else
				local id = resolveQuestFishId(q)
				if type(id) == "string" then
					set[id] = true
				end
			end
		end
	end
	return set
end

local function getQuestObjective(quest)
	if type(quest) ~= "table" then
		return nil
	end
	-- An intro step ("Say hello to Moss", asked=false) has no task yet; its
	-- step index would otherwise point at the cat's first fishing task.
	if quest.asked == false then
		return nil
	end
	if quest.ready == true then
		return nil
	end
	local need = questNeed(quest)
	if need <= 0 then
		return nil
	end
	local title = string.lower(tostring(quest.title or ""))
	local askText = string.lower(tostring(quest.ask or ""))
	local text = title .. "\n" .. askText
	local area = quest.area or LocalPlayer:GetAttribute("NextPlace")
	if type(area) ~= "string" or area == "" then
		area = playerArea()
	end

	local ask = questAsk(quest)

	-- Some asks name a specific water ("at" = bay / lagoon / pond). When the ask
	-- does not, look for a water word in the title ("Catch 6 in the lagoon").
	local water = nil
	if type(ask) == "table" then
		if type(ask.at) == "string" then
			water = ask.at
		elseif type(ask.water) == "string" then
			water = ask.water
		end
	end
	local askKind = type(ask) == "table" and string.lower(tostring(ask.kind or "")) or ""
	if type(water) ~= "string" and askKind ~= "crate" and askKind ~= "bring" then
		if string.find(text, "ice lake", 1, true) or area == "ice" then
			water = "ice"
		else
			for _, name in ipairs({ "lagoon", "harbour", "bay", "pond", "lake", "creek", "marsh", "deep" }) do
				if string.find(text, name, 1, true) then
					water = name
					break
				end
			end
		end
	elseif water == "lake" and area == "ice" then
		water = "ice"
	end

	local obj = {
		kind = "fish",
		need = need,
		have = tonumber(quest.have) or 0,
		n = tonumber(quest.n) or 1,
		area = area,
		water = water,
		title = quest.title,
		ask = ask,
	}

	if type(ask) == "table" then
		local kind = string.lower(tostring(ask.kind or ""))
		if type(ask.n) == "number" and ask.n > 0 then
			obj.n = ask.n
			obj.need = math.max(0, obj.n - obj.have)
		end
		if kind == "kinds" or kind == "kind" then
			obj.kinds = ask.ids
			obj.any = true
			if type(obj.kinds) ~= "table" then
				obj.kinds = nil
			end
			return obj
		elseif kind == "bring" then
			obj.fishId = ask.id
			obj.keep = ask.keep == true
			return obj
		elseif kind == "size" or kind == "big" then
			obj.fishId = ask.id
			local minSize = tonumber(ask.min)
			if minSize then
				obj.minCm = minSize * 25
			end
			local maxSize = tonumber(ask.max)
			if maxSize then
				obj.maxCm = maxSize * 25
			end
			return obj
		elseif kind == "crate" then
			-- Crates come out of the water like any other catch; just keep
			-- fishing the named area and the routine opens it after landing.
			obj.crate = ask.id
			obj.any = true
			return obj
		elseif kind == "catch" or kind == "heavy" or kind == "rare" or kind == "any" or kind == "huge" or kind == "version" then
			obj.any = true
			return obj
		elseif kind == "gimmick" or kind == "house" or kind == "piece" or kind == "buy" or kind == "place" or kind == "use" then
			-- Handled by gimmickStep/placeHouseGimmick, not by fishing.
			return nil
		end
	end

	-- Fallback: infer from the quest text when the raw ask is unavailable.
	local fishId = resolveQuestFishId(quest)
	local isFishing = fishId ~= nil
		or string.find(text, "catch", 1, true) ~= nil
		or string.find(text, "fish up", 1, true) ~= nil
		or string.find(text, "obtain", 1, true) ~= nil
		or string.find(text, "reel", 1, true) ~= nil
	if not isFishing then
		return nil
	end

	obj.fishId = fishId
	local minCm = tonumber(quest.minCm or quest.cm)
	if not minCm then
		local cm = string.match(text, "(%d+)%s*cm")
		if cm then
			minCm = tonumber(cm)
		end
	end
	obj.minCm = minCm
	obj.any = string.find(text, "any fish", 1, true) ~= nil
		or string.find(text, "anything", 1, true) ~= nil
		or string.find(text, "catch something", 1, true) ~= nil
	return obj
end

local function clearQuestTarget()
	STATE.questTarget = nil
	STATE.questSource = nil
end

local function setQuestTarget(source, quest)
	local obj = getQuestObjective(quest)
	if not obj then
		clearQuestTarget()
		return nil
	end
	obj.source = source
	obj.npc = quest.npc
	STATE.questTarget = obj
	STATE.questSource = source
	return obj
end

local function npcFolder()
	return workspace:FindFirstChild("Npcs") or workspace:FindFirstChild("NPCs")
end

local function findNpcModel(npcId)
	if type(npcId) ~= "string" or npcId == "" then
		return nil, nil
	end
	local folder = npcFolder()
	local model = folder and folder:FindFirstChild(npcId)
	if not model then
		return nil, nil
	end
	local part = model:FindFirstChild("HumanoidRootPart") or model:FindFirstChildWhichIsA("BasePart")
	return model, part
end

local function playerArea()
	local c = character()
	local hrp = c and c:FindFirstChild("HumanoidRootPart")
	if not hrp then
		return nil
	end
	return currentArea(hrp.Position)
end

-- Uses the game's own gate/travel remote instead of teleporting across areas.
local function travelToArea(area)
	if type(area) ~= "string" or area == "" then
		return false
	end
	if area == "icelake" then
		area = "ice"
	end
	if playerArea() == area then
		return true
	end
	local crescent = ReplicatedStorage:FindFirstChild("Crescent") or Shared:FindFirstChild("Crescent")
	local travel = crescent and crescent:FindFirstChild("Travel")
	if not travel or not travel:IsA("RemoteFunction") then
		return false
	end
	local ok, result = invokeTimed(function()
		return travel:InvokeServer(area)
	end, 6)
	if ok and type(result) == "table" and result.ok then
		setStatus("Travelling to " .. area .. "...")
		task.wait((tonumber(result.delay) or 0.4) + 1.5)
		return true
	end
	return false
end

local function getProfile()
	local profile = ReplicatedStorage:FindFirstChild("Profile")
	local get = profile and profile:FindFirstChild("Get")
	if not get or not get:IsA("RemoteFunction") then
		return nil
	end
	local ok, data = invokeTimed(function()
		return get:InvokeServer()
	end, 5)
	if ok and type(data) == "table" then
		return data
	end
	return nil
end

-- The server only lets a player sell while standing inside a keeper's ring.
-- RingCentre/RingRadius on the Npc model are exactly what HudSellRing uses,
-- so a short hop to that point is enough; no walking across the map.
local function sellSpot(area)
	local npcs = workspace:FindFirstChild("Npcs")
	local fallback = nil
	if npcs then
		for _, model in ipairs(npcs:GetChildren()) do
			local centre = model:GetAttribute("RingCentre")
			if typeof(centre) == "Vector3" then
				local stall = model:GetAttribute("Stall")
				if stall == area then
					return centre
				end
				if not fallback and stall == "town" then
					fallback = centre
				end
				fallback = fallback or centre
			end
		end
	end
	if fallback then
		return fallback
	end
	local stalls = workspace:FindFirstChild("ShopStalls")
	local stall = stalls and stalls:FindFirstChild("Stall_" .. tostring(area or "town"))
	local part = stall and stall:FindFirstChildWhichIsA("BasePart")
	return part and part.Position or nil
end

local function doAutoSell(force)
	if STATE.selling then
		return false
	end
	local shop = ReplicatedStorage:FindFirstChild("Shop")
	local sell = shop and shop:FindFirstChild("Sell")
	local sellAll = shop and shop:FindFirstChild("SellAll")
	local sellOne = shop and shop:FindFirstChild("SellOne")
	if not (sell and sell:IsA("RemoteFunction")) and not (sellAll and sellAll:IsA("RemoteFunction")) then
		return false
	end

	local profile = getProfile()
	if not profile or type(profile.bag) ~= "table" then
		return false
	end

	local protected = protectedFishIds()
	local uids = {}
	local hasProtectedInBag = false
	for _, entry in ipairs(profile.bag) do
		if type(entry) == "table" and tonumber(entry.u) then
			local id = tostring(entry.id or "")
			if protected[id] or entry.lock == true or entry.crate == true or isCrateId(id) then
				hasProtectedInBag = true
			else
				uids[#uids + 1] = entry.u
			end
		end
	end

	if #uids == 0 then
		return false
	end
	if not force and #uids < (tonumber(STATE.sellAt) or 3) then
		return false
	end

	STATE.selling = true
	local sold = 0
	local okRun, errRun = pcall(function()
		local seenRemote = shop and shop:FindFirstChild("Seen")
		if seenRemote and seenRemote:IsA("RemoteEvent") then
			pcall(function()
				seenRemote:FireServer()
			end)
		end

		-- Quick remote attempt first (works on some servers/contexts).
		if not hasProtectedInBag and sellAll and sellAll:IsA("RemoteFunction") then
			local ok, result = invokeTimed(function()
				return sellAll:InvokeServer()
			end, 6)
			if ok and type(result) == "number" and result > 0 then
				sold = result
				return
			end
		end
		if sold <= 0 and sell and sell:IsA("RemoteFunction") then
			local ok, result = invokeTimed(function()
				return sell:InvokeServer(uids)
			end, 6)
			if ok and type(result) == "number" and result > 0 then
				sold = result
				return
			end
		end

		-- Server usually requires standing in a shop sell ring. Do a single safe warp.
		local c = character()
		local hrp = c and c:FindFirstChild("HumanoidRootPart")
		if not hrp then
			return
		end

		local here = playerArea()
		local area = (type(here) == "string" and here ~= "") and here or "town"
		local spot = sellSpot(area) or sellSpot("town")
		if not spot then
			return
		end

		local savedCFrame = hrp.CFrame
		local savedVelocity = hrp.AssemblyLinearVelocity
		local savedFarm = STATE.farmArea

		setStatus("Selling " .. #uids .. " fish at shop...")
		hrp.CFrame = CFrame.new(spot + Vector3.new(0, 3, 0))
		hrp.AssemblyLinearVelocity = Vector3.zero
		task.wait(0.8)
		if seenRemote and seenRemote:IsA("RemoteEvent") then
			pcall(function()
				seenRemote:FireServer()
			end)
		end

		-- Try to sell while in ring.
		if not hasProtectedInBag and sellAll and sellAll:IsA("RemoteFunction") then
			local ok, result = invokeTimed(function()
				return sellAll:InvokeServer()
			end, 8)
			if ok and type(result) == "number" and result > 0 then
				sold = result
			end
		end
		if sold <= 0 and sell and sell:IsA("RemoteFunction") then
			local ok, result = invokeTimed(function()
				return sell:InvokeServer(uids)
			end, 8)
			if ok and type(result) == "number" and result > 0 then
				sold = result
			end
		end
		if sold <= 0 and sellOne and sellOne:IsA("RemoteFunction") then
			local total = 0
			for _, uid in ipairs(uids) do
				local ok, result = invokeTimed(function()
					return sellOne:InvokeServer(uid)
				end, 4)
				if ok and type(result) == "number" and result > 0 then
					total += result
				end
			end
			if total > 0 then
				sold = total
			end
		end

		-- Restore position (single warp back).
		pcall(function()
			local c2 = character()
			local hrp2 = c2 and c2:FindFirstChild("HumanoidRootPart")
			if hrp2 then
				hrp2.CFrame = savedCFrame
				hrp2.AssemblyLinearVelocity = savedVelocity
			end
		end)
		STATE.farmArea = savedFarm
	end)
	STATE.selling = false

	if not okRun then
		setStatus("Sell error: " .. tostring(errRun))
		return false
	end

	if sold > 0 then
		STATE.sold = (STATE.sold or 0) + sold
		setStatus(string.format("Sold for %d coins.", sold))
		refreshStats()
		return true
	end

	if hasProtectedInBag then
		setStatus("Sell skipped/partial: protected quest fish kept (no safe SellAll).")
	else
		setStatus("Sell failed (shop ring sell did not return coins).")
	end
	refreshStats()
	return false
end

STATE.doAutoSell = doAutoSell
STATE.protectedFishIds = protectedFishIds

local TALK_PREFERRED = {
	"yes",
	"accept",
	"take",
	"sure",
	"ok",
	"turnin",
	"turn_in",
	"stamp",
	"done",
	"help",
	"here",
	"next",
}

-- Drives Talk.Step through a whole conversation. Mainline cats answer the first
-- Step with text/options; secondary NPCs answer with nil because their dialogue
-- is opened through the Talk.Begin event, so the first Step is retried with the
-- preferred option instead of giving up.
local function talkToNpc(npcId, preferred)
	local talk = ReplicatedStorage:FindFirstChild("Talk")
	local step = talk and talk:FindFirstChild("Step")
	if not step or not step:IsA("RemoteFunction") then
		return false
	end
	local order = {}
	for _, id in ipairs(preferred or {}) do
		table.insert(order, id)
	end
	for _, id in ipairs(TALK_PREFERRED) do
		if not table.find(order, id) then
			table.insert(order, id)
		end
	end
	local function openOnce()
		local ok, reply = invokeTimed(function()
			return step:InvokeServer(npcId)
		end, 6)
		if ok and type(reply) == "table" then
			return reply
		end
		return nil
	end
	local reply = openOnce()
	if not reply then
		-- Secondary NPCs answer nil when they have nothing to say, but a stuck
		-- conversation also answers nil. Clear it once and retry.
		local leaveRemote = talk:FindFirstChild("Leave")
		if leaveRemote and leaveRemote:IsA("RemoteEvent") then
			pcall(function()
				leaveRemote:FireServer()
			end)
			task.wait(0.35)
		end
		reply = openOnce()
	end
	-- Still nil: genuinely nothing to say (secondary NPC mid-task). Never guess
	-- an option here, or the caller will think a turn-in happened.
	if type(reply) ~= "table" then
		return false
	end
	for _ = 1, 12 do
		if type(reply) ~= "table" then
			break
		end
		local choice = nil
		if type(reply.options) == "table" then
			local byId = {}
			for _, option in ipairs(reply.options) do
				if type(option) == "table" and option.id ~= nil then
					local id = tostring(option.id)
					local label = string.lower(tostring(option.label or option.text or option.name or ""))
					byId[id] = label
				end
			end
			for _, id in ipairs(order) do
				if byId[id] ~= nil then
					choice = id
					break
				end
			end
			-- Flexible match by label/id text (handles quest-specific option ids).
			if not choice then
				local bestId, bestScore = nil, -1
				for id, label in pairs(byId) do
					local text = string.lower(id) .. " " .. label
					local score = -1
					if string.find(text, "turn", 1, true) or string.find(text, "claim", 1, true) or string.find(text, "stamp", 1, true) or string.find(text, "reward", 1, true) then
						score = 100
					elseif string.find(text, "accept", 1, true) or string.find(text, "yes", 1, true) or string.find(text, "ok", 1, true) or string.find(text, "sure", 1, true) or string.find(text, "yeah", 1, true) then
						score = 90
					elseif string.find(text, "next", 1, true) or string.find(text, "continue", 1, true) or string.find(text, "done", 1, true) then
						score = 80
					elseif string.find(text, "bye", 1, true) or string.find(text, "leave", 1, true) or string.find(text, "cancel", 1, true) or string.find(text, "no", 1, true) then
						score = -100
					else
						score = 10
					end
					if score > bestScore then
						bestScore = score
						bestId = id
					end
				end
				if bestId and bestScore > 0 then
					choice = bestId
				end
			end
			if not choice then
				break
			end
		elseif type(reply.text) == "string" then
			choice = "next"
		else
			break
		end
		local nextOk, nextReply = invokeTimed(function()
			return step:InvokeServer(nil, choice)
		end, 6)
		if not nextOk then
			break
		end
		if type(nextReply) ~= "table" then
			reply = nextReply
			break
		end
		reply = nextReply
		task.wait(0.2)
	end
	local leave = talk:FindFirstChild("Leave")
	if leave and leave:IsA("RemoteEvent") then
		pcall(function()
			leave:FireServer()
		end)
	end
	return true
end

-- Finds a floor tile next to the NPC, on the player's side, so the hop lands
-- on solid ground. The server refuses to start a conversation while the
-- Humanoid reports FloorMaterial == Air, which is why talking mid-air failed.
local function standingSpot(part)
	local p = part.Position
	local c = character()
	local hrp = c and c:FindFirstChild("HumanoidRootPart")
	local from = hrp and hrp.Position or p
	local dir = (from - p) * Vector3.new(1, 0, 1)
	if dir.Magnitude < 1 then
		dir = Vector3.new(0, 0, 1)
	else
		dir = dir.Unit
	end
	local base = math.atan2(dir.Z, dir.X)
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = { workspace:FindFirstChild("Npcs"), c }
	params.IgnoreWater = true
	local angles = { 0, 1, -1, 2, -2, 3, -3, 4 }
	for _, radius in ipairs({ 2.5, 3.5, 4.5, 5.5 }) do
		for _, k in ipairs(angles) do
			local ang = base + k * (math.pi / 4)
			local x = p.X + math.cos(ang) * radius
			local z = p.Z + math.sin(ang) * radius
			local hit = workspace:Raycast(Vector3.new(x, p.Y + 20, z), Vector3.new(0, -60, 0), params)
			-- Ignore roof/ceiling surfaces above NPC level (common in caves).
			if hit and hit.Normal.Y > 0.7 and hit.Position.Y <= p.Y + 5 then
				return CFrame.lookAt(hit.Position + Vector3.new(0, 3, 0), Vector3.new(p.X, hit.Position.Y + 3, p.Z))
			end
		end
	end
	return nil
end

local function goTalkTo(npcId, preferred)
	local model, part = findNpcModel(npcId)
	local area = model and model:GetAttribute("Area")
	if type(area) == "string" and area ~= "" and playerArea() ~= area then
		travelToArea(area)
		task.wait(0.6)
		model, part = findNpcModel(npcId)
	end
	if not part then
		task.wait(1.2)
		model, part = findNpcModel(npcId)
	end
	if not part then
		return false
	end
	local c = character()
	local hrp = c and c:FindFirstChild("HumanoidRootPart")
	local hum = c and c:FindFirstChildOfClass("Humanoid")
	if not hrp then
		return false
	end
	local spot = standingSpot(part)
	if not spot then
		spot = CFrame.lookAt(part.Position + Vector3.new(0, 3, 3), part.Position)
	end
	hrp.CFrame = spot
	hrp.AssemblyLinearVelocity = Vector3.zero
	-- Let the Humanoid register a floor before the server is asked to talk.
	for _ = 1, 15 do
		if not hum or hum.FloorMaterial ~= Enum.Material.Air then
			break
		end
		task.wait(0.1)
	end
	task.wait(0.2)
	return talkToNpc(npcId, preferred)
end

local function houseGimmickPart(piece)
	local rooms = workspace:FindFirstChild("HouseRooms")
	if not rooms then
		return nil
	end
	for _, d in ipairs(rooms:GetDescendants()) do
		if d:IsA("BasePart") and d:GetAttribute("ItemId") == piece then
			return d
		end
	end
	return nil
end

local function firstFishUnique()
	local profile = ReplicatedStorage:FindFirstChild("Profile")
	local get = profile and profile:FindFirstChild("Get")
	if not get or not get:IsA("RemoteFunction") then
		return nil
	end
	local ok, data = invokeTimed(function()
		return get:InvokeServer()
	end, 5)
	if not ok or type(data) ~= "table" or type(data.bag) ~= "table" then
		return nil
	end
	for _, entry in ipairs(data.bag) do
		if type(entry) == "table" then
			local id = entry.id
			local u = tonumber(entry.u)
			if type(id) == "string" and string.sub(id, 1, 4) ~= "item" and u then
				return u
			end
		end
	end
	return nil
end

local function firstRecordId()
	local records = Shared:FindFirstChild("Records")
	if not records then
		return nil
	end
	local ok, module = pcall(function()
		return requireModule(records)
	end)
	if ok and type(module) == "table" and type(module.list) == "table" then
		local first = module.list[1]
		if type(first) == "table" and type(first.id) == "string" then
			return first.id
		end
	end
	return nil
end

-- Brew pots need a fish, record players need a tune. Both call Houses.Edit.
local function useHouseGimmick(piece)
	local part = houseGimmickPart(piece)
	local houses = ReplicatedStorage:FindFirstChild("Houses")
	local edit = houses and houses:FindFirstChild("Edit")
	if not edit or not edit:IsA("RemoteFunction") or not part then
		return false
	end
	local u = part:GetAttribute("PlacedU")
	local kind = part:GetAttribute("Gimmick")
	-- The fish tank has no Gimmick attribute on its part, so fall back to the
	-- shared gimmick definition ("use" = brew / tunes / tank / cradle).
	if type(kind) ~= "string" or kind == "" then
		local gq = Shared:FindFirstChild("GimmickQuests")
		if gq then
			local okMod, mod = pcall(function()
				return requireModule(gq)
			end)
			if okMod and type(mod) == "table" and type(mod.of) == "table" and type(mod.of[piece]) == "table" then
				kind = mod.of[piece].use
			end
		end
	end
	if kind == "brew" then
		local fish = firstFishUnique()
		if not fish then
			return false
		end
		local ok, result = invokeTimed(function()
			return edit:InvokeServer("brew", {confirm = true, u = u, fish = fish})
		end, 6)
		return ok and type(result) == "table" and result.ok == true
	end
	if kind == "tunes" or kind == "tune" then
		local tune = firstRecordId()
		if not tune then
			return false
		end
		local ok, result = invokeTimed(function()
			return edit:InvokeServer("tune", {u = u, tune = tune})
		end, 6)
		return ok and type(result) == "table" and result.ok == true
	end
	-- Fish tank / crystal cradle both want a bag fish; Houses.Edit names the
	-- call differently for each ("tankPut" vs "cradleIn").
	if kind == "tank" or kind == "cradle" then
		local fish = firstFishUnique()
		if not fish then
			return false
		end
		local ok, result = invokeTimed(function()
			if kind == "tank" then
				return edit:InvokeServer("tankPut", {tank = u, bag = fish})
			end
			return edit:InvokeServer("cradleIn", {confirm = true, u = u, fish = fish})
		end, 6)
		return ok and type(result) == "table" and result.ok == true
	end
	return false
end

-- Free quest pieces are bought through the house editor, not the fish shop.
-- HudHouse calls Edit:InvokeServer("buy", {id = piece, what = "item"}); the
-- server waives the price while that piece is in GimmickClaim.
local function claimHouseGimmick(piece)
	local houses = ReplicatedStorage:FindFirstChild("Houses")
	local edit = houses and houses:FindFirstChild("Edit")
	if not edit or not edit:IsA("RemoteFunction") then
		return false
	end
	local ok, result = invokeTimed(function()
		return edit:InvokeServer("buy", {id = piece, what = "item"})
	end, 8)
	if not ok then
		return false
	end
	return type(result) == "table" and result.ok == true
end

local function placeHouseGimmick(piece)
	local houses = ReplicatedStorage:FindFirstChild("Houses")
	local home = houses and houses:FindFirstChild("Home")
	local back = houses and houses:FindFirstChild("Back")
	local edit = houses and houses:FindFirstChild("Edit")
	if not (home and edit) then
		return false
	end
	invokeTimed(function()
		return home:InvokeServer()
	end, 8)
	task.wait(2.5)
	local placed = false
	-- Walk the floor grid; other furniture already occupies some cells and the
	-- server rejects overlapping placements with {ok=false, why="fits"}.
	for x = 0, 8 do
		for z = 0, 8 do
			local ok, result = invokeTimed(function()
				return edit:InvokeServer("place", {room = "main", p = {i = piece, x = x, z = z, r = 0}})
			end, 6)
			if ok and type(result) == "table" and result.ok == true then
				placed = true
				break
			end
			task.wait(0.1)
		end
		if placed then
			break
		end
	end
	if back then
		invokeTimed(function()
			return back:InvokeServer()
		end, 8)
		task.wait(1.5)
	end
	return placed
end

local function visitHouse(fn)
	local houses = ReplicatedStorage:FindFirstChild("Houses")
	local home = houses and houses:FindFirstChild("Home")
	local back = houses and houses:FindFirstChild("Back")
	if not home then
		return fn()
	end
	invokeTimed(function()
		return home:InvokeServer()
	end, 8)
	task.wait(2.5)
	local ok, result = pcall(fn)
	if back then
		invokeTimed(function()
			return back:InvokeServer()
		end, 8)
		task.wait(1.2)
	end
	return ok and result
end

-- stage 1 = claim at the shop, 2 = owned but not placed, 3 = placed and needs
-- its one-time use (brew a fish / play a record).
local function housePlacedCount(house, piece)
	local count = 0
	if type(house) ~= "table" or type(house.rooms) ~= "table" then
		return 0
	end
	for _, room in pairs(house.rooms) do
		local items = type(room) == "table" and room.items or nil
		if type(items) == "table" then
			for _, item in ipairs(items) do
				if type(item) == "table" and item.i == piece then
					count = count + 1
				end
			end
		end
	end
	return count
end

-- Reads the live profile to work out which gimmick stage a piece is on. This
-- is the same logic as Shared.GimmickQuests.stage, but forced (the quest-chain
-- guard hides the piece from GimmickQuests.open while a cat owns the step).
local function gimmickStageNow(piece)
	local data = getProfile()
	if type(data) ~= "table" then
		return nil
	end
	local flags = type(data.flags) == "table" and data.flags or {}
	if flags["gq_used_" .. piece] == true then
		return 4
	end
	local house = type(data.house) == "table" and data.house or {}
	if housePlacedCount(house, piece) >= 1 then
		return 3
	end
	local owned = type(data.furniture) == "table" and tonumber(data.furniture[piece]) or 0
	if (owned or 0) >= 1 then
		return 2
	end
	return 1
end

local function gimmickQuestStep(piece)
	local stage = gimmickStageNow(piece)
	if not stage then
		return false
	end
	if stage == 1 then
		setStatus("Claiming " .. piece .. "...")
		return claimHouseGimmick(piece)
	elseif stage == 2 then
		setStatus("Placing " .. piece .. " in your house...")
		return placeHouseGimmick(piece)
	elseif stage == 3 then
		setStatus("Using " .. piece .. "...")
		return visitHouse(function()
			return useHouseGimmick(piece)
		end)
	end
	return false
end

local function gimmickStep(stamp)
	if type(stamp.gimmicks) ~= "table" then
		return false
	end
	for _, g in ipairs(stamp.gimmicks) do
		if type(g) == "table" then
			local piece = g.piece or g.id
			local stage = tonumber(g.stage) or 0
			if type(piece) == "string" and stage >= 1 and stage <= 3 then
				if stage <= 1 or (g.claim == true and not houseGimmickPart(piece)) then
					local area = g.area
					if type(area) == "string" and area ~= "" and playerArea() ~= area then
						travelToArea(area)
					end
					return claimHouseGimmick(piece)
				end
				if stage == 2 then
					return placeHouseGimmick(piece)
				end
				if useHouseGimmick(piece) then
					return true
				end
				-- The piece only streams in inside the house, so fetch it first.
				local houses = ReplicatedStorage:FindFirstChild("Houses")
				local home = houses and houses:FindFirstChild("Home")
				local back = houses and houses:FindFirstChild("Back")
				if not home then
					return false
				end
				invokeTimed(function()
					return home:InvokeServer()
				end, 8)
				task.wait(2.5)
				local done = useHouseGimmick(piece)
				if back then
					invokeTimed(function()
						return back:InvokeServer()
					end, 8)
					task.wait(1.2)
				end
				return done
			end
		end
	end
	return false
end

-- StampCard.quest drops the npc/step fields, so prefer the matching entry in
-- StampCard.quests; that is what carries the task-chain index we need.
local function mainQuestEntry(stamp)
	local entry = nil
	if type(stamp.quests) == "table" then
		for _, q in ipairs(stamp.quests) do
			if type(q) == "table" and q.id == "main" then
				entry = q
				break
			end
		end
	end
	if not entry and type(stamp.quest) == "table" then
		entry = {}
		for k, v in pairs(stamp.quest) do
			entry[k] = v
		end
		entry.id = "main"
	end
	if type(entry) ~= "table" then
		return nil
	end
	-- StampCard.quest drops npc/step, while StampCard.list's main entry still
	-- carries who/area. Merge the missing bits so travel and talk work.
	if type(stamp.list) == "table" then
		for _, q in ipairs(stamp.list) do
			if type(q) == "table" and q.id == "main" then
				for _, k in ipairs({ "who", "area", "ready", "have", "n", "title", "asked" }) do
					if entry[k] == nil and q[k] ~= nil then
						entry[k] = q[k]
					end
				end
				break
			end
		end
	end
	if entry.npc == nil and type(entry.who) == "string" then
		entry.npc = npcIdForName(entry.who)
	end
	entry.npc = entry.npc or LocalPlayer:GetAttribute("NextNpc")
	entry.area = entry.area or LocalPlayer:GetAttribute("NextPlace")
	return entry
end

local function activeHouseGimmick()
	local stamp = stampCard()
	if not stamp then
		return nil
	end
	local quest = mainQuestEntry(stamp)
	local ask = questAsk(quest)
	if type(ask) == "table"
		and string.lower(tostring(ask.kind or "")) == "gimmick"
		and quest and quest.asked ~= false then
		local piece = ask.what or ask.id
		if type(piece) == "string" then
			local stage = gimmickStageNow(piece)
			if stage and stage ~= 4 then
				return piece, stage
			end
		end
	end
	if type(stamp.gimmicks) == "table" then
		for _, g in ipairs(stamp.gimmicks) do
			if type(g) == "table" then
				local piece = g.piece or g.id
				local stage = tonumber(g.stage) or 0
				if type(piece) == "string" and stage >= 1 and stage <= 3 then
					local realStage = gimmickStageNow(piece) or stage
					if realStage ~= 4 then
						return piece, realStage
					end
				end
			end
		end
	end
	return nil
end

-- Stable fingerprint of a quest entry, used to prove a turn-in actually landed
-- instead of trusting the Talk remote's reply.
local function questKey(q)
	if type(q) ~= "table" then
		return "none"
	end
	return table.concat({
		tostring(q.id),
		tostring(q.npc),
		tostring(q.step),
		tostring(q.have),
		tostring(q.ready),
		tostring(q.asked),
		tostring(q.title),
	}, "|")
end

-- Polls the StampCard until the given quest's fingerprint changes (turn-in,
-- step advance, quest swap) or the timeout expires.
local function waitForQuestChange(kind, id, before, secs)
	local deadline = os.clock() + (secs or 2)
	local last = before
	while os.clock() < deadline do
		task.wait(0.2)
		local stamp = stampCard()
		if stamp then
			local q
			if kind == "main" then
				q = mainQuestEntry(stamp)
			else
				for _, e in ipairs(stamp.quests or {}) do
					if type(e) == "table" and e.id == id then
						q = e
						break
					end
				end
			end
			last = questKey(q)
			if last ~= before then
				return true, last
			end
		end
	end
	return false, last
end

local function isGateQuest(quest)
	if type(quest) ~= "table" then
		return false
	end
	local text = string.lower(tostring(quest.title or "") .. " " .. tostring(quest.ask or ""))
	local hasGate = string.find(text, "gate", 1, true) ~= nil
	local hasOpen = string.find(text, "open", 1, true) ~= nil or string.find(text, "unlock", 1, true) ~= nil
	if hasGate and hasOpen then
		return true
	end
	local ask = questAsk(quest)
	if type(ask) == "table" then
		local kind = string.lower(tostring(ask.kind or ""))
		if kind == "gate" or kind == "open" or kind == "unlock" then
			return true
		end
	end
	return false
end

local function triggerGateOpen(quest)
	local wantedArea = quest and (quest.area or quest.place)
	local prompt = nil
	local promptPos = nil
	for _, inst in ipairs(workspace:GetDescendants()) do
		if inst:IsA("ProximityPrompt") then
			local name = string.lower(inst.Name)
			local action = string.lower(tostring(inst.ActionText or ""))
			local obj = string.lower(tostring(inst.ObjectText or ""))
			local isGate = string.find(name, "gate", 1, true) or string.find(obj, "gate", 1, true)
			local isOpen = string.find(action, "open", 1, true) or string.find(action, "unlock", 1, true)
			local isSoon = string.find(action, "soon", 1, true) or string.find(obj, "soon", 1, true)
			if inst.Enabled and isGate and isOpen and not isSoon then
				local parent = inst.Parent
				local pos = nil
				if parent and parent:IsA("BasePart") then
					pos = parent.Position
				elseif parent and parent:IsA("Attachment") then
					pos = parent.WorldPosition
				end
				if pos then
					-- Prefer gate in quest area when we can infer it, otherwise take first enabled.
					if not prompt then
						prompt = inst
						promptPos = pos
					end
					if type(wantedArea) == "string" and wantedArea ~= "" then
						-- loose area match via nearby gate model name/path
						local p = inst:FindFirstAncestorOfClass("Model")
						local pname = string.lower((p and p.Name) or "")
						if string.find(pname, wantedArea, 1, true) then
							prompt = inst
							promptPos = pos
							break
						end
					end
				end
			end
		end
	end

	if not prompt or not promptPos then
		setStatus("Gate quest: no enabled gate prompt found.")
		return false
	end

	local c = character()
	local hrp = c and c:FindFirstChild("HumanoidRootPart")
	if not hrp then
		return false
	end

	-- Travel to quest area first when possible.
	if type(wantedArea) == "string" and wantedArea ~= "" and playerArea() ~= wantedArea then
		pcall(travelToArea, wantedArea)
	end

	setStatus("Opening gate: " .. tostring(prompt.ObjectText or prompt.Name))
	hrp.CFrame = CFrame.new(promptPos + Vector3.new(0, 3, 0))
	hrp.AssemblyLinearVelocity = Vector3.zero
	task.wait(0.4)

	-- Executor-native prompt trigger if available.
	local fired = false
	if type(fireproximityprompt) == "function" then
		local ok = pcall(function()
			fireproximityprompt(prompt)
		end)
		fired = ok
	end

	-- Fallback: nudge into range and wait.
	if not fired then
		hrp.CFrame = CFrame.new(promptPos + Vector3.new(0, 2, 0))
		task.wait(0.5)
	end

	task.wait(1.0)
	clearQuestTarget()
	return true
end

local function mainQuestStep()
	local stamp = stampCard()
	if not stamp then
		return false
	end
	local quest = mainQuestEntry(stamp)

	-- Mainline house quests ("free fish tank at Shelly's stall") do not appear
	-- in StampCard.gimmicks while the cat chain owns them; the ask on the cat's
	-- current task says which piece to claim, place and use.
	local ask = questAsk(quest)
	if type(ask) == "table"
		and string.lower(tostring(ask.kind or "")) == "gimmick"
		and quest.asked ~= false then
		local piece = ask.what or ask.id
		if type(piece) == "string" then
			local stage = gimmickStageNow(piece)
			-- Stage 4 means the piece is already claimed, placed and used; the
			-- only thing left is the normal turn-in below.
			if stage ~= 4 then
				setStatus("House quest: " .. piece)
				if gimmickQuestStep(piece) then
					STATE.quests = (STATE.quests or 0) + 1
					clearQuestTarget()
					return true
				end
				return false
			end
		end
	end

	if gimmickStep(stamp) then
		STATE.quests = (STATE.quests or 0) + 1
		clearQuestTarget()
		return true
	end
	if type(quest) ~= "table" then
		clearQuestTarget()
		return false
	end

	local npcId = quest.npc
	local place = quest.area

	-- Intro steps ("Say hello to Moss") arrive with asked=false. Talk to the
	-- NPC to accept the chain before any objective/turn-in logic runs.
	if quest.asked == false then
		if type(place) == "string" and place ~= "" and playerArea() ~= place then
			travelToArea(place)
		end
		if type(npcId) == "string" then
			setStatus("Starting: " .. tostring(quest.title or "quest"))
			local before = questKey(quest)
			if goTalkTo(npcId, { "hello", "hi", "yes", "ok", "sure", "next", "here", "accept" }) then
				if waitForQuestChange("main", "main", before, 2.5) then
					clearQuestTarget()
					return true
				end
			end
		end
		return false
	end

	if isGateQuest(quest) then
		setStatus("Gate quest: " .. tostring(quest.title or "opening gate"))
		local before = questKey(quest)
		if triggerGateOpen(quest) then
			if waitForQuestChange("main", "main", before, 4) then
				STATE.quests = (STATE.quests or 0) + 1
			end
			clearQuestTarget()
			return true
		end
		return false
	end

	local obj = setQuestTarget("main", quest)
	if obj then
		-- Travel to the quest's area and let the autofarm catch the required fish.
		if type(obj.area) == "string" and obj.area ~= "" and playerArea() ~= obj.area then
			travelToArea(obj.area)
		end
		setStatus(string.format("Quest fishing: %s (%d/%d)", tostring(obj.fishId or obj.title or "fish"), obj.have, obj.n))
		return false
	end

	-- No fishing objective; if ready, turn in.
	if quest.ready ~= true then
		return false
	end
	if type(npcId) ~= "string" then
		return false
	end
	if type(place) == "string" and place ~= "" and playerArea() ~= place then
		travelToArea(place)
	end
	setStatus("Turning in: " .. tostring(quest.title or "quest"))
	local before = questKey(quest)
	for attempt = 1, 2 do
		local talked = goTalkTo(npcId, { "yes", "turnin", "turn_in", "stamp", "claim", "done", "ok", "next" })
		if talked and waitForQuestChange("main", "main", before, 4) then
			STATE.quests = (STATE.quests or 0) + 1
			clearQuestTarget()
			return true
		end
		if attempt < 2 then
			setStatus("Retrying turn-in: " .. tostring(quest.title or "quest"))
			task.wait(0.8)
		end
	end
	setStatus("Talked to " .. npcId .. " but the main quest did not advance.")
	return false
end

-- turnInOnly: a ready side quest can still be handed in while the mainline
-- owns the fishing target, so the two chains do not block each other.
local function sideQuestStep(turnInOnly)
	local stamp = stampCard()
	-- StampCard.quests carries npc + step (needed to read the raw ask); the
	-- shorter StampCard.list entries are only a fallback.
	local sideQuests = {}
	if stamp then
		if type(stamp.quests) == "table" then
			for _, q in ipairs(stamp.quests) do
				if type(q) == "table" and type(q.id) == "string" then
					if q.side == true or string.sub(q.id, 1, 5) == "side:" then
						sideQuests[#sideQuests + 1] = q
					end
				end
			end
		end
		if #sideQuests == 0 and type(stamp.list) == "table" then
			local byId = {}
			if type(stamp.quests) == "table" then
				for _, q in ipairs(stamp.quests) do
					if type(q) == "table" and type(q.id) == "string" then
						byId[q.id] = q
					end
				end
			end
			for _, q in ipairs(stamp.list) do
				if type(q) == "table" and q.kind == "side" then
					sideQuests[#sideQuests + 1] = byId[q.id] or q
				end
			end
		end
	end

	-- First pass: ready side quests get turned in.
	for _, q in ipairs(sideQuests) do
		if q.ready == true then
			local questId = tostring(q.id or "")
			local npcId = q.npc or string.gsub(questId, "^side:", "")
			if type(npcId) == "string" and npcId ~= "" then
				setStatus("Side turn-in: " .. tostring(q.title or npcId))
				local before = questKey(q)
				for attempt = 1, 2 do
					local talked = goTalkTo(npcId, { "yes", "turnin", "turn_in", "claim", "done", "ok", "here", "next" })
					if talked and waitForQuestChange("side", questId, before, 4) then
						STATE.quests = (STATE.quests or 0) + 1
						clearQuestTarget()
						return true
					end
					if attempt < 2 then
						task.wait(0.8)
					end
				end
				setStatus("Talked to " .. npcId .. " but the side quest did not advance.")
			end
		end
	end

	-- Second pass: active fishing objective from side quests. Skipped when the
	-- mainline already owns the target, so the two do not fight over the water.
	if not turnInOnly then
		for _, q in ipairs(sideQuests) do
			local obj = setQuestTarget("side", q)
			if obj then
				if type(obj.area) == "string" and obj.area ~= "" and playerArea() ~= obj.area then
					travelToArea(obj.area)
				end
				setStatus(string.format("Side fishing: %s (%d/%d)", tostring(obj.fishId or obj.title or "fish"), obj.have, obj.n))
				return false
			end
		end
	end

	-- Fallback: marks with request/offer - go talk to accept/start.
	local marks = decodeAttrJson("QuestMarks")
	if type(marks) ~= "table" then
		if not STATE.autoQuestMain then clearQuestTarget() end
		return false
	end
	for npcId, kind in pairs(marks) do
		if type(npcId) == "string" and string.sub(npcId, 1, 2) == "s_" then
			local k = string.lower(tostring(kind))
			if k == "request" or k == "offer" or k == "available" or k == "?" then
				setStatus("Side request: " .. npcId .. " (" .. tostring(kind) .. ")")
				if goTalkTo(npcId, {"yes", "accept", "ok", "sure", "take", "help", "next"}) then
					STATE.quests = (STATE.quests or 0) + 1
					return true
				end
			end
		end
	end
	if not STATE.autoQuestMain then
		clearQuestTarget()
	end
	return false
end

local function doAutoQuestStep()
	local did = false
	local prevTarget = STATE.questTarget
	local prevSource = STATE.questSource
	clearQuestTarget()
	if STATE.autoQuestMain then
		local ok, res = pcall(mainQuestStep)
		if ok then
			did = res and true or false
		else
			STATE.questDbg = "mainErr:" .. tostring(res)
			warn("[MeowAuto] mainQuestStep error: " .. tostring(res))
		end
	end
	if STATE.autoQuestSide then
		local mainTarget = STATE.autoQuestMain and STATE.questTarget and STATE.questSource == "main"
		local ok, res = pcall(sideQuestStep, mainTarget)
		if ok then
			did = (res and true) or did
		else
			STATE.questDbg = "sideErr:" .. tostring(res)
			warn("[MeowAuto] sideQuestStep error: " .. tostring(res))
		end
	end
	-- If nothing was resolved but we had a valid fishing target before, keep it
	-- so autofarm doesn't lose quest direction on a transient error.
	if not did and not STATE.questTarget and type(prevTarget) == "table" then
		STATE.questTarget = prevTarget
		STATE.questSource = prevSource
	end
	if did and STATE.enabled and not STATE.questTarget then
		local farm = STATE.farmArea
		if type(farm) == "string" and farm ~= "" and playerArea() ~= farm then
			pcall(travelToArea, farm)
		end
	end
	return did
end

local function ensureQuestDriver()
	if STATE.questDriverRunning then
		return
	end
	STATE.questDriverRunning = true
	task.spawn(function()
		while STATE.autoQuestMain or STATE.autoQuestSide do
			if STATE.enabled then
				-- Main autofarm loop is running; it already handles quest stepping/fishing.
				STATE.questFishing = false
				for _ = 1, 10 do
					if not (STATE.autoQuestMain or STATE.autoQuestSide) or not STATE.enabled then break end
					task.wait(1)
				end
			else
				-- Auto-quest is on but autofarm isn't. Drive quest steps and, when a
				-- fishing objective is active, run fishing cycles so quests actually complete.
				local okStep, stepErr = pcall(doAutoQuestStep)
				if not okStep then
					STATE.questDbg = "driverErr:" .. tostring(stepErr)
					warn("[MeowAuto] quest driver step error: " .. tostring(stepErr))
				end

				if STATE.questTarget then
					STATE.questFishing = true
					snapshotClientState()
					local okCycle, cycleErr = pcall(fishingCycle)
					STATE.questFishing = false
					if not okCycle then
						STATE.questDbg = "driverCycleErr:" .. tostring(cycleErr)
						warn("[MeowAuto] quest driver cycle error: " .. tostring(cycleErr))
						softReset()
						task.wait(1.5)
					end
				else
					STATE.questFishing = false
					-- No fishing target right now (turn-in/travel/action may have happened,
					-- or quest needs no fishing). Poll again shortly.
					for _ = 1, 4 do
						if not (STATE.autoQuestMain or STATE.autoQuestSide) or STATE.enabled then break end
						task.wait(1)
					end
				end
			end
		end
		STATE.questFishing = false
		STATE.questDriverRunning = false
	end)
end

STATE.ensureQuestDriver = ensureQuestDriver

-- Exposed for live testing; harmless to leave in.
STATE.stampCard = stampCard
STATE.travelToArea = travelToArea
STATE.goTalkTo = goTalkTo
STATE.doAutoQuestStep = doAutoQuestStep
STATE.mainQuestStep = mainQuestStep
STATE.sideQuestStep = sideQuestStep
STATE.getQuestObjective = getQuestObjective
STATE.gimmickQuestStep = gimmickQuestStep
STATE.gimmickStageNow = gimmickStageNow
STATE.claimHouseGimmick = claimHouseGimmick
STATE.placeHouseGimmick = placeHouseGimmick
STATE.useHouseGimmick = useHouseGimmick
STATE.questTarget = STATE.questTarget

STATE.cleanup = function()
	STATE.enabled = false
	STATE.autoSell = false
	STATE.autoQuest = false
	STATE.autoQuestMain = false
	STATE.autoQuestSide = false
	pcall(setJesus, false)
	pcall(setAntiLag, false)
	pcall(setFly, false)
	pcall(setNoclip, false)
	pcall(set3DRenderingDisabled, false)
	pcall(setAntiAfk, false)
	pcall(function() setWalkSpeed(16) end)
	disconnectAll()
	cleanupFishing()
end

-- ============================
-- Extras
-- ============================
-- HUD overlay, rare alarms, Discord webhook, rarity lock, Wren daily
-- claim, event radar and mythic hot-spot travel. Everything is wrapped:
-- if Drawing or HTTP is unavailable the farm simply stays quiet.

local EX = {
	rarityLock = false,
	minRarity = "rare",
	rareAlarm = true,
	hud = false,
	autoWren = true,
	mythicHunter = false,
	webhook = "",
	catches = 0,
	skips = 0,
	streak = 0,
	bestRank = 0,
	bestName = "",
	bestRarity = "",
	lastLine = "nothing yet",
	coins0 = nil,
	coinsNow = nil,
}
STATE.extras = EX
STATE.sessionStart = os.clock()

local WS = game:GetService("Workspace")

local RARITY_RANK = {
	common = 1, uncommon = 2, rare = 3, epic = 4,
	legend = 5, mythic = 6, event = 6, wonder = 7,
}

local function rarityRank(name)
	return RARITY_RANK[tostring(name or "common")] or 1
end

-- Config persistence
local CFG_FILE = "MeowFarmConfig.json"
local function saveCfg()
	pcall(function()
		writefile(CFG_FILE, HttpService:JSONEncode({
			rarityLock = EX.rarityLock,
			minRarity = EX.minRarity,
			rareAlarm = EX.rareAlarm,
			hud = EX.hud,
			autoWren = EX.autoWren,
			mythicHunter = EX.mythicHunter,
			webhook = EX.webhook,
		}))
	end)
end
STATE.saveCfg = saveCfg
pcall(function()
	if type(isfile) == "function" and isfile(CFG_FILE) then
		local data = HttpService:JSONDecode(readfile(CFG_FILE))
		if type(data) == "table" then
			if type(data.rarityLock) == "boolean" then EX.rarityLock = data.rarityLock end
			if type(data.minRarity) == "string" then EX.minRarity = data.minRarity end
			if type(data.rareAlarm) == "boolean" then EX.rareAlarm = data.rareAlarm end
			if type(data.hud) == "boolean" then EX.hud = data.hud end
			if type(data.autoWren) == "boolean" then EX.autoWren = data.autoWren end
			if type(data.mythicHunter) == "boolean" then EX.mythicHunter = data.mythicHunter end
			if type(data.webhook) == "string" then EX.webhook = data.webhook end
		end
	end
end)

-- Drawing
local HUD = { built = false, ok = false, bg = nil, lines = {} }
local ALARM = { built = false, obj = nil, seq = 0 }

local function setDraw(obj, props)
	for k, v in pairs(props) do
		pcall(function()
			obj[k] = v
		end)
	end
end

local function buildHudPanel()
	if HUD.built then
		return HUD.ok
	end
	HUD.built = true
	if type(Drawing) ~= "table" then
		return false
	end
	local okB, bg = pcall(function() return Drawing.new("Square") end)
	if not okB or not bg then
		return false
	end
	setDraw(bg, {
		Position = Vector2.new(12, 82),
		Size = Vector2.new(348, 140),
		Color = Color3.fromRGB(12, 12, 16),
		Transparency = 0.32,
		Filled = true,
		Visible = false,
	})
	HUD.bg = bg
	for i = 1, 7 do
		local okT, t = pcall(function() return Drawing.new("Text") end)
		if not okT or not t then
			HUD.ok = false
			return false
		end
		setDraw(t, {
			Position = Vector2.new(20, 88 + (i - 1) * 18),
			Size = 14,
			Color = i == 1 and Color3.fromRGB(255, 214, 120) or Color3.fromRGB(238, 238, 230),
			Outline = true,
			OutlineColor = Color3.fromRGB(0, 0, 0),
			Transparency = 0,
			Visible = false,
			Text = "",
		})
		HUD.lines[i] = t
	end
	HUD.ok = true
	return HUD.ok
end

local function ensureAlarm()
	if ALARM.built then
		return ALARM.obj ~= nil
	end
	ALARM.built = true
	if type(Drawing) ~= "table" then
		return false
	end
	local ok, obj = pcall(function() return Drawing.new("Text") end)
	if not ok or not obj then
		return false
	end
	setDraw(obj, {
		Size = 26,
		Color = Color3.fromRGB(255, 214, 90),
		Outline = true,
		OutlineColor = Color3.fromRGB(0, 0, 0),
		Transparency = 0,
		Visible = false,
		Text = "",
	})
	ALARM.obj = obj
	return true
end

local function fmtDur(sec)
	sec = math.floor(sec or 0)
	return string.format("%d:%02d", sec // 60, sec % 60)
end

local function eventLine()
	local raw = WS:GetAttribute("EventClockNext")
	if type(raw) ~= "string" then
		return "unknown"
	end
	local kind, ts = raw:match("^(%w+)|([%d%.]+)")
	local t = tonumber(ts)
	if not t or not kind then
		return "unknown"
	end
	local now = os.time()
	local guard = 0
	while t + 450 <= now and guard < 5000 do
		t = t + 450
		guard = guard + 1
	end
	if now >= t and now < t + 300 then
		local rem = math.floor(t + 300 - now)
		return string.format("%s LIVE %dm%02ds", string.upper(kind), rem // 60, rem % 60)
	end
	local nxt = (now >= t + 300) and (t + 450) or t
	local rem = math.max(0, math.floor(nxt - now))
	return string.format("%s in %dm%02ds", string.upper(kind), rem // 60, rem % 60)
end

local function luckLine()
	local brew = tostring(LocalPlayer:GetAttribute("BrewLuck") or "")
	local mult = brew:match("|([%d%.]+)")
	local charm = tonumber(LocalPlayer:GetAttribute("CharmLuck")) or 1
	local bits = {}
	if mult then
		bits[#bits + 1] = "brew x" .. mult
	end
	bits[#bits + 1] = "charm x" .. tostring(charm)
	return table.concat(bits, " ")
end

local function updateHud()
	if not EX.hud then
		if HUD.ok and HUD.bg then
			HUD.bg.Visible = false
			for _, t in ipairs(HUD.lines) do
				t.Visible = false
			end
		end
		return
	end
	if not buildHudPanel() then
		return
	end
	local session = os.clock() - (STATE.sessionStart or os.clock())
	local gained = (EX.coinsNow and EX.coins0) and (EX.coinsNow - EX.coins0) or nil
	local perHour = (gained and session > 5) and math.floor(gained / session * 3600) or nil
	local lines = {
		"MEOWFARM  " .. fmtDur(session),
		string.format("Catches %d  Skips %d  Fails %d  Streak %d", EX.catches, EX.skips, STATE.escaped or 0, EX.streak),
		gained and string.format("Coins +%d%s", math.floor(gained), perHour and ("  ~" .. perHour .. "/hr") or "") or "Coins ...",
		"Last  " .. EX.lastLine,
		(EX.bestRank > 0 and string.format("Best  %s (%s)", EX.bestName, EX.bestRarity)) or "Best  -",
		"Event  " .. eventLine(),
		string.format("Mythic %s  %s", tostring(LocalPlayer:GetAttribute("MythicHunt") or "?"), luckLine()),
	}
	HUD.bg.Visible = true
	for i, t in ipairs(HUD.lines) do
		local txt = lines[i] or ""
		if t.Text ~= txt then
			t.Text = txt
		end
		t.Visible = true
	end
	STATE.hudLines = lines
end
STATE.updateHud = updateHud

local function showAlarm(title, sub, color)
	if EX.rareAlarm ~= true then
		return
	end
	if not ensureAlarm() then
		return
	end
	ALARM.seq = ALARM.seq + 1
	local seq = ALARM.seq
	local camera = WS.CurrentCamera
	local vp = camera and camera.ViewportSize or Vector2.new(1280, 720)
	setDraw(ALARM.obj, {
		Text = title .. "  " .. sub,
		Color = color or Color3.fromRGB(255, 214, 90),
		Position = Vector2.new(math.max(16, vp.X / 2 - 250), vp.Y * 0.22),
		Visible = true,
	})
	task.delay(4, function()
		if ALARM.seq == seq and ALARM.obj then
			pcall(function() ALARM.obj.Visible = false end)
		end
	end)
end

local function sendWebhook(content)
	local url = tostring(EX.webhook or "")
	if not url:match("^https://") then
		return
	end
	task.spawn(function()
		pcall(function()
			request({
				Url = url,
				Method = "POST",
				Headers = { ["Content-Type"] = "application/json" },
				Body = HttpService:JSONEncode({ username = "MeowFarm", content = content }),
			})
		end)
	end)
end
STATE.sendWebhook = sendWebhook

local VERSION_COLOR = {
	pale = Color3.fromRGB(205, 228, 255),
	midnight = Color3.fromRGB(158, 130, 255),
	ember = Color3.fromRGB(255, 146, 66),
	starlit = Color3.fromRGB(255, 226, 130),
}

local function onCaughtEvent(data)
	if type(data) == "table" and data.crate == true then
		return
	end
	EX.catches = EX.catches + 1
	EX.streak = EX.streak + 1
	local rarity = tostring(STATE._hookedRarity or "common")
	local rank = rarityRank(rarity)
	local name, size, price, version = "fish", nil, nil, nil
	if type(data) == "table" then
		name = tostring(data.id or data.name or "fish")
		size = tonumber(data.size)
		price = tonumber(data.price)
		if type(data.version) == "string" and data.version ~= "" then
			version = data.version
		end
	end
	local pretty = name:gsub("_", " ")
	EX.lastLine = pretty
		.. (version and (" [" .. version .. "]") or "")
		.. (size and string.format(" %.2fm", size) or "")
		.. (price and (" +" .. price) or "")
	if rank >= EX.bestRank and name ~= "fish" then
		EX.bestRank = rank
		EX.bestName = pretty .. (version and (" [" .. version .. "]") or "")
		EX.bestRarity = rarity
	end
	local bold = rank >= 4 or version ~= nil
	if bold then
		local color = version and VERSION_COLOR[version] or nil
		if rarity == "mythic" then
			color = Color3.fromRGB(255, 110, 70)
		elseif rarity == "wonder" then
			color = Color3.fromRGB(255, 220, 80)
		end
		showAlarm("RARE CATCH", pretty .. (version and (" [" .. version .. "]") or "") .. "  " .. rarity, color)
		notify("Rare catch!", pretty .. " (" .. rarity .. ")", 4)
		if rank >= 5 or version ~= nil then
			sendWebhook(string.format("[MeowFarm] %s%s - %s%s%s",
				pretty,
				version and (" [" .. version .. "]") or "",
				rarity,
				size and string.format(" %.2fm", size) or "",
				price and (" +" .. price .. "c") or ""))
		end
	end
end
STATE.onCaughtEvent = onCaughtEvent

local function onHookPayload(payload)
	local style = payload.style
	if style == "mythic" then
		showAlarm("MYTHIC HOOKED", "landing it...", Color3.fromRGB(255, 120, 80))
		notify("Mythic on the line!", "Landing it now.", 5)
		sendWebhook("[MeowFarm] Mythic hooked (rarity " .. tostring(payload.rarity) .. ")")
	elseif style == "wonder" then
		showAlarm("WONDER HOOKED", "1 in 10,000", Color3.fromRGB(255, 215, 0))
		notify("WONDER on the line!", "A 1 in 10,000 fish. Landing it now.", 8)
		sendWebhook("[MeowFarm] WONDER hooked! rarity " .. tostring(payload.rarity))
	end
end
STATE.onHookPayload = onHookPayload

local function shouldDiscard(payload)
	if EX.rarityLock ~= true then
		return false
	end
	local style = payload.style
	if style == "mythic" or style == "wonder" then
		return false
	end
	return rarityRank(payload.rarity) < (RARITY_RANK[EX.minRarity] or 3)
end
STATE.shouldDiscard = shouldDiscard

local function destroyExtras()
	if ALARM.obj then
		pcall(function() ALARM.obj:Remove() end)
		ALARM.obj = nil
	end
	for i = #HUD.lines, 1, -1 do
		pcall(function() HUD.lines[i]:Remove() end)
		HUD.lines[i] = nil
	end
	if HUD.bg then
		pcall(function() HUD.bg:Remove() end)
		HUD.bg = nil
	end
	HUD.built = false
	HUD.ok = false
end
STATE.destroyExtras = destroyExtras

-- Wren daily card
local function tickWren()
	if EX.autoWren ~= true then
		return
	end
	local now = os.clock()
	if now - (EX.wrenAt or 0) < 45 then
		return
	end
	EX.wrenAt = now
	local remote = ReplicatedStorage:FindFirstChild("WrenRemote")
	if not remote or not remote:IsA("RemoteEvent") then
		return
	end
	local raw = LocalPlayer:GetAttribute("WrenCard")
	if type(raw) ~= "string" or #raw < 8 then
		return
	end
	local ok, card = pcall(function() return HttpService:JSONDecode(raw) end)
	if not ok or type(card) ~= "table" then
		return
	end
	if card.done == true and card.claimed ~= true then
		pcall(function() remote:FireServer("claim") end)
		notify("Wren card", "Daily card rewards claimed.", 4)
		sendWebhook("[MeowFarm] Claimed the Wren daily card.")
	end
end
STATE.tickWren = tickWren

-- Sky event radar
local function checkEvent()
	local raw = WS:GetAttribute("EventClockNext")
	if type(raw) ~= "string" then
		return
	end
	local kind, ts = raw:match("^(%w+)|([%d%.]+)")
	local t = tonumber(ts)
	if not t or not kind then
		return
	end
	local now = os.time()
	local guard = 0
	while t + 450 <= now and guard < 5000 do
		t = t + 450
		guard = guard + 1
	end
	local live = now >= t and now < t + 300
	local key = kind .. "|" .. tostring(t)
	if live and EX.lastEventKey ~= key then
		EX.lastEventKey = key
		notify("Sky event live", string.upper(kind) .. " event started - version fish are biting.", 5)
		sendWebhook("[MeowFarm] Sky event live: " .. kind .. " (" .. math.floor((t + 300 - now) / 60) .. " min left)")
	end
end
STATE.checkEvent = checkEvent

-- Mythic hot-spot travel
local function tickMythicTravel()
	if EX.mythicHunter ~= true then
		return
	end
	if actionName() ~= "" then
		return
	end
	local now = os.clock()
	if now - (EX.mythicAt or 0) < 30 then
		return
	end
	local area = LocalPlayer:GetAttribute("MythicHunt")
	if type(area) ~= "string" then
		return
	end
	local c = character()
	local hrp = c and c:FindFirstChild("HumanoidRootPart")
	if not hrp then
		return
	end
	if currentArea(hrp.Position) ~= area then
		EX.mythicAt = now
		travelToArea(area)
	end
end
STATE.tickMythicTravel = tickMythicTravel

-- Session coin snapshot
local function tickCoins()
	local Profile = ReplicatedStorage:FindFirstChild("Profile")
	local Get = Profile and Profile:FindFirstChild("Get")
	if not Get or not Get:IsA("RemoteFunction") then
		return
	end
	local ok, data = pcall(function() return Get:InvokeServer() end)
	if ok and type(data) == "table" and type(data.coins) == "number" then
		EX.coinsNow = data.coins
		if not EX.coins0 then
			EX.coins0 = data.coins
		end
	end
end
STATE.tickCoins = tickCoins

-- Hide Drawing objects on reload and persist config.
local baseCleanup = STATE.cleanup
STATE.cleanup = function()
	pcall(destroyExtras)
	pcall(saveCfg)
	pcall(baseCleanup)
end

-- =========================
-- Direct-remote autofarm core
-- =========================
-- The server validates a catch by replaying FishingFight from the fight seed
-- and the press timeline the client reports in "landed". So instead of
-- playing the minigame, we rebuild the fight from the "hooked" payload,
-- compute a winning press plan, verify it with FishingFight.replay (the same
-- function the server uses), and send it. Real time still has to pass, but
-- the win is guaranteed and the client's fight loop is never needed.

STATE._hooked = nil
STATE._caught = nil
STATE._caughtAt = 0
do
	local connKey = "fishingEvents"
	if STATE.connections[connKey] then
		pcall(function() STATE.connections[connKey]:Disconnect() end)
	end
	STATE.connections[connKey] = FishingRemote.OnClientEvent:Connect(function(kind, data)
		if kind == "hooked" and type(data) == "table" then
			STATE._hooked = data
			STATE._hookedRarity = tostring(data.rarity or "common")
		elseif kind == "caught" then
			STATE._caught = type(data) == "table" and data or true
			STATE._caughtAt = os.clock()
			pcall(onCaughtEvent, data)
		end
	end)
end

-- Wait inside the PerfectCast judge band (period 1.3s, band 8%, grace 25ms).
-- The server grades the charge from packet timing and stores it as CastLuck,
-- so releasing here is what keeps the x1.25 luck multiplier.
local function chargeToPerfect()
	if type(PerfectCast.judge) == "function" and (type(PerfectCast.on) ~= "function" or PerfectCast.on()) then
		local t0 = os.clock()
		while os.clock() - t0 < 2.2 do
			local elapsed = os.clock() - t0
			local ok, judged = pcall(PerfectCast.judge, elapsed)
			if ok and judged == true then
				return elapsed
			end
			task.wait(0.005)
		end
		return os.clock() - t0
	end

	local chargeTime = FishingConfig and tonumber(FishingConfig.CHARGE_TIME) or 1.1
	local t0 = os.clock()
	while os.clock() - t0 < chargeTime do
		task.wait(0.005)
	end
	return chargeTime
end

local function flatDistance(a, b)
	return (Vector3.new(a.X, 0, a.Z) - Vector3.new(b.X, 0, b.Z)).Magnitude
end

-- One shore/water search per area (or quest water) instead of several hundred
-- raycasts every cast. The cached stand is reused until the area or water
-- target changes, the cache ages out, or a cast gets rejected.
local function ensureCastSpot()
	local c = character()
	local root = c and c:FindFirstChild("HumanoidRootPart")
	if not root then
		return nil
	end

	local target = STATE.questTarget
	local wantKind = (type(target) == "table" and type(target.water) == "string" and not STATE.useOpenWater)
		and target.water
		or nil
	local area = currentArea(root.Position)

	local spot = STATE.castSpot
	if spot and spot.water and spot.kind == wantKind and spot.area == area and (os.clock() - spot.at) < 240 then
		local d = flatDistance(root.Position, spot.water)
		if d >= 2.5 and d <= 14.5 then
			if flatDistance(root.Position, spot.stand.Position) > 12 then
				root.CFrame = spot.stand
				root.AssemblyLinearVelocity = Vector3.zero
				task.wait(0.15)
			end
			return spot.water
		end
	end

	STATE.aimTarget = nil
	if not teleportToWater() then
		return nil
	end
	local water = STATE.aimTarget
	if typeof(water) ~= "Vector3" then
		return nil
	end

	local root2 = c and c:FindFirstChild("HumanoidRootPart")
	if not root2 then
		return nil
	end
	STATE.castSpot = {
		water = water,
		stand = root2.CFrame,
		kind = wantKind,
		area = area,
		at = os.clock(),
	}
	return water
end

local function castOnce()
	if not fishingActive() then
		return false
	end
	clearPrompts()

	local c = character()
	local root = c and c:FindFirstChild("HumanoidRootPart")
	if not root then
		STATE.dbg = "cast:noChar"
		setStatus("No character.")
		return false
	end

	if not hasRod() then
		STATE.dbg = "cast:noRod"
		setStatus("No rod held. Equipping...")
		if not equipRod() then
			setStatus("No rod held. Equip one manually, then re-enable.")
			return false
		end
	end

	local water = ensureCastSpot()
	if typeof(water) ~= "Vector3" then
		STATE.dbg = "cast:noWater"
		setStatus("No water found in this area.")
		return false
	end
	if flatDistance(root.Position, water) > 14.5 then
		STATE.castSpot = nil
		return false
	end

	setStatus("Charging cast to x1.25...")
	FishingRemote:FireServer("charge")
	chargeToPerfect()
	FishingRemote:FireServer("cast", water)
	STATE.casts = STATE.casts + 1

	local deadline = os.clock() + 1.1
	local started = false
	while os.clock() < deadline do
		local a = actionName()
		if a == "cast" or a == "wait" or a == "bite" then
			started = true
			break
		end
		task.wait(0.02)
	end

	if not started then
		STATE.dbg = "cast:rejected"
		STATE.castSpot = nil
		STATE.forceMove = true
		STATE.useOpenWater = true
		return false
	end

	STATE.useOpenWater = false
	STATE.farmArea = currentArea(root.Position) or STATE.farmArea
	STATE.last = actionName()
	return true
end

-- Event-driven bite detection: no polling window, no missed bites at 0.1s
-- granularity like the old loop.
local function waitForBite(timeout)
	local c = character()
	if not c then
		return false
	end
	if actionName() == "bite" then
		return true
	end

	local seen = false
	local conn = c:GetAttributeChangedSignal("Action"):Connect(function()
		if actionName() == "bite" then
			seen = true
		end
	end)

	local deadline = os.clock() + (tonumber(timeout) or 12)
	local ok = false
	while os.clock() < deadline do
		if seen or actionName() == "bite" then
			ok = true
			break
		end
		if actionName() == "" then
			break
		end
		if not fishingActive() then
			break
		end
		task.wait(0.02)
	end
	conn:Disconnect()
	return ok or actionName() == "bite"
end

local function buildFight(p)
	if type(p.rod) == "table" then
		return FishingFight.newRod(p.seed or 1, p.rod)
	end
	local style = (p.style == "mythic" or p.style == "wonder") and p.style or nil
	return FishingFight.new(
		p.seed or 1,
		tonumber(p.difficulty) or 0.3,
		tonumber(p.green) or 1,
		style,
		tonumber(p.slip),
		tonumber(p.gap)
	)
end

-- Two plans are tried: greedy centre-tracking, then the same hysteresis the
-- old fight loop used. A plan only ships if FishingFight.replay (the server's
-- own validator) agrees it ends in "landed".
local function planPresses(fight, reelTime, mode)
	local ctx = { tension = FishingFight.START.tension, progress = FishingFight.START.progress, fray = 0 }
	local held = false
	local presses = { 0 }
	local t = 0

	while t < 45 do
		local okZone, low, high = pcall(FishingFight.zone, fight, t, ctx)
		if not okZone or type(low) ~= "number" or type(high) ~= "number" then
			return nil
		end
		if high < low then
			low, high = high, low
		end
		local span = math.max(0.01, high - low)
		local want = held

		if mode == "centre" then
			local centre = (low + high) * 0.5
			local a = { tension = ctx.tension, progress = ctx.progress, fray = ctx.fray, stand = ctx.stand }
			FishingFight.step(fight, a, t, true, FishingFight.STEP, reelTime)
			local b = { tension = ctx.tension, progress = ctx.progress, fray = ctx.fray, stand = ctx.stand }
			FishingFight.step(fight, b, t, false, FishingFight.STEP, reelTime)
			want = math.abs(a.tension - centre) <= math.abs(b.tension - centre)
		else
			if ctx.tension <= low + span * 0.20 then
				want = true
			elseif ctx.tension >= high - span * 0.18 then
				want = false
			end
		end

		if want ~= held then
			held = want
			presses[#presses + 1] = t
		end

		FishingFight.step(fight, ctx, t, held, FishingFight.STEP, reelTime)
		t = t + FishingFight.STEP

		if ctx.progress >= 1 then
			return presses, t, true
		end
		if ctx.progress <= 0 then
			break
		end
	end

	return nil
end

local function planFight(payload)
	local okBuild, fight = pcall(buildFight, payload)
	if not okBuild or type(fight) ~= "table" then
		return nil
	end
	local reelTime = tonumber(payload.time) or 3

	local maxPresses = tonumber(FishingFight.MAX_PRESSES) or 1500
	for _, mode in ipairs({ "centre", "script" }) do
		local okPlan, presses, tWin, won = pcall(planPresses, fight, reelTime, mode)
		if okPlan and won and presses and tWin and #presses <= maxPresses then
			local valid = true
			if type(FishingFight.replay) == "function" then
				local okReplay, status = pcall(FishingFight.replay, fight, presses, reelTime, payload.canLose == true, tWin + 0.01)
				valid = okReplay and status == "landed"
			end
			if valid then
				return presses, tWin, mode
			end
		end
	end
	return nil
end

-- Hook the bite, rebuild the fight, wait the plan's win time in real time
-- (the server requires wall clock to pass) and claim the catch. The client's
-- own fight loop is told it cannot lose so it never sends "escaped" while the
-- plan finishes on a slow fish.
local function hookAndWin()
	STATE.hooked = STATE.hooked + 1
	STATE._hooked = nil
	STATE._caught = nil
	STATE.hookFiredAt = os.clock()
	FishingRemote:FireServer("hook")

	local deadline = os.clock() + 0.9
	while os.clock() < deadline and not STATE._hooked do
		task.wait(0.02)
	end
	local payload = STATE._hooked
	if type(payload) ~= "table" then
		STATE.dbg = "hook:noPayload"
		return false
	end
	if payload.tooStrong == true then
		setStatus("Too strong to hook - recasting.")
		FishingRemote:FireServer("stop")
		task.wait(0.4)
		return false
	end

	pcall(onHookPayload, payload)

	if shouldDiscard(payload) then
		EX.skips = EX.skips + 1
		STATE._skippedRarity = tostring(payload.rarity or "?")
		FishingRemote:FireServer("stop")
		local t0 = os.clock()
		while os.clock() - t0 < 1.2 do
			if actionName() == "" then
				break
			end
			task.wait(0.03)
		end
		STATE.dbg = "fight:skipped"
		return false
	end

	local serverFn, serverUps = liveServerClosure()
	disableClientCanLose(serverFn, serverUps)

	local presses, tWin, mode = planFight(payload)
	if not presses then
		STATE.dbg = "fight:noPlan"
		softReset()
		return false
	end
	STATE.lastPlan = string.format("%s %.2fs", mode, tWin)

	setStatus(string.format("Landing fish (%s, %.1fs)...", mode, tWin))
	local claimAt = STATE.hookFiredAt + tWin + 0.05
	while fishingActive() and os.clock() < claimAt do
		if STATE._caught and STATE._caughtAt >= STATE.hookFiredAt then
			finishCatch()
			return true
		end
		task.wait(0.01)
	end
	if not fishingActive() then
		return false
	end

	local landedAt = os.clock()
	STATE._caught = nil
	FishingRemote:FireServer("reel", 1, 0.5, false, false, false)
	task.wait(0.02)
	FishingRemote:FireServer("landed", presses, tWin)

	local waitUntil = os.clock() + 1.25
	while os.clock() < waitUntil do
		if STATE._caught and STATE._caughtAt >= landedAt then
			finishCatch()
			return true
		end
		task.wait(0.02)
	end

	STATE.dbg = "fight:notCaught"
	return false
end

local function tryHoldRod()
	prep()
	if equipRod() then
		notify("Rod", "Rod is held.")
	else
		notify("Rod", "Server did not accept the equip. Hold a rod manually.")
	end
	refreshStats()
end

local AUTO_TICK_SELL = 0
local AUTO_TICK_QUEST = 0

local function fishingCycle()
	STATE.dbg = "loop"
	STATE.loopN = (STATE.loopN or 0) + 1
	STATE.last = actionName()

	if currentCrateId() then
		openCrateIfAny()
		clearPrompts()
		task.wait(0.3)
	end

	local now = os.clock()
	if STATE.autoSell and now - AUTO_TICK_SELL > 25 then
		AUTO_TICK_SELL = now
		STATE.dbg = "sell"
		pcall(doAutoSell)
	end
	if STATE.autoQuest and (not STATE.questTarget or now - AUTO_TICK_QUEST > 15) then
		AUTO_TICK_QUEST = now
		STATE.dbg = "quest"
		-- Runs inline at this safe point (between casts) so a travel or
		-- house trip can never yank the character mid-fight.
		pcall(doAutoQuestStep)
		refreshStats()
	end

	-- House/furniture quest steps must not be interrupted by fishing teleports.
	if STATE.autoQuest then
		local piece, stage = activeHouseGimmick()
		if piece then
			STATE.dbg = "houseQuest"
			setStatus(("House quest: %s (stage %s) - stopping autofarm to place/use furniture..."):format(tostring(piece), tostring(stage)))
			pcall(doAutoQuestStep)
			task.wait(1.2)
			refreshStats()
			return
		end

		local stamp = stampCard()
		local mq = stamp and mainQuestEntry(stamp)
		if mq and isGateQuest(mq) then
			STATE.dbg = "gateQuest"
			setStatus("Gate quest detected - opening gate...")
			pcall(doAutoQuestStep)
			task.wait(1.2)
			refreshStats()
			return
		end
	end

	STATE.dbg = "cast"
	setStatus("Casting...")
	if not castOnce() then
		softReset()
		task.wait(0.8)
		return
	end

	STATE.dbg = "bite"
	setStatus("Waiting for bite...")
	if not waitForBite(12) then
		STATE.dbg = "bite:fail"
		softReset()
		task.wait(0.6)
		return
	end

	STATE.dbg = "reel"
	if not hookAndWin() then
		if STATE.dbg == "fight:skipped" then
			setStatus("Skipped " .. tostring(STATE._skippedRarity or "low") .. " fish (rarity lock).")
			task.wait(0.1)
			return
		end
		STATE.escaped = STATE.escaped + 1
		setStatus("Fight failed. Resetting...")
		softReset()
		task.wait(0.8)
		return
	end

	STATE.landed = STATE.landed + 1
	STATE._lastCaughtAt = os.clock()
	setStatus("Landed. Next cast...")

	-- After a catch, re-check quest state immediately so we can turn in/advance
	-- instead of continuing to fish a completed objective.
	if STATE.autoQuest then
		pcall(doAutoQuestStep)
		refreshStats()
	end

	if currentCrateId() then
		openCrateIfAny()
	end

	if STATE.autoSell then
		pcall(doAutoSell)
	end

	refreshStats()
	task.wait(0.1)
end

STATE.fishingCycle = fishingCycle

-- Extras loops: HUD repaint, coin snapshot, Wren/event/mythic ticks.
task.spawn(function()
	while true do
		task.wait(1)
		pcall(updateHud)
	end
end)
task.spawn(function()
	while true do
		task.wait(10)
		if STATE.enabled then
			pcall(tickCoins)
		end
	end
end)
task.spawn(function()
	while true do
		task.wait(15)
		if STATE.enabled then
			pcall(tickWren)
			pcall(checkEvent)
			pcall(tickMythicTravel)
		end
	end
end)

local function runLoop()
	while STATE.enabled do
		local ok, err = pcall(fishingCycle)
		if not ok then
			STATE.dbg = "error: " .. tostring(err)
			setStatus("Error: " .. tostring(err))
			softReset()
			task.wait(2)
		end
	end
end

local function setEnabled(value)
	value = value and true or false
	if STATE.enabled == value then
		return
	end

	STATE.enabled = value

	if value then
		snapshotClientState()
		pcall(recoverCharacter)
		if MainToggle then
			pcall(function()
				MainToggle:Set(true)
			end)
		end
		setStatus("Starting...")
		task.spawn(runLoop)
	else
		if MainToggle then
			pcall(function()
				MainToggle:Set(false)
			end)
		end
		cleanupFishing()
	end

	refreshStats()
end

-- Exposed for debugging and for UI-less automated testing; harmless to leave in.
STATE.setEnabled = setEnabled

pcall(function()
	WindUI:SetNotificationLower(true)
end)

local Window = WindUI:CreateWindow({
	Title = "k4rl's meowfarming",
	Icon = "fish",
	Author = "by k4rlson",
	Folder = "meowfarming",
	Size = UDim2.fromOffset(540, 420),
	Theme = "Dark",
	Resizable = true,
	SideBarWidth = 170,
	OpenButton = {
		Enabled = true,
		Draggable = true,
		OnlyMobile = false,
		Title = "meowfarming",
	},
})

pcall(function()
	Window:SetToggleKey(Enum.KeyCode.K)
end)

local MainTab = Window:Tab({
	Title = "Autofarm",
	Icon = "bot",
})

StatusParagraph = MainTab:Paragraph({
	Title = "Status",
	Desc = "Disabled",
})

StatsParagraph = MainTab:Paragraph({
	Title = "Counters",
	Desc = "Casts: 0   Hooked: 0   Landed: 0   Failed: 0",
})

MainToggle = MainTab:Toggle({
	Title = "Autofarm",
	Desc = "Casts at x1.25 luck, hooks, reels, closes the catch prompt, then repeats.",
	Value = false,
	Callback = function(value)
		setEnabled(value)
	end,
})

MainTab:Button({
	Title = "Reset fishing state",
	Desc = "Close prompts, stop, reset press/release state and re-enable the fishing UI gate.",
	Callback = function()
		prep()
		softReset()
		setStatus("Fishing state reset.")
		refreshStats()
	end,
})

local AutoTab = Window:Tab({
	Title = "Automation",
	Icon = "zap",
})

AutoTab:Paragraph({
	Title = "Automation",
	Desc = "Auto-sell sells at a shop ring (server requires it) with a single quick warp+return, then keeps quest-protected fish. Sells after catches/periodically. Quests are split: mainline reads the StampCard chain and turns in at the NPC; side requests walk the s_* QuestMarks NPCs.",
})

SellToggle = AutoTab:Toggle({
	Title = "Auto sell",
	Desc = "(semi-buggy) Sells the fish immediately after you catch it.",
	Value = false,
	Callback = function(v)
		STATE.autoSell = v and true or false
		if STATE.autoSell then task.spawn(function() doAutoSell(true) end) end
	end,
})

AutoTab:Button({
	Title = "Sell now",
	Desc = "Sell every unneeded fish now.",
	Callback = function()
		task.spawn(function()
			local ok = doAutoSell(true)
			notify("Auto sell", ok and "Sold inventory." or "Nothing sold (or only protected quest fish / sell rejected).", 3)
			refreshStats()
		end)
	end,
})

QuestMainToggle = AutoTab:Toggle({
	Title = "Auto quest: mainline",
	Desc = "Automatically completes the Mainline quests for you (pair with Autofarm).",
	Value = false,
	Callback = function(v)
		STATE.autoQuestMain = v and true or false
		STATE.autoQuest = STATE.autoQuestMain or STATE.autoQuestSide
		if v then task.spawn(function() pcall(doAutoQuestStep) end) end
		ensureQuestDriver()
	end,
})

QuestSideToggle = AutoTab:Toggle({
	Title = "Auto quest: side requests",
	Desc = "(semi-buggy) Automatically completes the Side quests for you (pair with Autofarm).",
	Value = false,
	Callback = function(v)
		STATE.autoQuestSide = v and true or false
		STATE.autoQuest = STATE.autoQuestMain or STATE.autoQuestSide
		if v then task.spawn(function() pcall(doAutoQuestStep) end) end
		ensureQuestDriver()
	end,
})

AutoTab:Button({
	Title = "Do quest step now",
	Desc = "Runs one mainline/side step immediately.",
	Callback = function()
		task.spawn(function()
			local ok = doAutoQuestStep()
			notify("Auto quest", ok and "Did one quest step." or "Nothing to do right now.", 3)
			refreshStats()
		end)
	end,
})

local PlayerTab = Window:Tab({
	Title = "Player",
	Icon = "user",
})

WalkSpeedSlider = PlayerTab:Slider({
	Title = "Walk Speed",
	Desc = "Change how fast your character moves.",
	Step = 1,
	Value = {
		Min = 8,
		Max = 200,
		Default = 8,
	},
	Callback = function(value)
		setWalkSpeed(value)
	end,
})

FlyToggle = PlayerTab:Toggle({
	Title = "Fly",
	Desc = "Allows you to fly. Use WASD to move, Space to go up, LeftCtrl/LeftShift to go down.",
	Value = false,
	Callback = function(v)
		setFly(v)
	end,
})

FlySpeedSlider = PlayerTab:Slider({
	Title = "Fly Speed",
	Desc = "How fast you fly while Fly is enabled.",
	Step = 1,
	Value = {
		Min = 10,
		Max = 300,
		Default = 80,
	},
	Callback = function(value)
		setFlySpeed(value)
	end,
})

NoclipToggle = PlayerTab:Toggle({
	Title = "Noclip",
	Desc = "Walk through walls and objects.",
	Value = false,
	Callback = function(v)
		setNoclip(v)
	end,
})

JesusToggle = PlayerTab:Toggle({
	Title = "Jesus mode (walk on water)",
	Desc = "Allows you to walk on water.",
	Value = false,
	Callback = function(v)
		setJesus(v)
	end,
})

PlayerTab:Button({
	Title = "Unstuck character",
	Desc = "Clears ragdoll/platform-stand and restores movement if you get stuck.",
	Callback = function()
		recoverCharacter()
	end,
})

local TeleportTab = Window:Tab({
	Title = "Teleport",
	Icon = "map-pin",
})

TeleportTab:Paragraph({
	Title = "Areas",
	Desc = "Teleport to map areas using the game's travel system.",
})

local function addTeleportButton(title, area)
	TeleportTab:Button({
		Title = title,
		Desc = "Teleport to " .. title .. ".",
		Callback = function()
			task.spawn(function()
				local ok = travelToArea(area)
				if ok then
					STATE.farmArea = area
					notify("Teleport", "Teleported to " .. title .. ".", 2)
					refreshStats()
				else
					notify("Teleport", "Could not teleport to " .. title .. ".", 3)
				end
			end)
		end,
	})
end

addTeleportButton("Town (spawn)", "town")
addTeleportButton("Creek woods", "creek")
addTeleportButton("The marsh", "marsh")
addTeleportButton("The beach", "beach")
addTeleportButton("Crystal cave", "cave")
addTeleportButton("Ice lake (Ice Ring)", "ice")

local MiscTab = Window:Tab({
	Title = "Misc",
	Icon = "sparkles",
})

AntiLagToggle = MiscTab:Toggle({
	Title = "Anti-lag / low graphics",
	Desc = "Disables shadows/effects, simplifies terrain materials and water. Toggle off to restore.",
	Value = false,
	Callback = function(v)
		setAntiLag(v)
	end,
})

Disable3DToggle = MiscTab:Toggle({
	Title = "Disable 3D Rendering",
	Desc = "Disables 3D rendering to reduce lag while autofarming. The UI stays visible so you can turn it back off.",
	Value = false,
	Callback = function(v)
		set3DRenderingDisabled(v)
	end,
})

MiscTab:Toggle({
	Title = "Anti-AFK",
	Desc = "Prevent Roblox from kicking you for inactivity.",
	Value = false,
	Callback = function(v)
		setAntiAfk(v)
	end,
})

-- ============================
-- Extras tab
-- ============================
pcall(function()
	local ExtrasTab = Window:Tab({
		Title = "Extras",
		Icon = "gift",
	})

	ExtrasTab:Paragraph({
		Title = "Cool extras",
		Desc = "Live HUD, rare alarms, Discord webhook, junk filter and daily card claims. Settings persist between sessions.",
	})

	ExtrasTab:Toggle({
		Title = "Live HUD overlay",
		Desc = "Drawing panel: catches, coins/hr, last and best catch, event countdown, mythic hunt area.",
		Value = EX.hud,
		Callback = function(v)
			EX.hud = v and true or false
			saveCfg()
			if EX.hud then
				pcall(updateHud)
			end
		end,
	})

	ExtrasTab:Toggle({
		Title = "Rarity lock (skip junk)",
		Desc = "After hooking, instantly release fish below the threshold and recast. Keeps the bag rares-only.",
		Value = EX.rarityLock,
		Callback = function(v)
			EX.rarityLock = v and true or false
			saveCfg()
		end,
	})

	ExtrasTab:Dropdown({
		Title = "Keep fish from",
		Desc = "Minimum rarity the rarity lock keeps.",
		Values = { "uncommon", "rare", "epic", "legend", "mythic" },
		Value = EX.minRarity,
		Callback = function(v)
			EX.minRarity = tostring(v)
			saveCfg()
		end,
	})

	ExtrasTab:Toggle({
		Title = "Rare catch alarm",
		Desc = "On-screen flash and notification on epic+, pale/midnight/ember versions, and mythic or wonder hooks.",
		Value = EX.rareAlarm,
		Callback = function(v)
			EX.rareAlarm = v and true or false
			saveCfg()
		end,
	})

	pcall(function()
		ExtrasTab:Input({
			Title = "Discord webhook URL",
			Desc = "Legendary+, version catches, mythics and events post here.",
			Value = EX.webhook,
			Placeholder = "https://discord.com/api/webhooks/...",
			Callback = function(v)
				EX.webhook = tostring(v or ""):gsub("%s+", "")
				saveCfg()
			end,
		})
	end)

	ExtrasTab:Button({
		Title = "Test webhook",
		Desc = "Send a test post to the configured URL.",
		Callback = function()
			if not tostring(EX.webhook):match("^https://") then
				notify("Webhook", "Set a URL first.", 3)
				return
			end
			sendWebhook("[MeowFarm] Webhook connected. Rare catches will post here.")
			notify("Webhook", "Test sent.", 3)
		end,
	})

	ExtrasTab:Toggle({
		Title = "Auto-claim Wren daily card",
		Desc = "When today's card is complete, claim it automatically (coins, luck boosts).",
		Value = EX.autoWren,
		Callback = function(v)
			EX.autoWren = v and true or false
			saveCfg()
		end,
	})

	ExtrasTab:Toggle({
		Title = "Mythic hunt auto-travel",
		Desc = "Follow the MythicHunt area while farming (the game's rotating mythic hotspot).",
		Value = EX.mythicHunter,
		Callback = function(v)
			EX.mythicHunter = v and true or false
			saveCfg()
		end,
	})

	ExtrasTab:Button({
		Title = "Rejoin server",
		Desc = "Hop back into this server (same place, fresh join).",
		Callback = function()
			task.spawn(function()
				pcall(function()
					game:GetService("TeleportService"):TeleportToPlaceInstance(game.PlaceId, game.JobId, LocalPlayer)
				end)
			end)
		end,
	})
	STATE.extrasTabOK = true
end)

local InfoTab = Window:Tab({
	Title = "Info",
	Icon = "info",
})

InfoTab:Paragraph({
	Title = "Credits",
	Desc = "Made by @k4rlson on Discord.",
})

InfoTab:Paragraph({
	Title = "How it works (Autofarm)",
	Desc = "casts from a cached shore spot, releases inside PerfectCast's x1.25 band, then rebuilds the fight from the hooked payload and sends a replay-verified winning press plan. The catch is real, the minigame is skipped. Extras: HUD, rare alarms, webhook, rarity lock, Wren daily claim, event radar and mythic hot-spot travel.",
})

InfoTab:Paragraph({
	Title = "Discord",
	Desc = "maybe, idk tbh.",
})

do
	local connKey = "areaStats"
	if STATE.connections[connKey] then
		pcall(function() STATE.connections[connKey]:Disconnect() end)
	end
	STATE.connections[connKey] = LocalPlayer:GetAttributeChangedSignal("Area"):Connect(function()
		refreshStats()
	end)
end

refreshStats()
notify("meowfishing", "WindUI autofarm loaded. Hold a rod, then toggle Auto farm.", 5)