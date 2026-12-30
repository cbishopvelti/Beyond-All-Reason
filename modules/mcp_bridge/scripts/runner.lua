-- The scripts that a client runs, each for one of its groups. Runs in the gadget's unsynced half, as the client's team.

local Orders = require("modules/mcp_bridge/orders")
local Queries = require("modules/mcp_bridge/queries")
local Sandbox = require("modules/mcp_bridge/scripts/sandbox")
local Troops = require("modules/mcp_bridge/standing_orders/troops")

local GAME_SPEED = Game.gameSpeed
local MAX_SCRIPTS = 10
local MAX_MILLISECONDS = 1 -- for each script in a frame, checked after each call to the game
local MAX_ORDERS_PER_SECOND = 20
local MAX_MESSAGES = 20 -- for each script, so that a loop cannot fill the LLM's context
local QUERIES =
	{ "get_summary", "get_unit", "get_unit_type", "get_path", "list_units", "list_features", "find_build_position" }

---@class McpScript
---@field group string
---@field sandbox McpSandbox
---@field startedFrame integer
---@field wakeFrame number
---@field awaited string? the event it waits for
---@field news table? that event
---@field orders integer in this second
---@field orderSecond integer
---@field messages integer
---@field milliseconds number in total
---@field slowest number milliseconds in one frame

---@class McpScripts
---@field private teamID TeamID
---@field private groups McpGroups
---@field private record fun(event: table)
---@field private byGroup table<string, McpScript>
local Scripts = {}
Scripts.__index = Scripts

---@param teamID TeamID
---@param groups McpGroups
---@param record fun(event: table)
---@return McpScripts
function Scripts.new(teamID, groups, record)
	return setmetatable({ teamID = teamID, groups = groups, record = record, byGroup = {} }, Scripts)
end

local function getMilliseconds(since)
	return Spring.DiffTimers(Spring.GetTimer(), since, true)
end

---@private
---@param script McpScript
---@return table<string, function>
function Scripts:getFunctions(script)
	local groups, teamID = self.groups, self.teamID
	local functions = {}
	for _, name in ipairs(QUERIES) do
		functions[name] = function(params)
			return Queries[name](teamID, params or {})
		end
	end

	functions.my_units = function()
		return groups:getScripted(script.group)
	end

	functions.enemies_near = function(x, z, radius)
		local enemies = {}
		for _, unitID in ipairs(Troops.GetEnemies(teamID, x, z, radius)) do
			local unitX, _, unitZ = Spring.GetUnitPosition(unitID)
			local unitDefID = Spring.GetUnitDefID(unitID)
			local unitType = unitDefID and Troops.GetDefType(unitDefID)
			enemies[#enemies + 1] = {
				unit_id = unitID,
				name = unitType and unitType.name,
				range = unitType and unitType.range,
				x = unitX,
				z = unitZ,
			}
		end
		return enemies
	end

	-- What the script orders is no direct order, and reaches only the units it may command.
	local commandable = {
		getOrderable = function()
			return nil, "a script commands my_units(), by unit_ids"
		end,
		onDirectOrder = function() end,
	}
	functions.give_orders = function(orders)
		local isMine = table.toSet(groups:getScripted(script.group))
		for _, order in ipairs(orders) do
			order.unit_ids = table.filterArray(order.unit_ids or {}, function(unitID)
				return isMine[unitID] ~= nil
			end)
		end
		script.orders = script.orders + 1
		return Orders.give_orders(teamID, { orders = orders }, commandable)
	end

	functions.tell = function(text)
		script.messages = script.messages + 1
		if script.messages <= MAX_MESSAGES then
			self.record({ event = "script_message", group = script.group, text = tostring(text):sub(1, 200) })
		end
	end
	return functions
end

---@param params table
---@return table? result
---@return string? err
function Scripts:run(params)
	local group = params.group
	local isGroup, err = self.groups:canScript(group)
	if not isGroup then
		return nil, err
	elseif not self.byGroup[group] and table.count(self.byGroup) >= MAX_SCRIPTS then
		return nil, "You run " .. MAX_SCRIPTS .. " scripts already; stop one"
	end
	local frame = Spring.GetGameFrame()
	local script = {
		group = group,
		startedFrame = frame,
		wakeFrame = frame,
		orders = 0,
		orderSecond = 0,
		messages = 0,
		milliseconds = 0,
		slowest = 0,
	}
	local sandbox, syntaxErr = Sandbox.new(
		params.code,
		self:getFunctions(script),
		{ args = params.args or {} },
		function()
			return script.orders >= MAX_ORDERS_PER_SECOND or getMilliseconds(script.sliceStart) > MAX_MILLISECONDS
		end
	)
	if not sandbox then
		return nil, syntaxErr
	end
	script.sandbox = sandbox
	self.byGroup[group] = script
	self.groups:setScripted(group, true)
	-- its first steps, so that most mistakes show in the answer to the call that made them
	local state, reason = self:step(script, frame)
	if state == "failed" then
		return nil, reason
	end
	return { group = group, state = state == "ended" and "ended" or "running" }
end

---@param params table
---@return table? result
---@return string? err
function Scripts:stop(params)
	if not self.byGroup[params.group] then
		return nil, "No script runs for " .. tostring(params.group)
	end
	self:remove(params.group)
	return { group = params.group, state = "stopped" }
end

---@private
function Scripts:remove(group)
	self.byGroup[group] = nil
	self.groups:setScripted(group, false)
end

---@return table
function Scripts:list()
	local rows = {}
	for i, group in ipairs(table.sortedKeys(self.byGroup)) do
		local script = self.byGroup[group]
		local frames = math.max(1, (Spring.GetGameFrame()) - script.startedFrame)
		rows[i] = {
			group = group,
			seconds = math.floor(frames / GAME_SPEED),
			mean_ms = math.floor(script.milliseconds / frames * 10000) / 10000,
			slowest_ms = math.floor(script.slowest * 100) / 100,
		}
	end
	return { scripts = rows }
end

---@private
---@param script McpScript
---@param frame integer
---@return "paused"|"ended"|"failed" state
---@return any err
function Scripts:step(script, frame)
	local second = math.floor(frame / GAME_SPEED)
	if script.orderSecond ~= second then
		script.orderSecond, script.orders = second, 0
	end
	local news = script.news
	script.news, script.awaited = nil, nil
	script.sliceStart = Spring.GetTimer()
	local state, result, event = script.sandbox:resume(news)
	local spent = getMilliseconds(script.sliceStart)
	script.milliseconds, script.slowest = script.milliseconds + spent, math.max(script.slowest, spent)
	if state == "paused" then
		script.awaited = event
		script.wakeFrame = frame + math.max(1, (result or 0) * GAME_SPEED)
		if script.orders >= MAX_ORDERS_PER_SECOND then
			script.wakeFrame = math.max(script.wakeFrame, (second + 1) * GAME_SPEED)
		end
	else
		self:remove(script.group)
	end
	return state, result
end

---To be called once a frame.
---@param frame integer
function Scripts:tick(frame)
	for _, group in ipairs(table.sortedKeys(self.byGroup)) do
		local script = self.byGroup[group]
		if frame >= script.wakeFrame then
			local state, err = self:step(script, frame)
			if state == "failed" then
				self.record({ event = "script_failed", group = group, error = err })
			elseif state == "ended" then
				self.record({ event = "script_ended", group = group })
			end
		end
	end
end

---Wakes the scripts that wait for this.
---@param event table
function Scripts:onEvent(event)
	for _, script in pairs(self.byGroup) do
		if script.awaited == event.event and not script.news then
			script.news, script.wakeFrame = event, 0
		end
	end
end

return Scripts
