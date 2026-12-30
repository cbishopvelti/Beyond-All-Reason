local SpecEnv = VFS.Include("spec/support/spec_env.lua")

describe("MCP AI List, the lobby add-on", function()
	local widget ---@type table<string, any>
	local listener ---@type McpListenerCallbacks? called as the clients would, nil while nobody listens
	local sent ---@type table<integer, table[]> by connection
	local lobby ---@type table the skirmish: Chris on the first team
	local window ---@type table the lobby's Choose AI window
	local rows ---@type table<string, table> buttons by row ID
	local selector ---@type table? on the player's row
	local codeButtons ---@type table<string, table> on the rows of AIs, by name
	local dialog ---@type table? the window that is open
	local clipboard ---@type string?
	local settings = {} ---@type table<string, string>
	local lobbyListeners ---@type table<string, function>
	local gameName ---@type string empty in the menu

	local function newLobby()
		local statuses = { Chris = { allyNumber = 0, side = 0 } }
		local self = { name = "singleplayer", battleAis = {}, modoptions = {}, statuses = statuses }
		function self:AddListener(event, func)
			lobbyListeners[event] = func
		end
		function self:GetMyUserName()
			return "Chris"
		end
		function self:GetMyBattleID()
			return 1
		end
		function self:GetBattle()
			return { gameName = "BAR", mapName = "Isthmus" }
		end
		function self:GetUserBattleStatus(name)
			return statuses[name]
		end
		function self:AddAi(name, shortName, allyNumber, version, options, status)
			table.insert(self.battleAis, name)
			local side = status and status.side
			statuses[name] = { aiLib = shortName, allyNumber = allyNumber, aiOptions = options, side = side }
		end
		function self:RemoveAi(name)
			table.removeFirst(self.battleAis, name)
			statuses[name] = nil
		end
		return self
	end

	before_each(function()
		widget, listener, sent, rows, lobbyListeners, gameName = {}, nil, {}, {}, {}, ""
		selector, dialog, clipboard, codeButtons = nil, nil, nil, {}
		settings = {}
		lobby = newLobby()
		local AiListWindow = {
			SetAllyTeam = function(self, allyTeam)
				self.allyTeam = allyTeam
			end,
		}
		window = setmetatable({
			window = { visible = true },
			lobby = lobby,
			AddRow = function(_, buttons, rowID)
				rows[rowID] = buttons[#buttons]
			end,
			AddAi = function(self, name, shortName, version, options)
				local number = self.lobby.statuses[name .. " (1)"] and 2 or 1
				self.lobby:AddAi(
					("%s (%d)"):format(name, number),
					shortName,
					self.allyTeam,
					version,
					options,
					{ side = 1 }
				)
			end,
			ItemInFilter = function()
				return true
			end,
			UpdateFilters = function() end,
			HideWindow = function() end,
		}, { __index = AiListWindow })
		local includedInstructions = {}
		local setCaption = function(self, caption)
			self.caption = caption
		end
		local function newControl(_, control)
			control.SetCaption = setCaption
			control.SetText = function(self, text)
				self.text = text
			end
			if control.name == "mcpCodeButton" then
				codeButtons[control.parent.user] = control
			elseif control.parent and control.parent.shown then
				table.insert(control.parent.shown, control)
			end
			return control
		end
		local env = SpecEnv.new({
			widget = widget,
			WG = {
				Chobby = {
					AiListWindow = AiListWindow,
					PriorityPopup = function()
						return { ClosePopup = function() end }
					end,
					Configuration = {
						gameConfig = {},
						GetFont = function() end,
						GetSideById = function(_, side)
							return { name = side == 0 and "Armada" or "Cortex" }
						end,
					},
				},
				Chili = {
					Image = { New = function() end },
					Button = { New = newControl },
					TextBox = { New = newControl },
					EditBox = { New = newControl },
					ScrollPanel = {
						New = function(_, panel)
							panel.shown = panel.parent.shown -- so that the rows count as the window's
							return panel
						end,
					},
					Window = {
						New = function(_, window)
							window.shown = {}
							function window:ClearChildren()
								self.shown = {}
							end
							function window:Dispose()
								dialog = nil
							end
							dialog = window
							return window
						end,
					},
					ComboBox = {
						New = function(_, box)
							box.SetCaption = setCaption
							box.Dispose = function()
								selector = nil
							end
							selector = box
							return box
						end,
					},
				},
				UserHandler = {
					GetSingleplayerUser = function(name)
						return {
							user = name,
							GetChildByName = function()
								if name == "Chris" then
									return selector
								end
								return codeButtons[name]
							end,
						}
					end,
				},
				LibLobby = { localLobby = lobby, lobby = newLobby() },
			},
			includes = {
				["LuaMenu/mcp_bridge/client_names.lua"] = VFS.Include("modules/mcp_bridge/client_names.lua"),
				["LuaMenu/mcp_bridge/codes.lua"] = VFS.Include("modules/mcp_bridge/codes.lua"),
				["LuaMenu/mcp_bridge/client_setup.lua"] = VFS.Include("modules/mcp_bridge/client_setup.lua"),
				["LuaMenu/mcp_bridge/instructions.lua"] = includedInstructions,
				["LuaMenu/mcp_bridge/picks.lua"] = VFS.Include("modules/mcp_bridge/lobby/picks.lua"),
				["LuaMenu/mcp_bridge/listener.lua"] = {
					new = function(_, callbacks)
						listener = callbacks
						return {
							update = function() end,
							send = function(_, peerID, text)
								sent[peerID] = sent[peerID] or {}
								table.insert(sent[peerID], Json.decode(text))
							end,
							close = function(_, peerID)
								callbacks.onClose(peerID)
							end,
							shutdown = function()
								listener = nil
							end,
						}
					end,
				},
			},
			Spring = {
				GetConfigString = function(name, default)
					return settings[name] or default
				end,
				SetConfigString = function(name, value)
					settings[name] = value
				end,
				GetConfigInt = function(_, default)
					return default
				end,
				SetClipboard = function(text)
					clipboard = text
				end,
				GetGameName = function()
					return gameName
				end,
				GetTimer = function()
					return 0
				end,
				DiffTimers = function()
					return 1
				end,
			},
		})
		local instructions = SpecEnv.include(env, "modules/mcp_bridge/instructions.lua")
		for name, value in pairs(instructions) do
			includedInstructions[name] = value
		end
		env.VFS.GetAvailableAIs = function()
			return { { shortName = "MCPAI" } }
		end
		SpecEnv.include(env, "modules/mcp_bridge/lobby/gui_mcp_ai_list.lua")
		widget:Initialize()
		widget:Update() -- the first has no time to measure from
	end)

	local function connect(peerID, name, clientKey, ownTeam)
		local hello = { type = "hello", protocol = 2, name = name, client_key = clientKey, own_team = ownTeam }
		listener.onLine(peerID, Json.encode(hello))
	end

	local function openAiList(allyTeam)
		window:SetAllyTeam(allyTeam)
	end

	local function click(rowID)
		local button = rows[rowID]
		button.OnClick[1](button)
	end

	---@return table[] messages that the client got since the last call
	local function read(peerID)
		widget:Update()
		local messages = sent[peerID] or {}
		sent[peerID] = {}
		return messages
	end

	local function choose(item)
		widget:Update()
		selector.OnSelect[1](selector, table.getKeyOf(selector.items, item))
		widget:Update()
	end

	---@return string? code on the player's row
	local function getOwnCode()
		widget:Update()
		return selector.caption:match("^AI help: code (%w+)$")
	end

	---@return string? code on the row of the AI
	local function getCode(aiName)
		widget:Update()
		return codeButtons[aiName].caption:match("^Code (%w+)$")
	end

	---@return string text of the open window
	local function readDialog()
		widget:Update()
		local texts = {}
		for _, control in ipairs(dialog.shown) do
			texts[#texts + 1] = control.text or control.caption
		end
		return table.concat(texts, "\n")
	end

	local function press(caption)
		for _, button in ipairs(dialog.shown) do
			if button.caption == caption then
				button.OnClick[1](button)
				return
			end
		end
		error("no button " .. caption)
	end

	describe("a code", function()
		it("connects a chat to the player, from a window that says when it has joined", function()
			choose("Connect a chat...")
			local code = getOwnCode()
			assert.are.equal(4, #code)
			assert.is_truthy(readDialog():find("Waiting for a chat", 1, true))
			press("Copy message")
			assert.is_truthy(clipboard:find(code, 1, true))

			connect(1, "red", code)
			assert.is_truthy(readDialog():find('"red" is connected', 1, true))
			assert.are.equal("AI help: red", selector.caption)
			assert.are.equal("helper", read(1)[2].lobby.role)
			lobbyListeners.OnBattleAboutToStart()
			assert.are.equal(code, lobby.modoptions.mcp_player_client)
		end)

		it("connects a chat to an AI, which shows who plays it", function()
			openAiList(1)
			click("mcp:any")
			local code = getCode("AI over MCP (1)")
			assert.is_truthy(readDialog():find("Code: " .. code, 1, true))
			assert.are_not.equal(getOwnCode(), code)
			connect(1, "red", code)
			assert.are.equal("AI over MCP (1)", read(1)[2].lobby.name)
			assert.are.equal("red", codeButtons["AI over MCP (1)"].caption)
			assert.are.equal(code, lobby.statuses["AI over MCP (1)"].aiOptions.mcp_client)
		end)

		it("is different for two AIs on one team", function()
			openAiList(1)
			click("mcp:any")
			click("mcp:any")
			local first, second = getCode("AI over MCP (1)"), getCode("AI over MCP (2)")
			assert.are_not.equal(first, second)
			connect(1, "red", first)
			connect(2, "blue", second)
			assert.are.equal("AI over MCP (1)", read(1)[2].lobby.name)
			assert.are.equal("AI over MCP (2)", read(2)[2].lobby.name)
		end)

		it("is for one chat", function()
			local code = getOwnCode()
			connect(1, "red", code)
			connect(2, "blue", code)
			assert.are.equal("rejected", sent[2][1].type)
			listener.onClose(1)
			connect(3, "blue", code)
			assert.are.equal("helper", read(3)[2].lobby.role)
		end)

		it("ends when the player wants another chat, or nobody", function()
			local code = getOwnCode()
			connect(1, "red", code)
			read(1)
			choose("Connect a chat...")
			press("Connect another chat")
			assert.are_not.equal(code, getOwnCode())
			local seat = read(1)[1]
			assert.is_nil(seat.lobby)
			assert.is_truthy(seat.reason:find("No player or AI in the lobby has the code " .. code, 1, true))
			choose("Nobody")
			assert.are.equal("AI help: nobody", selector.caption)
		end)

		it("comes to an AI that was added without one", function()
			lobby:AddAi("MCPAI (1)", "MCPAI", 1)
			lobby:AddAi("SimpleAI (1)", "SimpleAI", 1)
			assert.are.equal(4, #getCode("MCPAI (1)"))
			assert.is_nil(codeButtons["SimpleAI (1)"])
		end)
	end)

	describe("the instructions", function()
		---@return string[] rows with text
		local function readRows()
			local texts = {}
			for _, control in ipairs(dialog.shown) do
				if control.objectOverrideFont == nil and control.height == 28 and control.text ~= "" then
					texts[#texts + 1] = control.text
				end
			end
			return texts
		end

		---Opens the window of a player or AI, and replaces all the rows.
		local function write(open, text, button)
			open()
			press("Instructions")
			local isFirst = true
			for _, control in ipairs(dialog.shown) do
				if control.height == 28 then
					control:SetText(isFirst and text or "")
					isFirst = false
				end
			end
			press(button)
		end

		local function getInstructions(peerID)
			local messages = read(peerID)
			return messages[#messages].lobby.instructions
		end

		local function openAi(number)
			return function()
				widget:Update()
				codeButtons[("AI over MCP (%d)"):format(number)].OnMouseDown[1]()
			end
		end

		it("are the player's to edit for their own chat, which hears of it", function()
			connect(1, "red", getOwnCode())
			assert.is_truthy(getInstructions(1):find("carry out their orders", 1, true))
			write(function()
				choose("Connect a chat...")
			end, "Only scout.", "Save")
			assert.are.equal("Only scout.", getInstructions(1))
			assert.is_truthy(readDialog():find("Connect a chat to your own player", 1, true))
			press("Instructions")
			assert.are.same({ "Only scout." }, readRows())
			press("Default text")
			assert.is_true(#readRows() > 3)
			press("Cancel")
			assert.are.same({}, read(1))
		end)

		it("can differ for each AI, or be the same for all", function()
			openAiList(1)
			click("mcp:any")
			click("mcp:any")
			connect(1, "red", getCode("AI over MCP (1)"))
			connect(2, "blue", getCode("AI over MCP (2)"))
			read(1)
			read(2)
			write(openAi(1), "Rush.\nThen defend.", "Save for this AI")
			assert.are.equal("Rush.\nThen defend.", getInstructions(1))
			assert.are.same({}, read(2))
			write(openAi(2), "Turtle.", "Save for all AIs")
			assert.are.equal("Turtle.", getInstructions(1))
			assert.are.equal("Turtle.", getInstructions(2))
		end)

		it("stay with an AI that gets another chat, and with its clones", function()
			openAiList(1)
			click("mcp:any")
			write(openAi(1), "Rush.", "Save for this AI")
			local first = lobby.statuses["AI over MCP (1)"]
			connect(1, "red", first.aiOptions.mcp_client)
			openAi(1)()
			press("Connect another chat")
			lobby:AddAi("AI over MCP (3)", "MCPAI", 1, nil, lobby.statuses["AI over MCP (1)"].aiOptions, { side = 1 })
			widget:Update()
			connect(2, "blue", getCode("AI over MCP (1)"))
			connect(3, "green", getCode("AI over MCP (2)"))
			assert.are.equal("Rush.", getInstructions(2))
			assert.are.equal("Rush.", getInstructions(3))
		end)
	end)

	it("tells a client that there is no team yet, once", function()
		connect(1, "claude-code", "abc")
		local messages = read(1)
		assert.are.equal("welcome", messages[1].type)
		assert.are.equal("seat", messages[2].type)
		assert.is_nil(messages[2].team_id)
		assert.is_nil(messages[2].lobby)
		assert.are.same({}, read(1))
	end)

	it("lists the clients that are connected, also those that come while it is open", function()
		openAiList(1)
		connect(1, "claude-code", "abc")
		connect(2, "claude-code", "def")
		assert.are.equal("claude-code (MCP)", rows["mcp:abc"].caption)
		assert.are.equal("claude-code 2 (MCP)", rows["mcp:def"].caption)
		assert.is_true(window:ItemInFilter("mcp:abc"))
		listener.onClose(1)
		assert.is_false(window:ItemInFilter("mcp:abc"))
		assert.is_true(window:ItemInFilter("mcp:any"))
		assert.is_true(window:ItemInFilter("SimpleAI"))
	end)

	it("tells a client when it is picked, moved and removed", function()
		connect(1, "red", "abc")
		read(1)
		openAiList(1)
		click("mcp:abc")
		local seat = read(1)[1]
		assert.is_truthy(seat.lobby.instructions:find("play to win", 1, true))
		seat.lobby.instructions = nil
		assert.is_truthy(seat.reason:find('to play as "red (1)", on Team 2', 1, true))
		assert.are.same({
			role = "ai",
			name = "red (1)",
			team = 2,
			faction = "Cortex",
			map = "Isthmus",
			players = {
				{ name = "Chris", team = 1, faction = "Armada", is_ai = false },
				{ name = "red (1)", team = 2, faction = "Cortex", is_ai = true },
			},
		}, seat.lobby)

		lobby.statuses["red (1)"].allyNumber = 0
		assert.are.equal(1, read(1)[1].lobby.team)
		lobby:RemoveAi("red (1)")
		assert.is_nil(read(1)[1].lobby)
	end)

	it("gives a client one team at most", function()
		connect(1, "red", "abc")
		connect(2, "blue", "def")
		openAiList(1)
		click("mcp:abc")
		click("mcp:abc")
		assert.are.same({ "red (1)" }, lobby.battleAis)
		openAiList(1)
		assert.are.equal("red (plays on Team 2)", rows["mcp:abc"].caption)

		choose("red (plays on Team 2)")
		assert.is_truthy(getOwnCode())
		choose("blue")
		assert.are.equal("AI help: blue", selector.caption)
		openAiList(1)
		assert.are.equal("blue (helps you)", rows["mcp:def"].caption)
		click("mcp:def")
		assert.are.same({ "red (1)" }, lobby.battleAis)
	end)

	it("takes the client from a clone of its AI", function()
		connect(1, "red", "abc")
		openAiList(1)
		click("mcp:abc")
		lobby:AddAi("red (2)", "MCPAI", 1, nil, lobby.statuses["red (1)"].aiOptions, { side = 1 })
		widget:Update()
		assert.are.same({ "red (1)", "AI over MCP (1)" }, lobby.battleAis)
		assert.are.equal(4, #getCode("AI over MCP (1)"))
		assert.are.equal(1, lobby.statuses["AI over MCP (1)"].allyNumber)
	end)

	describe("the selector on the player's row", function()
		it("picks the client that helps the player, and tells it and the match", function()
			connect(1, "red", "abc")
			read(1)
			choose("red")
			local pick = read(1)[1].lobby
			assert.are.equal("helper", pick.role)
			assert.are.equal("Chris", pick.name)
			lobbyListeners.OnBattleAboutToStart()
			assert.are.equal("abc", lobby.modoptions.mcp_player_client)
		end)

		it("says when the client has gone, and gives the player to no other", function()
			connect(1, "red", "abc")
			choose("red")
			assert.are.equal("AI help: red", selector.caption)
			listener.onClose(1)
			widget:Update()
			assert.are.equal("AI help: red (offline)", selector.caption)

			choose("Nobody")
			connect(2, "blue", "def", true) -- asks to help
			widget:Update()
			assert.are.equal("AI help: nobody", selector.caption)
			lobbyListeners.OnBattleAboutToStart()
			assert.are.equal("none", lobby.modoptions.mcp_player_client)
		end)

		it("is gone while the player spectates, who then has no team to share", function()
			connect(1, "red", "abc")
			choose("red")
			lobby.statuses.Chris.isSpectator = true
			read(1)
			assert.is_nil(selector)
			lobby.statuses.Chris.isSpectator = false
			assert.are.equal("helper", read(1)[1].lobby.role)
		end)
	end)

	it("lists nothing in a lobby with other players", function()
		lobby.name = "teiserver"
		openAiList(1)
		widget:Update()
		assert.are.same({}, rows)
		assert.is_nil(selector)
	end)

	it("leaves the port to the match", function()
		lobbyListeners.OnBattleAboutToStart()
		assert.is_nil(listener)
		gameName = "BAR"
		openAiList(1)
		assert.is_nil(listener)
		gameName = ""
		widget:ActivateMenu()
		assert.is_not_nil(listener)
	end)
end)
