local SpecEnv = VFS.Include("spec/support/spec_env.lua")

describe("MCP AI List, the lobby add-on", function()
	local widget ---@type table<string, any>
	local listener ---@type McpListenerCallbacks? called as the clients would, nil while nobody listens
	local sent ---@type table<integer, table[]> by connection
	local lobby ---@type table the skirmish: Chris on the first team
	local window ---@type table the lobby's Choose AI window
	local rows ---@type table<string, table> buttons by row ID
	local selector ---@type table? on the player's row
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
		selector = nil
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
				self.lobby:AddAi(name .. " (1)", shortName, self.allyTeam, version, options, { side = 1 })
			end,
			ItemInFilter = function()
				return true
			end,
			UpdateFilters = function() end,
			HideWindow = function() end,
		}, { __index = AiListWindow })
		local setCaption = function(self, caption)
			self.caption = caption
		end
		local env = SpecEnv.new({
			widget = widget,
			WG = {
				Chobby = {
					AiListWindow = AiListWindow,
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
					Button = {
						New = function(_, button)
							button.SetCaption = setCaption
							return button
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
					GetSingleplayerUser = function()
						return {
							GetChildByName = function()
								return selector
							end,
						}
					end,
				},
				LibLobby = { localLobby = lobby, lobby = newLobby() },
			},
			includes = {
				["LuaMenu/mcp_bridge/client_names.lua"] = VFS.Include("modules/mcp_bridge/client_names.lua"),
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
				GetConfigInt = function(_, default)
					return default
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
		assert.are.equal("AI help: whoever asks", selector.caption)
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
		assert.is_nil(lobby.statuses["AI over MCP (1)"].aiOptions)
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

		it("starts with the first client that asks, unless the player wants nobody", function()
			connect(1, "red", "abc", true)
			widget:Update()
			assert.are.equal("AI help: red", selector.caption)
			listener.onClose(1)
			widget:Update()
			assert.are.equal("AI help: red (offline)", selector.caption)

			choose("Nobody")
			connect(2, "blue", "def", true)
			widget:Update()
			assert.are.equal("AI help: nobody", selector.caption)
			lobbyListeners.OnBattleAboutToStart()
			assert.are.equal("none", lobby.modoptions.mcp_player_client)
		end)

		it("leaves the match without a word of it while anyone may help, also after another pick", function()
			lobby.modoptions.mcp_player_client = "abc"
			lobbyListeners.OnBattleAboutToStart()
			assert.is_nil(lobby.modoptions.mcp_player_client)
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
