-- An add-on for the BAR lobby, which is a program of its own: `bar-mcp --install-lobby` copies this file there, along
-- with the files it includes. It lists the connected MCP clients in the lobby's "Choose AI" window, and gives the
-- player's own row a selector for the one that helps the player. The match reads the picks from the AIs' options and from
-- a mod option.

local widget = widget ---@type Widget

function widget:GetInfo()
	return {
		name = "MCP AI List",
		desc = "Lets you pick the AIs that are connected over MCP for teams, and tells them",
		author = "Chris",
		date = "December 2026",
		license = "GNU GPL, v2 or later",
		layer = 1002, -- after the lobby itself, which makes WG.Chobby
		enabled = true,
	}
end

local ClientNames = VFS.Include("LuaMenu/mcp_bridge/client_names.lua", nil, VFS.RAW)
local ClientSetup = VFS.Include("LuaMenu/mcp_bridge/client_setup.lua", nil, VFS.RAW)
local Listener = VFS.Include("LuaMenu/mcp_bridge/listener.lua", nil, VFS.RAW)
local Picks = VFS.Include("LuaMenu/mcp_bridge/picks.lua", nil, VFS.RAW)

local PROTOCOL = 2
local DEFAULT_PORT = 51235
local MCP_AI = "MCPAI"
local ROW_PREFIX = "mcp:"
local ANY_CLIENT = "any"
local SETTINGS_IMAGE = "LuaMenu/images/settings.png" -- the cog that the lobby has beside its own AIs
local FIRST_POSITION = 0.5 -- in the lobby's order of AIs, where the first has 1
local SETUP_HELP = [[
Connect an AI over MCP

Copy the settings for your client. Claude starts the MCP server itself, and the server finds the game on port %d of this computer, so there is no address to enter.

The server needs uv, from docs.astral.sh/uv.]]
local DESKTOP_COPIED = [[
Copied. In Claude Desktop, open Settings > Developer > Edit Config, paste it into the file and save. If the file has text already, merge the two. Then quit Claude Desktop and open it again.

]]
local CODE_COPIED = [[
Copied. Run it in a terminal, then start a new Claude Code session.

]]
local NO_SERVER = "This version of the game has no MCP server. Play from the source code, as BAR.sdd."
local MOD_OPTION = "mcp_player_client"
local SELECTOR_NAME = "mcpHelperSelector"
local PICKS_SECONDS = 0.5

---@class McpLobbyClient
---@field clientKey string
---@field name string
---@field lastSeat string? the message it got last

local listener ---@type McpListener
local clients = {} ---@type table<integer, McpLobbyClient> by connection
local lastUpdate ---@type userdata? an engine timer
local listWindow ---@type table? the Choose AI window that was opened last
local buttonsByWindow = setmetatable({}, { __mode = "k" }) ---@type table<table, table<string, table>>
local originalSetAllyTeam ---@type function?
local helper = { mode = "anyone" } ---@type McpHelper
local selector ---@type table? on the player's own row
local choices = {} ---@type { mode: string, client: McpLobbyClient? }[] of the selector
local picksTimer = 0
local mcpGames = {} ---@type table<string, boolean> whether the game lists MCPAI

---@return table lobby the one that holds the skirmish
local function getLobby()
	return WG.LibLobby.localLobby
end

local function onBattleAboutToStart()
	local modOptions = getLobby().modoptions
	if modOptions then
		-- set each time, because the lobby keeps them for its next match
		modOptions[MOD_OPTION] = Picks.GetModOption(helper)
	end
	-- the match listens on the same port
	if listener then
		listener:shutdown()
		listener = nil
	end
end

--------------------------------------------------------------------------------
-- The Choose AI window --------------------------------------------------------

---@return table<string, string> names by client key
local function getConnected()
	local names = {}
	for _, client in pairs(clients) do
		names[client.clientKey] = client.name
	end
	return names
end

---@param side integer?
---@return string?
local function getFaction(side)
	local data = side and WG.Chobby.Configuration:GetSideById(side)
	return data and data.name
end

---@param clientKey string
---@return McpPick?
local function getPick(clientKey)
	return Picks.Get(getLobby(), helper, clientKey, getFaction)
end

---@param clientKey string
---@return string suffix for the client's name, which says what it does already
local function getUse(clientKey)
	local pick = getPick(clientKey)
	if not pick then
		return ""
	end
	return pick.role == "helper" and " (helps you)" or " (plays on Team " .. pick.team .. ")"
end

---@param window table
---@param clientKey string
---@param name string
local function addAi(window, clientKey, name)
	if clientKey == ANY_CLIENT then
		window:AddAi(name, MCP_AI)
	elseif getPick(clientKey) then
		return -- a client has one team at most
	else
		window:AddAi(name, MCP_AI, nil, { mcp_client = clientKey })
	end
	window:HideWindow()
end

---@return integer
local function getPort()
	return Spring.GetConfigInt("MCPBridgePort", DEFAULT_PORT)
end

---How to connect an AI, with the settings to copy.
---@param gameName string
local function showSetup(gameName)
	local Chili, Chobby = WG.Chili, WG.Chobby
	local setup = ClientSetup.Get(gameName, getPort())
	local popup
	local dialog = Chili.Window:New({
		x = 700,
		y = 300,
		width = 640,
		height = 400,
		caption = "",
		resizable = false,
		draggable = false,
		parent = Chobby.lobbyInterfaceHolder,
		classname = "main_window_small",
	})
	local text = Chili.TextBox:New({
		x = 15,
		right = 15,
		y = 15,
		bottom = 90,
		objectOverrideFont = Chobby.Configuration:GetFont(2),
		text = setup and string.format(SETUP_HELP, getPort()) or NO_SERVER,
		parent = dialog,
	})
	local function addButton(x, width, caption, classname, onClick)
		Chili.Button:New({
			x = x,
			width = width,
			bottom = 1,
			height = 70,
			caption = caption,
			objectOverrideFont = Chobby.Configuration:GetFont(2),
			classname = classname,
			OnClick = { onClick },
			parent = dialog,
		})
	end
	if setup then
		addButton("0%", "38%", "Copy for Claude Desktop", "action_button", function()
			Spring.SetClipboard(setup.desktop)
			text:SetText(DESKTOP_COPIED .. setup.desktop)
		end)
		addButton("39%", "36%", "Copy for Claude Code", "action_button", function()
			Spring.SetClipboard(setup.code)
			text:SetText(CODE_COPIED .. setup.code)
		end)
	end
	local function close()
		dialog:Dispose()
		popup:ClosePopup()
	end
	addButton("76%", "24%", "Close", "negative_button", close)
	popup = Chobby.PriorityPopup(dialog, close)
end

---@param lobby table
---@return boolean
local function offersMcp(lobby)
	-- the bridge refuses matches with other players, and only versions of the game that have it list MCPAI
	if lobby.name ~= "singleplayer" then
		return false
	end
	local battle = lobby:GetBattle(lobby:GetMyBattleID())
	local gameName = battle and battle.gameName
	if not gameName then
		return false
	end
	if mcpGames[gameName] == nil then
		mcpGames[gameName] = false
		for _, ai in ipairs(VFS.GetAvailableAIs(gameName)) do
			if ai.shortName == MCP_AI then
				mcpGames[gameName] = true
			end
		end
	end
	return mcpGames[gameName]
end

local function newButton(x, width, tooltip, onClick)
	return WG.Chili.Button:New({
		x = x,
		y = 0,
		width = width,
		height = "100%",
		caption = "",
		classname = "button_small",
		objectOverrideFont = WG.Chobby.Configuration:GetFont(3),
		tooltip = tooltip,
		OnClick = { onClick },
	})
end

---The button that opens the setup, as the lobby's own for the options of an AI.
---@param window table
local function newSetupButton(window)
	local tooltip = "Connect an AI over MCP: how to, with settings to copy for Claude Desktop and Claude Code."
	local button = newButton("80%", "20%", tooltip, function()
		local gameName = window.lobby:GetBattle(window.lobby:GetMyBattleID()).gameName
		window:HideWindow()
		showSetup(gameName)
	end)
	WG.Chili.Image:New({
		x = "10%",
		y = "10%",
		width = "80%",
		height = "80%",
		file = SETTINGS_IMAGE,
		parent = button,
	})
	return button
end

local function addRow(window, clientKey, tooltip)
	local isAny = clientKey == ANY_CLIENT
	local button = newButton(0, isAny and "80%" or "100%", tooltip, function(self)
		addAi(window, clientKey, self.mcpName)
	end)
	buttonsByWindow[window][clientKey] = button
	window:AddRow(isAny and { newSetupButton(window), button } or { button }, ROW_PREFIX .. clientKey)
	return button
end

---@param window table
local function refresh(window)
	if not buttonsByWindow[window] then
		buttonsByWindow[window] = {}
		local original = window.ItemInFilter
		function window:ItemInFilter(rowID)
			local clientKey = rowID:match("^" .. ROW_PREFIX .. "(.*)$")
			if clientKey then
				return clientKey == ANY_CLIENT or getConnected()[clientKey] ~= nil
			end
			return original(self, rowID)
		end
	end

	local buttons = buttonsByWindow[window]
	local order = WG.Chobby.Configuration.gameConfig.simpleAiOrder or {}
	for clientKey, name in pairs(getConnected()) do
		order[ROW_PREFIX .. clientKey] = FIRST_POSITION
		local button = buttons[clientKey]
			or addRow(window, clientKey, "Connected over MCP. Plays this team in the match.")
		button.mcpName = name
		local use = getUse(clientKey)
		button:SetCaption(name .. (use ~= "" and use or " (MCP)"))
	end
	order[ROW_PREFIX .. ANY_CLIENT] = FIRST_POSITION + 0.1
	local anyButton = buttons[ANY_CLIENT]
		or addRow(
			window,
			ANY_CLIENT,
			"For an AI that connects over MCP later. The first one without a team gets this one."
		)
	anyButton.mcpName = "AI over MCP"
	anyButton:SetCaption(next(getConnected()) and "Any other AI over MCP" or "AI over MCP (none connected yet)")
	window:UpdateFilters()
end

local function refreshOpenWindow()
	if listWindow and listWindow.window.visible then
		refresh(listWindow)
	end
end

--------------------------------------------------------------------------------
-- The player's own row --------------------------------------------------------

local function getSelectorCaption()
	if helper.mode == "client" then
		local isConnected = getConnected()[helper.clientKey] ~= nil
		return "AI help: " .. helper.name .. (isConnected and "" or " (offline)")
	end
	return helper.mode == "nobody" and "AI help: nobody" or "AI help: whoever asks"
end

---@param index integer
local function choose(index)
	local choice = choices[index]
	if choice.mode == "setup" then
		showSetup(getLobby():GetBattle(getLobby():GetMyBattleID()).gameName)
	elseif not choice.client then
		helper = { mode = choice.mode }
	elseif not getPick(choice.client.clientKey) then -- a client has one team at most
		helper = { mode = "client", clientKey = choice.client.clientKey, name = choice.client.name }
	end
	picksTimer = PICKS_SECONDS -- tell the clients at once
end

local function fillSelector()
	choices = { { mode = "anyone" }, { mode = "nobody" } }
	local items = { "Whoever asks", "Nobody" }
	local peerIDs = {}
	for peerID in pairs(clients) do
		peerIDs[#peerIDs + 1] = peerID
	end
	table.sort(peerIDs)
	for _, peerID in ipairs(peerIDs) do
		local client = clients[peerID]
		choices[#choices + 1] = { mode = "client", client = client }
		items[#items + 1] = client.name .. getUse(client.clientKey)
	end
	choices[#choices + 1] = { mode = "setup" }
	items[#items + 1] = "Connect an AI..."
	selector.items = items
end

---A row is a drop-down list itself, and takes every click before what stands on it.
---@param row table
local function passClicks(row)
	if row.mcpMouseDown then
		return
	end
	row.mcpMouseDown = row.MouseDown
	function row:MouseDown(x, y, ...)
		if selector and self:GetChildByName(SELECTOR_NAME) then
			local selectorX, selectorY = selector:ParentToLocal(self:LocalToClient(x, y))
			if selectorX >= 0 and selectorY >= 0 and selectorX <= selector.width and selectorY <= selector.height then
				return selector:MouseDown(selectorX, selectorY, ...)
			end
		end
		return self:mcpMouseDown(x, y, ...)
	end
end

local function updateSelector()
	local lobby = getLobby()
	local myName = lobby:GetMyUserName()
	local status = myName and lobby:GetUserBattleStatus(myName)
	if not status or status.isSpectator or not WG.UserHandler then
		if selector then
			selector:Dispose()
			selector = nil
		end
		return
	end
	-- The lobby makes a row once, but clears it at times.
	local row = WG.UserHandler.GetSingleplayerUser(myName)
	if row and not row:GetChildByName(SELECTOR_NAME) then
		selector = WG.Chili.ComboBox:New({
			name = SELECTOR_NAME,
			right = 2,
			y = 0,
			width = 190,
			height = 22,
			caption = "",
			ignoreItemCaption = true,
			showSelection = false,
			selected = 0,
			items = {},
			itemHeight = 30,
			maxDropDownHeight = 400,
			objectOverrideFont = WG.Chobby.Configuration:GetFont(1),
			tooltip = "The AI over MCP that plays your team together with you",
			OnSelect = {
				function(_, index)
					choose(index)
				end,
			},
			parent = row,
		})
		passClicks(row)
	end
	-- An open list keeps the choices that it shows.
	if selector and not selector._dropDownWindow then
		fillSelector()
		local caption = getSelectorCaption()
		if selector.caption ~= caption then
			selector:SetCaption(caption)
		end
	end
end

--------------------------------------------------------------------------------
-- Clients ---------------------------------------------------------------------

local function send(peerID, message)
	listener:send(peerID, Json.encode(message))
end

---@param peerID integer
---@param client McpLobbyClient
local function sendSeat(peerID, client)
	local pick = offersMcp(getLobby()) and getPick(client.clientKey) or nil
	local seat = Json.encode({ type = "seat", reason = Picks.Explain(pick), lobby = pick })
	if seat ~= client.lastSeat then
		client.lastSeat = seat
		listener:send(peerID, seat)
	end
end

local function updatePicks()
	if offersMcp(getLobby()) then
		Picks.ReleaseClones(getLobby())
		updateSelector()
	end
	for peerID, client in pairs(clients) do
		sendSeat(peerID, client)
	end
	refreshOpenWindow()
end

local function greet(peerID, hello)
	if hello.type ~= "hello" or type(hello.name) ~= "string" or type(hello.client_key) ~= "string" then
		listener:close(peerID)
		return
	elseif hello.protocol ~= PROTOCOL or not hello.client_key:find("^%w+$") then
		send(peerID, { type = "rejected", reason = "this lobby add-on speaks protocol " .. PROTOCOL })
		listener:close(peerID)
		return
	end
	local isTaken = {}
	for _, client in pairs(clients) do
		isTaken[client.name] = true
	end
	local client = { clientKey = hello.client_key, name = ClientNames.MakeUnique(hello.name, isTaken) }
	clients[peerID] = client
	if hello.own_team == true and helper.mode == "anyone" and not Picks.GetAis(getLobby())[client.clientKey] then
		helper = { mode = "client", clientKey = client.clientKey, name = client.name }
	end
	send(peerID, { type = "welcome", protocol = PROTOCOL, game_id = "lobby", game = "Beyond All Reason lobby" })
	sendSeat(peerID, client)
	refreshOpenWindow()
end

local function onLine(peerID, line)
	local decoded, message = pcall(Json.decode, line)
	if not decoded or type(message) ~= "table" then
		listener:close(peerID)
	elseif not clients[peerID] then
		greet(peerID, message)
	elseif message.type == "request" then
		send(peerID, {
			type = "response",
			id = message.id,
			ok = false,
			error = Picks.Explain(getPick(clients[peerID].clientKey)),
		})
	end
end

local function onClose(peerID)
	if clients[peerID] then
		clients[peerID] = nil
		refreshOpenWindow()
	end
end

local function listen()
	-- the player can open the lobby during a match, which needs the port even while its bridge is still off
	if not listener and Spring.GetGameName() == "" then
		listener = Listener.new(getPort(), {
			onLine = onLine,
			onClose = onClose,
			onStatus = function()
				Spring.Echo("[MCP AI List] " .. (listener.problem or "listening on port " .. listener.port))
			end,
		})
	end
end

--------------------------------------------------------------------------------
-- Callins ---------------------------------------------------------------------

function widget:Initialize()
	if not WG.Chobby or not WG.Chobby.AiListWindow or not WG.LibLobby then
		Spring.Echo("[MCP AI List] this lobby has no Choose AI window that the add-on knows")
		widgetHandler:RemoveWidget(widget)
		return
	end
	-- The lobby calls this each time it opens the window, which it otherwise keeps.
	local AiListWindow = WG.Chobby.AiListWindow
	originalSetAllyTeam = AiListWindow.SetAllyTeam
	function AiListWindow:SetAllyTeam(...)
		originalSetAllyTeam(self, ...)
		if offersMcp(self.lobby) then
			listWindow = self
			listen()
			refresh(self)
		end
	end
	WG.LibLobby.localLobby:AddListener("OnBattleAboutToStart", onBattleAboutToStart)
	WG.LibLobby.lobby:AddListener("OnBattleAboutToStart", onBattleAboutToStart)
	listen()
end

function widget:Shutdown()
	if originalSetAllyTeam then
		WG.Chobby.AiListWindow.SetAllyTeam = originalSetAllyTeam
		WG.LibLobby.localLobby:RemoveListener("OnBattleAboutToStart", onBattleAboutToStart)
		WG.LibLobby.lobby:RemoveListener("OnBattleAboutToStart", onBattleAboutToStart)
	end
	if selector then
		selector:Dispose()
	end
	if listener then
		listener:shutdown()
	end
end

function widget:ActivateGame()
	if listener then
		listener:shutdown()
		listener = nil
	end
end

function widget:ActivateMenu()
	listen()
end

function widget:Update()
	local now = Spring.GetTimer()
	local passed = lastUpdate and Spring.DiffTimers(now, lastUpdate) or 0
	lastUpdate = now
	if not listener then
		return
	end
	listener:update(passed)
	picksTimer = picksTimer + passed
	if picksTimer >= PICKS_SECONDS then
		picksTimer = 0
		updatePicks()
	end
end
