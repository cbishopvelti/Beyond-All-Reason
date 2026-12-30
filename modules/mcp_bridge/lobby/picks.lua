-- Which client the player picked for which team, in the battle of the lobby's skirmish. One client has one team at most.

local MCP_AI = "MCPAI"
local ANY_NAME = "AI over MCP"
local IN_LOBBY = "The match has not started, and you have no team yet. "

local Picks = {}

---@class McpHelper who plays the player's own team together with the player
---@field mode "code"|"client"|"nobody" whoever joins with a code, or a client picked by name
---@field clientKey string? the code or the client's own key
---@field name string? for `client`

---@class McpPick
---@field role "ai"|"helper"
---@field name string the player's name for the team
---@field team integer as the lobby numbers them, where allies share a number
---@field faction string?
---@field map string?
---@field players table[]
---@field instructions string?

---@param lobby table
---@param aiName string
---@param option "mcp_client"|"mcp_instructions"
---@return string?
local function getOption(lobby, aiName, option)
	local status = lobby:GetUserBattleStatus(aiName)
	local options = status and status.aiOptions
	return type(options) == "table" and options[option] or nil
end

---@param lobby table
---@param aiName string
---@return string? clientKey
function Picks.GetKey(lobby, aiName)
	return getOption(lobby, aiName, "mcp_client")
end

---@param lobby table
---@param aiName string
---@return string? encoded instructions for this AI alone
function Picks.GetInstructions(lobby, aiName)
	return getOption(lobby, aiName, "mcp_instructions")
end

---@param lobby table
---@return table<string, string> names of AIs by the key of their client
function Picks.GetAis(lobby)
	local names = {}
	for _, aiName in ipairs(lobby.battleAis) do
		local clientKey = Picks.GetKey(lobby, aiName)
		if clientKey and not names[clientKey] then
			names[clientKey] = aiName
		end
	end
	return names
end

---@param lobby table
---@param aiName string
---@param clientKey string
function Picks.SetKey(lobby, aiName, clientKey)
	-- a new table, since clones share theirs
	lobby:GetUserBattleStatus(aiName).aiOptions =
		{ mcp_client = clientKey, mcp_instructions = Picks.GetInstructions(lobby, aiName) }
end

---@param lobby table
---@param aiName string
---@param encoded string? nil for those of every AI
function Picks.SetInstructions(lobby, aiName, encoded)
	lobby:GetUserBattleStatus(aiName).aiOptions =
		{ mcp_client = Picks.GetKey(lobby, aiName), mcp_instructions = encoded }
end

---Gives a code to each AI over MCP that has none. "Clone AI" in the lobby copies the client too, so clones also get one.
---@param lobby table
---@param newCode fun(): string
function Picks.GiveCodes(lobby, newCode)
	for _, aiName in ipairs(lobby.battleAis) do
		local status = lobby:GetUserBattleStatus(aiName)
		if status and status.aiLib == MCP_AI and not Picks.GetKey(lobby, aiName) then
			Picks.SetKey(lobby, aiName, newCode())
		end
	end
	local clones = {}
	local first = Picks.GetAis(lobby)
	for _, aiName in ipairs(lobby.battleAis) do
		local clientKey = Picks.GetKey(lobby, aiName)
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
		lobby:AddAi(
			("%s (%d)"):format(ANY_NAME, number),
			MCP_AI,
			status.allyNumber,
			status.aiVersion,
			{ mcp_client = newCode(), mcp_instructions = status.aiOptions.mcp_instructions },
			{
				teamColor = status.teamColor,
				side = status.side,
				handicap = status.handicap,
			}
		)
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
---@param code string? that the client joined with
---@return string text for the client
function Picks.Explain(pick, code)
	if not pick and code then
		return IN_LOBBY
			.. ("No player or AI in the lobby has the code %s now. Ask the player for the present code, and join again with it."):format(
				code
			)
	elseif not pick then
		return IN_LOBBY
			.. "Ask the player for the code that the lobby shows beside their name or their AI, and join again with it. "
			.. "They can also pick you by name there."
	end
	local task = pick.role == "helper" and "to help with their own team" or 'to play as "' .. pick.name .. '"'
	return ("The player picked you %s, on Team %d. The match has not started."):format(task, pick.team)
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
