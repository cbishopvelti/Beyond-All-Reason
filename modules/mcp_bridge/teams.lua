-- Facts about teams that both LuaUI and LuaRules need.

local MCP_AI = "MCPAI" -- the name in luaai.lua
-- The lobby lists MCPAI only with its "Simplified AI list" setting off. This one it always lists, as "Inactive AI".
local INACTIVE_AI = "NullAI"
local UNKNOWN_TO_SYNCED = "SYNCED_NOSHORTNAME" -- what the engine tells synced code instead of the name

local Teams = {}

---Whether the team is meant for a client and nothing else. An Inactive AI may well be left without one.
---@param teamID TeamID
---@return boolean
function Teams.IsForMcp(teamID)
	return Spring.GetTeamLuaAI(teamID) == MCP_AI
end

---Whether the team waits for a client. Synced code cannot tell engine AIs apart, so there any of them passes.
---@param teamID TeamID
---@return boolean
function Teams.IsMcpTeam(teamID)
	if Spring.GetTeamLuaAI(teamID) == MCP_AI then
		return true
	end
	local _, _, _, shortName = Spring.GetAIInfo(teamID)
	return shortName == INACTIVE_AI or shortName == UNKNOWN_TO_SYNCED
end

---The client that the player chose for the team with the lobby add-on. For unsynced code.
---@param teamID TeamID
---@return string?
function Teams.GetChosenClientKey(teamID)
	local options = select(6, Spring.GetAIInfo(teamID))
	return type(options) == "table" and options.mcp_client or nil
end

---The instructions that the player wrote for this AI alone. For unsynced code.
---@param teamID TeamID
---@return string? encoded
function Teams.GetInstructions(teamID)
	local options = select(6, Spring.GetAIInfo(teamID))
	return type(options) == "table" and options.mcp_instructions or nil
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
