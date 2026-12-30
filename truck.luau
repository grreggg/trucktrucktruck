--!optimize 2
-- TruckDriverHub — Full-feature auto-farm & road autopilot for Truck Driver
-- F9 toggle UI | End close script

local Players = game:GetService("Players")
local RS = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UIS = game:GetService("UserInputService")
local CollectionService = game:GetService("CollectionService")

local genv = (getgenv and getgenv()) or _G
local prevSavedState = nil
if type(genv._TDHubHookState) == "table" then
	prevSavedState = table.clone(genv._TDHubHookState)
end
if genv._TDHubCleanup then
	pcall(genv._TDHubCleanup)
	task.wait(0.05)
end

local plr = Players.LocalPlayer
local gui = plr:WaitForChild("PlayerGui")
local Remotes = RS:WaitForChild("Remotes")
local clientFolder = plr:WaitForChild("PlayerScripts"):WaitForChild("Client")
local sharedFolder = RS:WaitForChild("Shared")

----------------------------------------------------------------
-- GAME MODULES
----------------------------------------------------------------
local function req(inst: any): any
	return (require :: any)(inst)
end

local ContractsState = req(clientFolder:WaitForChild("ContractsState"))
local RouteGuide = req(clientFolder:WaitForChild("RouteGuide"))
local TruckController = req(clientFolder:WaitForChild("TruckController"))
local DriveInput = req(clientFolder:WaitForChild("DriveInput"))
local TruckRecovery = req(clientFolder:WaitForChild("TruckRecovery"))

local Depots = req(sharedFolder:WaitForChild("Jobs"):WaitForChild("Depots"))
local CargoConfig = req(sharedFolder:WaitForChild("Jobs"):WaitForChild("CargoConfig"))
local RouteTime = req(sharedFolder:WaitForChild("Jobs"):WaitForChild("RouteTime"))
local World = req(sharedFolder:WaitForChild("World"):WaitForChild("World"))
local RoadFurniture = req(sharedFolder:WaitForChild("World"):WaitForChild("RoadFurniture"))
local TruckConfig = req(sharedFolder:WaitForChild("Vehicle"):WaitForChild("TruckConfig"))
local SpeedCameraConfig = req(sharedFolder:WaitForChild("SpeedCameraConfig"))
local TruckBox = req(sharedFolder:WaitForChild("Traffic"):WaitForChild("TruckBox"))
local PropTouch = req(sharedFolder:WaitForChild("Vehicle"):WaitForChild("PropTouch"))

local METERS_PER_STUD = TruckConfig.WORLD.METERS_PER_STUD
local UNLOAD_HOLD_SEC = (CargoConfig.UNLOAD and CargoConfig.UNLOAD.HOLD_SECONDS or 1.5) + 0.6

----------------------------------------------------------------
-- CONNECTION & HOOK TRACKING
----------------------------------------------------------------
local running = true
local conns = {}
local function trackConn(c)
	table.insert(conns, c)
	return c
end

local function deepClone(tbl)
	if type(tbl) ~= "table" then return tbl end
	local copy = {}
	for k, v in pairs(tbl) do
		copy[k] = deepClone(v)
	end
	return copy
end

----------------------------------------------------------------
-- TRUCK & TELEMETRY HELPERS
----------------------------------------------------------------
local function getTruck()
	local t = ContractsState.truck()
	if t and t.Parent then return t end
	local trucks = workspace:FindFirstChild("Trucks")
	if not trucks then return nil end
	for _, m in ipairs(trucks:GetChildren()) do
		if m:IsA("Model") and (m:GetAttribute("OwnerUserId") == plr.UserId or m.Name == "Truck_" .. plr.Name) then
			return m
		end
	end
	return nil
end

local function getChassis()
	local t = getTruck()
	if not t then return nil end
	return t.PrimaryPart or t:FindFirstChild("Chassis")
end

local function getDollars(): number
	local ls = plr:FindFirstChild("leaderstats")
	local d = ls and (ls:FindFirstChild("Dollars") or ls:FindFirstChildOfClass("IntValue") or ls:FindFirstChildOfClass("NumberValue"))
	return d and d.Value or 0
end

local function getFuelShare(): number
	local t = getTruck()
	local f = t and t:GetAttribute("Fuel")
	return type(f) == "number" and f or 1
end

local function getConditionPct(): number
	local t = getTruck()
	local c = t and t:GetAttribute("VehicleCondition")
	return type(c) == "number" and c or 100
end

local function getSpeedKmh(): number
	local sim = TruckController.getSim()
	if sim and type(sim.speedKmh) == "number" then
		return math.abs(sim.speedKmh)
	end
	local c = getChassis()
	if not c then return 0 end
	return c.AssemblyLinearVelocity.Magnitude * METERS_PER_STUD * 3.6
end

local function getSignedSpeedKmh(): number
	local sim = TruckController.getSim()
	if sim and type(sim.speedKmh) == "number" then
		return sim.speedKmh
	end
	local c = getChassis()
	if not c then return 0 end
	return c.AssemblyLinearVelocity:Dot(c.CFrame.LookVector) * METERS_PER_STUD * 3.6
end

local function formatSpeed(kmh: number): string
	if plr:GetAttribute("MphOn") then
		return string.format("%d mph", math.round(kmh * 0.621371))
	end
	return string.format("%d km/h", math.round(kmh))
end

local function flatDist(a: Vector3, b: Vector3): number
	local dx, dz = a.X - b.X, a.Z - b.Z
	return math.sqrt(dx * dx + dz * dz)
end

local function truckPos(): Vector3?
	local c = getChassis()
	return c and c.Position or nil
end

local function roadGroundAt(pos: Vector3): number
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	local exclude = {}
	local t = getTruck()
	if t then table.insert(exclude, t) end
	if plr.Character then table.insert(exclude, plr.Character) end
	local tc = workspace:FindFirstChild("TrafficCars")
	if tc then table.insert(exclude, tc) end
	local tw = workspace:FindFirstChild("TrafficWrecks")
	if tw then table.insert(exclude, tw) end
	params.FilterDescendantsInstances = exclude
	params.RespectCanCollide = true

	local hit = workspace:Raycast(pos + Vector3.new(0, 28, 0), Vector3.new(0, -64, 0), params)
	if hit and hit.Normal.Y > 0.65 then
		return hit.Position.Y
	end
	return pos.Y
end

local function safeTeleportTruck(targetCF: CFrame)
	local t = getTruck()
	local c = getChassis()
	if not t or not c then return false end

	pcall(TruckRecovery.clear)
	c.Anchored = true
	c.AssemblyLinearVelocity = Vector3.zero
	c.AssemblyAngularVelocity = Vector3.zero

	if workspace.StreamingEnabled then
		pcall(function()
			plr:RequestStreamAroundAsync(targetCF.Position, 3)
		end)
		task.wait(0.15)
	end

	t = getTruck()
	c = getChassis()
	if not t or not c then return false end

	local look = Vector3.new(targetCF.LookVector.X, 0, targetCF.LookVector.Z)
	if look.Magnitude < 0.05 then
		look = Vector3.new(0, 0, -1)
	else
		look = look.Unit
	end

	local groundY = roadGroundAt(targetCF.Position)
	local finalCF = CFrame.lookAlong(Vector3.new(targetCF.Position.X, groundY + 3.3, targetCF.Position.Z), look)
	local pivotOffset = c.CFrame:ToObjectSpace(t:GetPivot())

	pcall(TruckRecovery.clear)
	t:PivotTo(finalCF * pivotOffset)

	local sim = TruckController.getSim()
	if sim then
		sim.gear = 1
		sim.steerAngle = 0
		sim.visualSteerAngle = 0
		sim.lastForce = Vector3.zero
		sim.lastTorque = Vector3.zero
		sim.lastVelocity = Vector3.zero
		if sim.force then sim.force.Force = Vector3.zero end
		if sim.torque then sim.torque.Torque = Vector3.zero end
	end

	c.AssemblyLinearVelocity = Vector3.zero
	c.AssemblyAngularVelocity = Vector3.zero
	c.Anchored = false
	c.AssemblyLinearVelocity = Vector3.zero
	c.AssemblyAngularVelocity = Vector3.zero
	return true
end

----------------------------------------------------------------
-- WORLD DATA: Fuel Stations, Repair Zones, City Depots, Cameras, Tolls
----------------------------------------------------------------
local FUEL_STATIONS = {}
local function refreshFuelStations()
	table.clear(FUEL_STATIONS)
	local fs = workspace:FindFirstChild("FuelStations")
	if not fs then return end
	for _, p in ipairs(fs:GetChildren()) do
		if p:IsA("BasePart") then
			table.insert(FUEL_STATIONS, { name = p.Name, pos = p.Position, cf = p.CFrame, part = p })
		end
	end
	table.sort(FUEL_STATIONS, function(a, b) return a.name < b.name end)
end
refreshFuelStations()

local REPAIR_ZONES = {}
local function refreshRepairZones()
	table.clear(REPAIR_ZONES)
	local ts = workspace:FindFirstChild("TruckServices")
	local rz = ts and ts:FindFirstChild("RepairZones")
	if not rz then return end
	for _, p in ipairs(rz:GetChildren()) do
		if p:IsA("BasePart") then
			table.insert(REPAIR_ZONES, { name = p.Name, pos = p.Position, cf = p.CFrame, part = p })
		end
	end
	table.sort(REPAIR_ZONES, function(a, b) return a.name < b.name end)
end
refreshRepairZones()

local DEPOTS = {}
local DEPOT_BY_ID = {}
local function refreshDepots()
	table.clear(DEPOTS)
	table.clear(DEPOT_BY_ID)
	for townId, _ in pairs(World.towns or {}) do
		local ok, parkCF = pcall(Depots.parkingSlot, townId, 1)
		local ok2, zoneCF = pcall(Depots.zoneCFrame, townId)
		local cf = (ok and parkCF) or (ok2 and zoneCF)
		if cf then
			local displayName = Depots.townName(townId)
			local entry = {
				id = townId,
				name = displayName,
				label = displayName ~= townId and (displayName .. " (" .. townId .. ")") or displayName,
				pos = cf.Position,
				cf = cf,
				zoneCF = (ok2 and zoneCF) or cf,
			}
			table.insert(DEPOTS, entry)
			DEPOT_BY_ID[townId] = entry
		end
	end
	table.sort(DEPOTS, function(a, b) return a.name < b.name end)
end
refreshDepots()

local SPEED_CAMERAS = {}
local TOLL_GATES = {}
local NAV_ADJ = nil
task.spawn(function()
	local okCam, built = pcall(function() return RoadFurniture.build() end)
	if okCam and built and built.cameras then
		SPEED_CAMERAS = built.cameras
	end

	local okGraph, nav = pcall(function() return World.navigationGraph() end)
	if okGraph and nav and nav.roads then
		local adj = {}
		for _, r in ipairs(nav.roads) do
			if not r.secret then
				adj[r.from] = adj[r.from] or {}
				table.insert(adj[r.from], { to = r.to, road = r, back = false, cost = World.routeCost(r) })
				if not r.oneway then
					adj[r.to] = adj[r.to] or {}
					table.insert(adj[r.to], { to = r.from, road = r, back = true, cost = World.routeCost(r) })
				end
			end
		end
		NAV_ADJ = adj
	end
	local biomesFolder = sharedFolder:FindFirstChild("World") and sharedFolder.World:FindFirstChild("Biomes")
	if okGraph and nav and nav.roads and biomesFolder then
		local roadById = {}
		for _, r in ipairs(nav.roads) do
			if r.id then roadById[r.id] = r end
		end
		for _, mod in ipairs(biomesFolder:GetChildren()) do
			if mod:IsA("ModuleScript") then
				local okB, biome = pcall(require, mod)
				if okB and type(biome) == "table" and type(biome.tolls) == "table" and type(biome.tollGates) == "function" then
					for _, t in ipairs(biome.tolls) do
						local road = roadById[t.road]
						if road then
							local okG, gates = pcall(biome.tollGates, road)
							if okG and type(gates) == "table" then
								for _, g in ipairs(gates) do
									table.insert(TOLL_GATES, g)
								end
							end
						end
					end
				end
			end
		end
	end
end)

local function nearestFromList(list, refPos: Vector3?)
	local p = refPos or truckPos()
	if not p then return nil, math.huge end
	local best, bestD = nil, math.huge
	for _, item in ipairs(list) do
		local d = flatDist(p, item.pos)
		if d < bestD then
			best, bestD = item, d
		end
	end
	return best, bestD
end

local function nearestFuelStation(refPos: Vector3?)
	return nearestFromList(FUEL_STATIONS, refPos)
end

local function nearestRepairZone(refPos: Vector3?)
	return nearestFromList(REPAIR_ZONES, refPos)
end

local function nearestDepot(refPos: Vector3?)
	return nearestFromList(DEPOTS, refPos)
end

local function activeDeliveryCFrame(): (CFrame?, string?)
	local active = ContractsState.active
	if not active or not active.to then return nil, nil end
	local bay = ContractsState.dockBay()
	local ok, cf = pcall(Depots.zoneCFrame, active.to, bay)
	if ok and cf then
		return cf, active.to
	end
	return nil, nil
end

----------------------------------------------------------------
-- STATE
----------------------------------------------------------------
local STATE = {
	-- Auto Farm
	autoFarm = false,
	jobPriority = "Shortest Distance",
	maxDistKm = 8,
	autoDeliverInstant = false,
	autoDeliverSmooth = false,
	smoothDriveSpeed = 130,
	autoDrive = true,
	autoRefuel = true,
	autoRepair = true,
	autoClaimRewards = true,
	-- Vehicle
	speedBoost = false,
	boostPower = 1.5,
	passTraffic = false,
	instantBrake = false,
	-- Garage
	selectedTruck = nil,
	-- Protection
	ignoreSpeedCam = true,
	ignoreCrash = true,
	ignorePropHits = true,
	freeTolls = false,
	-- Teleports
	selectedDepot = 1,
	selectedGasStation = 1,
	selectedRepairShop = 1,
	-- Visuals
	showGasStations = false,
	showRepairShops = false,
	showDelivery = false,
	showOtherTrucks = false,
	antiAFK = true,
	lowPowerAFK = false,
	-- Runtime
	status = "Ready",
	trips = 0,
	earned = 0,
	servicing = false,
	contractStartedAt = os.clock(),
	contractTrackId = nil,
	timeSafetyMult = 1.0,
}

if prevSavedState then
	for _, k in ipairs({
		"autoFarm", "jobPriority", "maxDistKm", "autoDeliverInstant", "autoDeliverSmooth",
		"smoothDriveSpeed", "autoDrive", "autoRefuel", "autoRepair", "autoClaimRewards",
		"speedBoost", "boostPower", "passTraffic", "instantBrake", "ignoreSpeedCam",
		"ignoreCrash", "ignorePropHits", "freeTolls", "showGasStations", "showRepairShops",
		"showDelivery", "showOtherTrucks", "antiAFK", "lowPowerAFK", "trips", "earned",
	}) do
		if prevSavedState[k] ~= nil then
			STATE[k] = prevSavedState[k]
		end
	end
end

if ContractsState.active then
	STATE.contractTrackId = ContractsState.active.id
	if prevSavedState and prevSavedState.contractTrackId == ContractsState.active.id and type(prevSavedState.contractStartedAt) == "number" then
		STATE.contractStartedAt = prevSavedState.contractStartedAt
	else
		STATE.contractStartedAt = os.clock() - 15
	end
end

----------------------------------------------------------------
-- ROUTE POLYLINE MATH & ROAD AUTOPILOT (DriveInput.read hook)
----------------------------------------------------------------
local AUTOPILOT = {
	active = false,
	holdStop = false,
	throttle = 0,
	brake = 0,
	steer = 0,
	handbrake = false,
	hintIdx = 1,
	routeRef = nil,
	stuckTimer = 0,
	hardStuckTimer = 0,
	reverseUntil = 0,
	reverseSteer = 0,
	lastCheckPos = nil,
}

local origDriveInputRead = DriveInput.read
DriveInput.read = function(...)
	local real = origDriveInputRead(...)
	if running and (AUTOPILOT.active or AUTOPILOT.holdStop) then
		if AUTOPILOT.holdStop then
			return {
				throttle = 0,
				brake = 1,
				steer = 0,
				handbrake = true,
				wheel = true,
			}
		end
		return {
			throttle = AUTOPILOT.throttle,
			brake = AUTOPILOT.brake,
			steer = AUTOPILOT.steer,
			handbrake = AUTOPILOT.handbrake,
			wheel = true,
		}
	end
	return real
end

local function locateOnRoute(route, pos: Vector3, hintIdx: number): (number, number, number)
	local pts = route.pts
	local cum = route.cum
	local nSeg = #pts - 1
	if nSeg < 1 then return 1, 0, 0 end

	local function scanRange(iMin: number, iMax: number)
		local bIdx = iMin
		local bS = cum[iMin] or 0
		local bDist2 = math.huge
		for i = iMin, iMax do
			local a = pts[i]
			local b = pts[i + 1]
			local abx, abz = b.X - a.X, b.Z - a.Z
			local len2 = abx * abx + abz * abz
			local t = 0
			if len2 > 1e-5 then
				t = math.clamp(((pos.X - a.X) * abx + (pos.Z - a.Z) * abz) / len2, 0, 1)
			end
			local px = a.X + abx * t
			local pz = a.Z + abz * t
			local dx, dz = pos.X - px, pos.Z - pz
			local d2 = dx * dx + dz * dz
			if d2 < bDist2 then
				bDist2 = d2
				bIdx = i
				bS = cum[i] + (cum[i + 1] - cum[i]) * t
			end
		end
		return bIdx, bS, math.sqrt(bDist2)
	end

	local lo = math.max(1, hintIdx - 15)
	local hi = math.min(nSeg, hintIdx + 90)
	local idx, sVal, dist = scanRange(lo, hi)
	if dist > 48 and (lo > 1 or hi < nSeg) then
		idx, sVal, dist = scanRange(1, nSeg)
	end
	return idx, sVal, dist
end

local function sampleRoute(route, sQuery: number): (Vector3, Vector3)
	local pts = route.pts
	local cum = route.cum
	local n = #cum
	if n < 2 then
		return pts[1] or Vector3.zero, Vector3.new(0, 0, -1)
	end
	local sClamped = math.clamp(sQuery, 0, route.total)
	local lo, hi = 1, n
	while hi - lo > 1 do
		local mid = (lo + hi) // 2
		if cum[mid] <= sClamped then
			lo = mid
		else
			hi = mid
		end
	end
	local segLen = cum[hi] - cum[lo]
	local alpha = segLen > 1e-4 and math.clamp((sClamped - cum[lo]) / segLen, 0, 1) or 0
	local p = pts[lo]:Lerp(pts[hi], alpha)
	local d = pts[hi] - pts[lo]
	local flat = Vector3.new(d.X, 0, d.Z)
	local tang = flat.Magnitude > 1e-3 and flat.Unit or Vector3.new(0, 0, -1)
	return p, tang
end

local function nearestCameraLimitKmh(c: BasePart): number?
	if #SPEED_CAMERAS == 0 then return nil end
	local pos = c.Position
	local look = c.CFrame.LookVector
	local bestLimit = nil
	for _, cam in ipairs(SPEED_CAMERAS) do
		if cam.limitKmh and look:Dot(cam.forward) > 0.35 then
			local rel = pos - cam.position
			local along = rel:Dot(cam.forward)
			if along >= -190 and along <= 10 and math.abs(rel.Y) <= 30 then
				local right = cam.forward:Cross(Vector3.yAxis)
				if math.abs(rel:Dot(right)) <= (cam.halfWidth or 20) + 6 then
					local allowed = SpeedCameraConfig.limitFor(cam.limitKmh) + SpeedCameraConfig.TOLERANCE - 3
					if not bestLimit or allowed < bestLimit then
						bestLimit = allowed
					end
				end
			end
		end
	end
	return bestLimit
end

local SAMPLE_OFFSETS = { 18, 38, 65, 100, 145, 200, 260 }
local function computeTargetSpeedKmh(route, sNow: number, c: BasePart): number
	local sim = TruckController.getSim()
	local baseMax = (sim and sim.config and sim.config.maxSpeedKmh) or 160
	local targetKmh = baseMax

	-- Road curvature speed limits ahead
	for _, off in ipairs(SAMPLE_OFFSETS) do
		local sMid = sNow + off
		if sMid >= route.total - 6 then break end
		local _, t1 = sampleRoute(route, math.max(0, sMid - 14))
		local _, t2 = sampleRoute(route, math.min(route.total, sMid + 14))
		local dot = math.clamp(t1:Dot(t2), -1, 1)
		local angle = math.acos(dot)
		if angle > 0.035 then
			local arcMeters = 28 * METERS_PER_STUD
			local radiusM = math.max(6, arcMeters / angle)
			local cornerMps = math.sqrt(4.2 * radiusM)
			local distM = math.max(0, (off - 12) * METERS_PER_STUD)
			local allowMps = math.sqrt(cornerMps * cornerMps + 2 * 4.8 * distM)
			local allowKmh = math.max(24, allowMps * 3.6)
			if allowKmh < targetKmh then
				targetKmh = allowKmh
			end
		end
	end

	-- Final dock / waypoint approach braking
	local remStuds = math.max(0, route.total - sNow)
	if remStuds < 280 then
		local approachKmh = math.clamp(14 + remStuds * 0.24, 14, 75)
		if approachKmh < targetKmh then
			targetKmh = approachKmh
		end
	end
	if remStuds < 45 then
		targetKmh = math.min(targetKmh, 16)
	end

	-- Speed camera compliance
	local camAllow = nearestCameraLimitKmh(c)
	if camAllow and camAllow < targetKmh then
		targetKmh = camAllow
	end

	return targetKmh
end

local function stepRoadAutopilot(dt: number)
	if STATE.servicing then
		AUTOPILOT.holdStop = true
		AUTOPILOT.active = false
		return
	end
	AUTOPILOT.holdStop = false

	local wantRoadDrive = STATE.autoDrive and not STATE.autoDeliverInstant and not STATE.autoDeliverSmooth
	if not wantRoadDrive then
		AUTOPILOT.active = false
		return
	end

	local t = getTruck()
	local c = getChassis()
	if not t or not c or t:GetAttribute("Frozen") then
		AUTOPILOT.active = false
		return
	end

	-- If inside active delivery dock zone, hold full brake & handbrake to unload!
	local active = ContractsState.active
	if active and active.to and Depots.inZone(active.to, c.Position) then
		AUTOPILOT.active = true
		AUTOPILOT.throttle = 0
		AUTOPILOT.brake = 1
		AUTOPILOT.steer = 0
		AUTOPILOT.handbrake = true
		AUTOPILOT.stuckTimer = 0
		AUTOPILOT.hardStuckTimer = 0
		if STATE.autoFarm then
			STATE.status = string.format("Unloading %s at %s...", tostring(active.cargo), Depots.townName(active.to))
		end
		return
	end

	local route, rgIdx = RouteGuide.mapRoute()
	if not route or not route.pts or #route.pts < 2 then
		-- Fallback: if very close to delivery bay (< 140 studs) and RouteGuide hid chevrons in dock row, steer directly into bay!
		if active and active.to and Depots.inPark(active.to, c.Position) then
			local zoneCF = activeDeliveryCFrame()
			if zoneCF then
				local pos = c.Position
				local toBay = zoneCF.Position - pos
				local dBay = Vector3.new(toBay.X, 0, toBay.Z).Magnitude
				if dBay < 4 then
					AUTOPILOT.active = true
					AUTOPILOT.throttle = 0
					AUTOPILOT.brake = 1
					AUTOPILOT.steer = 0
					AUTOPILOT.handbrake = true
					return
				end
				local flatLook = Vector3.new(c.CFrame.LookVector.X, 0, c.CFrame.LookVector.Z)
				flatLook = flatLook.Magnitude > 0.05 and flatLook.Unit or Vector3.new(0, 0, -1)
				local flatRight = Vector3.new(-flatLook.Z, 0, flatLook.X)
				local localX = toBay:Dot(flatRight)
				local localZ = toBay:Dot(flatLook)
				local angle = math.atan2(localX, math.max(localZ, 0.5))
				local spd = getSignedSpeedKmh()
				local wantSpd = math.clamp(dBay * 0.45, 10, 28)
				AUTOPILOT.active = true
				AUTOPILOT.steer = math.clamp(angle * 2.4, -1, 1)
				AUTOPILOT.throttle = spd < wantSpd and 0.45 or 0
				AUTOPILOT.brake = spd > wantSpd + 4 and 0.6 or 0
				AUTOPILOT.handbrake = false
				return
			end
		end
		AUTOPILOT.active = false
		return
	end

	if AUTOPILOT.routeRef ~= route then
		AUTOPILOT.routeRef = route
		AUTOPILOT.hintIdx = rgIdx or 1
		AUTOPILOT.stuckTimer = 0
		AUTOPILOT.hardStuckTimer = 0
	end

	local frontPos = c.Position + c.CFrame.LookVector * 7
	local idx, sNow, crossErr = locateOnRoute(route, frontPos, AUTOPILOT.hintIdx)
	AUTOPILOT.hintIdx = idx

	local remStuds = math.max(0, route.total - sNow)
	if not active and remStuds < 18 then
		AUTOPILOT.active = true
		AUTOPILOT.throttle = 0
		AUTOPILOT.brake = 1
		AUTOPILOT.steer = 0
		AUTOPILOT.handbrake = true
		return
	end

	local signedKmh = getSignedSpeedKmh()
	local absKmh = math.abs(signedKmh)
	local now = os.clock()

	-- Reverse maneuver if currently unstucking
	if now < AUTOPILOT.reverseUntil then
		AUTOPILOT.active = true
		AUTOPILOT.throttle = 0
		AUTOPILOT.brake = 0.85
		AUTOPILOT.steer = AUTOPILOT.reverseSteer
		AUTOPILOT.handbrake = false
		return
	end

	local lookDist = math.clamp(15 + absKmh * 0.36, 15, 64)
	local targetPt, routeTang = sampleRoute(route, math.min(route.total, sNow + lookDist))

	local flatLook = Vector3.new(c.CFrame.LookVector.X, 0, c.CFrame.LookVector.Z)
	flatLook = flatLook.Magnitude > 0.05 and flatLook.Unit or Vector3.new(0, 0, -1)
	local flatRight = Vector3.new(-flatLook.Z, 0, flatLook.X)

	local rel = targetPt - frontPos
	local localX = rel:Dot(flatRight)
	local localZ = rel:Dot(flatLook)

	local steerCmd
	local sharpReversal = false
	if localZ <= 1.0 then
		sharpReversal = true
		steerCmd = localX >= 0 and 1 or -1
	else
		local angle = math.atan2(localX, localZ)
		local headingErr = math.atan2(routeTang:Dot(flatRight), math.max(0.1, routeTang:Dot(flatLook)))
		local damp = absKmh > 60 and 0.22 or 0.1
		steerCmd = math.clamp((angle + headingErr * damp) * 2.2, -1, 1)
	end

	local targetKmh = computeTargetSpeedKmh(route, sNow, c)
	if sharpReversal then
		targetKmh = math.min(targetKmh, 22)
	elseif math.abs(steerCmd) > 0.65 then
		targetKmh = math.min(targetKmh, 48)
	end
	if crossErr > 16 then
		targetKmh = math.min(targetKmh, 55)
	end

	local throttleCmd = 0
	local brakeCmd = 0
	local errKmh = targetKmh - signedKmh

	if signedKmh < -1.5 then
		-- Transition from reverse back to forward cleanly
		throttleCmd = 1
		brakeCmd = 0
	elseif errKmh > 2 then
		throttleCmd = math.clamp(0.28 + errKmh / 28, 0.25, 1)
		brakeCmd = 0
	elseif errKmh >= -4 then
		throttleCmd = math.clamp(0.12 + errKmh * 0.03, 0, 0.25)
		brakeCmd = 0
	else
		throttleCmd = 0
		brakeCmd = math.clamp((-errKmh - 3) / 26, 0.1, 1)
	end

	-- Stuck detection & automatic recovery
	if throttleCmd > 0.35 and absKmh < 2.5 then
		AUTOPILOT.stuckTimer += dt
		AUTOPILOT.hardStuckTimer += dt
		if AUTOPILOT.hardStuckTimer >= 6.5 then
			AUTOPILOT.hardStuckTimer = 0
			AUTOPILOT.stuckTimer = 0
			local snapPt, snapTang = sampleRoute(route, math.min(route.total - 4, sNow + 10))
			task.spawn(safeTeleportTruck, CFrame.lookAlong(snapPt + Vector3.new(0, 2, 0), snapTang))
		elseif AUTOPILOT.stuckTimer >= 2.2 then
			AUTOPILOT.stuckTimer = 0
			AUTOPILOT.reverseUntil = now + 1.6
			AUTOPILOT.reverseSteer = -(steerCmd >= 0 and 1 or -1)
		end
	elseif absKmh > 6 then
		AUTOPILOT.stuckTimer = 0
		if crossErr < 35 then
			AUTOPILOT.hardStuckTimer = 0
		end
	end

	-- Off-road snap-back if knocked > 65 studs off the route for 4s
	if crossErr > 65 then
		AUTOPILOT.hardStuckTimer += dt
		if AUTOPILOT.hardStuckTimer >= 4.5 then
			AUTOPILOT.hardStuckTimer = 0
			local snapPt, snapTang = sampleRoute(route, sNow)
			task.spawn(safeTeleportTruck, CFrame.lookAlong(snapPt + Vector3.new(0, 2, 0), snapTang))
		end
	end

	AUTOPILOT.active = true
	AUTOPILOT.throttle = throttleCmd
	AUTOPILOT.brake = brakeCmd
	AUTOPILOT.steer = steerCmd
	AUTOPILOT.handbrake = false

	if STATE.autoFarm and active and active.to then
		STATE.status = string.format(
			"Road Driving -> %s (%.1f km left | %s)",
			Depots.townName(active.to),
			(remStuds * METERS_PER_STUD) / 1000,
			formatSpeed(absKmh)
		)
	end
end

trackConn(RunService.Heartbeat:Connect(stepRoadAutopilot))

----------------------------------------------------------------
-- SPEED BOOST (Real TruckPhysics Config Scaling)
----------------------------------------------------------------
local baseSimSpecs = setmetatable({}, { __mode = "k" })

local function syncSimBoost()
	local sim = TruckController.getSim()
	if not sim or not sim.config then return end

	local base = baseSimSpecs[sim]
	if not base then
		-- Clone shared TruckConfig table onto this sim instance so shared specs stay untouched
		local sharedCfg = TruckConfig.exists(sim.truckId) and TruckConfig.get(sim.truckId) or nil
		if sharedCfg and sim.config == sharedCfg then
			sim.config = deepClone(sharedCfg)
		end
		base = {
			maxSpeedKmh = sim.config.maxSpeedKmh or 150,
			torqueCurve = deepClone(sim.config.engine.torqueCurve),
			maxDecelG = sim.config.brakes.maxDecelG,
		}
		baseSimSpecs[sim] = base
	end

	local mult = STATE.speedBoost and STATE.boostPower or 1.0
	sim.config.maxSpeedKmh = base.maxSpeedKmh * mult
	for i, pt in ipairs(base.torqueCurve) do
		sim.config.engine.torqueCurve[i][2] = pt[2] * mult
	end
	sim.config.brakes.maxDecelG = base.maxDecelG * (1 + (mult - 1) * 0.45)
end

local function restoreAllSimBoost()
	local sim = TruckController.getSim()
	if sim and baseSimSpecs[sim] then
		local base = baseSimSpecs[sim]
		sim.config.maxSpeedKmh = base.maxSpeedKmh
		for i, pt in ipairs(base.torqueCurve) do
			sim.config.engine.torqueCurve[i][2] = pt[2]
		end
		sim.config.brakes.maxDecelG = base.maxDecelG
	end
end

----------------------------------------------------------------
-- TRAFFIC, PROP, CAMERA & TOLL PROTECTIONS
----------------------------------------------------------------
local origTruckBoxGet = TruckBox.get
TruckBox.get = function(model, ...)
	if running and (STATE.passTraffic or STATE.ignoreCrash) and model == getTruck() then
		return nil
	end
	return origTruckBoxGet(model, ...)
end

local origOnPost = PropTouch.onPost
local origPost = PropTouch.post
local origBlocks = PropTouch.blocks

PropTouch.onPost = function(name, ...)
	if running and STATE.ignorePropHits then
		return true
	end
	return origOnPost(name, ...)
end

PropTouch.post = function(self, ...)
	if running and STATE.ignorePropHits then
		return false
	end
	return origPost(self, ...)
end

PropTouch.blocks = function(self, ...)
	if running and STATE.ignorePropHits then
		return false
	end
	return origBlocks(self, ...)
end

-- Persistent single-install __namecall hook (never stacks on re-execute)
genv._TDHubHookState = STATE
if not genv._TDHubNamecallInstalled then
	local mt = getrawmetatable and getrawmetatable(game)
	if mt and setreadonly and newcclosure and getnamecallmethod then
		local oldNamecall = mt.__namecall
		if pcall(setreadonly, mt, false) then
			mt.__namecall = newcclosure(function(self, ...)
				local st = genv._TDHubHookState
				if st and getnamecallmethod() == "FireServer" then
					local n = self.Name
					if (n == "TrafficHit" or n == "TrafficRest" or n == "TruckCrashDiag") and (st.ignoreCrash or st.passTraffic) then
						return nil
					end
					if n == "PropHit" and st.ignorePropHits then
						return nil
					end
				end
				return oldNamecall(self, ...)
			end)
			pcall(setreadonly, mt, true)
			genv._TDHubNamecallInstalled = true
		end
	end
end

local tollCooldowns = {}
trackConn(RunService.Heartbeat:Connect(function()
	syncSimBoost()

	local c = getChassis()
	if not c then return end

	-- Instant brake: stop forward speed cleanly without blocking reverse gear
	if STATE.instantBrake and UIS:IsKeyDown(Enum.KeyCode.S) and not UIS:GetFocusedTextBox() then
		local fwd = c.AssemblyLinearVelocity:Dot(c.CFrame.LookVector)
		if fwd > 2 then
			c.AssemblyLinearVelocity = Vector3.new(0, math.min(0, c.AssemblyLinearVelocity.Y), 0)
			c.AssemblyAngularVelocity = Vector3.zero
		end
	end

	-- Server-side Speed Camera velocity limiter when approaching a camera trap
	if STATE.ignoreSpeedCam and #SPEED_CAMERAS > 0 then
		local camAllowKmh = nearestCameraLimitKmh(c)
		if camAllowKmh then
			local vel = c.AssemblyLinearVelocity
			local fwdStuds = vel:Dot(c.CFrame.LookVector)
			local curKmh = math.abs(fwdStuds) * METERS_PER_STUD * 3.6
			if curKmh > camAllowKmh then
				local maxStuds = camAllowKmh / (METERS_PER_STUD * 3.6)
				local excess = (math.abs(fwdStuds) - maxStuds) * math.sign(fwdStuds)
				c.AssemblyLinearVelocity = vel - c.CFrame.LookVector * excess
			end
		end
	end

	-- Server-side Toll Gate plane skip
	if STATE.freeTolls and #TOLL_GATES > 0 then
		local pos = c.Position
		local look = c.CFrame.LookVector
		local now = os.clock()
		for idx, gate in ipairs(TOLL_GATES) do
			if (tollCooldowns[idx] or 0) <= now and look:Dot(gate.forward) > 0.35 then
				local rel = pos - gate.position
				local along = rel:Dot(gate.forward)
				if along >= -24 and along <= -3 and math.abs(rel.Y) <= 28 then
					local right = gate.forward:Cross(Vector3.yAxis)
					if math.abs(rel:Dot(right)) <= (gate.halfWidth or 60) + 4 then
						tollCooldowns[idx] = now + 4
						local t = getTruck()
						if t then
							local jumpOffset = gate.forward * (math.abs(along) + 18)
							t:PivotTo(t:GetPivot() + jumpOffset)
						end
						break
					end
				end
			end
		end
	end
end))

-- Disable CanCollide on TrafficWrecks & Breakable street props when toggles are active
task.spawn(function()
	while running do
		if STATE.passTraffic or STATE.ignoreCrash then
			local wrecks = workspace:FindFirstChild("TrafficWrecks")
			if wrecks then
				for _, d in ipairs(wrecks:GetDescendants()) do
					if d:IsA("BasePart") and d.CanCollide then
						d.CanCollide = false
					end
				end
			end
		end
		if STATE.ignorePropHits then
			local c = getChassis()
			local rf = workspace:FindFirstChild("World") and workspace.World:FindFirstChild("RoadFurniture")
			if c and rf then
				local p = c.Position
				for _, prop in ipairs(CollectionService:GetTagged("Breakable")) do
					if prop:IsDescendantOf(rf) then
						local piv = prop:GetPivot().Position
						if (math.abs(piv.X - p.X) < 160 and math.abs(piv.Z - p.Z) < 160) then
							for _, part in ipairs(prop:GetDescendants()) do
								if part:IsA("BasePart") and part.CanCollide then
									part.CanCollide = false
								end
							end
						end
					end
				end
			end
		end
		task.wait(0.4)
	end
end)

----------------------------------------------------------------
-- JOB EVENT TRACKING (Trips, Cash Earned, Anti-Cheat Calibration)
----------------------------------------------------------------
local jobEventRemote = Remotes:FindFirstChild("JobEvent")
if jobEventRemote then
	trackConn(jobEventRemote.OnClientEvent:Connect(function(kind, payload)
		if kind == "active" and type(payload) == "table" then
			STATE.contractTrackId = payload.id
			STATE.contractStartedAt = os.clock()
		elseif kind == "delivered" and type(payload) == "table" then
			local cnt = tonumber(payload.count) or 1
			local pay = tonumber(payload.pay) or 0
			STATE.trips += cnt
			STATE.earned += pay
			STATE.status = string.format("Delivered! +$%d (Trips: %d)", pay, STATE.trips)
		elseif kind == "rejected" then
			STATE.timeSafetyMult = math.min(1.25, STATE.timeSafetyMult + 0.12)
			STATE.status = "Trip rejected by server speed check — increased safe timer"
		end
	end))
end

----------------------------------------------------------------
-- LEVEL UI
----------------------------------------------------------------
local Level = (function()
	local Players = game:GetService("Players")
	local UIS = game:GetService("UserInputService")
	local TweenService = game:GetService("TweenService")
	local RunService = game:GetService("RunService")
	local HttpService = game:GetService("HttpService")
	local Stats = game:GetService("Stats")
	local TeleportService = game:GetService("TeleportService")

	local player = Players.LocalPlayer
	local env = (getgenv and getgenv()) or _G
	for _, key in { "LevelUI", "LevelTruckUI" } do
		if env[key] and env[key].Unload then
			pcall(env[key].Unload)
		end
	end

	local VERSION = "v1.0"
	local WIDTH, HEIGHT, SIDEBAR = 820, 520, 184
	local FOLDER, CONFIG = "Level", "Level/truckdriver.json"

	---------------------------------------------------------------- CONFIG

	local config = { accent = "Violet", key = "F9", scale = 100, opacity = 94 }

	pcall(function()
		if isfile and isfile(CONFIG) then
			for k, v in HttpService:JSONDecode(readfile(CONFIG)) do
				if type(config[k]) == type(v) then
					config[k] = v
				end
			end
		end
	end)

	local saveQueued = false
	local function saveConfig()
		if saveQueued or not writefile then
			return
		end
		saveQueued = true
		task.delay(0.5, function()
			saveQueued = false
			pcall(function()
				if makefolder and isfolder and not isfolder(FOLDER) then
					makefolder(FOLDER)
				end
				writefile(CONFIG, HttpService:JSONEncode(config))
			end)
		end)
	end

	---------------------------------------------------------------- THEME

	local ACCENTS = {
		{ "Violet", Color3.fromRGB(150, 122, 255) },
		{ "Orchid", Color3.fromRGB(200, 80, 235) },
		{ "Azure", Color3.fromRGB(84, 156, 255) },
		{ "Mint", Color3.fromRGB(72, 210, 150) },
		{ "Ember", Color3.fromRGB(255, 128, 82) },
	}

	local C = {
		window = Color3.fromRGB(17, 16, 22),
		side = Color3.fromRGB(24, 22, 32),
		card = Color3.fromRGB(29, 28, 37),
		raised = Color3.fromRGB(43, 41, 54),
		line = Color3.fromRGB(62, 59, 77),
		text = Color3.fromRGB(242, 240, 248),
		sub = Color3.fromRGB(165, 161, 180),
		dim = Color3.fromRGB(122, 118, 138),
		good = Color3.fromRGB(92, 220, 140),
	}

	local accent = ACCENTS[1][2]
	for _, a in ACCENTS do
		if a[1] == config.accent then
			accent = a[2]
		end
	end

	local SANS = "rbxasset://fonts/families/Montserrat.json"
	local SERIF = "rbxasset://fonts/families/Merriweather.json"
	local MONO = "rbxasset://fonts/families/RobotoMono.json"
	local W = Enum.FontWeight
	local function font(family, weight, italic)
		return Font.new(family, weight or W.Medium, italic and Enum.FontStyle.Italic or Enum.FontStyle.Normal)
	end

	---------------------------------------------------------------- HELPERS

	local connections, cleanups, accentHooks = {}, {}, {}

	local function connect(signal, fn)
		local c = signal:Connect(fn)
		table.insert(connections, c)
		return c
	end

	local function onAccent(fn)
		table.insert(accentHooks, fn)
		fn(accent)
	end

	local function new(class, props, parent)
		local inst = Instance.new(class)
		if inst:IsA("GuiObject") then
			inst.BorderSizePixel = 0
			inst.BackgroundColor3 = C.card
		end
		if inst:IsA("GuiButton") then
			inst.AutoButtonColor = false
		end
		for k, v in props do
			inst[k] = v
		end
		inst.Parent = parent
		return inst
	end

	local function corner(parent, r)
		return new("UICorner", { CornerRadius = UDim.new(0, r) }, parent)
	end

	local function stroke(parent, color, transparency)
		return new("UIStroke", {
			Color = color or C.line,
			Transparency = transparency or 0.45,
			ApplyStrokeMode = Enum.ApplyStrokeMode.Border,
		}, parent)
	end

	local function pad(parent, x, y)
		return new("UIPadding", {
			PaddingLeft = UDim.new(0, x),
			PaddingRight = UDim.new(0, x),
			PaddingTop = UDim.new(0, y),
			PaddingBottom = UDim.new(0, y),
		}, parent)
	end

	local function list(parent, gap, horizontal)
		return new("UIListLayout", {
			Padding = UDim.new(0, gap),
			SortOrder = Enum.SortOrder.LayoutOrder,
			FillDirection = horizontal and Enum.FillDirection.Horizontal or Enum.FillDirection.Vertical,
		}, parent)
	end

	local function label(parent, text, size, color, face, props)
		local l = new("TextLabel", {
			BackgroundTransparency = 1,
			Text = text,
			TextSize = size,
			TextColor3 = color,
			FontFace = face or font(SANS),
			TextXAlignment = Enum.TextXAlignment.Left,
			Size = UDim2.new(1, 0, 0, size + 6),
		}, parent)
		for k, v in props or {} do
			l[k] = v
		end
		return l
	end

	local function tween(inst, time, props)
		local t = TweenService:Create(inst, TweenInfo.new(time, Enum.EasingStyle.Quint, Enum.EasingDirection.Out), props)
		t:Play()
		return t
	end

	-- Line icons on a 24x24 grid: {x1,y1,x2,y2} is a line, {cx,cy,r} a circle.
	local ICONS = {
		home = { { 4, 11, 12, 4 }, { 12, 4, 20, 11 }, { 6, 10, 6, 20 }, { 18, 10, 18, 20 }, { 6, 20, 18, 20 }, { 12, 15, 12, 20 } },
		eye = { { 2, 12, 7, 7 }, { 7, 7, 17, 7 }, { 17, 7, 22, 12 }, { 22, 12, 17, 17 }, { 17, 17, 7, 17 }, { 7, 17, 2, 12 }, { 12, 12, 2.6 } },
		globe = { { 12, 12, 9 }, { 3, 12, 21, 12 }, { 12, 3, 8, 12 }, { 8, 12, 12, 21 }, { 12, 3, 16, 12 }, { 16, 12, 12, 21 } },
		users = { { 9, 8, 3.5 }, { 3, 20, 4, 16 }, { 4, 16, 14, 16 }, { 14, 16, 15, 20 }, { 17, 8, 2.5 }, { 17, 15, 20, 15 }, { 20, 15, 21, 19 } },
		server = { { 4, 4, 20, 4 }, { 4, 10, 20, 10 }, { 4, 4, 4, 10 }, { 20, 4, 20, 10 }, { 4, 14, 20, 14 }, { 4, 20, 20, 20 }, { 4, 14, 4, 20 }, { 20, 14, 20, 20 }, { 7, 7, 9, 7 }, { 7, 17, 9, 17 } },
		sliders = { { 4, 7, 11, 7 }, { 17, 7, 20, 7 }, { 14, 7, 2.6 }, { 4, 17, 7, 17 }, { 13, 17, 20, 17 }, { 10, 17, 2.6 } },
		search = { { 11, 11, 6 }, { 15.5, 15.5, 20, 20 } },
		chevron = { { 6, 9, 12, 15 }, { 12, 15, 18, 9 } },
		minus = { { 6, 12, 18, 12 } },
		close = { { 7, 7, 17, 17 }, { 17, 7, 7, 17 } },
		gauge = { { 12, 13, 8 }, { 12, 13, 16, 9 } },
		wifi = { { 3, 10, 12, 5 }, { 12, 5, 21, 10 }, { 7, 14, 12, 11 }, { 12, 11, 17, 14 }, { 12, 18, 1 } },
		clock = { { 12, 12, 9 }, { 12, 7, 12, 12 }, { 12, 12, 15, 14 } },
		play = { { 12, 12, 9 }, { 10, 8, 16, 12 }, { 16, 12, 10, 16 }, { 10, 8, 10, 16 } },
		truck = { { 2, 6, 14, 6 }, { 14, 6, 14, 17 }, { 2, 6, 2, 17 }, { 2, 17, 22, 17 }, { 14, 10, 19, 10 }, { 19, 10, 22, 13 }, { 22, 13, 22, 17 }, { 7, 19, 2 }, { 18, 19, 2 } },
		garage = { { 3, 9, 12, 4 }, { 12, 4, 21, 9 }, { 3, 9, 3, 20 }, { 21, 9, 21, 20 }, { 7, 12, 7, 20 }, { 17, 12, 17, 20 }, { 7, 12, 17, 12 }, { 7, 16, 17, 16 } },
		shield = { { 12, 3, 20, 6 }, { 20, 6, 19, 14 }, { 19, 14, 12, 21 }, { 12, 21, 5, 14 }, { 5, 14, 4, 6 }, { 4, 6, 12, 3 } },
		pin = { { 12, 10, 2.6 }, { 5, 10, 8, 4 }, { 8, 4, 16, 4 }, { 16, 4, 19, 10 }, { 19, 10, 12, 21 }, { 12, 21, 5, 10 } },
		coin = { { 12, 12, 9 }, { 12, 7, 12, 17 } },
		check = { { 5, 13, 10, 18 }, { 10, 18, 19, 7 } },
		fuel = { { 5, 4, 13, 4 }, { 5, 4, 5, 20 }, { 13, 4, 13, 20 }, { 3, 20, 15, 20 }, { 5, 10, 13, 10 }, { 13, 12, 18, 12 }, { 18, 12, 18, 17 } },
		pulse = { { 2, 12, 7, 12 }, { 7, 12, 10, 5 }, { 10, 5, 14, 19 }, { 14, 19, 17, 12 }, { 17, 12, 22, 12 } },
		bars = { { 5, 20, 5, 14 }, { 12, 20, 12, 9 }, { 19, 20, 19, 4 } },
	}

	local function icon(parent, name, size, color, props)
		local holder = new("Frame", { BackgroundTransparency = 1, Size = UDim2.fromOffset(size, size) }, parent)
		for k, v in props or {} do
			holder[k] = v
		end
		local s, thick = size / 24, name == "bars" and size / 6 or math.max(1.4, size / 13)
		local parts = {}
		for _, d in ICONS[name] do
			if #d == 3 then
				local f = new("Frame", {
					BackgroundTransparency = 1,
					AnchorPoint = Vector2.new(0.5, 0.5),
					Position = UDim2.fromOffset(d[1] * s, d[2] * s),
					Size = UDim2.fromOffset(d[3] * 2 * s, d[3] * 2 * s),
				}, holder)
				new("UICorner", { CornerRadius = UDim.new(1, 0) }, f)
				table.insert(parts, { new("UIStroke", { Thickness = thick }, f), "Color" })
			else
				local a, b = Vector2.new(d[1], d[2]) * s, Vector2.new(d[3], d[4]) * s
				local delta, mid = b - a, (a + b) / 2
				local f = new("Frame", {
					AnchorPoint = Vector2.new(0.5, 0.5),
					Position = UDim2.fromOffset(mid.X, mid.Y),
					Size = UDim2.fromOffset(delta.Magnitude + thick * 0.6, thick),
					Rotation = math.deg(math.atan2(delta.Y, delta.X)),
				}, holder)
				new("UICorner", { CornerRadius = UDim.new(1, 0) }, f)
				table.insert(parts, { f, "BackgroundColor3" })
			end
		end
		local function setColor(c)
			for _, p in parts do
				p[1][p[2]] = c
			end
		end
		setColor(color)
		return holder, setColor
	end

	---------------------------------------------------------------- WINDOW

	local gui = new("ScreenGui", {
		Name = "Level",
		ResetOnSpawn = false,
		IgnoreGuiInset = true,
		DisplayOrder = 1000,
		ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
	}, player:WaitForChild("PlayerGui"))

	local window = new("Frame", {
		Name = "Window",
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.fromOffset(WIDTH, HEIGHT),
		BackgroundColor3 = C.window,
		Active = true,
	}, gui)
	corner(window, 16)
	stroke(window, C.line, 0.2)
	local windowScale = new("UIScale", {}, window)

	local function fitScale(factor)
		local view = gui.AbsoluteSize
		local fit = math.min(1, (view.X - 24) / WIDTH, (view.Y - 24) / HEIGHT)
		return math.max(0.35, fit * config.scale / 100) * (factor or 1)
	end
	windowScale.Scale = fitScale(0.94)
	connect(gui:GetPropertyChangedSignal("AbsoluteSize"), function()
		windowScale.Scale = fitScale()
	end)

	local side = new("Frame", {
		Position = UDim2.fromOffset(8, 8),
		Size = UDim2.new(0, SIDEBAR, 1, -16),
		BackgroundColor3 = Color3.new(1, 1, 1),
	}, window)
	corner(side, 12)
	stroke(side, C.line, 0.55)
	local sideGradient = new("UIGradient", { Rotation = 65 }, side)
	onAccent(function(a)
		sideGradient.Color = ColorSequence.new(C.side, C.side:Lerp(a, 0.16))
	end)

	local function applyOpacity()
		local t = 1 - config.opacity / 100
		window.BackgroundTransparency = t
		side.BackgroundTransparency = t
	end
	applyOpacity()

	-- Brand
	local _, brandColor = icon(side, "bars", 20, accent, { Position = UDim2.fromOffset(16, 18) })
	onAccent(brandColor)
	label(side, "Level", 21, C.text, font(SANS, W.Bold), {
		Position = UDim2.fromOffset(44, 14),
		Size = UDim2.fromOffset(80, 28),
	})
	local version = label(side, VERSION, 10, accent, font(SANS, W.SemiBold), {
		AnchorPoint = Vector2.new(1, 0),
		Position = UDim2.new(1, -14, 0, 19),
		Size = UDim2.fromOffset(38, 18),
		TextXAlignment = Enum.TextXAlignment.Center,
	})
	corner(version, 6)
	local versionStroke = stroke(version, accent, 0.4)
	onAccent(function(a)
		version.TextColor3 = a
		versionStroke.Color = a
	end)

	local nav = new("ScrollingFrame", {
		BackgroundTransparency = 1,
		Position = UDim2.fromOffset(8, 58),
		Size = UDim2.new(1, -16, 1, -122),
		ScrollBarThickness = 0,
		CanvasSize = UDim2.new(),
		AutomaticCanvasSize = Enum.AutomaticSize.Y,
	}, side)
	list(nav, 3)

	-- Profile
	local profile = new("Frame", {
		BackgroundTransparency = 1,
		AnchorPoint = Vector2.new(0, 1),
		Position = UDim2.new(0, 12, 1, -10),
		Size = UDim2.new(1, -24, 0, 40),
	}, side)
	local function avatar(parent, userId, size, props)
		local img = new("ImageLabel", {
			Size = UDim2.fromOffset(size, size),
			BackgroundColor3 = C.raised,
			Image = ("rbxthumb://type=AvatarHeadShot&id=%d&w=150&h=150"):format(userId),
		}, parent)
		for k, v in props or {} do
			img[k] = v
		end
		new("UICorner", { CornerRadius = UDim.new(1, 0) }, img)
		return img
	end
	local myAvatar = avatar(profile, player.UserId, 32, { Position = UDim2.fromOffset(0, 4) })
	local avatarRing = stroke(myAvatar, accent, 0)
	onAccent(function(a)
		avatarRing.Color = a
	end)
	local truncate = Enum.TextTruncate.AtEnd
	label(profile, player.DisplayName, 12, C.text, font(SANS, W.SemiBold), {
		Position = UDim2.fromOffset(42, 4),
		Size = UDim2.new(1, -42, 0, 16),
		TextTruncate = truncate,
	})
	label(profile, "@" .. player.Name, 11, C.dim, nil, {
		Position = UDim2.fromOffset(42, 20),
		Size = UDim2.new(1, -42, 0, 14),
		TextTruncate = truncate,
	})

	-- Header
	local header = new("Frame", {
		BackgroundTransparency = 1,
		Position = UDim2.fromOffset(SIDEBAR + 24, 8),
		Size = UDim2.new(1, -(SIDEBAR + 40), 0, 56),
		Active = true,
	}, window)
	local statusLine = label(header, "Ready", 11, C.dim, nil, {
		Position = UDim2.fromOffset(0, 6),
		Size = UDim2.new(1, -290, 0, 14),
		TextTruncate = truncate,
	})
	local pageTitle = label(header, "Home", 22, C.text, font(SERIF, W.Regular, true), {
		Position = UDim2.fromOffset(0, 22),
		Size = UDim2.new(1, -290, 0, 30),
	})

	local function headerButton(name, offset, fn)
		local b = new("TextButton", {
			Text = "",
			AnchorPoint = Vector2.new(1, 0.5),
			Position = UDim2.new(1, offset, 0.5, 0),
			Size = UDim2.fromOffset(32, 32),
			BackgroundColor3 = C.card,
		}, header)
		new("UICorner", { CornerRadius = UDim.new(1, 0) }, b)
		stroke(b)
		icon(b, name, 16, C.sub, { AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromScale(0.5, 0.5) })
		b.MouseEnter:Connect(function()
			tween(b, 0.2, { BackgroundColor3 = C.raised })
		end)
		b.MouseLeave:Connect(function()
			tween(b, 0.2, { BackgroundColor3 = C.card })
		end)
		b.Activated:Connect(fn)
		return b
	end

	local searchBox = new("Frame", {
		AnchorPoint = Vector2.new(1, 0.5),
		Position = UDim2.new(1, -80, 0.5, 0),
		Size = UDim2.fromOffset(196, 32),
	}, header)
	corner(searchBox, 10)
	local searchStroke = stroke(searchBox)
	icon(searchBox, "search", 15, C.dim, { AnchorPoint = Vector2.new(0, 0.5), Position = UDim2.new(0, 10, 0.5, 0) })
	local searchInput = new("TextBox", {
		BackgroundTransparency = 1,
		Position = UDim2.fromOffset(33, 0),
		Size = UDim2.new(1, -88, 1, 0),
		Text = "",
		PlaceholderText = "Search",
		PlaceholderColor3 = C.dim,
		TextColor3 = C.text,
		TextSize = 13,
		FontFace = font(SANS),
		TextXAlignment = Enum.TextXAlignment.Left,
		ClearTextOnFocus = false,
		ClipsDescendants = true,
	}, searchBox)
	local hint = label(searchBox, "Ctrl K", 10, C.sub, font(MONO), {
		AnchorPoint = Vector2.new(1, 0.5),
		Position = UDim2.new(1, -7, 0.5, 0),
		Size = UDim2.fromOffset(44, 20),
		BackgroundTransparency = 0,
		BackgroundColor3 = C.raised,
		TextXAlignment = Enum.TextXAlignment.Center,
	})
	corner(hint, 6)

	local body = new("Frame", {
		BackgroundTransparency = 1,
		Position = UDim2.fromOffset(SIDEBAR + 20, 68),
		Size = UDim2.new(1, -(SIDEBAR + 32), 1, -78),
		ClipsDescendants = true,
	}, window)

	-- Toasts
	local toasts = new("Frame", {
		BackgroundTransparency = 1,
		AnchorPoint = Vector2.new(1, 1),
		Position = UDim2.new(1, -20, 1, -20),
		Size = UDim2.fromOffset(280, 300),
	}, gui)
	list(toasts, 8).VerticalAlignment = Enum.VerticalAlignment.Bottom

	local function notify(title, text)
		local t = new("Frame", { Size = UDim2.new(1, 0, 0, 56), BackgroundColor3 = C.card }, toasts)
		corner(t, 10)
		stroke(t)
		local bar = new("Frame", {
			Position = UDim2.fromOffset(10, 12),
			Size = UDim2.new(0, 3, 1, -24),
			BackgroundColor3 = accent,
		}, t)
		corner(bar, 2)
		label(t, title, 13, C.text, font(SANS, W.SemiBold), { Position = UDim2.fromOffset(24, 9), Size = UDim2.new(1, -34, 0, 18) })
		label(t, text, 12, C.sub, nil, {
			Position = UDim2.fromOffset(24, 28),
			Size = UDim2.new(1, -34, 0, 16),
			TextTruncate = truncate,
		})
		task.delay(3.5, function()
			if t.Parent then
				t:Destroy()
			end
		end)
	end

	---------------------------------------------------------------- UI KIT

	local Level = { Notify = notify }
	local pages, current, searchable = {}, nil, {}

	local function makeScroll()
		local s = new("ScrollingFrame", {
			BackgroundTransparency = 1,
			Size = UDim2.fromScale(1, 1),
			CanvasSize = UDim2.new(),
			AutomaticCanvasSize = Enum.AutomaticSize.Y,
			ScrollBarThickness = 3,
			ScrollBarImageColor3 = C.line,
			ScrollingDirection = Enum.ScrollingDirection.Y,
			Visible = false,
		}, body)
		list(s, 10)
		new("UIPadding", {
			PaddingLeft = UDim.new(0, 2),
			PaddingRight = UDim.new(0, 10),
			PaddingTop = UDim.new(0, 2),
			PaddingBottom = UDim.new(0, 8),
		}, s)
		return s
	end

	local results = makeScroll()

	local function select(page)
		if searchInput.Text ~= "" then
			searchInput.Text = ""
		end
		results.Visible = false
		current = page
		pageTitle.Text = page.name
		for _, p in pages do
			p.paint(p == page)
			p.frame.Visible = p == page
		end
		page.frame.Position = UDim2.fromOffset(0, 10)
		tween(page.frame, 0.35, { Position = UDim2.new() })
	end

	function Level:Group(name)
		label(nav, name, 11, C.dim, font(SANS, W.SemiBold), {
			Size = UDim2.new(1, 0, 0, 28),
			TextYAlignment = Enum.TextYAlignment.Bottom,
			LayoutOrder = #nav:GetChildren(),
		})
		new("UIPadding", { PaddingLeft = UDim.new(0, 10), PaddingBottom = UDim.new(0, 5) }, nav:GetChildren()[#nav:GetChildren()])
	end

	local Section = {}
	Section.__index = Section

	function Level:Page(name, iconName)
		local page = { name = name, frame = makeScroll() }
		local b = new("TextButton", {
			Text = "",
			Size = UDim2.new(1, 0, 0, 34),
			BackgroundTransparency = 1,
			LayoutOrder = #nav:GetChildren(),
		}, nav)
		corner(b, 9)
		local mark = new("Frame", {
			AnchorPoint = Vector2.new(0, 0.5),
			Position = UDim2.new(0, 0, 0.5, 0),
			Size = UDim2.fromOffset(3, 16),
			Visible = false,
		}, b)
		corner(mark, 2)
		local _, setIcon = icon(b, iconName, 17, C.sub, { AnchorPoint = Vector2.new(0, 0.5), Position = UDim2.new(0, 12, 0.5, 0) })
		local text = label(b, name, 13, C.sub, nil, { Position = UDim2.fromOffset(39, 0), Size = UDim2.new(1, -45, 1, 0) })

		local active = false
		function page.paint(on)
			active = on
			mark.Visible = on
			mark.BackgroundColor3 = accent
			setIcon(on and accent or C.sub)
			text.TextColor3 = on and C.text or C.sub
			b.BackgroundColor3 = on and accent or C.raised
			tween(b, 0.2, { BackgroundTransparency = on and 0.84 or 1 })
		end
		onAccent(function()
			page.paint(active)
		end)
		b.MouseEnter:Connect(function()
			if not active then
				tween(b, 0.2, { BackgroundTransparency = 0.5 })
			end
		end)
		b.MouseLeave:Connect(function()
			if not active then
				tween(b, 0.2, { BackgroundTransparency = 1 })
			end
		end)
		b.Activated:Connect(function()
			select(page)
		end)

		function page:Section(title, desc)
			local card = new("Frame", {
				Size = UDim2.new(1, 0, 0, 0),
				AutomaticSize = Enum.AutomaticSize.Y,
				LayoutOrder = #page.frame:GetChildren(),
			}, page.frame)
			corner(card, 12)
			stroke(card)
			pad(card, 16, 13)
			list(card, 6)
			if title then
				label(card, title, 14, C.text, font(SANS, W.SemiBold))
			end
			if desc then
				label(card, desc, 12, C.sub, nil, {
					TextWrapped = true,
					AutomaticSize = Enum.AutomaticSize.Y,
					Size = UDim2.new(1, 0, 0, 16),
				})
			end
			return setmetatable({ card = card, page = page }, Section)
		end

		table.insert(pages, page)
		table.insert(searchable, { name = name, page = page })
		return page
	end

	function Section:_row(name, height)
		local row = new("Frame", {
			BackgroundTransparency = 1,
			Size = UDim2.new(1, 0, 0, height or 32),
			LayoutOrder = #self.card:GetChildren(),
		}, self.card)
		label(row, name, 13, C.text, nil, { Size = UDim2.new(0.6, 0, 0, height and 20 or 32) })
		table.insert(searchable, { name = name, page = self.page })
		return row
	end

	function Section:Info(name, value, color)
		local row = self:_row(name, 26)
		row:FindFirstChildOfClass("TextLabel").TextColor3 = C.dim
		local v = label(row, tostring(value), 13, color or C.text, nil, {
			Position = UDim2.fromScale(0.34, 0),
			Size = UDim2.new(0.66, 0, 0, 20),
			TextTruncate = truncate,
		})
		return function(x)
			v.Text = tostring(x)
		end
	end

	function Section:Button(name, action, fn)
		local row = self:_row(name)
		local b = new("TextButton", {
			Text = action,
			TextSize = 12,
			TextColor3 = C.text,
			FontFace = font(SANS, W.SemiBold),
			AnchorPoint = Vector2.new(1, 0.5),
			Position = UDim2.fromScale(1, 0.5),
			Size = UDim2.fromOffset(92, 28),
			BackgroundColor3 = C.raised,
		}, row)
		corner(b, 8)
		stroke(b)
		b.MouseEnter:Connect(function()
			tween(b, 0.2, { BackgroundColor3 = C.raised:Lerp(accent, 0.35) })
		end)
		b.MouseLeave:Connect(function()
			tween(b, 0.2, { BackgroundColor3 = C.raised })
		end)
		b.Activated:Connect(function()
			task.spawn(fn)
		end)
		return b
	end

	function Section:Toggle(name, default, fn)
		local row, on = self:_row(name), default and true or false
		local track = new("TextButton", {
			Text = "",
			AnchorPoint = Vector2.new(1, 0.5),
			Position = UDim2.fromScale(1, 0.5),
			Size = UDim2.fromOffset(40, 22),
		}, row)
		new("UICorner", { CornerRadius = UDim.new(1, 0) }, track)
		local knob = new("Frame", {
			AnchorPoint = Vector2.new(0, 0.5),
			Size = UDim2.fromOffset(16, 16),
			BackgroundColor3 = C.text,
		}, track)
		new("UICorner", { CornerRadius = UDim.new(1, 0) }, knob)
		local function paint()
			tween(track, 0.2, { BackgroundColor3 = on and accent or C.raised })
			tween(knob, 0.2, { Position = UDim2.new(0, on and 21 or 3, 0.5, 0) })
		end
		onAccent(paint)
		local function set(v, silent)
			on = v
			paint()
			if not silent then
				task.spawn(fn, on)
			end
		end
		track.Activated:Connect(function()
			set(not on)
		end)
		return set
	end

	local dragging -- the slider being dragged

	function Section:Slider(name, min, max, default, suffix, fn, step)
		step = step or 1
		local row = self:_row(name, 42)
		local value = label(row, "", 12, C.sub, font(MONO), {
			AnchorPoint = Vector2.new(1, 0),
			Position = UDim2.fromScale(1, 0),
			Size = UDim2.new(0.4, 0, 0, 20),
			TextXAlignment = Enum.TextXAlignment.Right,
		})
		local hit = new("TextButton", {
			Text = "",
			BackgroundTransparency = 1,
			Position = UDim2.fromOffset(0, 22),
			Size = UDim2.new(1, 0, 0, 18),
		}, row)
		local track = new("Frame", {
			AnchorPoint = Vector2.new(0, 0.5),
			Position = UDim2.fromScale(0, 0.5),
			Size = UDim2.new(1, 0, 0, 4),
			BackgroundColor3 = C.raised,
		}, hit)
		corner(track, 2)
		local fill = new("Frame", {}, track)
		corner(fill, 2)
		local knob = new("Frame", {
			AnchorPoint = Vector2.new(0.5, 0.5),
			Size = UDim2.fromOffset(12, 12),
			BackgroundColor3 = C.text,
		}, track)
		new("UICorner", { CornerRadius = UDim.new(1, 0) }, knob)
		onAccent(function(a)
			fill.BackgroundColor3 = a
		end)
		local now
		local function set(v, silent)
			v = math.clamp(math.round(v / step) * step, min, max)
			if v == now then
				return
			end
			now = v
			local a = (v - min) / (max - min)
			fill.Size = UDim2.fromScale(a, 1)
			knob.Position = UDim2.fromScale(a, 0.5)
			value.Text = (step >= 1 and "%d" or "%.1f"):format(v) .. (suffix or "")
			if not silent then
				task.spawn(fn, v)
			end
		end
		set(default, true)
		hit.InputBegan:Connect(function(i)
			if i.UserInputType == Enum.UserInputType.MouseButton1 or i.UserInputType == Enum.UserInputType.Touch then
				dragging = function(x)
					set(min + (max - min) * math.clamp((x - track.AbsolutePosition.X) / track.AbsoluteSize.X, 0, 1))
				end
				dragging(i.Position.X)
			end
		end)
		return set
	end

	function Section:Dropdown(name, options, index, fn)
		local row = self:_row(name)
		row.AutomaticSize = Enum.AutomaticSize.Y
		local b = new("TextButton", {
			Text = "",
			AnchorPoint = Vector2.new(1, 0),
			Position = UDim2.new(1, 0, 0, 2),
			Size = UDim2.new(0.55, 0, 0, 28),
			BackgroundColor3 = C.raised,
		}, row)
		corner(b, 8)
		stroke(b)
		local chosen = label(b, "", 12, C.text, font(SANS, W.SemiBold), {
			Position = UDim2.fromOffset(12, 0),
			Size = UDim2.new(1, -40, 1, 0),
			TextTruncate = truncate,
		})
		local arrow = icon(b, "chevron", 14, C.sub, { AnchorPoint = Vector2.new(1, 0.5), Position = UDim2.new(1, -10, 0.5, 0) })
		local menu = new("ScrollingFrame", {
			Visible = false,
			AnchorPoint = Vector2.new(1, 0),
			Position = UDim2.new(1, 0, 0, 36),
			BackgroundColor3 = C.window,
			CanvasSize = UDim2.new(),
			AutomaticCanvasSize = Enum.AutomaticSize.Y,
			ScrollBarThickness = 3,
			ScrollBarImageColor3 = C.line,
		}, row)
		corner(menu, 8)
		list(menu, 0)
		local function open(v)
			menu.Visible = v
			arrow.Rotation = v and 180 or 0
		end
		local function fill()
			for _, c in menu:GetChildren() do
				if c:IsA("TextButton") then
					c:Destroy()
				end
			end
			chosen.Text = options[index] or "None"
			menu.Size = UDim2.new(0.55, 0, 0, math.min(#options, 6) * 28)
			for i, text in options do
				local o = new("TextButton", {
					Text = "",
					Size = UDim2.new(1, 0, 0, 28),
					BackgroundColor3 = C.raised,
					BackgroundTransparency = 1,
					LayoutOrder = i,
				}, menu)
				label(o, text, 12, i == index and C.text or C.sub, nil, {
					Position = UDim2.fromOffset(12, 0),
					Size = UDim2.new(1, -20, 1, 0),
					TextTruncate = truncate,
				})
				o.MouseEnter:Connect(function()
					o.BackgroundTransparency = 0
				end)
				o.MouseLeave:Connect(function()
					o.BackgroundTransparency = 1
				end)
				o.Activated:Connect(function()
					index = i
					open(false)
					fill()
					task.spawn(fn, text, i)
				end)
			end
		end
		fill()
		b.Activated:Connect(function()
			open(not menu.Visible)
		end)
		return function(newOptions, newIndex)
			options, index = newOptions, newIndex
			fill()
		end
	end

	---------------------------------------------------------------- WINDOW BEHAVIOUR

	local visible, listening = true, nil

	local function setVisible(v)
		visible = v
		if v then
			window.Visible = true
			windowScale.Scale = fitScale(0.94)
			tween(windowScale, 0.35, { Scale = fitScale() })
		else
			searchInput:ReleaseFocus()
			window.Visible = false
			notify("Level is hidden", "Press " .. config.key .. " to bring it back")
		end
	end

	function Level.Unload()
		for _, c in connections do
			c:Disconnect()
		end
		for _, fn in cleanups do
			pcall(fn)
		end
		gui:Destroy()
		if env.LevelTruckUI == Level then
			env.LevelTruckUI = nil
		end
	end

	Level.Close = Level.Unload -- the hub swaps in its own cleanup
	headerButton("close", 0, function()
		Level.Close()
	end)
	headerButton("minus", -38, function()
		setVisible(false)
	end)

	local moveStart, moveFrom
	local function beginMove(i)
		if i.UserInputType == Enum.UserInputType.MouseButton1 or i.UserInputType == Enum.UserInputType.Touch then
			moveStart, moveFrom = i.Position, window.Position
		end
	end
	header.InputBegan:Connect(beginMove)
	side.InputBegan:Connect(beginMove)

	connect(UIS.InputChanged, function(i)
		if i.UserInputType ~= Enum.UserInputType.MouseMovement and i.UserInputType ~= Enum.UserInputType.Touch then
			return
		end
		if dragging then
			dragging(i.Position.X)
		elseif moveStart then
			local d = i.Position - moveStart
			window.Position = moveFrom + UDim2.fromOffset(d.X, d.Y)
		end
	end)
	connect(UIS.InputEnded, function(i)
		if i.UserInputType == Enum.UserInputType.MouseButton1 or i.UserInputType == Enum.UserInputType.Touch then
			dragging, moveStart = nil, nil
		end
	end)
	connect(UIS.InputBegan, function(i)
		if i.UserInputType ~= Enum.UserInputType.Keyboard then
			return
		end
		if listening then
			listening(i.KeyCode)
			return
		end
		if i.KeyCode == Enum.KeyCode.K and visible and UIS:IsKeyDown(Enum.KeyCode.LeftControl) then
			task.defer(function()
				searchInput:CaptureFocus()
			end)
		elseif i.KeyCode.Name == config.key and not UIS:GetFocusedTextBox() then
			setVisible(not visible)
		end
	end)

	searchInput.Focused:Connect(function()
		searchStroke.Color = accent
	end)
	searchInput.FocusLost:Connect(function()
		searchStroke.Color = C.line
	end)
	searchInput:GetPropertyChangedSignal("Text"):Connect(function()
		local q = searchInput.Text:lower()
		for _, c in results:GetChildren() do
			if c:IsA("GuiObject") then
				c:Destroy()
			end
		end
		results.Visible = q ~= ""
		current.frame.Visible = q == ""
		pageTitle.Text = q == "" and current.name or "Search"
		if q == "" then
			return
		end
		local found = 0
		for _, item in searchable do
			if found < 20 and item.name:lower():find(q, 1, true) then
				found += 1
				local b = new("TextButton", { Text = "", Size = UDim2.new(1, 0, 0, 42), LayoutOrder = found }, results)
				corner(b, 10)
				stroke(b)
				label(b, item.name, 13, C.text, nil, { Position = UDim2.fromOffset(14, 0), Size = UDim2.new(0.6, 0, 1, 0) })
				label(b, item.page.name, 12, C.dim, nil, {
					AnchorPoint = Vector2.new(1, 0),
					Position = UDim2.new(1, -14, 0, 0),
					Size = UDim2.new(0.3, 0, 1, 0),
					TextXAlignment = Enum.TextXAlignment.Right,
				})
				b.Activated:Connect(function()
					select(item.page)
				end)
			end
		end
		if found == 0 then
			label(results, "Nothing matches that search.", 13, C.sub, nil, { Size = UDim2.new(1, 0, 0, 40) })
		end
	end)

	---------------------------------------------------------------- PAGES

	local gameName = "This game"
	local gameNameHooks = {}

	-- Home
	local home = Level:Page("Home", "home")

	local hero = new("Frame", {
		Size = UDim2.new(1, 0, 0, 158),
		BackgroundColor3 = Color3.new(1, 1, 1),
		ClipsDescendants = true,
		LayoutOrder = 1,
	}, home.frame)
	corner(hero, 14)
	stroke(hero)
	local heroGradient = new("UIGradient", { Rotation = 20 }, hero)
	onAccent(function(a)
		heroGradient.Color = ColorSequence.new({
			ColorSequenceKeypoint.new(0, C.card),
			ColorSequenceKeypoint.new(0.5, C.card:Lerp(a, 0.1)),
			ColorSequenceKeypoint.new(1, C.card:Lerp(a, 0.5)),
		})
	end)
	for i = 1, 7 do -- rising bars, Level's mark
		local bar = new("Frame", {
			AnchorPoint = Vector2.new(0, 1),
			Position = UDim2.new(1, -226 + i * 28, 1, 0),
			Size = UDim2.fromOffset(18, 0),
			BackgroundColor3 = Color3.new(1, 1, 1),
		}, hero)
		corner(bar, 5)
		new("UIGradient", {
			Rotation = 90,
			Transparency = NumberSequence.new(0.1 + (7 - i) * 0.08, 1),
		}, bar)
		onAccent(function(a)
			bar.BackgroundColor3 = a:Lerp(Color3.new(1, 1, 1), 0.15)
		end)
		task.delay(0.1 + i * 0.05, function()
			tween(bar, 0.9, { Size = UDim2.fromOffset(18, 14 + i * 17) })
		end)
	end
	label(hero, "Truck Driver Hub", 12, C.sub, font(SANS, W.SemiBold), {
		Position = UDim2.fromOffset(20, 40),
		Size = UDim2.new(1, -250, 0, 16),
	})
	local heroTitle = label(hero, gameName, 27, C.text, font(SERIF, W.Regular, true), {
		Position = UDim2.fromOffset(20, 60),
		Size = UDim2.new(1, -250, 0, 38),
		TextTruncate = truncate,
	})
	local heroStatus = label(hero, "Ready", 12, C.sub, nil, {
		Position = UDim2.fromOffset(20, 102),
		Size = UDim2.new(1, -250, 0, 34),
		TextWrapped = true,
		TextYAlignment = Enum.TextYAlignment.Top,
	})
	table.insert(gameNameHooks, function(n)
		heroTitle.Text = n
	end)

	local statRow
	local function newStatRow(order)
		statRow = new("Frame", { BackgroundTransparency = 1, Size = UDim2.new(1, 0, 0, 68), LayoutOrder = order }, home.frame)
		list(statRow, 10, true)
	end
	local function stat(name, iconName)
		local card = new("Frame", { Size = UDim2.new(0.25, -7.5, 1, 0), LayoutOrder = #statRow:GetChildren() }, statRow)
		corner(card, 12)
		stroke(card)
		icon(card, iconName, 14, C.dim, { Position = UDim2.fromOffset(14, 13) })
		label(card, name, 11, C.dim, font(SANS, W.SemiBold), { Position = UDim2.fromOffset(34, 11), Size = UDim2.new(1, -40, 0, 18) })
		return label(card, "–", 17, C.text, font(MONO, W.SemiBold), { Position = UDim2.fromOffset(14, 34), Size = UDim2.new(1, -20, 0, 24) })
	end
	newStatRow(2)
	local cashText, tripsText = stat("Cash", "coin"), stat("Trips", "check")
	local fuelText, healthText = stat("Fuel", "fuel"), stat("Health", "pulse")
	newStatRow(3)
	local fpsText, pingText = stat("FPS", "gauge"), stat("Ping", "wifi")
	local playersText, sessionText = stat("Players", "users"), stat("Session", "clock")
	local run = home:Section("This run")
	local setEarned, setSpeed = run:Info("Earned", "$0", C.good), run:Info("Speed", "0")

	function Level.SetStatus(cash, earned, trips, fuel, health, speed, status)
		cashText.Text = "$" .. cash
		tripsText.Text = tostring(trips)
		fuelText.Text = fuel .. "%"
		healthText.Text = health .. "%"
		setEarned("$" .. earned)
		setSpeed(speed)
		heroStatus.Text = status
		statusLine.Text = status
	end

	-- Hub pages, filled in further down by the hub itself
	Level:Group("Truck")
	Level.Tabs = {}
	for _, t in {
		{ "Auto Farm", "play" },
		{ "Vehicle", "truck" },
		{ "Garage", "garage" },
		{ "Protection", "shield" },
		{ "Teleports", "pin" },
		{ "Visuals", "eye" },
	} do
		Level.Tabs[t[1]] = { page = Level:Page(t[1], t[2]) }
	end

	Level:Group("Level")

	-- Server
	local server = Level:Page("Server", "server")
	local info = server:Section("Server")
	table.insert(gameNameHooks, info:Info("Game", gameName))
	local serverPlayers = info:Info("Players", "–", C.good)
	info:Info("Place ID", game.PlaceId)
	info:Info("Job ID", game.JobId, C.sub)
	local actions = server:Section("Actions")
	actions:Button("Copy job ID", "Copy", function()
		if setclipboard then
			setclipboard(game.JobId)
			notify("Copied", "The job ID is on your clipboard")
		else
			notify("Can't copy", "This client has no clipboard access")
		end
	end)
	actions:Button("Rejoin this server", "Rejoin", function()
		notify("Rejoining", "Connecting to the same server")
		TeleportService:TeleportToPlaceInstance(game.PlaceId, game.JobId, player)
	end)

	-- Settings
	local settings = Level:Page("Settings", "sliders")
	local look = settings:Section("Appearance")
	local swatchRow = look:_row("Accent")
	local swatches = new("Frame", {
		BackgroundTransparency = 1,
		AnchorPoint = Vector2.new(1, 0.5),
		Position = UDim2.new(1, -3, 0.5, 0),
		Size = UDim2.fromOffset(#ACCENTS * 32 - 10, 22),
	}, swatchRow)
	list(swatches, 10, true)
	for i, a in ACCENTS do
		local s = new("TextButton", { Text = "", Size = UDim2.fromOffset(22, 22), BackgroundColor3 = a[2], LayoutOrder = i }, swatches)
		new("UICorner", { CornerRadius = UDim.new(1, 0) }, s)
		local ring = stroke(s, C.text, 1)
		ring.Thickness = 2
		onAccent(function()
			ring.Transparency = accent == a[2] and 0 or 1
		end)
		s.Activated:Connect(function()
			accent, config.accent = a[2], a[1]
			for _, fn in accentHooks do
				fn(accent)
			end
			saveConfig()
		end)
	end
	look:Slider("Window opacity", 60, 100, config.opacity, "%", function(v)
		config.opacity = v
		applyOpacity()
		saveConfig()
	end)
	-- Steps through sizes, since a slider would move under the mouse.
	local sizes, sizeButton = { 80, 90, 100, 110, 120 }, nil
	sizeButton = look:Button("Window size", config.scale .. "%", function()
		config.scale = sizes[(table.find(sizes, config.scale) or 3) % #sizes + 1]
		sizeButton.Text = config.scale .. "%"
		tween(windowScale, 0.25, { Scale = fitScale() })
		saveConfig()
	end)

	local control = settings:Section("Controls")
	local keyButton
	keyButton = control:Button("Show or hide Level", config.key, function()
		keyButton.Text = "Press a key"
		listening = function(code)
			listening = nil
			if code ~= Enum.KeyCode.Escape and code ~= Enum.KeyCode.Unknown then
				config.key = code.Name
				saveConfig()
			end
			keyButton.Text = config.key
		end
	end)
	control:Button("Stop the hub and undo its changes", "Unload", function()
		Level.Close()
	end)

	---------------------------------------------------------------- LIVE DATA

	local started, frames, last = os.clock(), 0, os.clock()
	connect(RunService.RenderStepped, function()
		frames += 1
		local now = os.clock()
		if now - last < 0.5 then
			return
		end
		fpsText.Text = tostring(math.round(frames / (now - last)))
		frames, last = 0, now
		local ok, ping = pcall(function()
			return Stats.Network.ServerStatsItem["Data Ping"]:GetValue()
		end)
		pingText.Text = ok and math.round(ping) .. " ms" or "–"
		local count = #Players:GetPlayers() .. " / " .. Players.MaxPlayers
		playersText.Text = count
		serverPlayers(count)
		local t = math.floor(now - started)
		sessionText.Text = t >= 3600 and ("%d:%02d:%02d"):format(t // 3600, t // 60 % 60, t % 60) or ("%d:%02d"):format(t // 60, t % 60)
	end)

	task.spawn(function()
		local ok, product = pcall(function()
			return game:GetService("MarketplaceService"):GetProductInfo(game.PlaceId)
		end)
		if ok and product and gui.Parent then
			gameName = product.Name
			for _, fn in gameNameHooks do
				fn(gameName)
			end
		end
	end)

	function Level:Select(name)
		for _, p in pages do
			if p.name == name then
				select(p)
			end
		end
	end

	env.LevelTruckUI = Level
	select(home)
	tween(windowScale, 0.45, { Scale = fitScale() })
	return Level
end)()

-- Holds the map markers. The window itself belongs to Level.
local oldGui = gui:FindFirstChild("TruckDriverHub")
if oldGui then oldGui:Destroy() end
local screenGui = Instance.new("ScreenGui")
screenGui.Name = "TruckDriverHub"
screenGui.ResetOnSpawn = false
screenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
screenGui.DisplayOrder = 100
screenGui.Parent = gui

local C = {
	accent = Color3.fromRGB(150, 122, 255),
	accentDark = Color3.fromRGB(98, 78, 180),
	green = Color3.fromRGB(0, 200, 100),
	yellow = Color3.fromRGB(255, 200, 0),
}

----------------------------------------------------------------
-- UI COMPONENTS (the hub's helpers, drawn by Level)
----------------------------------------------------------------
local tabPages = Level.Tabs

local function cardOf(tab)
	if not tab.card then tab.card = tab.page:Section() end
	return tab.card
end

local function makeSection(tab, text: string)
	tab.card = tab.page:Section(text)
end

local function makeToggle(tab, text: string, default: boolean, callback)
	local state = default
	local set = cardOf(tab):Toggle(text, default, function(v)
		state = v
		if callback then callback(v) end
	end)
	return function() return state end, function(v: boolean)
		state = v
		set(v, true)
	end
end

local function makeButton(tab, text: string, callback)
	local verb = text:match("^%a+")
	return cardOf(tab):Button(text, verb == "Emergency" and "Call" or verb, callback)
end

local function makeSlider(tab, text: string, min: number, max: number, default: number, step: number?, callback)
	local val = default
	cardOf(tab):Slider(text, min, max, default, "", function(v)
		val = v
		if callback then callback(v) end
	end, step)
	return function() return val end
end

local function makeDropdown(tab, text: string, options: { string }, default: string?, callback)
	local selIdx = table.find(options, default) or 1
	local set = cardOf(tab):Dropdown(text, options, selIdx, function(v, i)
		selIdx = i
		if callback then callback(v, i) end
	end)
	return function() return options[selIdx], selIdx end, function(newOptions: { string }, newDefault: string?)
		options = newOptions
		selIdx = table.find(options, newDefault) or 1
		set(options, selIdx)
	end
end

----------------------------------------------------------------
-- SERVICE STATION ROUTINE (Refuel / Repair)
----------------------------------------------------------------
local function performStationVisit(entry, isRepair: boolean)
	if not entry or not getChassis() then return false end
	STATE.servicing = true
	STATE.status = (isRepair and "Repairing at " or "Refueling at ") .. entry.name

	safeTeleportTruck(entry.cf)

	local deadline = os.clock() + 5.5
	while running and os.clock() < deadline do
		local c = getChassis()
		if c then
			c.AssemblyLinearVelocity = Vector3.zero
			c.AssemblyAngularVelocity = Vector3.zero
		end
		if isRepair then
			if getConditionPct() >= 99 or getDollars() <= 0 then break end
		else
			if getFuelShare() >= 0.98 or getDollars() <= 0 then break end
		end
		task.wait(0.15)
	end

	STATE.servicing = false
	return true
end

----------------------------------------------------------------
-- TAB 1: AUTO FARM
----------------------------------------------------------------
do
	local page = tabPages["Auto Farm"]

	local setInstantVis, setSmoothVis, setRoadVis

	local _, _ = makeToggle(page, "Auto Farm", STATE.autoFarm, function(v)
		STATE.autoFarm = v
		if v and not STATE.autoDrive and not STATE.autoDeliverSmooth and not STATE.autoDeliverInstant then
			STATE.autoDrive = true
			if setRoadVis then setRoadVis(true) end
		end
		if not v then
			pcall(RouteGuide.cancelWaypoint)
			STATE.status = "Idle"
		end
	end)

	makeDropdown(page, "Job Priority", { "Shortest Distance", "Best Pay Per Km", "Highest Pay" }, STATE.jobPriority, function(v)
		STATE.jobPriority = v
	end)

	makeSlider(page, "Max Distance (km)", 1, 20, STATE.maxDistKm, 1, function(v)
		STATE.maxDistKm = v
	end)

	makeSection(page, "Delivery Mode")

	_, setRoadVis = makeToggle(page, "Auto Drive (Follow Roads)", STATE.autoDrive, function(v)
		STATE.autoDrive = v
		if v then
			STATE.autoDeliverInstant = false
			STATE.autoDeliverSmooth = false
			if setInstantVis then setInstantVis(false) end
			if setSmoothVis then setSmoothVis(false) end
		end
	end)

	_, setSmoothVis = makeToggle(page, "Auto Deliver (Smooth Road Glide)", STATE.autoDeliverSmooth, function(v)
		STATE.autoDeliverSmooth = v
		if v then
			STATE.autoDrive = false
			STATE.autoDeliverInstant = false
			if setRoadVis then setRoadVis(false) end
			if setInstantVis then setInstantVis(false) end
		end
	end)

	makeSlider(page, "Smooth Glide Speed (km/h)", 40, 220, STATE.smoothDriveSpeed, 5, function(v)
		STATE.smoothDriveSpeed = v
	end)

	_, setInstantVis = makeToggle(page, "Auto Deliver (Instant / Max-Speed)", STATE.autoDeliverInstant, function(v)
		STATE.autoDeliverInstant = v
		if v then
			STATE.autoDrive = false
			STATE.autoDeliverSmooth = false
			if setRoadVis then setRoadVis(false) end
			if setSmoothVis then setSmoothVis(false) end
		end
	end)

	makeSection(page, "Actions")
	makeButton(page, "Cancel Current Contract", function()
		local active = ContractsState.active
		if not active then
			STATE.status = "No active contract to cancel"
			return
		end
		local res = ContractsState.cancel(active.id)
		if res and res.ok then
			STATE.status = "Cancelled contract #" .. tostring(active.id)
		else
			-- Cancel all active loads if multiple stacked
			for _, load in ipairs(table.clone(ContractsState.loads or {})) do
				ContractsState.cancel(load.id)
			end
			STATE.status = "Contract cancelled"
		end
	end)

	makeSection(page, "Maintenance")
	makeToggle(page, "Auto Refuel at Station (< 22%)", STATE.autoRefuel, function(v) STATE.autoRefuel = v end)
	makeToggle(page, "Auto Repair at Workshop (< 55%)", STATE.autoRepair, function(v) STATE.autoRepair = v end)
	makeToggle(page, "Auto Claim Free Rewards", STATE.autoClaimRewards, function(v) STATE.autoClaimRewards = v end)
end

----------------------------------------------------------------
-- TAB 2: VEHICLE
----------------------------------------------------------------
do
	local page = tabPages["Vehicle"]

	makeToggle(page, "Truck Speed & Torque Boost", STATE.speedBoost, function(v)
		STATE.speedBoost = v
		syncSimBoost()
	end)
	makeSlider(page, "Boost Multiplier", 1.0, 4.0, STATE.boostPower, 0.1, function(v)
		STATE.boostPower = v
		syncSimBoost()
	end)
	makeToggle(page, "Pass Through Traffic & Trucks", STATE.passTraffic, function(v) STATE.passTraffic = v end)
	makeToggle(page, "Instant Brake (Hold S)", STATE.instantBrake, function(v) STATE.instantBrake = v end)

	makeSection(page, "Actions")
	makeButton(page, "Refuel Truck Now", function()
		local best = nearestFuelStation()
		if best then
			performStationVisit(best, false)
			STATE.status = string.format("Fuel: %d%%", math.round(getFuelShare() * 100))
		end
	end)
	makeButton(page, "Repair Truck Now", function()
		local best = nearestRepairZone()
		if best then
			performStationVisit(best, true)
			STATE.status = string.format("Condition: %d%%", math.round(getConditionPct()))
		end
	end)
	makeButton(page, "Toggle Headlights", function()
		local r = Remotes:FindFirstChild("TruckLights")
		if r then
			r:FireServer("headlights")
			STATE.status = "Toggled headlights"
		end
	end)
end

----------------------------------------------------------------
-- TAB 3: GARAGE
----------------------------------------------------------------
do
	local page = tabPages["Garage"]

	local shopState = nil
	pcall(function() shopState = Remotes.VehicleShopState:InvokeServer() end)

	local truckIds = TruckConfig.list()
	if #truckIds == 0 then truckIds = { "NorvikRanger" } end

	local truckLabels = {}
	local idByIndex = {}

	local function rebuildTruckLabels()
		table.clear(truckLabels)
		table.clear(idByIndex)
		for i, id in ipairs(truckIds) do
			local cfg = TruckConfig.get(id)
			local isOwned = shopState and shopState.owned and shopState.owned[id] == true
			local isCurrent = shopState and shopState.current == id
			local tag = isCurrent and "[IN USE]" or (isOwned and "[OWNED]" or ("[$" .. tostring(cfg.price or 0) .. "]"))
			local disp = cfg.displayName or id
			truckLabels[i] = string.format("%s %s (%dkg)", disp, tag, cfg.cargoMaxKg or 0)
			idByIndex[i] = id
		end
	end
	rebuildTruckLabels()

	local defaultIdx = 1
	local currentId = (shopState and shopState.current) or (getTruck() and getTruck():GetAttribute("TruckId")) or truckIds[1]
	for i, id in ipairs(truckIds) do
		if id == currentId then defaultIdx = i; break end
	end
	STATE.selectedTruck = truckIds[defaultIdx]

	local _, updateTruckDropdown = makeDropdown(page, "Choose Truck", truckLabels, truckLabels[defaultIdx], function(_, idx)
		STATE.selectedTruck = idByIndex[idx]
	end)

	local SHOP_ERRORS = {
		notInTown = "Must be inside a town depot to use Garage",
		noMoney = "Not enough money",
		tooHeavy = "Deliver or cancel heavy cargo first",
		unavailable = "Truck not currently on offer here",
		soldOut = "Limited truck sold out",
	}

	local function ensureInTownForGarage()
		local p = truckPos()
		if p and Depots.townAt(p) then return true end
		local d = nearestDepot(p)
		if d then
			STATE.status = "Teleporting to " .. d.name .. " depot for Garage..."
			safeTeleportTruck(d.cf)
			task.wait(0.5)
			return true
		end
		return false
	end

	makeButton(page, "Equip Selected Truck", function()
		local targetId = STATE.selectedTruck
		if not targetId then return end
		ensureInTownForGarage()
		local ok, res = pcall(function() return Remotes.VehicleShopSelect:InvokeServer(targetId) end)
		if ok and type(res) == "table" and not res.err then
			shopState = res
			rebuildTruckLabels()
			for i, id in ipairs(truckIds) do
				if id == targetId then
					updateTruckDropdown(truckLabels, truckLabels[i])
					break
				end
			end
			STATE.status = "Equipped: " .. targetId
		else
			local errKey = type(res) == "table" and res.err or nil
			STATE.status = SHOP_ERRORS[errKey] or ("Equip failed (" .. tostring(errKey or "unowned") .. ")")
		end
	end)

	makeButton(page, "Buy Selected Truck", function()
		local targetId = STATE.selectedTruck
		if not targetId then return end
		ensureInTownForGarage()
		local ok, res = pcall(function() return Remotes.VehicleShopBuy:InvokeServer(targetId) end)
		if ok and type(res) == "table" and not res.err and res.owned and res.owned[targetId] then
			shopState = res
			rebuildTruckLabels()
			for i, id in ipairs(truckIds) do
				if id == targetId then
					updateTruckDropdown(truckLabels, truckLabels[i])
					break
				end
			end
			STATE.status = "Purchased & equipped: " .. targetId
		else
			local errKey = type(res) == "table" and res.err or nil
			STATE.status = SHOP_ERRORS[errKey] or ("Buy failed (" .. tostring(errKey or "not on offer") .. ")")
		end
	end)

	makeSection(page, "Emergency")
	makeButton(page, "Emergency Tow & Fuel Rescue", function()
		local ok, res = pcall(function() return Remotes.FuelRescue:InvokeServer() end)
		STATE.status = ok and ("Rescue called" .. (type(res) == "table" and res.err and (" (" .. res.err .. ")") or "")) or "Rescue failed"
	end)
end

----------------------------------------------------------------
-- TAB 4: PROTECTION
----------------------------------------------------------------
do
	local page = tabPages["Protection"]

	makeToggle(page, "Auto-Limit Speed at Speed Cameras", STATE.ignoreSpeedCam, function(v) STATE.ignoreSpeedCam = v end)
	makeToggle(page, "No Traffic / Player Crash Penalties", STATE.ignoreCrash, function(v) STATE.ignoreCrash = v end)
	makeToggle(page, "Ignore Street Prop Hits & Slowdown", STATE.ignorePropHits, function(v) STATE.ignorePropHits = v end)
	makeToggle(page, "Bypass Highway Toll Gates", STATE.freeTolls, function(v) STATE.freeTolls = v end)
end

----------------------------------------------------------------
-- TAB 5: TELEPORTS
----------------------------------------------------------------
do
	local page = tabPages["Teleports"]

	makeSection(page, "Delivery")
	makeButton(page, "Teleport to Active Delivery Dock", function()
		local cf, townId = activeDeliveryCFrame()
		if cf and townId then
			safeTeleportTruck(cf)
			STATE.status = "Teleported to " .. Depots.townName(townId) .. " dock"
		else
			STATE.status = "No active delivery contract"
		end
	end)

	makeSection(page, "City Depots (" .. tostring(#DEPOTS) .. ")")
	local depotLabels = {}
	for i, d in ipairs(DEPOTS) do depotLabels[i] = d.label end
	if #depotLabels == 0 then depotLabels = { "None" } end
	makeDropdown(page, "Select City Depot", depotLabels, depotLabels[1], function(_, idx)
		STATE.selectedDepot = idx
	end)
	makeButton(page, "Teleport to Selected City Depot", function()
		local d = DEPOTS[STATE.selectedDepot]
		if d then
			safeTeleportTruck(d.cf)
			STATE.status = "TP Depot: " .. d.name
		end
	end)

	makeSection(page, "Gas Stations (" .. tostring(#FUEL_STATIONS) .. ")")
	makeButton(page, "Teleport to Nearest Gas Station", function()
		local s = nearestFuelStation()
		if s then
			safeTeleportTruck(s.cf)
			STATE.status = "TP Gas: " .. s.name
		end
	end)
	local gasNames = {}
	for i, s in ipairs(FUEL_STATIONS) do gasNames[i] = s.name end
	if #gasNames == 0 then gasNames = { "None" } end
	makeDropdown(page, "Select Gas Station", gasNames, gasNames[1], function(_, idx)
		STATE.selectedGasStation = idx
	end)
	makeButton(page, "Teleport to Selected Gas Station", function()
		local s = FUEL_STATIONS[STATE.selectedGasStation]
		if s then
			safeTeleportTruck(s.cf)
			STATE.status = "TP Gas: " .. s.name
		end
	end)

	makeSection(page, "Repair Workshops (" .. tostring(#REPAIR_ZONES) .. ")")
	makeButton(page, "Teleport to Nearest Repair Workshop", function()
		local r = nearestRepairZone()
		if r then
			safeTeleportTruck(r.cf)
			STATE.status = "TP Repair: " .. r.name
		end
	end)
	local repairNames = {}
	for i, r in ipairs(REPAIR_ZONES) do repairNames[i] = r.name end
	if #repairNames == 0 then repairNames = { "None" } end
	makeDropdown(page, "Select Repair Workshop", repairNames, repairNames[1], function(_, idx)
		STATE.selectedRepairShop = idx
	end)
	makeButton(page, "Teleport to Selected Repair Workshop", function()
		local r = REPAIR_ZONES[STATE.selectedRepairShop]
		if r then
			safeTeleportTruck(r.cf)
			STATE.status = "TP Repair: " .. r.name
		end
	end)
end

----------------------------------------------------------------
-- TAB 6: VISUALS & AFK
----------------------------------------------------------------
local espBillboards = {}
local deliveryAnchorAtt = Instance.new("Attachment")
deliveryAnchorAtt.Name = "TDHub_DeliveryESPAnchor"
deliveryAnchorAtt.Parent = workspace.Terrain
local deliveryBillboard = nil

local function clearBillboards(tag: string?)
	for i = #espBillboards, 1, -1 do
		if not tag or espBillboards[i].tag == tag then
			pcall(function() espBillboards[i].gui:Destroy() end)
			table.remove(espBillboards, i)
		end
	end
end

local function makeBillboard(adornee: Instance, text: string, color: Color3, tag: string)
	local bb = Instance.new("BillboardGui")
	bb.Name = "TDHub_" .. tag
	bb.Size = UDim2.fromOffset(145, 30)
	bb.StudsOffset = Vector3.new(0, 10, 0)
	bb.AlwaysOnTop = true
	bb.Adornee = adornee
	bb.Parent = screenGui

	local lbl = Instance.new("TextLabel", bb)
	lbl.Size = UDim2.new(1, 0, 1, 0)
	lbl.BackgroundColor3 = color
	lbl.BackgroundTransparency = 0.25
	lbl.TextColor3 = Color3.new(1, 1, 1)
	lbl.Font = Enum.Font.GothamBold
	lbl.TextSize = 11
	lbl.Text = text
	Instance.new("UICorner", lbl).CornerRadius = UDim.new(0, 6)

	table.insert(espBillboards, { gui = bb, label = lbl, tag = tag, adornee = adornee })
	return bb, lbl
end

local function rebuildTruckESP()
	clearBillboards("trucks")
	if not STATE.showOtherTrucks then return end
	local trucks = workspace:FindFirstChild("Trucks")
	if not trucks then return end
	local myTruck = getTruck()
	for _, t in ipairs(trucks:GetChildren()) do
		if t:IsA("Model") and t ~= myTruck then
			local c = t.PrimaryPart or t:FindFirstChild("Chassis")
			if c then
				local pName = t.Name:gsub("^Truck_", "")
				makeBillboard(c, "Truck: " .. pName, C.accentDark, "trucks")
			end
		end
	end
end

do
	local page = tabPages["Visuals"]

	makeToggle(page, "Show Gas Stations", STATE.showGasStations, function(v)
		STATE.showGasStations = v
		clearBillboards("gas")
		if v then
			for _, s in ipairs(FUEL_STATIONS) do
				makeBillboard(s.part, "Gas: " .. s.name, C.yellow, "gas")
			end
		end
	end)

	makeToggle(page, "Show Repair Workshops", STATE.showRepairShops, function(v)
		STATE.showRepairShops = v
		clearBillboards("repair")
		if v then
			for _, r in ipairs(REPAIR_ZONES) do
				makeBillboard(r.part, "Repair: " .. r.name, C.green, "repair")
			end
		end
	end)

	makeToggle(page, "Show Active Delivery Spot", STATE.showDelivery, function(v)
		STATE.showDelivery = v
		if not v and deliveryBillboard then
			deliveryBillboard:Destroy()
			deliveryBillboard = nil
		end
	end)

	makeToggle(page, "Show Other Players' Trucks", STATE.showOtherTrucks, function(v)
		STATE.showOtherTrucks = v
		rebuildTruckESP()
	end)

	local trucksFolder = workspace:FindFirstChild("Trucks")
	if trucksFolder then
		trackConn(trucksFolder.ChildAdded:Connect(function()
			task.wait(0.5)
			if running and STATE.showOtherTrucks then rebuildTruckESP() end
		end))
		trackConn(trucksFolder.ChildRemoved:Connect(function()
			if running and STATE.showOtherTrucks then rebuildTruckESP() end
		end))
	end

	makeSection(page, "AFK")
	makeToggle(page, "Anti-AFK", STATE.antiAFK, function(v) STATE.antiAFK = v end)
	makeToggle(page, "Low Power AFK Mode", STATE.lowPowerAFK, function(v)
		STATE.lowPowerAFK = v
		pcall(function()
			settings().Rendering.QualityLevel = v and Enum.QualityLevel.Level01 or Enum.QualityLevel.Automatic
		end)
	end)
end

----------------------------------------------------------------
-- ANTI-AFK & REWARD CLAIMERS
----------------------------------------------------------------
trackConn(plr.Idled:Connect(function()
	if STATE.antiAFK then
		pcall(function()
			local vu = game:GetService("VirtualUser")
			vu:CaptureController()
			vu:ClickButton2(Vector2.zero)
		end)
	end
end))

task.spawn(function()
	while running do
		if STATE.autoClaimRewards then
			pcall(function()
				local rSpawn = Remotes:FindFirstChild("FriendRewardShouldSpawn")
				local rClaim = Remotes:FindFirstChild("ClaimFriendReward")
				if rSpawn and rClaim and rSpawn:InvokeServer() then
					for _, other in ipairs(Players:GetPlayers()) do
						if other ~= plr and plr:IsFriendsWith(other.UserId) then
							rClaim:FireServer()
							break
						end
					end
				end
			end)
			pcall(function()
				local rSpawn = Remotes:FindFirstChild("GroupRewardShouldSpawn")
				local rClaim = Remotes:FindFirstChild("ClaimGroupReward")
				if rSpawn and rClaim and rSpawn:InvokeServer() then
					rClaim:FireServer()
				end
			end)
		end
		task.wait(60)
	end
end)

----------------------------------------------------------------
-- CONTRACT SELECTION & DELIVERY HELPERS
----------------------------------------------------------------
local function scoreContract(job): number
	local km = math.max(tonumber(job.km) or 1, 0.1)
	local pay = tonumber(job.pay) or 0
	if STATE.jobPriority == "Shortest Distance" then
		return -km * 10000 + pay * 0.01
	elseif STATE.jobPriority == "Best Pay Per Km" then
		return pay / km
	else
		return pay
	end
end

local function pickAndTakeContracts(townId: string): (boolean, string)
	ContractsState.town = townId
	local ok, state = pcall(function()
		return Remotes.JobGetState:InvokeServer(townId)
	end)
	if not ok or type(state) ~= "table" then
		return false, "Failed to query contracts in " .. Depots.townName(townId)
	end

	local board = state.board
	local capKg = tonumber(state.capKg) or ContractsState.capKg or 1000
	if type(board) ~= "table" or #board == 0 then
		return false, "No contracts on board in " .. Depots.townName(townId)
	end

	local fitting = {}
	local withinMax = {}
	for _, job in ipairs(board) do
		if (tonumber(job.kg) or 0) <= capKg then
			table.insert(fitting, job)
			if (tonumber(job.km) or 0) <= STATE.maxDistKm then
				table.insert(withinMax, job)
			end
		end
	end

	local pool = #withinMax > 0 and withinMax or fitting
	if #pool == 0 then
		return false, string.format("All contracts exceed truck %dkg cap", capKg)
	end

	if #withinMax == 0 then
		-- Fallback to shortest available job when board has none <= maxDistKm
		table.sort(pool, function(a, b) return (a.km or 999) < (b.km or 999) end)
	else
		table.sort(pool, function(a, b) return scoreContract(a) > scoreContract(b) end)
	end

	local primary = pool[1]
	local res = ContractsState.take(primary.id)
	if not (res and res.ok) then
		return false, "Take failed (" .. tostring(res and res.err or "busy") .. ")"
	end

	STATE.contractTrackId = primary.id
	STATE.contractStartedAt = os.clock()
	local totalKg = tonumber(primary.kg) or 0
	local count = 1

	-- Stack extra contracts going to the exact same town if capacity permits!
	if not primary.starter then
		for i = 2, #fitting do
			local extra = fitting[i]
			if extra.id ~= primary.id and extra.to == primary.to and (totalKg + (extra.kg or 0)) <= capKg then
				local r2 = ContractsState.take(extra.id)
				if r2 and r2.ok then
					totalKg += (extra.kg or 0)
					count += 1
				end
			end
		end
	end

	local desc = string.format(
		"Took %dx -> %s (%.1f km, $%d)",
		count,
		Depots.townName(primary.to),
		primary.km or 0,
		primary.pay or 0
	)
	return true, desc
end

local function exactRouteTimeSeconds(fromTown: string?, toTown: string?, stockCfg: any): number
	if not NAV_ADJ or not fromTown or not toTown or not stockCfg then return 0 end
	local ok, sec = pcall(function()
		local startNode = World.nodeOf(fromTown)
		local goalNode = World.nodeOf(toTown)
		if not startNode or not goalNode then return 0 end
		local dist = { [startNode] = 0 }
		local prev = {}
		local visited = {}
		while true do
			local u, best = nil, math.huge
			for k, d in pairs(dist) do
				if not visited[k] and d < best then u, best = k, d end
			end
			if not u or u == goalNode then break end
			visited[u] = true
			for _, e in ipairs(NAV_ADJ[u] or {}) do
				local nd = best + e.cost
				if nd < (dist[e.to] or math.huge) then
					dist[e.to] = nd
					prev[e.to] = { from = u, road = e.road, back = e.back }
				end
			end
		end
		local legs = {}
		local cur = goalNode
		while cur and cur ~= startNode do
			local p = prev[cur]
			if not p then return 0 end
			table.insert(legs, 1, { road = p.road, back = p.back })
			cur = p.from
		end
		if #legs == 0 then return 0 end
		return RouteTime.seconds(legs, stockCfg, World.speedLimitAt, World.hasLights, METERS_PER_STUD)
	end)
	return (ok and type(sec) == "number") and sec or 0
end

local function minSafeTripSeconds(job, route): number
	local t = getTruck()
	local truckId = (t and t:GetAttribute("TruckId")) or "NorvikRanger"
	-- Always use unboosted server-known TruckConfig specs so Speed Boost never under-estimates server trip checks
	local stockCfg = TruckConfig.exists(truckId) and TruckConfig.get(truckId) or nil
	local stockMaxKmh = (stockCfg and stockCfg.maxSpeedKmh) or 150
	local stockMaxMps = math.max(20, stockMaxKmh / 3.6)

	local jobMeters = (tonumber(job and job.km) or 1.5) * 1000
	local routeMeters = (route and type(route.total) == "number" and route.total > 50) and (route.total * METERS_PER_STUD) or jobMeters
	local distMeters = math.max(jobMeters * 0.9, routeMeters)

	local physFloorSec = distMeters / stockMaxMps
	local rtSec = exactRouteTimeSeconds(job and job.from, job and job.to, stockCfg)
	local baseSafe = math.max(physFloorSec * 1.06, rtSec * 0.275)
	return math.max(8, baseSafe * STATE.timeSafetyMult)
end

local function holdInDockToUnload(job, zoneCF: CFrame, isModeActiveFn)
	-- Place directly INSIDE the dock bay (never outside!), unanchored on wheels so position replicates & unloads immediately
	safeTeleportTruck(zoneCF)
	local holdEnd = os.clock() + UNLOAD_HOLD_SEC + 4.5
	STATE.servicing = true
	while running and STATE.autoFarm and isModeActiveFn() and ContractsState.active and ContractsState.active.id == job.id and os.clock() < holdEnd do
		local c = getChassis()
		if c then
			c.Anchored = false
			if not Depots.inZone(job.to, c.Position) then
				safeTeleportTruck(zoneCF)
			else
				c.AssemblyLinearVelocity = Vector3.zero
				c.AssemblyAngularVelocity = Vector3.zero
			end
		end
		STATE.status = "Unloading cargo inside " .. Depots.townName(job.to) .. " dock..."
		task.wait(0.1)
	end
	STATE.servicing = false
end

local function runPacedRoadDelivery(job, zoneCF: CFrame, isInstantMode: boolean)
	local function isModeActive(): boolean
		return (isInstantMode and STATE.autoDeliverInstant) or (not isInstantMode and STATE.autoDeliverSmooth)
	end

	-- Wait briefly for RouteGuide to build the lane-centered polyline ending inside zoneCF
	local waitDeadline = os.clock() + 3.0
	local route, rgIdx = RouteGuide.mapRoute()
	while running and STATE.autoFarm and isModeActive() and (not route or route.contractId ~= job.id) and os.clock() < waitDeadline do
		task.wait(0.12)
		route, rgIdx = RouteGuide.mapRoute()
	end

	local c = getChassis()
	local t = getTruck()
	if not c or not t or not isModeActive() then return end

	local safeTotalSec = minSafeTripSeconds(job, route)

	if route and route.pts and #route.pts >= 2 then
		local _, sCursor = locateOnRoute(route, c.Position, rgIdx or 1)
		local lastStreamS = sCursor
		local lastTick = os.clock()

		while running and STATE.autoFarm and isModeActive() and ContractsState.active and ContractsState.active.id == job.id do
			t = getTruck()
			c = getChassis()
			if not t or not c then break end

			local now = os.clock()
			local dt = math.clamp(now - lastTick, 0.005, 0.15)
			lastTick = now

			local elapsed = now - STATE.contractStartedAt
			local remSec = math.max(0, safeTotalSec - elapsed)
			local remStuds = math.max(0, route.total - sCursor)
			if remStuds <= 4 then break end

			local stepStuds
			local reportedSpeedStuds
			if isInstantMode then
				-- Catch up rapidly along road points (< 95 studs/frame so MAX_JUMP=120 is never tripped), then glide straight into the bay at max server-legal speed
				local sAllowedNow = remSec <= 0 and route.total or math.clamp((elapsed / safeTotalSec) * route.total, 0, route.total)
				if sAllowedNow > sCursor + 24 then
					stepStuds = math.min(92, sAllowedNow - sCursor)
					reportedSpeedStuds = math.min(stepStuds / dt, 145 / (METERS_PER_STUD * 3.6))
				else
					local legalSpeedStuds = remStuds / math.max(0.25, remSec)
					stepStuds = math.min(92, legalSpeedStuds * dt)
					reportedSpeedStuds = math.min(legalSpeedStuds, 160 / (METERS_PER_STUD * 3.6))
				end
			else
				local userSpeedStuds = math.max(30, STATE.smoothDriveSpeed) / (METERS_PER_STUD * 3.6)
				local safeCeilStuds = remSec > 0.1 and (remStuds / remSec) or userSpeedStuds
				local glideSpeedStuds = math.min(userSpeedStuds, safeCeilStuds)
				stepStuds = math.min(92, glideSpeedStuds * dt)
				reportedSpeedStuds = glideSpeedStuds
			end

			sCursor = math.min(route.total, sCursor + stepStuds)
			local pt, tang = sampleRoute(route, sCursor)

			if workspace.StreamingEnabled and (sCursor - lastStreamS) > 380 then
				lastStreamS = sCursor
				task.spawn(function()
					pcall(function() plr:RequestStreamAroundAsync(pt, 2) end)
				end)
			end

			-- Clamp velocity past any speed camera on the route so no speeding fines occur
			local camLimitKmh = nearestCameraLimitKmh(c)
			if camLimitKmh then
				reportedSpeedStuds = math.min(reportedSpeedStuds, camLimitKmh / (METERS_PER_STUD * 3.6))
			end

			local targetCF = CFrame.lookAlong(Vector3.new(pt.X, pt.Y + 3.15, pt.Z), tang)
			local pivotOff = c.CFrame:ToObjectSpace(t:GetPivot())
			pcall(TruckRecovery.clear)
			c.Anchored = false
			t:PivotTo(targetCF * pivotOff)
			c.AssemblyLinearVelocity = tang * reportedSpeedStuds
			c.AssemblyAngularVelocity = Vector3.zero

			local leftKm = ((route.total - sCursor) * METERS_PER_STUD) / 1000
			local curKmh = (stepStuds / dt) * METERS_PER_STUD * 3.6
			STATE.status = string.format(
				"%s -> %s (%.2f km | %s)",
				isInstantMode and "Fast Deliver" or "Smooth Glide",
				Depots.townName(job.to),
				leftKm,
				formatSpeed(curKmh)
			)

			if sCursor >= route.total - 4 then break end
			RunService.Heartbeat:Wait()
		end
	else
		-- Fallback direct road-height step into dock bay if RouteGuide polyline unavailable
		local startPos = c.Position
		local endPos = zoneCF.Position
		local totalStuds = math.max(1, flatDist(startPos, endPos))
		local traveled = 0
		local lastTick = os.clock()
		while running and STATE.autoFarm and isModeActive() and ContractsState.active and ContractsState.active.id == job.id do
			t = getTruck()
			c = getChassis()
			if not t or not c then break end
			local now = os.clock()
			local dt = math.clamp(now - lastTick, 0.005, 0.15)
			lastTick = now
			local remSec = math.max(0.25, safeTotalSec - (now - STATE.contractStartedAt))
			local remStuds = math.max(0, totalStuds - traveled)
			local maxStudsPerSec = remStuds / remSec
			local userStuds = isInstantMode and maxStudsPerSec or math.min(math.max(30, STATE.smoothDriveSpeed) / (METERS_PER_STUD * 3.6), maxStudsPerSec)
			local step = math.min(90, userStuds * dt)
			traveled = math.min(totalStuds, traveled + step)
			local alpha = traveled / totalStuds
			local flatP = startPos:Lerp(endPos, alpha)
			local y = roadGroundAt(flatP) + 3.35
			local dirVec = Vector3.new(endPos.X - startPos.X, 0, endPos.Z - startPos.Z)
			local dir = dirVec.Magnitude > 0.05 and dirVec.Unit or zoneCF.LookVector
			local pivotOff = c.CFrame:ToObjectSpace(t:GetPivot())
			pcall(TruckRecovery.clear)
			t:PivotTo(CFrame.lookAlong(Vector3.new(flatP.X, y, flatP.Z), dir) * pivotOff)
			c.AssemblyLinearVelocity = dir * math.min(userStuds, 145 / (METERS_PER_STUD * 3.6))
			c.AssemblyAngularVelocity = Vector3.zero
			if traveled >= totalStuds - 4 then break end
			RunService.Heartbeat:Wait()
		end
	end

	-- Pull straight INSIDE the dock bay and unload immediately (never stage outside!)
	if running and STATE.autoFarm and isModeActive() and ContractsState.active and ContractsState.active.id == job.id then
		holdInDockToUnload(job, zoneCF, isModeActive)
	end
end

----------------------------------------------------------------
-- MAIN AUTO FARM ORCHESTRATOR LOOP
----------------------------------------------------------------
task.spawn(function()
	while running do
		if STATE.autoFarm then
			local c = getChassis()
			if not c then
				STATE.status = "Waiting for truck..."
				task.wait(1)
				continue
			end

			-- 1. Maintenance checks (Fuel & Vehicle Condition)
			if STATE.autoRefuel and getFuelShare() < 0.22 and getDollars() > 15 then
				local fs = nearestFuelStation(c.Position)
				if fs then
					performStationVisit(fs, false)
				end
			end

			if STATE.autoRepair and getConditionPct() < 55 and getDollars() > 25 then
				local rz = nearestRepairZone(c.Position)
				if rz then
					performStationVisit(rz, true)
				end
			end

			-- 2. Contract check
			local active = ContractsState.active
			if not active then
				ContractsState.fetch()
				active = ContractsState.active
			end

			if not active then
				local pos = c.Position
				local townId = Depots.townAt(pos)

				if not townId then
					local nearest = nearestDepot(pos)
					if nearest then
						if STATE.autoDeliverInstant or STATE.autoDeliverSmooth then
							STATE.status = "Moving to " .. nearest.name .. " depot for contracts..."
							safeTeleportTruck(nearest.cf)
							task.wait(0.6)
						else
							-- Road Autopilot: let RouteGuide plan road route to nearest depot!
							if not RouteGuide.waypoint() then
								local led = RouteGuide.leadToTown()
								if not led then
									RouteGuide.setWaypoint(nearest.zoneCF.Position, nearest.id)
								end
							end
							STATE.status = "Driving on roads to " .. nearest.name .. " depot..."
							task.wait(0.8)
						end
					else
						task.wait(1)
					end
				else
					pcall(RouteGuide.cancelWaypoint)
					STATE.status = "Selecting best contract in " .. Depots.townName(townId) .. "..."
					local took, msg = pickAndTakeContracts(townId)
					STATE.status = msg
					task.wait(took and 0.6 or 2.5)
				end
			else
				if STATE.contractTrackId ~= active.id then
					STATE.contractTrackId = active.id
					STATE.contractStartedAt = os.clock()
				end

				-- Check if active contract is wider than maxDistKm? Only user-accepted or fallback contracts run; deliver them!
				local zoneCF = activeDeliveryCFrame()
				if not zoneCF then
					STATE.status = "Resolving depot for " .. tostring(active.to)
					task.wait(1)
				elseif STATE.autoDeliverInstant then
					runPacedRoadDelivery(active, zoneCF, true)
				elseif STATE.autoDeliverSmooth then
					runPacedRoadDelivery(active, zoneCF, false)
				elseif STATE.autoDrive then
					-- Handled at 60 Hz by stepRoadAutopilot! Ensure RouteGuide setting isn't required for planning
					local route = RouteGuide.mapRoute()
					if not route then
						STATE.status = string.format("Planning road route -> %s...", Depots.townName(active.to))
					end
					task.wait(0.4)
				else
					STATE.status = "Enable a Delivery Mode to move!"
					task.wait(1)
				end
			end
		end
		task.wait(0.35)
	end
end)

----------------------------------------------------------------
-- STATUS BAR & DELIVERY ESP LOOP
----------------------------------------------------------------
task.spawn(function()
	while running and screenGui.Parent do
		local cash = getDollars()
		local fuelPct = math.round(getFuelShare() * 100)
		local condPct = math.round(getConditionPct())
		local spdStr = formatSpeed(getSpeedKmh())

		Level.SetStatus(cash, STATE.earned, STATE.trips, fuelPct, condPct, spdStr, STATE.status)

		-- Active Delivery 3D ESP
		if STATE.showDelivery then
			local cf, townId = activeDeliveryCFrame()
			if cf and townId then
				deliveryAnchorAtt.WorldPosition = cf.Position + Vector3.new(0, 14, 0)
				if not deliveryBillboard or not deliveryBillboard.Parent then
					local bb = makeBillboard(deliveryAnchorAtt, "", C.accent, "delivery")
					bb.Size = UDim2.fromOffset(190, 34)
					deliveryBillboard = bb
				end
				local p = truckPos()
				local dKm = p and (flatDist(p, cf.Position) * METERS_PER_STUD / 1000) or 0
				local lbl = deliveryBillboard:FindFirstChildOfClass("TextLabel")
				if lbl then
					lbl.Text = string.format("Deliver: %s (%.1f km)", Depots.townName(townId), dKm)
				end
			elseif deliveryBillboard then
				deliveryBillboard:Destroy()
				deliveryBillboard = nil
			end
		end

		task.wait(0.35)
	end
end)

----------------------------------------------------------------
-- CLEANUP, MINIMIZE, CLOSE & HOTKEYS
----------------------------------------------------------------
local function cleanup()
	if not running then return end
	running = false
	AUTOPILOT.active = false
	AUTOPILOT.holdStop = false
	genv._TDHubHookState = nil

	pcall(function() DriveInput.read = origDriveInputRead end)
	pcall(function() TruckBox.get = origTruckBoxGet end)
	pcall(function()
		PropTouch.onPost = origOnPost
		PropTouch.post = origPost
		PropTouch.blocks = origBlocks
	end)
	pcall(restoreAllSimBoost)
	pcall(RouteGuide.cancelWaypoint)
	if STATE.lowPowerAFK then
		pcall(function() settings().Rendering.QualityLevel = Enum.QualityLevel.Automatic end)
	end

	for _, c in ipairs(conns) do
		pcall(function() c:Disconnect() end)
	end
	table.clear(conns)

	clearBillboards()
	if deliveryBillboard then pcall(function() deliveryBillboard:Destroy() end) end
	if deliveryAnchorAtt then pcall(function() deliveryAnchorAtt:Destroy() end) end
	if screenGui and screenGui.Parent then pcall(function() screenGui:Destroy() end) end
	pcall(Level.Unload)
	if genv._TDHubCleanup == cleanup then
		genv._TDHubCleanup = nil
	end
end
genv._TDHubCleanup = cleanup

Level.Close = cleanup

trackConn(UIS.InputBegan:Connect(function(input, gpe)
	if gpe then return end
	if input.KeyCode == Enum.KeyCode.End then
		cleanup()
	end
end))

print("[TruckDriverHub] Loaded v2! F9 toggle | End close")
