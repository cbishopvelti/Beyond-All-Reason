local widget = widget ---@type Widget

function widget:GetInfo()
	return {
		name = "MCP Bridge",
		desc = "Lets an MCP server on this computer play your team, in games without other players",
		author = "Chris",
		date = "December 2026",
		license = "GNU GPL, v2 or later",
		layer = 0,
		enabled = false,
	}
end

local Connection = require("modules/mcp_bridge/connection")
local Orders = require("modules/mcp_bridge/orders")
local Queries = require("modules/mcp_bridge/queries")
local UnitIdleStates = require("modules/unit_idle_states")
local UnitKinds = require("modules/mcp_bridge/unit_kinds")
local Updates = require("modules/mcp_bridge/updates")

local PROTOCOL = 1
local DEFAULT_PORT = 51235
local GAME_SPEED = Game.gameSpeed

local connection ---@type McpConnection
local updates ---@type McpUpdates
local welcomed = false
local refusalTimer = 0
local gameOverSent = false

local workerDefIDs = {} ---@type UnitDefID[] builders and factories
local wasIdle = {} ---@type table<UnitID, boolean>
local unitNames = {} ---@type table<UnitDefID, string>
for unitDefID, unitDef in pairs(UnitDefs) do
	unitNames[unitDefID] = unitDef.name
	if UnitKinds.NeedsOrders(unitDefID) then
		workerDefIDs[#workerDefIDs + 1] = unitDefID
	end
end

---@return string? reason why this game may not be played over the bridge
local function getRefusal()
	if Spring.IsReplay() then
		return "this is a replay"
	end
	if Spring.GetSpectatingState() then
		return "you are spectating"
	end
	local localPlayerID = Spring.GetLocalPlayerID()
	for _, playerID in ipairs(Spring.GetPlayerList()) do
		local _, _, isSpectator = Spring.GetPlayerInfo(playerID, false)
		if playerID ~= localPlayerID and not isSpectator then
			return "another player is in this game"
		end
	end
end

local function send(message)
	connection:send(Json.encode(message))
end

local methods = {}
for _, source in ipairs({ Queries, Orders }) do
	for name, method in pairs(source) do
		methods[name] = method
	end
end

function methods.set_updates(params)
	return updates:configure(params)
end

local function handleRequest(request)
	local method = methods[request.method]
	local response = { type = "response", id = request.id, ok = false }
	if not method then
		response.error = "Unknown method: " .. tostring(request.method)
	else
		local ran, result, err = pcall(method, request.params or {})
		if not ran then
			Spring.Log(widget:GetInfo().name, LOG.ERROR, request.method .. ": " .. tostring(result))
			response.error = "The game failed to run " .. request.method .. "; see its infolog.txt"
		elseif result == nil then
			response.error = err or "No result"
		else
			response.ok = true
			response.result = result
		end
	end
	send(response)
end

local function onLine(line)
	local decoded, message = pcall(Json.decode, line)
	if not decoded or type(message) ~= "table" then
		Spring.Log(widget:GetInfo().name, LOG.WARNING, "Closing the connection: the server sent something unreadable")
		connection:close()
	elseif message.type == "welcome" then
		welcomed = true
		wasIdle = {}
		updates:restart(Spring.GetGameFrame())
		Spring.Echo("[MCP Bridge] connected")
	elseif message.type == "rejected" then
		Spring.Echo("[MCP Bridge] rejected: " .. tostring(message.reason))
		connection:close()
	elseif message.type == "request" and welcomed then
		handleRequest(message)
	end
end

local function onOpen()
	send({
		type = "hello",
		protocol = PROTOCOL,
		game = Game.gameName,
		map = Game.mapName,
		team_id = Spring.GetLocalTeamID(),
		player = Spring.GetPlayerInfo(Spring.GetLocalPlayerID(), false),
	})
end

local function onClose()
	if welcomed then
		Spring.Echo("[MCP Bridge] disconnected")
	end
	welcomed = false
end

local function isIdle(unitID)
	local unitDefID = Spring.GetUnitDefID(unitID)
	return unitDefID ~= nil and not Spring.GetUnitIsDead(unitID) and UnitIdleStates.IsIdle(unitID, unitDefID)
end

---@param name string
---@param unitID UnitID
---@param unitDefID UnitDefID
local function recordUnit(name, unitID, unitDefID)
	if not welcomed then
		return
	end
	local x, _, z = Spring.GetUnitPosition(unitID)
	if x then
		updates:record({
			event = name,
			unit_id = unitID,
			name = unitNames[unitDefID],
			x = math.floor(x),
			z = math.floor(z),
		}, Spring.GetGameFrame())
	end
end

local function sendGameOver(won)
	if welcomed and not gameOverSent then
		gameOverSent = true
		local frame = Spring.GetGameFrame()
		updates:record({ event = "game_over", won = won }, frame)
		updates:send("event", frame)
	end
end

-- The engine leaves out many idle units, such as finished factories and new builders.
local function recordNewlyIdle()
	local idle = {}
	for _, unitID in ipairs(Spring.GetTeamUnitsByDefs(Spring.GetLocalTeamID(), workerDefIDs)) do
		if isIdle(unitID) then
			idle[unitID] = true
			if not wasIdle[unitID] then
				recordUnit("unit_idle", unitID, Spring.GetUnitDefID(unitID) --[[@as UnitDefID]])
			end
		end
	end
	wasIdle = idle
end

function widget:Initialize()
	local refusal = getRefusal()
	if refusal then
		Spring.Echo("[MCP Bridge] not available: " .. refusal)
		widgetHandler:RemoveWidget()
		return
	end
	updates = Updates.new({
		getSummary = function()
			return Queries.get_summary({})
		end,
		isIdle = isIdle,
		send = send,
	})
	connection = Connection.new(Spring.GetConfigInt("MCPBridgePort", DEFAULT_PORT), {
		onOpen = onOpen,
		onLine = onLine,
		onClose = onClose,
	})
end

function widget:Shutdown()
	if connection then
		connection:close()
	end
end

function widget:Update(deltaTime)
	refusalTimer = refusalTimer + deltaTime
	if refusalTimer >= 1 then
		refusalTimer = 0
		local refusal = getRefusal()
		if refusal then
			Spring.Echo("[MCP Bridge] stopped: " .. refusal)
			widgetHandler:RemoveWidget()
			return
		end
	end
	connection:update(deltaTime)
end

function widget:GameFrame(frame)
	if not welcomed or frame % GAME_SPEED ~= 0 then
		return
	end
	local teamID = Spring.GetLocalTeamID()
	for _, resource in ipairs({ "metal", "energy" }) do
		local current, storage = Spring.GetTeamResources(teamID, resource)
		if current and storage then
			updates:checkResource(resource, current, storage, frame)
		end
	end
	recordNewlyIdle()
	updates:tick(frame)
end

function widget:GameStart()
	if welcomed then
		updates:record({ event = "game_start" }, Spring.GetGameFrame())
	end
end

function widget:GameOver(winningAllyTeams)
	sendGameOver(table.contains(winningAllyTeams, Spring.GetLocalAllyTeamID()))
end

function widget:TeamDied(teamID)
	if teamID == Spring.GetLocalTeamID() then
		sendGameOver(false)
	end
end

function widget:UnitFinished(unitID, unitDefID, unitTeam)
	if unitTeam == Spring.GetLocalTeamID() then
		recordUnit("unit_finished", unitID, unitDefID)
	end
end

function widget:UnitDestroyed(unitID, unitDefID, unitTeam)
	if unitTeam == Spring.GetLocalTeamID() then
		recordUnit("unit_destroyed", unitID, unitDefID)
	elseif not Spring.AreTeamsAllied(unitTeam, Spring.GetLocalTeamID()) then
		recordUnit("enemy_destroyed", unitID, unitDefID)
	end
end

function widget:UnitDamaged(unitID, unitDefID, unitTeam)
	if unitTeam == Spring.GetLocalTeamID() then
		recordUnit("under_attack", unitID, unitDefID)
	end
end

function widget:UnitEnteredLos(unitID, unitTeam)
	if not Spring.AreTeamsAllied(unitTeam, Spring.GetLocalTeamID()) then
		local unitDefID = Spring.GetUnitDefID(unitID)
		if unitDefID then
			recordUnit("enemy_spotted", unitID, unitDefID)
		end
	end
end
