-- An add-on for the BAR lobby, which is a program of its own: `bar-mcp --install-lobby` copies this file there, along
-- with the files it includes. It gives the player and each AI over MCP a code of their own, with which one client takes
-- that place, and shows it on their rows. It also lists the connected clients in the lobby's "Choose AI" window. The match reads
-- the codes and picks from the AIs' options and from a mod option.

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
local Codes = VFS.Include("LuaMenu/mcp_bridge/codes.lua", nil, VFS.RAW)
local Instructions = VFS.Include("LuaMenu/mcp_bridge/instructions.lua", nil, VFS.RAW)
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
local CODE_HELP = [[
1. Press "Copy message".
2. Open a chat in Claude, paste it there and press Enter:

"%s"

Each player or AI has its own code and its own chat. This window says when the chat has joined.]]
local CONNECTED = [[
"%s" is connected. You can start the match.

%s]]
local HELPER_NEXT = "Once it has started, tell Claude in the chat what to do."
local AI_NEXT = "If Claude has stopped waiting by then, tell it in the chat that the match has started."
local INSTRUCTIONS_HELP = [[
These tell the chat how to behave, one on each row. It gets them when it joins, when the match starts, and when you change them before that.]]
local INSTRUCTION_ROWS = 12
local ROW_HEIGHT = 30
local OFFLINE = [[
The chat picked for this AI is not connected. It plays it again when it joins under its old name.]]
local MOD_OPTION = "mcp_player_client"
local SELECTOR_NAME = "mcpHelperSelector"
local CODE_BUTTON_NAME = "mcpCodeButton"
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
local helper ---@type McpHelper
local selector ---@type table? on the player's own row
local choices = {} ---@type { mode: string, client: McpLobbyClient? }[] of the selector
local connectWindow ---@type McpConnectWindow? while it is open
local picksTimer = 0
local mcpGames = {} ---@type table<string, boolean> whether the game lists MCPAI

---@return table lobby the one that holds the skirmish
local function getLobby()
	return WG.LibLobby.localLobby
end

---@return string code that no team has
local function newCode()
	local isTaken = Picks.GetAis(getLobby()) ---@type table<string, any>
	for _, client in pairs(clients) do
		isTaken[client.clientKey] = true
	end
	if helper and helper.clientKey then
		isTaken[helper.clientKey] = true
	end
	return Codes.New(isTaken)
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
-- Clients and their teams -----------------------------------------------------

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
	local lobby = getLobby()
	local pick = Picks.Get(lobby, helper, clientKey, getFaction)
	if pick then
		local own = pick.role == "ai" and Picks.GetInstructions(lobby, pick.name) or nil
		pick.instructions = Instructions.Get(pick.role, own)
	end
	return pick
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

---@return integer
local function getPort()
	return Spring.GetConfigInt("MCPBridgePort", DEFAULT_PORT)
end

---@param width integer
---@param height integer
---@param onClose fun()?
---@return table dialog
---@return fun() close
local function openDialog(width, height, onClose)
	local popup
	local dialog = WG.Chili.Window:New({
		x = 1020 - width / 2,
		y = 500 - height / 2,
		width = width,
		height = height,
		caption = "",
		resizable = false,
		draggable = false,
		parent = WG.Chobby.lobbyInterfaceHolder,
		classname = "main_window_small",
	})
	local function close()
		dialog:Dispose()
		popup:ClosePopup()
		if onClose then
			onClose()
		end
	end
	popup = WG.Chobby.PriorityPopup(dialog, close)
	return dialog, close
end

---@param dialog table
---@param x string
---@param width string
---@param caption string
---@param classname "action_button"|"option_button"|"negative_button"
---@param onClick fun(self: table)
local function addButton(dialog, x, width, caption, classname, onClick)
	WG.Chili.Button:New({
		x = x,
		width = width,
		bottom = 1,
		height = 70,
		caption = caption,
		objectOverrideFont = WG.Chobby.Configuration:GetFont(2),
		classname = classname,
		OnClick = { onClick },
		parent = dialog,
	})
end

---How to connect an AI, with the settings to copy.
---@param onClose fun()?
local function showSetup(onClose)
	local gameName = getLobby():GetBattle(getLobby():GetMyBattleID()).gameName
	local setup = ClientSetup.Get(gameName, getPort())
	local dialog, close = openDialog(640, 400, onClose)
	local text = WG.Chili.TextBox:New({
		x = 15,
		right = 15,
		y = 15,
		bottom = 90,
		objectOverrideFont = WG.Chobby.Configuration:GetFont(2),
		text = setup and string.format(SETUP_HELP, getPort()) or NO_SERVER,
		parent = dialog,
	})
	if setup then
		addButton(dialog, "0%", "38%", "Copy for Claude Desktop", "action_button", function()
			Spring.SetClipboard(setup.desktop)
			text:SetText(DESKTOP_COPIED .. setup.desktop)
		end)
		addButton(dialog, "39%", "36%", "Copy for Claude Code", "action_button", function()
			Spring.SetClipboard(setup.code)
			text:SetText(CODE_COPIED .. setup.code)
		end)
	end
	addButton(dialog, "76%", "24%", onClose and "Back" or "Close", "negative_button", close)
end

--------------------------------------------------------------------------------
-- The window with the instructions for one chat -------------------------------

---@param text string
---@return string[] lines without the empty ones
local function splitLines(text)
	local lines = {}
	for line in text:gmatch("[^\r\n]+") do
		line = line:match("^%s*(.-)%s*$")
		if line ~= "" then
			lines[#lines + 1] = line
		end
	end
	return lines
end

---@param aiName string
---@param text string
local function saveForAi(aiName, text)
	local isShared = text == "" or text == Instructions.Get("ai")
	Picks.SetInstructions(getLobby(), aiName, not isShared and Instructions.Encode(text) or nil)
end

---@param text string
local function saveForAllAis(text)
	Instructions.Save("ai", text)
	for _, aiName in ipairs(getLobby().battleAis) do
		if Picks.GetKey(getLobby(), aiName) then
			Picks.SetInstructions(getLobby(), aiName, nil)
		end
	end
end

---@param aiName string? nil for the player's own chat
---@param onClose fun()
local function showInstructions(aiName, onClose)
	local Chili, Configuration = WG.Chili, WG.Chobby.Configuration
	local role = aiName and "ai" or "helper"
	local dialog, close = openDialog(1000, 640, onClose)
	local function addText(y, height, font, text)
		Chili.TextBox:New({
			x = 15,
			right = 15,
			y = y,
			height = height,
			objectOverrideFont = Configuration:GetFont(font),
			text = text,
			parent = dialog,
		})
	end
	addText(15, 30, 3, "Instructions for " .. (aiName and "the chat that plays " .. aiName or "your own chat"))
	addText(50, 40, 1, INSTRUCTIONS_HELP)
	local panel = Chili.ScrollPanel:New({
		x = 10,
		right = 10,
		y = 95,
		bottom = 80,
		horizontalScrollbar = false,
		parent = dialog,
	})
	local rows = {} ---@type table[]
	local function fill(text)
		local lines = splitLines(text)
		for i = #rows + 1, math.max(INSTRUCTION_ROWS, #lines + 2) do
			rows[i] = Chili.EditBox:New({
				x = 0,
				right = 0,
				y = (i - 1) * ROW_HEIGHT,
				height = ROW_HEIGHT - 2,
				text = "",
				useIME = false,
				objectOverrideFont = Configuration:GetFont(1),
				parent = panel,
			})
		end
		for i, row in ipairs(rows) do
			row:SetText(lines[i] or "")
		end
	end
	fill(Instructions.Get(role, aiName and Picks.GetInstructions(getLobby(), aiName) or nil))

	local function addSave(x, width, caption, save)
		addButton(dialog, x, width, caption, "action_button", function()
			local texts = {}
			for i, row in ipairs(rows) do
				texts[i] = row.text
			end
			save(table.concat(splitLines(table.concat(texts, "\n")), "\n"))
			picksTimer = PICKS_SECONDS -- tell the clients at once
			close()
		end)
	end
	if aiName then
		addSave("0%", "24%", "Save for this AI", function(text)
			saveForAi(aiName, text)
		end)
		addSave("25%", "24%", "Save for all AIs", saveForAllAis)
	else
		addSave("0%", "24%", "Save", function(text)
			Instructions.Save("helper", text)
		end)
	end
	addButton(dialog, "50%", "24%", "Default text", "option_button", function()
		fill(Instructions.GetDefault(role))
	end)
	addButton(dialog, "76%", "24%", "Cancel", "negative_button", close)
end

--------------------------------------------------------------------------------
-- The window that connects a chat to one team ---------------------------------

---@class McpConnectWindow
---@field dialog table
---@field aiName string? nil for the player's own team
---@field shown string? what it shows, to tell when that changes
---@field close fun()

---@param aiName string? nil for the player's own team
---@return string? clientKey
local function getTeamKey(aiName)
	if aiName then
		return Picks.GetKey(getLobby(), aiName)
	end
	return helper.clientKey
end

---@param aiName string? nil for the player's own team
local function renewCode(aiName)
	if aiName then
		Picks.SetKey(getLobby(), aiName, newCode())
	else
		helper = { mode = "code", clientKey = newCode() }
	end
	picksTimer = PICKS_SECONDS -- tell the clients at once
end

local showConnect ---@type fun(aiName: string?)

local function fillConnectWindow()
	local window = connectWindow
	if not window then
		return
	end
	local clientKey = getTeamKey(window.aiName)
	if not clientKey then -- the AI has gone
		window.close()
		return
	end
	local clientName = getConnected()[clientKey]
	local shown = clientKey .. " " .. (clientName or "")
	if shown == window.shown then
		return
	end
	window.shown = shown

	local Chili, Configuration = WG.Chili, WG.Chobby.Configuration
	local dialog = window.dialog
	dialog:ClearChildren()
	local function addText(y, height, font, text)
		Chili.TextBox:New({
			x = 15,
			right = 15,
			y = y,
			height = height,
			objectOverrideFont = Configuration:GetFont(font),
			text = text,
			parent = dialog,
		})
	end
	---@param show fun(onClose: fun())
	local function addWindow(x, width, caption, show)
		addButton(dialog, x, width, caption, "option_button", function()
			local aiName = window.aiName
			window.close()
			show(function()
				showConnect(aiName)
			end)
		end)
	end
	local function editInstructions(onClose)
		showInstructions(window.aiName, onClose)
	end
	local role = window.aiName and "ai" or "helper"
	addText(15, 30, 3, "Connect a chat to " .. (window.aiName or "your own player"))
	if not clientName and Codes.IsCode(clientKey) then
		local message = ClientSetup.GetMessage(clientKey, role)
		addText(60, 40, 4, "Code: " .. clientKey)
		addText(110, 160, 2, CODE_HELP:format(message))
		local status = "Waiting for a chat with this code..."
		addText(280, 30, 2, status)
		addButton(dialog, "0%", "27%", "Copy message", "action_button", function(self)
			Spring.SetClipboard(message)
			self:SetCaption("Copied")
		end)
		addWindow("28%", "23%", "Instructions", editInstructions)
		addWindow("52%", "26%", "First time? Set up", showSetup)
	else
		local nextStep = window.aiName and AI_NEXT or HELPER_NEXT
		addText(60, 200, 2, clientName and CONNECTED:format(clientName, nextStep) or OFFLINE)
		addWindow("44%", "34%", "Instructions", editInstructions)
		addButton(dialog, "0%", "43%", "Connect another chat", "option_button", function()
			renewCode(window.aiName)
			fillConnectWindow()
		end)
	end
	addButton(dialog, "79%", "21%", "Close", "negative_button", window.close)
end

showConnect = function(aiName)
	local dialog, close = openDialog(640, 400, function()
		connectWindow = nil
	end)
	connectWindow = { dialog = dialog, aiName = aiName, close = close }
	fillConnectWindow()
end

--------------------------------------------------------------------------------
-- The Choose AI window --------------------------------------------------------

---@param window table
---@param clientKey string
---@param name string
local function addAi(window, clientKey, name)
	if clientKey ~= ANY_CLIENT and getPick(clientKey) then
		return -- a client has one team at most
	end
	local teamKey = clientKey == ANY_CLIENT and newCode() or clientKey
	window:AddAi(name, MCP_AI, nil, { mcp_client = teamKey })
	window:HideWindow()
	local aiName = Picks.GetAis(getLobby())[teamKey]
	if clientKey == ANY_CLIENT and aiName then
		showConnect(aiName)
	end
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
		window:HideWindow()
		showSetup()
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
			or addRow(window, clientKey, "Connected over MCP. Plays as an AI of its own in the match.")
		button.mcpName = name
		local use = getUse(clientKey)
		button:SetCaption(name .. (use ~= "" and use or " (MCP)"))
	end
	order[ROW_PREFIX .. ANY_CLIENT] = FIRST_POSITION + 0.1
	local anyButton = buttons[ANY_CLIENT]
		or addRow(
			window,
			ANY_CLIENT,
			"For a chat that is not connected yet. You get a code, and the chat joins with it."
		)
	anyButton.mcpName = "AI over MCP"
	anyButton:SetCaption("AI over MCP (joins with a code)")
	window:UpdateFilters()
end

local function refreshOpenWindow()
	if listWindow and listWindow.window.visible then
		refresh(listWindow)
	end
end

--------------------------------------------------------------------------------
-- The rows of the player and the AIs ------------------------------------------

local function getSelectorCaption()
	if helper.mode == "nobody" then
		return "AI help: nobody"
	end
	local connectedName = getConnected()[helper.clientKey]
	if connectedName then
		return "AI help: " .. connectedName
	end
	return "AI help: " .. (helper.mode == "code" and "code " .. helper.clientKey or helper.name .. " (offline)")
end

---@param index integer
local function choose(index)
	local choice = choices[index]
	if choice.mode == "code" then
		if helper.mode ~= "code" then
			renewCode()
		end
		showConnect()
	elseif choice.mode == "nobody" then
		helper = { mode = "nobody" }
	elseif not getPick(choice.client.clientKey) then -- a client has one team at most
		helper = { mode = "client", clientKey = choice.client.clientKey, name = choice.client.name }
	end
	picksTimer = PICKS_SECONDS -- tell the clients at once
end

local function fillSelector()
	choices = { { mode = "code" }, { mode = "nobody" } }
	local items = { "Connect a chat...", "Nobody" }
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
	selector.items = items
end

---A row is a drop-down list itself, and takes every click before what stands on it.
---@param row table
---@param controlName string
local function passClicks(row, controlName)
	if row.mcpMouseDown then
		return
	end
	row.mcpMouseDown = row.MouseDown
	function row:MouseDown(x, y, ...)
		local control = self:GetChildByName(controlName)
		if control then
			local controlX, controlY = control:ParentToLocal(self:LocalToClient(x, y))
			if controlX >= 0 and controlY >= 0 and controlX <= control.width and controlY <= control.height then
				return control:MouseDown(controlX, controlY, ...)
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
			tooltip = "The chat that commands your units together with you",
			OnSelect = {
				function(_, index)
					choose(index)
				end,
			},
			parent = row,
		})
		passClicks(row, SELECTOR_NAME)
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

---@param clientKey string
---@return string
local function getButtonCaption(clientKey)
	return getConnected()[clientKey] or (Codes.IsCode(clientKey) and "Code " .. clientKey or "Offline")
end

---Shows on the row of each AI over MCP which chat plays it, or the code for one.
local function updateCodeButtons()
	if not WG.UserHandler then
		return
	end
	for _, aiName in ipairs(getLobby().battleAis) do
		local clientKey = getTeamKey(aiName)
		local row = clientKey and WG.UserHandler.GetSingleplayerUser(aiName)
		if clientKey and row then
			local caption = getButtonCaption(clientKey)
			local button = row:GetChildByName(CODE_BUTTON_NAME)
			if not button then
				button = WG.Chili.Button:New({
					name = CODE_BUTTON_NAME,
					right = 2,
					y = 0,
					width = 120,
					height = 22,
					padding = { 0, 0, 0, 0 },
					caption = caption,
					classname = "button_small",
					objectOverrideFont = WG.Chobby.Configuration:GetFont(1),
					tooltip = "The chat that plays this AI, or the code with which one can join",
					OnMouseDown = { -- the row keeps a click from completing
						function()
							showConnect(aiName)
							return true
						end,
					},
					parent = row,
				})
				passClicks(row, CODE_BUTTON_NAME)
			elseif button.caption ~= caption then
				button:SetCaption(caption)
			end
		end
	end
end

--------------------------------------------------------------------------------
-- Clients ---------------------------------------------------------------------

local function send(peerID, message)
	listener:send(peerID, Json.encode(message))
end

---@param client McpLobbyClient
---@return string
local function explain(client)
	local clientKey = client.clientKey
	return Picks.Explain(getPick(clientKey), Codes.IsCode(clientKey) and clientKey or nil)
end

---@param peerID integer
---@param client McpLobbyClient
local function sendSeat(peerID, client)
	local pick = offersMcp(getLobby()) and getPick(client.clientKey) or nil
	local seat = Json.encode({ type = "seat", reason = explain(client), lobby = pick })
	if seat ~= client.lastSeat then
		client.lastSeat = seat
		listener:send(peerID, seat)
	end
end

local function updatePicks()
	if offersMcp(getLobby()) then
		Picks.GiveCodes(getLobby(), newCode)
		updateSelector()
		updateCodeButtons()
	end
	for peerID, client in pairs(clients) do
		sendSeat(peerID, client)
	end
	fillConnectWindow()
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
		if client.clientKey == hello.client_key and Codes.IsCode(client.clientKey) then
			send(peerID, {
				type = "rejected",
				reason = ('"%s" has joined with the same code. Ask the player for a code of your own'):format(
					client.name
				),
			})
			listener:close(peerID)
			return
		end
		isTaken[client.name] = true
	end
	local client = { clientKey = hello.client_key, name = ClientNames.MakeUnique(hello.name, isTaken) }
	clients[peerID] = client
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
			error = explain(clients[peerID]),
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
	helper = { mode = "code", clientKey = newCode() }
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
