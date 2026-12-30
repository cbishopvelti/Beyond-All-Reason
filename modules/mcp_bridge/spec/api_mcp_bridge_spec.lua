local SpecEnv = VFS.Include("spec/support/spec_env.lua")

local MY_TEAM, ENEMY_TEAM = 0, 1
local BUILDER, TANK = 1, 2

describe("MCP Bridge widget", function()
	local widget ---@type table<string, any>
	local line ---@type McpConnectionCallbacks the connection's callbacks, called as the server would
	local sent ---@type table[]
	local removed ---@type boolean
	local players ---@type table<integer, { spectator: boolean }>
	local idle ---@type table<integer, boolean>
	local queries ---@type table<string, fun(params: table): table?, string?>

	local function start()
		widget, sent, removed = {}, {}, false
		local env = SpecEnv.new({
			widget = widget,
			widgetHandler = {
				RemoveWidget = function()
					removed = true
				end,
			},
			Game = { gameSpeed = 30, gameName = "BAR", mapName = "Map" },
			UnitDefs = {
				[BUILDER] = { name = "armck" },
				[TANK] = { name = "armstump" },
			},
			includes = {
				["modules/mcp_bridge/queries.lua"] = queries,
				["modules/mcp_bridge/orders.lua"] = {},
				["modules/mcp_bridge/unit_kinds.lua"] = {
					NeedsOrders = function(unitDefID)
						return unitDefID == BUILDER
					end,
				},
				["modules/unit_idle_states.lua"] = {
					IsIdle = function(unitID)
						return idle[unitID] == true
					end,
				},
				["modules/mcp_bridge/connection.lua"] = {
					new = function(_, callbacks)
						line = callbacks
						return {
							update = function() end,
							close = function() end,
							send = function(_, text)
								sent[#sent + 1] = Json.decode(text)
							end,
						}
					end,
				},
			},
			Spring = {
				Log = function() end,
				IsReplay = function()
					return false
				end,
				GetSpectatingState = function()
					return false
				end,
				GetLocalPlayerID = function()
					return 0
				end,
				GetLocalTeamID = function()
					return MY_TEAM
				end,
				GetLocalAllyTeamID = function()
					return 0
				end,
				GetPlayerList = function()
					local list = {}
					for playerID in pairs(players) do
						list[#list + 1] = playerID
					end
					return list
				end,
				GetPlayerInfo = function(playerID)
					return "Name", true, players[playerID].spectator
				end,
				GetConfigInt = function(_, default)
					return default
				end,
				GetGameFrame = function()
					return 300
				end,
				GetTeamResources = function()
					return 500, 1000
				end,
				GetTeamUnitsByDefs = function()
					return { 11 }
				end,
				GetUnitDefID = function()
					return BUILDER
				end,
				GetUnitIsDead = function()
					return false
				end,
				GetUnitPosition = function()
					return 10.6, 0, 20.2
				end,
				AreTeamsAllied = function(a, b)
					return a == b
				end,
			},
		})
		SpecEnv.include(env, "modules/mcp_bridge/widgets/api_mcp_bridge.lua")
		widget:Initialize()
	end

	local function connect()
		line.onOpen()
		line.onLine('{"type":"welcome","protocol":1}')
		sent = {}
	end

	before_each(function()
		players = { [0] = { spectator = false } }
		idle = {}
		queries = {
			get_summary = function()
				return { marker = true }
			end,
			explode = function()
				error("boom")
			end,
			fail = function()
				return nil, "Not visible"
			end,
		}
	end)

	it("runs with spectators, and stops once another player joins", function()
		players[1] = { spectator = true }
		start()
		assert.is_false(removed)
		players[1] = { spectator = false }
		widget:Update(1.5)
		assert.is_true(removed)
	end)

	it("does not start in a game with another player", function()
		players[1] = { spectator = false }
		start()
		assert.is_true(removed)
	end)

	it("introduces itself first, and answers nothing before it is welcome", function()
		start()
		line.onOpen()
		line.onLine('{"type":"request","id":1,"method":"get_summary"}')
		assert.equal(1, #sent)
		assert.equal("hello", sent[1].type)
	end)

	it("answers each request with its result or a reason", function()
		start()
		connect()
		for id, method in ipairs({ "get_summary", "fail", "explode", "missing" }) do
			line.onLine(string.format('{"type":"request","id":%d,"method":"%s","params":{}}', id, method))
		end
		assert.same({ type = "response", id = 1, ok = true, result = { marker = true } }, sent[1])
		assert.same({ type = "response", id = 2, ok = false, error = "Not visible" }, sent[2])
		for i = 3, 4 do
			assert.equal(i, sent[i].id)
			assert.is_false(sent[i].ok)
			assert.is_string(sent[i].error)
		end
	end)

	it("reports a builder that runs out of orders once", function()
		start()
		connect()
		idle[11] = true
		for second = 1, 60 do
			widget:GameFrame(300 + second * 30)
		end
		local reported = 0
		for _, message in ipairs(sent) do
			for _, event in ipairs(message.events) do
				assert.equal("unit_idle", event.event)
				assert.same({ 11, "armck", 10, 20 }, { event.unit_id, event.name, event.x, event.z })
				reported = reported + 1
			end
		end
		assert.equal(1, reported)
	end)

	it("tells the end of the game once, at once", function()
		start()
		connect()
		widget:TeamDied(ENEMY_TEAM)
		assert.equal(0, #sent)
		widget:TeamDied(MY_TEAM)
		widget:GameOver({ 1 })
		assert.equal(1, #sent)
		assert.is_false(sent[1].events[1].won)
	end)
end)
