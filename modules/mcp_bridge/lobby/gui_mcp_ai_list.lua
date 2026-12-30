-- An add-on for the BAR lobby, which is a program of its own: `bar-mcp --install-lobby` copies this file there, along
-- with the files it includes. It lists the connected MCP clients in the lobby's "Choose AI" window. The match reads
-- the choice from the AI's options.

local widget = widget ---@type Widget

function widget:GetInfo()
	return {
		name = "MCP AI List",
		desc = "Lists the AIs that are connected over MCP in the Choose AI window",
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
local WAITING = "The match has not started. The player is in the lobby, and can give you a team there."

---@class McpLobbyClient
---@field clientKey string
---@field name string
---@field isHelper boolean whether it is to play the player's own team

local listener ---@type McpListener
local clients = {} ---@type table<integer, McpLobbyClient> by connection
local lastUpdate ---@type userdata? an engine timer
local listWindow ---@type table? the Choose AI window that was opened last
local buttonsByWindow = setmetatable({}, { __mode = "k" }) ---@type table<table, table<string, table>>
local originalSetAllyTeam ---@type function?

local function onBattleAboutToStart()
	-- the match listens on the same port
	listener:shutdown()
	listener = nil
end

--------------------------------------------------------------------------------
-- The Choose AI window --------------------------------------------------------

---@return table<string, string> names by client key
local function getConnected()
	local names = {}
	for _, client in pairs(clients) do
		if not client.isHelper then
			names[client.clientKey] = client.name
		end
	end
	return names
end

---@param window table
---@param clientKey string
---@return boolean
local function isInBattle(window, clientKey)
	for _, name in pairs(window.lobby.battleAis) do
		local status = window.lobby:GetUserBattleStatus(name)
		local options = status and status.aiOptions
		if type(options) == "table" and options.mcp_client == clientKey then
			return true
		end
	end
	return false
end

---@param window table
---@param clientKey string
---@param name string
local function addAi(window, clientKey, name)
	if clientKey == ANY_CLIENT then
		window:AddAi(name, MCP_AI)
	elseif not isInBattle(window, clientKey) then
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

---@param window table
---@return boolean
local function offersMcp(window)
	-- the bridge refuses matches with other players, and only versions of the game that have it list MCPAI
	if window.lobby.name ~= "singleplayer" then
		return false
	end
	local battle = window.lobby:GetBattle(window.lobby:GetMyBattleID())
	for _, ai in ipairs(battle and VFS.GetAvailableAIs(battle.gameName) or {}) do
		if ai.shortName == MCP_AI then
			return true
		end
	end
	return false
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
		button:SetCaption(name .. (isInBattle(window, clientKey) and " (already has a team)" or " (MCP)"))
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
-- Clients ---------------------------------------------------------------------

local function send(peerID, message)
	listener:send(peerID, Json.encode(message))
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
	clients[peerID] = {
		clientKey = hello.client_key,
		name = ClientNames.MakeUnique(hello.name, isTaken),
		isHelper = hello.own_team == true,
	}
	send(peerID, { type = "welcome", protocol = PROTOCOL, game_id = "lobby", game = "Beyond All Reason lobby" })
	send(peerID, { type = "seat", reason = WAITING })
	refreshOpenWindow()
end

local function onLine(peerID, line)
	local decoded, message = pcall(Json.decode, line)
	if not decoded or type(message) ~= "table" then
		listener:close(peerID)
	elseif not clients[peerID] then
		greet(peerID, message)
	elseif message.type == "request" then
		send(peerID, { type = "response", id = message.id, ok = false, error = WAITING })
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
		if offersMcp(self) then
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
	if listener then
		listener:update(lastUpdate and Spring.DiffTimers(now, lastUpdate) or 0)
	end
	lastUpdate = now
end
