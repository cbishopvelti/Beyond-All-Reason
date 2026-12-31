-- The scripts that a client runs, each for one of its groups. Runs in the gadget's unsynced half, as the client's team.

local Orders = require("modules/mcp_bridge/orders")
local Queries = require("modules/mcp_bridge/queries")
local Sandbox = require("modules/mcp_bridge/scripts/sandbox")
local Troops = require("modules/mcp_bridge/standing_orders/troops")

local GAME_SPEED = Game.gameSpeed
local MAX_SCRIPTS = 20
-- One script pauses after this many milliseconds, at its next call to the game.
local MAX_SLICE = 1
local MAX_ORDERS_PER_SECOND = 100
-- What a loop tells must not fill the LLM's context.
local MAX_MESSAGES, MESSAGES_FRAMES = 5, 60 * GAME_SPEED
local MAX_MESSAGE_LENGTH = 200

local QUERIES = {
	"get_summary",
	"get_unit",
	"get_unit_type",
	"get_path",
	"list_units",
	"list_features",
	"find_build_position",
}
local EVENTS = {
	unit_finished = true,
	unit_destroyed = true,
	under_attack = true,
	enemy_spotted = true,
	enemy_destroyed = true,
}

-- What a script orders is no direct order, which would take the units from it.
local NO_GROUPS = { onDirectOrder = function() end } --[[@as McpGroups]]

---@class McpScript
---@field group string
---@field sandbox McpSandbox
---@field startedFrame integer
---@field wakeFrame number
---@field awaited string? the event it waits for
---@field news table? that event
---@field orders integer in this second
---@field orderSecond integer
---@field messageFrames integer[] when it last told the client something
---@field sliceStart userdata an engine timer
---@field milliseconds number in total
---@field slowest number milliseconds in one frame
---@field problem string? why its last failed order failed

---@class McpScripts
---@field private teamID TeamID
---@field private groups McpGroups
---@field private record fun(event: table)
---@field private byGroup table<string, McpScript>
local Scripts = {}
Scripts.__index = Scripts

---@param teamID TeamID
---@param groups McpGroups
---@return McpScripts
function Scripts.new(teamID, groups)
	return setmetatable({ teamID = teamID, groups = groups, byGroup = {} }, Scripts)
end

---To be called before anything else.
---@param record fun(event: table)
function Scripts:connect(record)
	self.record = record
end

---@param since userdata
---@return number
local function getMilliseconds(since)
	return Spring.DiffTimers(Spring.GetTimer(), since, true)
end

---@param x any
---@param z any
---@param radius any
---@param teamID TeamID
---@return table[]? enemies
---@return string? err
local function findEnemies(x, z, radius, teamID)
	if type(x) ~= "number" or type(z) ~= "number" or type(radius) ~= "number" then
		return nil, "x, z and radius must be numbers"
	end
	local enemies = {}
	for _, unitID in ipairs(Troops.GetEnemies(teamID, x, z, radius)) do
		local unitDefID = Spring.GetUnitDefID(unitID)
		local unitType = unitDefID and Troops.GetDefType(unitDefID)
		local unitX, _, unitZ = Spring.GetUnitPosition(unitID)
		enemies[#enemies + 1] = {
			unit_id = unitID,
			name = unitType and unitType.name,
			range = unitType and unitType.range,
			is_building = unitType and not unitType.isMobile,
			x = unitX,
			z = unitZ,
			distance = Troops.GetDistance(unitID, x, z),
		}
	end
	table.sort(enemies, function(a, b)
		return a.distance < b.distance
	end)
	return enemies
end

---@private
---@param script McpScript
---@param orders any one order, or a list of them
---@return table[]? results
---@return string? err
function Scripts:giveOrders(script, orders)
	if type(orders) ~= "table" then
		return nil, "it takes an order or a list of orders"
	end
	local mine = self.groups:getScripted(script.group)
	local isMine = table.toSet(mine)
	local copies = {}
	for i, order in ipairs(orders.command and { orders } or orders) do
		if type(order) ~= "table" then
			return nil, "an order must be a table"
		elseif order.group ~= nil then
			return nil, "a script commands my_units(), by unit_ids, and no other group"
		elseif order.unit_ids ~= nil and type(order.unit_ids) ~= "table" then
			return nil, "unit_ids must be a list"
		end
		local copy = table.copy(order)
		copy.unit_ids = order.unit_ids
				and table.filterArray(order.unit_ids, function(unitID)
					return isMine[unitID] ~= nil
				end)
			or mine
		copies[i] = copy
	end
	script.orders = script.orders + #copies
	local answer, err = Orders.give_orders(self.teamID, { orders = copies }, NO_GROUPS)
	if not answer then
		return nil, err
	end
	for i, result in ipairs(answer.results) do
		self.groups:onScriptOrder(copies[i].unit_ids)
		-- without units left it only came too late
		if not result.ok and copies[i].unit_ids[1] then
			script.problem = result.error
		end
	end
	return answer.results
end

---@private
---@param script McpScript
---@param text any
---@return boolean isTold
function Scripts:tell(script, text)
	local frames = script.messageFrames
	local frame = Spring.GetGameFrame()
	if #frames >= MAX_MESSAGES then
		if frame - frames[1] < MESSAGES_FRAMES then
			return false
		end
		table.remove(frames, 1)
	end
	frames[#frames + 1] = frame
	self.record({
		event = "script_message",
		group = script.group,
		text = tostring(text):sub(1, MAX_MESSAGE_LENGTH),
	})
	return true
end

---@private
---@param script McpScript
---@return table<string, function>
function Scripts:getFunctions(script)
	local functions = {}
	for _, name in ipairs(QUERIES) do
		functions[name] = function(params)
			if params ~= nil and type(params) ~= "table" then
				return nil, "it takes one table, as in " .. name .. "({unit_id = 5})"
			end
			return Queries[name](self.teamID, params or {})
		end
	end
	functions.my_units = function()
		return self.groups:getScripted(script.group)
	end
	functions.enemies_near = function(x, z, radius)
		return findEnemies(x, z, radius, self.teamID)
	end
	functions.give_orders = function(orders)
		return self:giveOrders(script, orders)
	end
	functions.tell = function(text)
		return self:tell(script, text)
	end
	functions.time = function()
		return Spring.GetGameFrame() / GAME_SPEED
	end
	return functions
end

---Starts a script, in place of the one that the group had.
---@param params table
---@return table? result
---@return string? err
function Scripts:run(params)
	local group = params.group
	local isAble, err = self.groups:canScript(group)
	if not isAble then
		return nil, err
	elseif params.args ~= nil and type(params.args) ~= "table" then
		return nil, "args must be an object"
	elseif not self.byGroup[group] and table.count(self.byGroup) >= MAX_SCRIPTS then
		return nil, "You run " .. MAX_SCRIPTS .. " scripts already; stop one"
	end
	local frame = Spring.GetGameFrame()
	if frame <= 0 then
		return nil, "The game has not started"
	end
	local script = {
		group = group,
		startedFrame = frame,
		wakeFrame = frame,
		orders = 0,
		orderSecond = 0,
		messageFrames = {},
		milliseconds = 0,
		slowest = 0,
	}
	local function shouldPause()
		return script.orders >= MAX_ORDERS_PER_SECOND or getMilliseconds(script.sliceStart) > MAX_SLICE
	end
	local sandbox, syntaxErr =
		Sandbox.new(params.code, self:getFunctions(script), { args = params.args or {} }, EVENTS, shouldPause)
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
	return { group = group, state = state == "ended" and "ended" or "running", problem = script.problem }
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
---@param group string
function Scripts:remove(group)
	self.byGroup[group] = nil
	self.groups:setScripted(group, false)
end

---@return table
function Scripts:list()
	local rows = {}
	for i, group in ipairs(table.sortedKeys(self.byGroup)) do
		local script = self.byGroup[group]
		rows[i] = {
			group = group,
			units = #self.groups:getScripted(group),
			seconds = math.floor((Spring.GetGameFrame() - script.startedFrame) / GAME_SPEED),
			slowest_ms = math.ceil(script.slowest * 10) / 10,
			problem = script.problem,
		}
	end
	return { running = rows }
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
---@param milliseconds number that all scripts together may take; those left over go first in the next frame
function Scripts:tick(frame, milliseconds)
	local due = {}
	for _, script in pairs(self.byGroup) do
		if frame >= script.wakeFrame then
			due[#due + 1] = script
		end
	end
	table.sort(due, function(a, b)
		if a.wakeFrame ~= b.wakeFrame then
			return a.wakeFrame < b.wakeFrame
		end
		return a.group < b.group
	end)
	local start = Spring.GetTimer()
	for _, script in ipairs(due) do
		if not self.groups:isScripted(script.group) then -- the group is gone
			self:remove(script.group)
		else
			local state, err = self:step(script, frame)
			if state == "failed" then
				self.record({ event = "script_failed", group = script.group, error = err })
			elseif state == "ended" then
				self.record({ event = "script_ended", group = script.group, problem = script.problem })
			end
		end
		if getMilliseconds(start) > milliseconds then
			return
		end
	end
end

---Wakes the scripts that wait for this.
---@param event table
function Scripts:onEvent(event)
	for _, script in pairs(self.byGroup) do
		if script.awaited == event.event and not script.news then
			script.news = table.copy(event) -- the updates change theirs
			script.wakeFrame = 0
		end
	end
end

return Scripts
