-- Read-only methods of the MCP bridge. README.md in this folder specifies the params and results.
-- Everything is read through LuaUI, which knows only what the local player may see.

local buildSites = require("modules/mcp_bridge/build_sites")
local unitBlocking = require("common/unitBlocking")
local unitIdleStates = require("modules/unit_idle_states")
local unitKinds = require("modules/mcp_bridge/unit_kinds")
local userFirestate = require("modules/custom_firestate_defs")
local windFunctions = require("common/wind_functions")

local LIST_UNITS_LIMIT = 100
local LIST_UNITS_LIMIT_MAX = 500
local LIST_FEATURES_LIMIT = 50
local LIST_FEATURES_LIMIT_MAX = 500
local BUILD_RADIUS = 600
local BUILD_RADIUS_MAX = 2000
local BUILD_SEARCH_STEP = Game.squareSize * Game.footprintScale

local SCOPES = { own = true, ally = true, enemy = true }
local KINDS = { builder = true, factory = true, combat = true, building = true, economy = true }

-- `visible_enemies` counts the ones known only from radar under this key.
local UNKNOWN_UNIT = "unknown"

local ORDER_NAMES = {
	[CMD.MOVE] = "move",
	[CMD.FIGHT] = "fight",
	[CMD.PATROL] = "patrol",
	[CMD.ATTACK] = "attack",
	[CMD.AREA_ATTACK] = "attack",
	[CMD.GUARD] = "guard",
	[CMD.LOAD_UNITS] = "load",
	[CMD.LOAD_ONTO] = "load",
	[CMD.CAPTURE] = "capture",
	[CMD.REPAIR] = "repair",
	[CMD.RECLAIM] = "reclaim",
	[CMD.RESURRECT] = "resurrect",
	[CMD.UNLOAD_UNITS] = "unload",
	[CMD.UNLOAD_UNIT] = "unload",
	[CMD.MANUALFIRE] = "dgun",
	[CMD.STOP] = "stop",
	[CMD.WAIT] = "wait",
	[CMD.SELFD] = "self_destruct",
	[GameCMD.RAW_MOVE] = "move",
	[GameCMD.AREA_ATTACK_GROUND] = "attack",
	[GameCMD.TRANSPORT_AREA_LOAD] = "load",
	[GameCMD.TRANSPORT_LOAD_UNIT] = "load",
}

-- Orders whose single param is a unit, or a feature numbered after the units.
local TARGET_ORDERS = {
	attack = true,
	guard = true,
	load = true,
	capture = true,
	repair = true,
	reclaim = true,
	resurrect = true,
	dgun = true,
}

local FIRE_STATES = {
	[userFirestate.HOLD_FIRE] = "hold_fire",
	[userFirestate.DEFEND] = "defend",
	[userFirestate.RETURN_FIRE] = "return_fire",
	[userFirestate.FIRE_AT_WILL] = "fire_at_will",
	[userFirestate.FIRE_AT_ALL] = "fire_at_all",
}

local MOVE_STATES = { [0] = "hold_position", [1] = "maneuver", [2] = "roam" }

-- Any aircraft is in all of these, so a weapon limited to one of them still reaches aircraft.
local AIRCRAFT_CATEGORIES = { "vtol", "notsub", "notship", "nothover", "all", "mobile" }

local spGetFactoryCommands = Spring.GetFactoryCommands
local spGetUnitCurrentCommand = Spring.GetUnitCurrentCommand
local spGetUnitDefID = Spring.GetUnitDefID
local spGetUnitHealth = Spring.GetUnitHealth
local spGetUnitIsBeingBuilt = Spring.GetUnitIsBeingBuilt
local spGetUnitPosition = Spring.GetUnitPosition
local spGetUnitTeam = Spring.GetUnitTeam

local getKind = unitKinds.GetKind
local isIdle = unitIdleStates.IsIdle

--------------------------------------------------------------------------------
-- Helpers ---------------------------------------------------------------------

---@param value number
---@return number
local function round(value)
	if value % 1 == 0 then
		return value
	end
	return math.floor(value * 100 + 0.5) / 100
end

---@param teamID TeamID
---@return "self"|"ally"|"enemy"
local function getRelation(teamID)
	local myTeamID = Spring.GetMyTeamID()
	if teamID == myTeamID then
		return "self"
	end
	return Spring.AreTeamsAllied(myTeamID, teamID) and "ally" or "enemy"
end

---@param teamID TeamID
---@return string
local function getFaction(teamID)
	-- An enemy's start unit is hidden, which leaves the side it chose in the lobby.
	local startUnit = Spring.GetTeamRulesParam(teamID, "startUnit")
	local startUnitDef = startUnit and UnitDefs[tonumber(startUnit)]
	if startUnitDef then
		for _, side in ipairs(Spring.GetSideData()) do
			if side.startUnit == startUnitDef.name then
				return side.sideName:lower()
			end
		end
	end
	return (select(5, Spring.GetTeamInfo(teamID, false)) or ""):lower()
end

---@param unitDefID UnitDefID
---@return string
local function getTitle(unitDefID)
	local unitDef = UnitDefs[unitDefID]
	return unitDef.translatedHumanName or unitDef.humanName or unitDef.name
end

---@param unitDef UnitDef
---@return integer
local function getTechLevel(unitDef)
	return tonumber(unitDef.customParams.techlevel) or 1
end

---@param unitDefIDs UnitDefID[]
---@return string[]
local function getUnitNames(unitDefIDs)
	local names = {}
	for i, unitDefID in ipairs(unitDefIDs) do
		names[i] = UnitDefs[unitDefID].name
	end
	return names
end

---What a builder may build at present: tech, terrain and modoptions can block some of its options.
---@param teamID TeamID
---@param unitDefID UnitDefID
---@return UnitDefID[]
local function getBuildOptions(teamID, unitDefID)
	local options = UnitDefs[unitDefID].buildOptions
	local blocked = unitBlocking.getBlockedUnitDefs(teamID, options)
	local blockedForBuilder = unitBlocking.getBuilderBlockedUnitDefs(teamID)[unitDefID] or {}
	local allowed = {}
	for _, option in ipairs(options) do
		if not blocked[option] and not blockedForBuilder[option] then
			allowed[#allowed + 1] = option
		end
	end
	return allowed
end

--------------------------------------------------------------------------------
-- Params ----------------------------------------------------------------------

---@param params table
---@param key string
---@param default number?
---@param minimum number?
---@param maximum number? a larger value is lowered to it
---@return number? value
---@return string? err
local function readNumber(params, key, default, minimum, maximum)
	local value = params[key]
	if value == nil then
		return default
	elseif type(value) ~= "number" then
		return nil, ("`%s` must be a number"):format(key)
	elseif minimum and value < minimum then
		return nil, ("`%s` must be at least %g"):format(key, minimum)
	end
	return maximum and math.min(value, maximum) or value
end

---@class MCPArea
---@field x number
---@field z number
---@field radius number

---@param params table
---@return MCPArea? area nil when the params name none
---@return string? err
local function readArea(params)
	local x, z, radius = params.x, params.z, params.radius
	if x == nil and z == nil and radius == nil then
		return nil
	elseif type(x) ~= "number" or type(z) ~= "number" or type(radius) ~= "number" or radius < 0 then
		return nil, "`x`, `z` and `radius` must be given together, as numbers in elmos"
	end
	return { x = x, z = z, radius = radius }
end

---@param params table
---@param key string
---@param allowed table<string, true>
---@param default string?
---@return string? value
---@return string? err
local function readChoice(params, key, allowed, default)
	local value = params[key]
	if value == nil then
		return default
	elseif not allowed[value] then
		return nil, ("`%s` must be one of: %s"):format(key, table.concat(table.sortedKeys(allowed), ", "))
	end
	return value
end

---@param params table
---@return UnitDefID? unitDefID
---@return string? err
local function readUnitType(params)
	local name = params.name
	if type(name) ~= "string" then
		return nil, "`name` must be a unit's internal name, such as armcom"
	end
	local unitDef = UnitDefNames[name]
	if not unitDef then
		return nil, ("There is no unit type `%s`. Use an internal name, such as armcom"):format(name)
	end
	return unitDef.id
end

---@param params table
---@return UnitID? unitID
---@return string? err
local function readVisibleUnit(params)
	local unitID = params.unit_id
	if type(unitID) ~= "number" or unitID < 0 or unitID % 1 ~= 0 then
		return nil, "`unit_id` must be a unit ID, as list_units returns them"
	elseif not spGetUnitTeam(unitID) or not spGetUnitPosition(unitID) then
		return nil, ("Unit %d is not visible or does not exist"):format(unitID)
	end
	return unitID
end

--------------------------------------------------------------------------------
-- Orders ----------------------------------------------------------------------

---@param commandID integer
---@param isFactoryQueue boolean
---@return string
local function getOrderName(commandID, isFactoryQueue)
	if commandID < 0 then
		return isFactoryQueue and "produce" or "build"
	end
	return ORDER_NAMES[commandID] or tostring(CMD[commandID] or GameCMD[commandID] or commandID):lower()
end

---@param unitID UnitID
---@param isFactory boolean
---@return string? order
local function getCurrentOrder(unitID, isFactory)
	if isFactory then
		local queue = spGetFactoryCommands(unitID, 1)
		return queue and queue[1] and getOrderName(queue[1].id, true)
	end
	local commandID = spGetUnitCurrentCommand(unitID)
	return commandID and getOrderName(commandID, false)
end

---@param command Command
---@param isFactoryQueue boolean
---@return table
local function describeOrder(command, isFactoryQueue)
	local params = command.params
	local count = #params
	local order = { command = getOrderName(command.id, isFactoryQueue) } ---@type table<string, any>
	if command.id < 0 then
		order.name = UnitDefs[-command.id].name
		if isFactoryQueue then
			order.count = 1
			return order
		end
		order.facing = params[4]
	end
	-- Five params are a target and the area it was picked from.
	if TARGET_ORDERS[order.command] and (count == 1 or count == 5) then
		if params[1] >= Game.maxUnits then
			order.feature_id = params[1] - Game.maxUnits
		else
			order.target_id = params[1]
		end
	elseif count >= 3 then
		order.x, order.z = round(params[1]), round(params[3])
		if count == 4 and command.id >= 0 then
			order.radius = round(params[4])
		end
	end
	return order
end

---@param unitID UnitID
---@param isFactory boolean
---@return table[]? orders nil when the player may not see them
local function getOrders(unitID, isFactory)
	local queue = isFactory and spGetFactoryCommands(unitID, -1) or Spring.GetUnitCommands(unitID, -1)
	if not queue then
		return nil
	end
	local orders = {}
	for _, command in ipairs(queue) do
		local order = describeOrder(command, isFactory)
		local previous = orders[#orders]
		if order.count and previous and previous.name == order.name then
			previous.count = previous.count + 1
		else
			orders[#orders + 1] = order
		end
	end
	return orders
end

--------------------------------------------------------------------------------
-- Units -----------------------------------------------------------------------

---@param unitID UnitID
---@return table
local function describeUnit(unitID)
	local teamID = spGetUnitTeam(unitID)
	local unitDefID = spGetUnitDefID(unitID)
	local x, _, z = spGetUnitPosition(unitID)
	local row = { unit_id = unitID, team_id = teamID, x = round(x), z = round(z) } ---@type table<string, any>
	if not unitDefID then
		row.radar = true
		return row
	end
	row.name = UnitDefs[unitDefID].name
	local health, maxHealth, _, _, buildProgress = spGetUnitHealth(unitID)
	if health and maxHealth > 0 then
		row.health = round(math.max(health / maxHealth, 0))
	end
	if buildProgress and buildProgress < 1 then
		row.build_progress = round(buildProgress)
	end
	if teamID == Spring.GetMyTeamID() then
		row.order = getCurrentOrder(unitID, getKind(unitDefID) == "factory")
	end
	return row
end

---@param scope string
---@return UnitID[]
local function getUnitsInScope(scope)
	if scope == "own" then
		return Spring.GetTeamUnits(Spring.GetMyTeamID())
	end
	local gaiaTeamID = Spring.GetGaiaTeamID()
	local isInScope = {} ---@type table<TeamID, boolean>
	for _, teamID in ipairs(Spring.GetTeamList()) do
		isInScope[teamID] = teamID ~= gaiaTeamID and getRelation(teamID) == scope
	end
	local units = {}
	for _, unitID in ipairs(Spring.GetAllUnits()) do
		if isInScope[spGetUnitTeam(unitID)] then
			units[#units + 1] = unitID
		end
	end
	return units
end

---Keeps the entries inside the area, nearest first, or all of them by ID without one.
---@generic T
---@param ids T[]
---@param area MCPArea?
---@param getPosition fun(id: T): number?, number?, number?
---@return T[]
local function selectInArea(ids, area, getPosition)
	local selected = {}
	if not area then
		for i, id in ipairs(ids) do
			selected[i] = id
		end
		table.sort(selected)
		return selected
	end
	local distances = {}
	for _, id in ipairs(ids) do
		local x, _, z = getPosition(id)
		local distance = x and math.distance2dSquared(x, z, area.x, area.z)
		if distance and distance <= area.radius * area.radius then
			selected[#selected + 1] = id
			distances[id] = distance
		end
	end
	table.sort(selected, function(a, b)
		if distances[a] ~= distances[b] then
			return distances[a] < distances[b]
		end
		return a < b
	end)
	return selected
end

---@generic T
---@param ids T[]
---@param limit number
---@param describe fun(id: T): table
---@return table[] rows
---@return true? truncated
local function describeUpTo(ids, limit, describe)
	local rows = {}
	for i = 1, math.min(#ids, limit) do
		rows[i] = describe(ids[i])
	end
	return rows, #ids > limit or nil
end

--------------------------------------------------------------------------------
-- Unit types ------------------------------------------------------------------

---@param unitDef UnitDef
---@return number
local function getEnergyMake(unitDef)
	-- Solar collectors have a negative upkeep instead of an output.
	local energy = unitDef.energyMake + math.max(-unitDef.energyUpkeep, 0)
	if unitDef.windGenerator > 0 then
		energy = energy + math.min(windFunctions.getAverageWind(), unitDef.windGenerator)
	end
	return energy + unitDef.tidalGenerator * Game.tidal
end

---For an extractor, the yield of an average spot on this map; nil where it depends on the placement.
---@param unitDef UnitDef
---@return number?
local function getMetalMake(unitDef)
	if unitDef.extractsMetal > 0 then
		local spots = WG.resource_spot_finder and WG.resource_spot_finder.metalSpotsList
		if not spots or not spots[1] then
			return nil
		end
		local worth = 0.0
		for _, spot in ipairs(spots) do
			worth = worth + spot.worth
		end
		return worth / #spots * unitDef.extractsMetal
	end
	local capacity = tonumber(unitDef.customParams.energyconv_capacity) or 0
	local efficiency = tonumber(unitDef.customParams.energyconv_efficiency) or 0
	return unitDef.metalMake + capacity * efficiency
end

---@param unitDef UnitDef
---@return boolean
local function targetsAir(unitDef)
	for _, weapon in ipairs(unitDef.weapons) do
		if unitKinds.IsGun(WeaponDefs[weapon.weaponDef]) then
			for _, category in ipairs(AIRCRAFT_CATEGORIES) do
				if weapon.onlyTargets[category] then
					return true
				end
			end
		end
	end
	return false
end

--------------------------------------------------------------------------------
-- Build positions -------------------------------------------------------------

---@param x number
---@param z number
---@return boolean
local function isHidden(x, z)
	local shroud = WG.shroud
	return shroud ~= nil and shroud.active and shroud.isHidden(x, z)
end

---@return McpBuildSite[]
local function getTeamBuildSites()
	local builders = {}
	for _, unitID in ipairs(Spring.GetTeamUnits(Spring.GetMyTeamID())) do
		local unitDefID = spGetUnitDefID(unitID)
		if unitDefID and getKind(unitDefID) == "builder" then
			builders[#builders + 1] = unitID
		end
	end
	return buildSites.GetQueued(builders)
end

---@param unitDefID UnitDefID
---@param spots table[]
---@param area MCPArea
---@param facing integer
---@return { x: number, z: number }?
local function findSpotPosition(unitDefID, spots, area, facing)
	local bestSpot, bestDistance = nil, area.radius * area.radius
	local queued = getTeamBuildSites()
	for _, spot in ipairs(spots) do
		local distance = math.distance2dSquared(spot.x, spot.z, area.x, area.z)
		if distance <= bestDistance then
			local positions = WG.resource_spot_builder.GetExtractorBuildOptions(spot, unitDefID, facing)
			local position = math.getClosestPosition(spot.x, spot.z, positions)
			if
				position
				and not buildSites.FindOverlap(
					queued,
					{ defID = unitDefID, x = position.x, z = position.z, facing = facing }
				)
			then
				bestSpot, bestDistance = position, distance
			end
		end
	end
	return bestSpot
end

---Walks square rings outwards. Spring.ClosestBuildPos would be faster, but it gives away units the player cannot see.
---@param unitDefID UnitDefID
---@param area MCPArea
---@param facing integer
---@return { x: number, z: number }?
local function findOpenPosition(unitDefID, area, facing)
	local best, bestDistance = nil, area.radius * area.radius
	local queued = getTeamBuildSites()

	local function try(offsetX, offsetZ)
		local x, z = area.x + offsetX, area.z + offsetZ
		if x < 0 or z < 0 or x > Game.mapSizeX or z > Game.mapSizeZ then
			return
		end
		local buildX, buildY, buildZ = Spring.Pos2BuildPos(unitDefID, x, Spring.GetGroundHeight(x, z), z, facing)
		local distance = math.distance2dSquared(buildX, buildZ, area.x, area.z)
		if
			distance <= bestDistance
			and (not best or distance < bestDistance)
			and not isHidden(buildX, buildZ)
			and Spring.TestBuildOrder(unitDefID, buildX, buildY, buildZ, facing) ~= 0
			and not buildSites.FindOverlap(queued, { defID = unitDefID, x = buildX, z = buildZ, facing = facing })
		then
			best, bestDistance = { x = buildX, z = buildZ }, distance
		end
	end

	for ring = 0, math.ceil(area.radius / BUILD_SEARCH_STEP) do
		-- Snapping moves a position by at most one step, so later rings hold nothing nearer.
		local nearest = (ring - 1) * BUILD_SEARCH_STEP
		if best and nearest > 0 and nearest * nearest > bestDistance then
			break
		end
		local edge = ring * BUILD_SEARCH_STEP
		for offset = -edge, edge, BUILD_SEARCH_STEP do
			try(offset, -edge)
			if ring > 0 then
				try(offset, edge)
				if offset > -edge and offset < edge then
					try(-edge, offset)
					try(edge, offset)
				end
			end
		end
	end
	return best
end

--------------------------------------------------------------------------------
-- Methods ---------------------------------------------------------------------

local queries = {}

---@param resource "metal"|"energy"
---@return table
local function describeResource(teamID, resource)
	local current, storage, pull, income, expense = Spring.GetTeamResources(teamID, resource)
	return {
		current = round(current or 0),
		storage = round(storage or 0),
		income = round(income or 0),
		expense = round(expense or 0),
		pull = round(pull or 0),
	}
end

function queries.get_summary()
	local teamID = Spring.GetMyTeamID()
	local ownUnits, visibleEnemies = {}, {}
	local idleBuilders, idleFactories = {}, {}
	local underConstruction = 0

	for _, unitID in ipairs(Spring.GetTeamUnits(teamID)) do
		local unitDefID = spGetUnitDefID(unitID)
		if spGetUnitIsBeingBuilt(unitID) then
			underConstruction = underConstruction + 1
		elseif unitDefID then
			local name = UnitDefs[unitDefID].name
			ownUnits[name] = (ownUnits[name] or 0) + 1
			if unitKinds.NeedsOrders(unitDefID) and isIdle(unitID, unitDefID) then
				local idleUnits = getKind(unitDefID) == "factory" and idleFactories or idleBuilders
				idleUnits[#idleUnits + 1] = unitID
			end
		end
	end

	for _, unitID in ipairs(getUnitsInScope("enemy")) do
		local unitDefID = spGetUnitDefID(unitID)
		local name = unitDefID and UnitDefs[unitDefID].name or UNKNOWN_UNIT
		visibleEnemies[name] = (visibleEnemies[name] or 0) + 1
	end

	local frame = Spring.GetGameFrame()
	local speed, _, paused = Spring.GetGameSpeed()
	local _, _, _, windStrength = Spring.GetWind()
	return {
		frame = frame,
		time = round(frame / Game.gameSpeed),
		paused = paused,
		speed = round(speed),
		started = frame > 0,
		over = Spring.IsGameOver(),
		team_id = teamID,
		faction = getFaction(teamID),
		metal = describeResource(teamID, "metal"),
		energy = describeResource(teamID, "energy"),
		own_units = ownUnits,
		under_construction = underConstruction,
		idle_builders = idleBuilders,
		idle_factories = idleFactories,
		visible_enemies = visibleEnemies,
		wind = round(windStrength),
	}
end

---@param spots table[]|false|nil
---@return table[]
local function describeSpots(spots)
	local rows = {}
	for i, spot in ipairs(spots or {}) do
		local extractorID = WG.resource_spot_builder and WG.resource_spot_builder.SpotHasExtractor(spot)
		local relation = extractorID and getRelation(spGetUnitTeam(extractorID))
		rows[i] = {
			x = round(spot.x),
			z = round(spot.z),
			occupied_by = relation == "self" and "own" or relation or nil,
		}
	end
	return rows
end

function queries.get_map()
	local finder = WG.resource_spot_finder
	if not finder then
		return nil, "Metal and geothermal spots are not known yet. Try again in a moment"
	end
	local _, _, minGround, maxGround = Spring.GetGroundExtremes()
	local startX, _, startZ = Spring.GetTeamStartPosition(Spring.GetMyTeamID())
	local hasStart = startX and startX > 0 and startZ > 0
	return {
		name = Game.mapName,
		width = Game.mapSizeX,
		height = Game.mapSizeZ,
		min_ground = round(minGround),
		max_ground = round(maxGround),
		water = minGround < 0 and not BAR.Lava.isLavaMap and not gl.GetMapRendering("voidWater"),
		wind_min = round(Game.windMin),
		wind_max = round(Game.windMax),
		tidal = round(Game.tidal),
		start_position = hasStart and { x = round(startX), z = round(startZ) } or nil,
		metal_map = finder.isMetalMap or nil,
		metal_spots = describeSpots(finder.metalSpotsList),
		geo_spots = describeSpots(finder.geoSpotsList),
	}
end

function queries.list_teams()
	local gaiaTeamID = Spring.GetGaiaTeamID()
	local teams = {}
	for _, teamID in ipairs(Spring.GetTeamList()) do
		if teamID ~= gaiaTeamID then
			local _, leader, isDead, hasAI, _, allyTeamID = Spring.GetTeamInfo(teamID, false)
			local luaAI = Spring.GetTeamLuaAI(teamID)
			local isAI = hasAI or (luaAI ~= nil and luaAI ~= "")
			local name
			if isAI then
				name = Spring.GetGameRulesParam("ainame_" .. teamID) or select(4, Spring.GetAIInfo(teamID)) or luaAI
			elseif leader and leader >= 0 then
				name = Spring.GetPlayerInfo(leader, false)
			end
			teams[#teams + 1] = {
				team_id = teamID,
				ally_team_id = allyTeamID,
				relation = getRelation(teamID),
				faction = getFaction(teamID),
				is_ai = isAI,
				dead = isDead,
				name = name,
			}
		end
	end
	return { teams = teams }
end

function queries.list_units(params)
	local scope, scopeError = readChoice(params, "scope", SCOPES, "own")
	local kind, kindError = readChoice(params, "kind", KINDS)
	local limit, limitError = readNumber(params, "limit", LIST_UNITS_LIMIT, 1, LIST_UNITS_LIMIT_MAX)
	local area, areaError = readArea(params)
	local err = scopeError or kindError or limitError or areaError
	local filterDefID
	if not err and params.name ~= nil then
		filterDefID, err = readUnitType(params)
	end
	if err then
		return nil, err
	end

	local matches = {}
	for _, unitID in ipairs(getUnitsInScope(scope)) do
		local unitDefID = spGetUnitDefID(unitID)
		if
			(not filterDefID or unitDefID == filterDefID)
			and (not kind or (unitDefID and getKind(unitDefID) == kind))
		then
			matches[#matches + 1] = unitID
		end
	end
	matches = selectInArea(matches, area, spGetUnitPosition)
	local units, truncated = describeUpTo(matches, limit, describeUnit)
	return { units = units, total = #matches, truncated = truncated }
end

function queries.get_unit(params)
	local unitID, err = readVisibleUnit(params)
	if not unitID then
		return nil, err
	end

	local unit = describeUnit(unitID)
	local unitDefID = spGetUnitDefID(unitID)
	if not unitDefID then
		return unit
	end
	unit.title = getTitle(unitDefID)
	local _, maxHealth = spGetUnitHealth(unitID)
	unit.max_health = maxHealth and round(maxHealth)

	local relation = getRelation(unit.team_id)
	if relation == "enemy" then
		return unit
	end
	unit.orders = getOrders(unitID, getKind(unitDefID) == "factory")
	local states = Spring.GetUnitStates(unitID)
	if states then
		unit.fire_state = FIRE_STATES[userFirestate.getUnitUserFirestate(unitID)]
		unit.move_state = MOVE_STATES[states.movestate]
		unit["repeat"] = states["repeat"]
	end
	if relation == "self" and UnitDefs[unitDefID].buildOptions[1] then
		unit.build_options = getUnitNames(getBuildOptions(unit.team_id, unitDefID))
	end
	return unit
end

function queries.get_unit_type(params)
	local unitDefID, err = readUnitType(params)
	if not unitDefID then
		return nil, err
	end

	local unitDef = UnitDefs[unitDefID]
	local metalMake = getMetalMake(unitDef)
	return {
		name = unitDef.name,
		title = getTitle(unitDefID),
		description = unitDef.translatedTooltip or unitDef.tooltip,
		metal_cost = round(unitDef.metalCost),
		energy_cost = round(unitDef.energyCost),
		build_time = round(unitDef.buildTime),
		health = round(unitDef.health),
		speed = round(unitDef.speed),
		sight = round(unitDef.sightDistance),
		radar = round(unitDef.radarDistance),
		build_power = round(unitDef.buildSpeed),
		build_range = round(unitDef.buildDistance),
		metal_make = metalMake and round(metalMake),
		energy_make = round(getEnergyMake(unitDef)),
		max_range = round(unitDef.maxWeaponRange),
		dps = round(unitKinds.GetDamagePerSecond(unitDef)),
		targets_air = targetsAir(unitDef),
		kind = getKind(unitDefID),
		tech_level = getTechLevel(unitDef),
		footprint = { x = unitDef.xsize * Game.squareSize, z = unitDef.zsize * Game.squareSize },
		build_options = getUnitNames(unitDef.buildOptions),
	}
end

function queries.list_build_options(params)
	local unitID, err = readVisibleUnit(params)
	if not unitID then
		return nil, err
	end
	local teamID, unitDefID = spGetUnitTeam(unitID), spGetUnitDefID(unitID)
	if teamID ~= Spring.GetMyTeamID() then
		return nil, ("Unit %d is not yours. get_unit_type lists what a unit type builds"):format(unitID)
	elseif not UnitDefs[unitDefID].buildOptions[1] then
		return nil, ("Unit %d (%s) cannot build anything"):format(unitID, UnitDefs[unitDefID].name)
	end

	local options = {}
	for i, optionDefID in ipairs(getBuildOptions(teamID, unitDefID)) do
		local optionDef = UnitDefs[optionDefID]
		options[i] = {
			name = optionDef.name,
			title = getTitle(optionDefID),
			kind = getKind(optionDefID),
			metal_cost = round(optionDef.metalCost),
			energy_cost = round(optionDef.energyCost),
			tech_level = getTechLevel(optionDef),
		}
	end
	return { options = options }
end

function queries.find_build_position(params)
	local unitDefID, nameError = readUnitType(params)
	local radius, radiusError = readNumber(params, "radius", BUILD_RADIUS, 0, BUILD_RADIUS_MAX)
	local facing, facingError = readNumber(params, "facing", 0, 0)
	if nameError or radiusError or facingError then
		return nil, nameError or radiusError or facingError
	elseif facing > 3 or facing % 1 ~= 0 then
		return nil, "`facing` must be 0, 1, 2 or 3"
	end
	local area, areaError = readArea({ x = params.x, z = params.z, radius = radius })
	if not area then
		return nil, areaError
	end
	local unitDef = UnitDefs[unitDefID]
	if (unitDef.speed or 0) > 0 then
		return nil, ("%s is not a building. Factories produce it"):format(unitDef.name)
	end

	local finder, spotBuilder = WG.resource_spot_finder, WG.resource_spot_builder
	if not finder or not spotBuilder then
		return nil, "Metal and geothermal spots are not known yet. Try again in a moment"
	end
	local isExtractor = spotBuilder.GetMexBuildings()[unitDefID] and not finder.isMetalMap
	local isGeothermal = spotBuilder.GetGeoBuildings()[unitDefID]
	local position
	if isExtractor or isGeothermal then
		local spots = isExtractor and finder.metalSpotsList or finder.geoSpotsList
		position = findSpotPosition(unitDefID, spots, area, facing)
	else
		position = findOpenPosition(unitDefID, area, facing)
	end
	if not position then
		return nil,
			("Found no place for %s within %g elmos of %g, %g. Try a larger radius or another position"):format(
				unitDef.name,
				area.radius,
				area.x,
				area.z
			)
	end
	return { x = round(position.x), z = round(position.z), facing = facing }
end

---@param featureID FeatureID
---@return string? unitName
local function getResurrectable(featureID)
	local unitName = Spring.GetFeatureResurrect(featureID)
	return unitName ~= "" and unitName or nil
end

---@param featureID FeatureID
---@return table
local function describeFeature(featureID)
	local x, _, z = Spring.GetFeaturePosition(featureID)
	local metal, _, energy = Spring.GetFeatureResources(featureID)
	return {
		feature_id = featureID,
		name = FeatureDefs[Spring.GetFeatureDefID(featureID)].name,
		x = round(x),
		z = round(z),
		metal = round(metal or 0),
		energy = round(energy or 0),
		resurrectable = getResurrectable(featureID),
	}
end

function queries.list_features(params)
	local limit, limitError = readNumber(params, "limit", LIST_FEATURES_LIMIT, 1, LIST_FEATURES_LIMIT_MAX)
	local area, areaError = readArea(params)
	if limitError or areaError then
		return nil, limitError or areaError
	end

	local shroud = WG.shroud
	local matches = {}
	for _, featureID in ipairs(Spring.GetAllFeatures()) do
		local metal, _, energy = Spring.GetFeatureResources(featureID)
		local isUseful = (metal or 0) > 0 or (energy or 0) > 0 or getResurrectable(featureID)
		if isUseful and not (shroud and shroud.isFeatureHidden(featureID)) then
			matches[#matches + 1] = featureID
		end
	end
	matches = selectInArea(matches, area, Spring.GetFeaturePosition)
	local features, truncated = describeUpTo(matches, limit, describeFeature)
	return { features = features, total = #matches, truncated = truncated }
end

return queries
