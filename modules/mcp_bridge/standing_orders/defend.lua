local Troops = require("modules/mcp_bridge/standing_orders/troops")

local GAME_SPEED = Game.gameSpeed
local MAX_RADIUS = 5000 -- elmos
local REDIRECT_FRAMES = 3 * GAME_SPEED
local REDIRECT_DISTANCE = 300 -- elmos
local ALL_CLEAR_FRAMES = 5 * GAME_SPEED
local UNKNOWN_UNIT = "unknown"

local Defend = {} ---@type McpStandingOrder

function Defend.read(params)
	local x, z = Troops.ReadPoint(params)
	if not x then
		return nil, z --[[@as string]]
	end
	local radius = params.radius
	if type(radius) ~= "number" or radius <= 0 or radius > MAX_RADIUS then
		return nil, "radius must be a number up to " .. MAX_RADIUS
	end
	return { x = x, z = z, radius = radius }
end

function Defend.start(troops)
	for _, member in ipairs(troops.members) do
		member.isReleased = false
		if not member.retreat then
			member.sentFrame = nil
		end
	end
end

---@param troops McpTroops
---@return McpGroupMember[]
local function getDefenders(troops)
	return table.filterArray(troops.members, function(member)
		return not member.isReleased and not member.retreat and Troops.GetType(member.unitID).isMobile
	end)
end

---@param troops McpTroops
---@param order table
---@return UnitID? enemyID the one nearest to the middle of the area
local function findIntruder(troops, order)
	local nearest, nearestDistance
	for _, unitID in ipairs(Troops.GetEnemies(troops.teamID, order.x, order.z, order.radius)) do
		local distance = Troops.GetDistance(unitID, order.x, order.z)
		if not nearest or distance < nearestDistance then
			nearest, nearestDistance = unitID, distance
		end
	end
	return nearest
end

function Defend.tick(troops, order)
	local defenders = getDefenders(troops)
	local intruderID = findIntruder(troops, order)
	if not intruderID then
		if order.alarm then
			if troops.frame - order.alarm.seenFrame < ALL_CLEAR_FRAMES then
				return
			end
			order.alarm = nil
			for _, member in ipairs(defenders) do
				member.sentFrame = nil
			end
		end
		local radius = Troops.GetCrowdRadius(#defenders)
		local called = table.filterArray(defenders, function(member)
			return Troops.NeedsSending(troops, member, radius, order.x, order.z)
		end)
		Troops.Send(troops, called, CMD.FIGHT, order.x, order.z)
		return
	end

	local x, _, z = Spring.GetUnitPosition(intruderID)
	local alarm = order.alarm
	if not alarm then
		local unitDefID = Spring.GetUnitDefID(intruderID)
		troops.report("defend", unitDefID and Troops.GetDefType(unitDefID).name or UNKNOWN_UNIT, x, z)
		alarm = { x = x, z = z, beganFrame = troops.frame }
		order.alarm = alarm
	elseif math.distance2dSquared(x, z, alarm.x, alarm.z) > REDIRECT_DISTANCE * REDIRECT_DISTANCE then
		alarm.x, alarm.z, alarm.beganFrame = x, z, troops.frame
	end
	alarm.seenFrame = troops.frame
	local called = table.filterArray(defenders, function(member)
		local sentFrame = member.sentFrame or 0
		if sentFrame < alarm.beganFrame then
			return true
		end
		return troops.frame - sentFrame >= REDIRECT_FRAMES and troops.isIdle(member.unitID)
	end)
	Troops.Send(troops, called, CMD.FIGHT, x, z)
end

function Defend.stop() end

function Defend.isStandingBy(member)
	return not member.isReleased
end

function Defend.describe(troops, order)
	return {
		x = order.x,
		z = order.z,
		radius = order.radius,
		defenders = #getDefenders(troops),
		fighting = order.alarm ~= nil,
	}
end

return Defend
