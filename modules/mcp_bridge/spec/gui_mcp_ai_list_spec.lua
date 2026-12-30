local SpecEnv = VFS.Include("spec/support/spec_env.lua")

describe("MCP AI List, the lobby add-on", function()
	local widget ---@type table<string, any>
	local listener ---@type McpListenerCallbacks? called as the clients would, nil while nobody listens
	local sent ---@type table[]
	local window ---@type table the lobby's Choose AI window
	local added ---@type table[] what AddAi got
	local rows ---@type table<string, table> buttons by row ID
	local lobbyListeners ---@type table<string, function>
	local gameName ---@type string empty in the menu

	before_each(function()
		widget, listener, sent, added, rows, lobbyListeners, gameName = {}, nil, {}, {}, {}, {}, ""
		local AiListWindow = { SetAllyTeam = function() end }
		local lobby = {
			AddListener = function(_, event, func)
				lobbyListeners[event] = func
			end,
		}
		window = setmetatable({
			window = { visible = true },
			lobby = {
				name = "singleplayer",
				battleAis = {},
				GetMyBattleID = function() end,
				GetBattle = function()
					return { gameName = "BAR" }
				end,
				GetUserBattleStatus = function(_, name)
					return { aiOptions = added[name] }
				end,
			},
			AddRow = function(_, buttons, rowID)
				rows[rowID] = buttons[#buttons]
			end,
			AddAi = function(self, name, shortName, _, options)
				table.insert(self.lobby.battleAis, name)
				added[name] = options or {}
				added[#added + 1] = { name = name, shortName = shortName, options = options }
			end,
			ItemInFilter = function()
				return true
			end,
			UpdateFilters = function() end,
			HideWindow = function() end,
		}, { __index = AiListWindow })
		local env = SpecEnv.new({
			widget = widget,
			WG = {
				Chobby = {
					AiListWindow = AiListWindow,
					Configuration = { gameConfig = {}, GetFont = function() end },
				},
				Chili = {
					Image = { New = function() end },
					Button = {
						New = function(_, button)
							button.SetCaption = function(self, caption)
								self.caption = caption
							end
							return button
						end,
					},
				},
				LibLobby = { localLobby = lobby, lobby = lobby },
			},
			includes = {
				["LuaMenu/mcp_bridge/client_names.lua"] = VFS.Include("modules/mcp_bridge/client_names.lua"),
				["LuaMenu/mcp_bridge/listener.lua"] = {
					new = function(_, callbacks)
						listener = callbacks
						return {
							send = function(_, _, text)
								sent[#sent + 1] = Json.decode(text)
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
			},
		})
		env.VFS.GetAvailableAIs = function()
			return { { shortName = "MCPAI" } }
		end
		SpecEnv.include(env, "modules/mcp_bridge/lobby/gui_mcp_ai_list.lua")
		widget:Initialize()
	end)

	local function connect(peerID, name, clientKey)
		local hello = { type = "hello", protocol = 2, name = name, client_key = clientKey }
		listener.onLine(peerID, Json.encode(hello))
	end

	local function click(rowID)
		local button = rows[rowID]
		button.OnClick[1](button)
	end

	it("tells a client that there is no team yet", function()
		connect(1, "claude-code", "abc")
		assert.are.equal("welcome", sent[1].type)
		assert.are.equal("seat", sent[2].type)
		assert.is_nil(sent[2].team_id)
	end)

	it("lists the clients that are connected, also those that come while it is open", function()
		window:SetAllyTeam(1)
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

	it("adds the chosen client once, and an unnamed one any number of times", function()
		connect(1, "claude-code", "abc")
		window:SetAllyTeam(1)
		click("mcp:abc")
		click("mcp:abc")
		assert.are.same(
			{ { name = "claude-code", shortName = "MCPAI", options = { mcp_client = "abc" } } },
			{ unpack(added) }
		)
		window:SetAllyTeam(1)
		assert.are.equal("claude-code (already has a team)", rows["mcp:abc"].caption)
		click("mcp:any")
		click("mcp:any")
		assert.are.equal(3, #added)
		assert.is_nil(added[3].options)
	end)

	it("lists nothing in a lobby with other players", function()
		window.lobby.name = "teiserver"
		window:SetAllyTeam(1)
		assert.are.same({}, rows)
	end)

	it("leaves the port to the match", function()
		lobbyListeners.OnBattleAboutToStart()
		assert.is_nil(listener)
		gameName = "BAR"
		window:SetAllyTeam(1)
		assert.is_nil(listener)
		gameName = ""
		widget:ActivateMenu()
		assert.is_not_nil(listener)
	end)
end)
