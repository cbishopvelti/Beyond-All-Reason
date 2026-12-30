-- Facts about teams that both LuaUI and LuaRules need.

local MCP_AI = "MCPAI" -- the name in luaai.lua

local Teams = {}

---@param teamID TeamID
---@return boolean
function Teams.IsMcpTeam(teamID)
	return Spring.GetTeamLuaAI(teamID) == MCP_AI
end

---Whether every other player only watches. The bridge would be a cheat in a match between people.
---@param playerID PlayerID
---@return boolean
function Teams.IsOnlyHuman(playerID)
	for _, otherID in ipairs(Spring.GetPlayerList()) do
		local _, _, isSpectator = Spring.GetPlayerInfo(otherID, false)
		if otherID ~= playerID and not isSpectator then
			return false
		end
	end
	return true
end

---Whether clients on the player's computer may see and command this team.
---@param playerID PlayerID
---@param teamID TeamID
---@return boolean
function Teams.MayPlay(playerID, teamID)
	if not Teams.IsOnlyHuman(playerID) then
		return false
	elseif Teams.IsMcpTeam(teamID) then
		return select(2, Spring.GetTeamInfo(teamID, false)) == playerID -- the player who runs the AI
	end
	local _, _, isSpectator, playerTeamID = Spring.GetPlayerInfo(playerID, false)
	return not isSpectator and playerTeamID == teamID
end

---@param teamID TeamID
---@return string?
function Teams.GetName(teamID)
	local _, leaderID, _, hasAI = Spring.GetTeamInfo(teamID, false)
	local luaAI = Spring.GetTeamLuaAI(teamID)
	if hasAI or (luaAI ~= nil and luaAI ~= "") then
		return Spring.GetGameRulesParam("ainame_" .. teamID) or select(4, Spring.GetAIInfo(teamID)) or luaAI
	elseif leaderID and leaderID >= 0 then
		return (Spring.GetPlayerInfo(leaderID, false))
	end
end

---@param teamID TeamID
---@return string faction may be `random` before the start, and for a team whose start unit is hidden
function Teams.GetFaction(teamID)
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

return Teams
