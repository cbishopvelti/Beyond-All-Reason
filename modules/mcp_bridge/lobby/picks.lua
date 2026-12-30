-- Which client the player picked for which team, in the battle of the lobby's skirmish. One client has one team at most.

local MCP_AI = "MCPAI"
local ANY_NAME = "AI over MCP"

local Picks = {}

---@class McpHelper who plays the player's own team together with the player
---@field mode "anyone"|"nobody"|"client" `anyone` is for the first that asks
---@field clientKey string? for `client`
---@field name string? for `client`

---@class McpPick
---@field role "ai"|"helper"
---@field name string the player's name for the team
---@field team integer as the lobby numbers them, where allies share a number
---@field faction string?
---@field map string?
---@field players table[]

---@param lobby table
---@param aiName string
---@return string?
local function getKey(lobby, aiName)
	local status = lobby:GetUserBattleStatus(aiName)
	local options = status and status.aiOptions
	return type(options) == "table" and options.mcp_client or nil
end

---@param lobby table
---@return table<string, string> names of AIs by the key of their client
function Picks.GetAis(lobby)
	local names = {}
	for _, aiName in ipairs(lobby.battleAis) do
		local clientKey = getKey(lobby, aiName)
		if clientKey and not names[clientKey] then
			names[clientKey] = aiName
		end
	end
	return names
end

---"Clone AI" in the lobby copies the client too. The copies become teams for any client.
---@param lobby table
function Picks.ReleaseClones(lobby)
	local clones = {}
	local first = Picks.GetAis(lobby)
	for _, aiName in ipairs(lobby.battleAis) do
		local clientKey = getKey(lobby, aiName)
		if clientKey and first[clientKey] ~= aiName then
			clones[#clones + 1] = aiName
		end
	end
	for _, aiName in ipairs(clones) do
		local status = lobby:GetUserBattleStatus(aiName)
		lobby:RemoveAi(aiName)
		local isTaken = {}
		for _, other in ipairs(lobby.battleAis) do
			isTaken[other] = true
		end
		local number = 1
		while isTaken[("%s (%d)"):format(ANY_NAME, number)] do
			number = number + 1
		end
		lobby:AddAi(("%s (%d)"):format(ANY_NAME, number), MCP_AI, status.allyNumber, status.aiVersion, nil, {
			teamColor = status.teamColor,
			side = status.side,
			handicap = status.handicap,
		})
	end
end

---@param lobby table
---@param helper McpHelper
---@param clientKey string
---@return string? user the name in the lobby of the AI or player whose team the client has
---@return "ai"|"helper"|nil role
local function findUser(lobby, helper, clientKey)
	local aiName = Picks.GetAis(lobby)[clientKey]
	if aiName then
		return aiName, "ai"
	end
	local myName = lobby:GetMyUserName()
	local status = lobby:GetUserBattleStatus(myName)
	if helper.clientKey == clientKey and status and status.allyNumber and not status.isSpectator then
		return myName, "helper"
	end
end

---@param lobby table
---@param helper McpHelper
---@param clientKey string
---@param getFaction fun(side: integer?): string?
---@return McpPick? pick nil if the client has no team
function Picks.Get(lobby, helper, clientKey, getFaction)
	local battle = lobby:GetBattle(lobby:GetMyBattleID())
	if not battle then
		return nil
	end
	local user, role = findUser(lobby, helper, clientKey)
	if not user then
		return nil
	end
	local players, pick = {}, nil
	local function add(name, isAi)
		local status = lobby:GetUserBattleStatus(name)
		if status and status.allyNumber and not status.isSpectator then
			local player =
				{ name = name, team = status.allyNumber + 1, faction = getFaction(status.side), is_ai = isAi }
			players[#players + 1] = player
			if name == user then
				pick = { role = role, name = name, team = player.team, faction = player.faction, map = battle.mapName }
			end
		end
	end
	add(lobby:GetMyUserName(), false)
	for _, aiName in ipairs(lobby.battleAis) do
		add(aiName, true)
	end
	if pick then
		pick.players = players
	end
	return pick
end

---@param pick McpPick?
---@return string text for the client
function Picks.Explain(pick)
	if not pick then
		return "The match has not started, and the player has not picked you for a team in the lobby yet."
	end
	local task = pick.role == "helper" and "to help with their own team" or 'to play as "' .. pick.name .. '"'
	return ("The player picked you %s, on Team %d. The match has not started: wait for it with wait_for_update."):format(
		task,
		pick.team
	)
end

---@param helper McpHelper
---@return string? value of the mod option by which the match knows
function Picks.GetModOption(helper)
	if helper.mode == "nobody" then
		return "none"
	end
	return helper.clientKey
end

return Picks
