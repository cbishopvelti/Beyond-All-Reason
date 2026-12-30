local SpecEnv = VFS.Include("spec/support/spec_env.lua")

local MY_TEAM, ENEMY_TEAM, GAIA = 0, 1, 2
local BUILDER, FACTORY, TANK, MEX, MOHO = 1, 2, 3, 4, 5
local MOVE, FIGHT = 10, 16
local KILLED, RECLAIMED, KILLED_BY_LUA = -5, -12, -6
local HOME = { x = 100, z = 100 }

describe("MCP bridge groups", function()
	local OrderMessage ---@type table
	local groups ---@type McpGroups
	local units ---@type table<integer, { team: integer, def: integer, x: number, z: number, health: number, order: Command?, unfinished: boolean? }>
	local events ---@type table[]
	local given ---@type McpOrder[]
	local frame ---@type integer
	local isBlocked ---@type boolean
	local remembered ---@type McpMemory[]
	local spots ---@type { isMetalMap: boolean, metal: McpSpot[] }

	local function addUnit(unitID, def, x, z, team)
		units[unitID] = { team = team or MY_TEAM, def = def, x = x, z = z, health = 1 }
	end

	---A second passes: the groups act, and the units take their orders.
	---@return McpOrder[] given what was ordered meanwhile
	local function tick(seconds)
		given = {}
		for _ = 1, seconds or 1 do
			frame = frame + 30
			groups:tick()
		end
		return given
	end

	local function arrive()
		for _, unit in pairs(units) do
			if unit.order then
				unit.x, unit.z, unit.order = unit.order.params[1], unit.order.params[3], nil
			end
		end
	end

	local function set(params)
		local result, err = groups:set(params)
		assert(result, err)
		return result
	end

	local function getUnitIDs(name)
		local unitIDs = {}
		for _, ids in pairs(groups:list({ group = name }).groups[1].units) do
			table.append(unitIDs, ids)
		end
		return unitIDs
	end

	local function eventNames()
		local names = {}
		for i, event in ipairs(events) do
			names[i] = event.event .. ":" .. (event.order or event.group)
		end
		return names
	end

	before_each(function()
		events, given, frame, isBlocked = {}, {}, 3000, false
		units, remembered = {}, {}
		spots = { isMetalMap = false, metal = {} }
		local env
		env = SpecEnv.new({
			CMD = { MOVE = MOVE, FIGHT = FIGHT },
			Game = {
				gameSpeed = 30,
				mapSizeX = 4096,
				mapSizeZ = 4096,
				extractorRadius = 80,
				envDamageTypes = { Killed = KILLED, Reclaimed = RECLAIMED, KilledByLua = KILLED_BY_LUA },
			},
			UnitDefs = {
				[BUILDER] = { name = "armck", speed = 30, buildOptions = { MEX } },
				[FACTORY] = { name = "armlab", isFactory = true, buildOptions = { TANK } },
				[TANK] = { name = "armstump", speed = 60, maxWeaponRange = 350 },
				[MEX] = { name = "armmex", extractsMetal = 0.001 },
				[MOHO] = { name = "armmoho", extractsMetal = 0.004 },
			},
			UnitDefNames = { armmex = { id = MEX }, armstump = { id = TANK } },
			Script = {
				LuaUI = {
					McpGetSpots = function()
						return spots
					end,
				},
			},
			includes = {
				["modules/mcp_bridge/queries.lua"] = {
					find_build_position = function(_, params)
						return { x = params.x, z = params.z, facing = 0 }
					end,
				},
				["modules/mcp_bridge/enemy_memory.lua"] = {
					GetUnseen = function()
						return remembered
					end,
				},
				["modules/mcp_bridge/order_names.lua"] = {
					GetCurrent = function(unitID)
						local order = units[unitID].order
						return order and ({ [MOVE] = "move", [FIGHT] = "fight" })[order.id] or nil
					end,
				},
				["modules/mcp_bridge/build_sites.lua"] = { Remember = function() end },
				["modules/mcp_bridge/unit_kinds.lua"] = {
					GetKind = function(unitDefID)
						return ({ "builder", "factory", "combat", "economy", "economy" })[unitDefID]
					end,
				},
			},
			Spring = {
				GetGameFrame = function()
					return frame
				end,
				GetGaiaTeamID = function()
					return GAIA
				end,
				AreTeamsAllied = function(a, b)
					return a == b
				end,
				GetUnitTeam = function(unitID)
					return units[unitID] and units[unitID].team
				end,
				GetUnitDefID = function(unitID)
					return units[unitID].def
				end,
				GetUnitIsDead = function(unitID)
					return units[unitID] == nil
				end,
				GetUnitIsBeingBuilt = function(unitID)
					return units[unitID].unfinished == true
				end,
				GetUnitHealth = function(unitID)
					return units[unitID].health * 500, 500
				end,
				GetUnitPosition = function(unitID)
					return units[unitID].x, 0, units[unitID].z
				end,
				GetUnitBuildFacing = function()
					return 0
				end,
				GetUnitCommands = function(unitID)
					return { units[unitID].order }
				end,
				GetUnitsInCylinder = function(x, z, radius, teamID)
					local found = {}
					for unitID, unit in pairs(units) do
						if
							math.distance2dSquared(x, z, unit.x, unit.z) <= radius * radius
							and (not teamID or unit.team == teamID)
						then
							found[#found + 1] = unitID
						end
					end
					return found
				end,
				GetGroundHeight = function()
					return 0
				end,
				Pos2BuildPos = function(_, x, y, z)
					return x, y, z
				end,
				TestBuildOrder = function()
					return isBlocked and 0 or 2
				end,
				SendLuaRulesMsg = function(message)
					local order = OrderMessage.Decode(message)
					given[#given + 1] = order
					for _, unitID in ipairs(order.unitIDs) do
						units[unitID].order = { id = order.commandID, params = order.params }
					end
				end,
			},
		})
		OrderMessage = SpecEnv.include(env, "modules/mcp_bridge/order_message.lua")
		groups = SpecEnv.include(env, "modules/mcp_bridge/groups.lua").new(MY_TEAM)
		groups:connect({
			isIdle = function(unitID)
				return units[unitID].order == nil
			end,
			record = function(event)
				events[#events + 1] = event
			end,
		})
	end)

	describe("membership", function()
		before_each(function()
			addUnit(11, TANK, 100, 100)
			addUnit(12, TANK, 100, 100)
			addUnit(21, TANK, 100, 100, ENEMY_TEAM)
			addUnit(31, FACTORY, 200, 200)
		end)

		it("holds a unit in one group at most, and tells which IDs it skipped", function()
			local army = set({ group = "army", add = { 11, 12, 21, 99 } })
			assert.same({ 11, 12 }, getUnitIDs("army"))
			assert.same({ 21, 99 }, army.skipped)
			assert.same({ armstump = 2 }, army.units)
			set({ group = "raid", add = { 12 } })
			assert.same({ 11 }, getUnitIDs("army"))
			assert.same({ 12 }, getUnitIDs("raid"))
			set({ group = "army", disband = true })
			assert.equal(1, #groups:list({}).groups)
		end)

		it("takes in what its factories make, of the kind it wants", function()
			set({ group = "army", join_from = { 31 } })
			addUnit(13, TANK, 200, 200)
			addUnit(14, BUILDER, 200, 200)
			addUnit(15, TANK, 200, 200)
			groups:onProduced(13, TANK, 31)
			groups:onProduced(14, BUILDER, 31)
			groups:onProduced(15, TANK, 32)
			assert.same({ 13 }, getUnitIDs("army"))
			set({ group = "army", join_from = {}, remove = { 13 } })
			assert.same({}, getUnitIDs("army"))
		end)

		it("tells once that a group has lost all its units, and keeps its standing orders", function()
			set({ group = "army", add = { 11 }, retreat = HOME })
			units[11] = nil
			tick(3)
			assert.same({ "group_empty:army" }, eventNames())
			local army = set({ group = "army", add = { 12 } })
			assert.equal(100, army.standing_orders.retreat.x)
			units[12] = nil
			tick()
			assert.equal(2, #events)
		end)

		it("sums up how a group is doing", function()
			set({ group = "army", add = { 11, 12 } })
			units[11].order, units[11].health = { id = FIGHT, params = {} }, 0.5
			units[12].x, units[12].z = 300, 200
			local army = groups:list({}).groups[1]
			assert.same({ fight = 1, none = 1 }, army.orders)
			assert.near(0.75, army.health, 1e-5)
			assert.equal(200, army.x)
			assert.equal(150, army.z)
			assert.is_nil(groups:list({ group = "navy" }))
		end)

		it("changes nothing when part of the call is wrong", function()
			set({ group = "army", add = { 11 } })
			for _, params in ipairs({
				{ group = "" },
				{ group = "new" },
				{ group = "new", add = { 99 } },
				{ group = "gone", disband = true },
				{ group = "army", add = { 12 }, join_from = { 12 } },
				{ group = "army", add = { 12 }, join_kind = "all" },
				{ group = "army", add = { 12 }, cancel = { "fight" } },
				{ group = "army", add = { 12 }, retreat = { x = 1 } },
				{ group = "army", add = { 12 }, retreat = { x = 1, z = 9999 } },
				{ group = "army", add = { 12 }, retreat = { x = 1, z = 1, below = 0.95 } },
				{ group = "army", add = { 12 }, attack_when_gathered = { x = 1, z = 1, target_x = 1, target_z = 1 } },
				{ group = "army", add = { 12 }, rebuild = { unit_ids = { 11 } } },
				{ group = "army", add = { 12 }, rebuild = { unit_ids = { 99 } } },
			}) do
				local result, err = groups:set(params)
				assert.is_nil(result)
				assert.is_string(err)
			end
			assert.same({ 11 }, getUnitIDs("army"))
			assert.equal(1, #groups:list({}).groups)
		end)
	end)

	describe("retreat", function()
		before_each(function()
			for unitID = 11, 13 do
				addUnit(unitID, TANK, 2000, 2000 + unitID)
			end
			set({ group = "army", add = { 11, 12, 13 }, retreat = { x = 100, z = 100, below = 0.4, ["until"] = 0.8 } })
		end)

		it("sends off who is hurt, and back to the others once recovered", function()
			assert.same({}, tick())
			units[12].health = 0.39
			local orders = tick()
			assert.equal(1, #orders)
			assert.same({ 12 }, orders[1].unitIDs)
			assert.equal(MOVE, orders[1].commandID)
			assert.same({ 100, 0, 100 }, orders[1].params)
			assert.same({ "standing_order_fired:retreat" }, eventNames())
			assert.same({ 12 }, groups:list({}).groups[1].standing_orders.retreat.retreating)
			assert.is_true(groups:isStandingBy(12))
			assert.is_false(groups:isStandingBy(11))

			arrive()
			units[12].health = 0.7
			assert.same({}, tick(20))
			units[12].health = 0.8
			orders = tick()
			assert.same({ 12 }, orders[1].unitIDs)
			assert.equal(FIGHT, orders[1].commandID)
			assert.near(2000, orders[1].params[1], 1e-3)
			assert.equal(1, #events)
		end)

		it("sends a unit again that has stopped on the way", function()
			units[12].health = 0.1
			tick()
			units[12].order = nil
			assert.same({}, tick(9))
			assert.same({ 12 }, tick()[1].unitIDs)
		end)

		it("leaves alone a unit that got a direct order, until it is hurt anew", function()
			units[12].health = 0.1
			tick()
			groups:onDirectOrder({ 12 })
			units[12].order = nil
			assert.same({}, tick(20))
			units[12].health = 0.9
			assert.same({}, tick())
			units[12].health = 0.1
			assert.equal(1, #tick())
		end)

		it("keeps those who retreat out of orders to the group", function()
			units[12].health = 0.1
			tick()
			local unitIDs, retreating = groups:getOrderable("army")
			assert.same({ 11, 13 }, unitIDs)
			assert.equal(1, retreating)
			units[11].health, units[13].health = 0.1, 0.1
			tick()
			assert.is_nil(groups:getOrderable("army"))
			assert.is_nil(groups:getOrderable("navy"))
			set({ group = "army", cancel = { "retreat" } })
			assert.equal(3, #groups:getOrderable("army"))
		end)
	end)

	describe("attack when gathered", function()
		local attack ---@type table

		before_each(function()
			attack = { count = 3, x = 1000, z = 1000, target_x = 3000, target_z = 3000 }
			addUnit(31, FACTORY, 200, 200)
			for unitID = 11, 14 do
				addUnit(unitID, TANK, 200, 200)
			end
		end)

		it("gathers, attacks once with everyone, and ends", function()
			set({ group = "army", add = { 11, 12, 13, 14 }, attack_when_gathered = attack })
			local orders = tick()
			assert.same({ 11, 12, 13, 14 }, orders[1].unitIDs)
			assert.equal(MOVE, orders[1].commandID)
			assert.same({}, tick(3))
			for unitID = 11, 12 do
				units[unitID].x, units[unitID].z, units[unitID].order = 1000, 1100, nil
			end
			assert.same({}, tick())
			local state = groups:list({}).groups[1].standing_orders.attack_when_gathered
			assert.equal(2, state.gathered)
			assert.equal(2, state.on_the_way)
			assert.is_true(groups:isStandingBy(11))

			units[13].x, units[13].z = 1000, 900
			orders = tick()
			assert.equal(1, #orders)
			table.sort(orders[1].unitIDs)
			assert.same({ 11, 12, 13, 14 }, orders[1].unitIDs)
			assert.equal(FIGHT, orders[1].commandID)
			assert.same({ 3000, 0, 3000 }, orders[1].params)
			assert.equal("standing_order_ended", events[#events].event)
			assert.is_nil(groups:list({}).groups[1].standing_orders.attack_when_gathered)
			assert.same({}, tick(20))
		end)

		it("sends wave after wave when it repeats", function()
			attack["repeat"] = true
			set({ group = "army", add = { 11, 12, 13 }, join_from = { 31 }, attack_when_gathered = attack })
			tick()
			arrive()
			assert.equal(FIGHT, tick()[1].commandID)
			groups:onProduced(14, TANK, 31)
			local orders = tick()
			assert.equal(1, #orders)
			assert.same({ 14 }, orders[1].unitIDs)
			assert.equal(MOVE, orders[1].commandID)
			for unitID = 15, 16 do
				addUnit(unitID, TANK, 200, 200)
				groups:onProduced(unitID, TANK, 31)
			end
			tick()
			arrive()
			orders = tick()
			assert.same({ 14, 15, 16 }, orders[1].unitIDs)
			assert.equal(FIGHT, orders[1].commandID)
			assert.is_nil(table.concat(eventNames(), " "):find("ended"))
		end)

		it("no longer counts on a unit that got a direct order, until it is added again", function()
			set({ group = "army", add = { 11, 12, 13 }, attack_when_gathered = attack })
			tick()
			groups:onDirectOrder({ 13 })
			units[13].order = nil
			arrive()
			assert.same({}, tick(20))
			assert.is_false(groups:isStandingBy(13))
			set({ group = "army", add = { 13 } })
			assert.same({ 13 }, tick()[1].unitIDs)
			arrive()
			assert.equal(FIGHT, tick()[1].commandID)
		end)

		it("gathers those who come back from a retreat", function()
			attack["repeat"] = true
			set({ group = "army", add = { 11, 12, 13 }, attack_when_gathered = attack, retreat = HOME })
			tick()
			arrive()
			tick()
			units[11].health = 0.2
			tick()
			arrive()
			units[11].health = 1
			local orders = tick()
			assert.equal(1, #orders)
			assert.same({ 11 }, orders[1].unitIDs)
			assert.same({ 1000, 0, 1000 }, orders[1].params)
		end)
	end)

	describe("rebuild", function()
		local function destroy(unitID, damageID)
			groups:onDestroyed(unitID, damageID)
			units[unitID] = nil
		end

		local function getState()
			return groups:list({}).groups[1].standing_orders.rebuild
		end

		---@return string? problem why the first missing building is not being rebuilt
		local function getProblem()
			return getState().missing[1].waiting_for
		end

		before_each(function()
			addUnit(11, BUILDER, 200, 200)
			addUnit(12, BUILDER, 900, 1000)
			addUnit(13, TANK, 1000, 1000)
			addUnit(41, MEX, 1000, 1000)
			addUnit(42, MEX, 1500, 1500)
			set({ group = "crew", add = { 11, 12, 13 }, rebuild = { unit_ids = { 41, 42 } } })
		end)

		it("has the nearest free builder replace what was destroyed, each time", function()
			assert.same({}, tick())
			for round = 1, 2 do
				destroy(41, KILLED)
				local orders = tick()
				assert.equal(1, #orders)
				assert.same({ 12 }, orders[1].unitIDs)
				assert.equal(-MEX, orders[1].commandID)
				assert.same({ 1000, 0, 1000, 0 }, orders[1].params)
				assert.equal(1, #getState().missing)
				assert.is_nil(getProblem())
				assert.same({}, tick(20))
				assert.equal(round, #events)
				addUnit(41, MEX, 1000, 1000)
				units[12].order = nil
				tick()
				assert.same({ buildings = 2, missing = {} }, getState())
			end
		end)

		it("starts over when the new building falls at once", function()
			units[11] = nil
			destroy(41, KILLED)
			tick(5)
			addUnit(41, MEX, 1000, 1000)
			units[41].unfinished = true
			tick()
			units[41].unfinished, units[12].order = nil, nil
			destroy(41, KILLED)
			assert.equal(1, #tick())
			assert.equal(2, #events)
		end)

		it("leaves busy builders to their work", function()
			units[11].order, units[12].order = { id = MOVE, params = {} }, { id = MOVE, params = {} }
			destroy(41, KILLED)
			assert.same({}, tick())
			assert.is_truthy(getProblem():find("free builder"))
			units[11].order = nil
			assert.same({ 11 }, tick()[1].unitIDs)
		end)

		it("does not fight over a builder that was ordered elsewhere", function()
			units[11].order = { id = MOVE, params = {} }
			destroy(41, KILLED)
			tick()
			units[12].order = { id = MOVE, params = {} }
			assert.same({}, tick(20))
			units[12].order = nil
			assert.equal(1, #tick())
		end)

		it("pauses after a builder gives up", function()
			units[11] = nil
			destroy(41, KILLED)
			tick()
			units[12].order = nil
			assert.same({}, tick(25))
			assert.is_truthy(getProblem():find("another try"))
			assert.equal(1, #tick(20))
			assert.equal(1, #events)
		end)

		it("waits for armed enemies in sight to leave, and for a free place", function()
			destroy(41, KILLED)
			addUnit(21, TANK, 1200, 1000, ENEMY_TEAM)
			assert.same({}, tick())
			assert.is_truthy(getProblem():find("enemies"))
			units[21] = nil
			remembered = { { unitID = 22, defID = TANK, x = 1300, z = 1000, frame = 0 } }
			assert.same({}, tick())
			assert.is_truthy(getProblem():find("enemies"))
			remembered[1].x, isBlocked = 1400, true
			assert.same({}, tick())
			assert.is_truthy(getProblem():find("free"))
			isBlocked = false
			assert.equal(1, #tick())
		end)

		it("finishes what somebody else began there", function()
			destroy(41, KILLED)
			addUnit(43, MEX, 1000, 1000)
			units[43].unfinished = true
			isBlocked = true
			assert.equal(1, #tick())
		end)

		it("gives up a building that was removed on purpose, and ends with the last", function()
			destroy(41, RECLAIMED)
			assert.same({}, tick())
			assert.same({ buildings = 1, missing = {} }, getState())
			destroy(42, RECLAIMED)
			assert.same({ "standing_order_ended:rebuild" }, eventNames())
		end)

		it("goes on with the upgrade of a building", function()
			addUnit(51, MOHO, 1000, 1000)
			destroy(41, KILLED_BY_LUA)
			tick()
			destroy(51, KILLED)
			assert.same({}, tick())
			assert.equal("armmoho", getState().missing[1].name)
			assert.is_truthy(getProblem():find("can build it"))
		end)

		it("adds buildings to those it has", function()
			addUnit(43, MEX, 2000, 2000)
			destroy(41, KILLED)
			local crew = set({ group = "crew", rebuild = { unit_ids = { 42, 43 } } })
			assert.equal(3, crew.standing_orders.rebuild.buildings)
			crew = set({ group = "crew", cancel = { "rebuild" }, rebuild = { unit_ids = { 43 } } })
			assert.equal(1, crew.standing_orders.rebuild.buildings)
		end)
	end)

	describe("claim metal", function()
		local function claim(params)
			return groups:set({
				group = "crew",
				add = { 11, 12 },
				claim_metal = table.merge({ name = "armmex", x = 1000, z = 1000, radius = 800 }, params or {}),
			})
		end

		before_each(function()
			addUnit(11, BUILDER, 900, 1000)
			addUnit(12, BUILDER, 1100, 1000)
			for i, x in ipairs({ 800, 1000, 1200, 3000 }) do
				spots.metal[i] = { x = x, z = 1000 }
			end
		end)

		it("sends each free builder to the nearest spot that nobody has or goes to", function()
			addUnit(41, MEX, 1000, 1000)
			addUnit(21, MOHO, 1200, 1000, ENEMY_TEAM)
			claim()
			local orders = tick()
			assert.equal(1, #orders)
			assert.same({ 11 }, orders[1].unitIDs)
			assert.equal(-MEX, orders[1].commandID)
			assert.near(800, orders[1].params[1], 1e-3)
			units[21] = nil
			assert.same({ 12 }, tick()[1].unitIDs)
			assert.is_true(groups:isStandingBy(11))
		end)

		it("lets builders count as idle once no spot is left", function()
			spots.metal = {}
			claim()
			tick()
			assert.is_false(groups:isStandingBy(11))
			spots.metal = { { x = 1000, z = 1000 } }
			assert.equal(1, #tick())
		end)

		it("keeps away for a minute from where a builder was lost, and from armed enemies", function()
			spots.metal = { { x = 1000, z = 1000 } }
			claim()
			assert.same({ 11 }, tick()[1].unitIDs)
			units[11] = nil
			assert.same({}, tick(50))
			addUnit(21, TANK, 1000, 1200, ENEMY_TEAM)
			assert.same({}, tick(30))
			units[21] = nil
			assert.same({ 12 }, tick()[1].unitIDs)
		end)

		it("leaves missing buildings to be rebuilt first", function()
			units[12] = nil
			addUnit(41, MEX, 2000, 2000)
			claim({})
			set({ group = "crew", rebuild = { unit_ids = { 41 } } })
			groups:onDestroyed(41, KILLED)
			units[41] = nil
			local orders = tick()
			assert.equal(1, #orders)
			assert.same({ 2000, 0, 2000, 0 }, orders[1].params)
		end)

		it("refuses what is no extractor, and maps without spots", function()
			assert.is_nil(claim({ name = "armstump" }))
			spots.isMetalMap = true
			assert.is_nil(claim())
		end)
	end)

	describe("defend", function()
		before_each(function()
			addUnit(11, TANK, 200, 200)
			addUnit(12, TANK, 1000, 1000)
			set({ group = "guard", add = { 11, 12 }, defend = { x = 1000, z = 1000, radius = 900 } })
			tick()
			arrive()
		end)

		it("waits at its post, meets intruders, and returns", function()
			assert.same({}, tick(20))
			assert.is_true(groups:isStandingBy(11))
			addUnit(21, TANK, 1500, 1000, ENEMY_TEAM)
			addUnit(22, TANK, 3000, 3000, ENEMY_TEAM)
			local orders = tick()
			assert.equal(1, #orders)
			assert.same({ 11, 12 }, orders[1].unitIDs)
			assert.equal(FIGHT, orders[1].commandID)
			assert.same({ 1500, 0, 1000 }, orders[1].params)
			assert.same({}, tick(5))
			units[21].x = 1000
			assert.near(1000, tick()[1].params[1], 1e-3)
			assert.same({ "standing_order_fired:defend" }, eventNames())
			arrive()
			units[21] = nil
			orders = tick(6)
			assert.equal(1, #orders)
			assert.same({ 1000, 0, 1000 }, orders[1].params)
		end)

		it("leaves alone a unit that got a direct order", function()
			groups:onDirectOrder({ 11 })
			addUnit(21, TANK, 1500, 1000, ENEMY_TEAM)
			assert.same({ 12 }, tick()[1].unitIDs)
		end)

		it("does not go together with gathering for an attack", function()
			local attack = { count = 2, x = 100, z = 100, target_x = 200, target_z = 200 }
			assert.is_nil(groups:set({ group = "guard", attack_when_gathered = attack }))
			set({ group = "guard", attack_when_gathered = attack, cancel = { "defend" } })
			assert.is_nil(groups:list({}).groups[1].standing_orders.defend)
		end)
	end)
end)
