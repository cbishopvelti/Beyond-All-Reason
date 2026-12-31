local SpecEnv = VFS.Include("spec/support/spec_env.lua")

local MY_TEAM = 0

describe("MCP bridge scripts", function()
	local scripts ---@type McpScripts
	local mine ---@type UnitID[] what the group's script may command
	local given ---@type table[]
	local events ---@type table[]
	local frame ---@type integer
	local milliseconds ---@type number what the clock shows
	local secondsPerQuery ---@type number
	local canScript ---@type string? why not
	local isScripted ---@type table<string, boolean>

	before_each(function()
		mine, given, events, frame, milliseconds = { 1, 2 }, {}, {}, 3000, 0
		secondsPerQuery, canScript, isScripted = 0, nil, {}
		local env = SpecEnv.new({
			Game = { gameSpeed = 30 },
			Spring = {
				GetGameFrame = function()
					return frame, 0
				end,
				GetTimer = function()
					return milliseconds
				end,
				DiffTimers = function(a, b)
					return a - b
				end,
				GetUnitDefID = function(unitID)
					return unitID == 50 and 7 or nil
				end,
				GetUnitPosition = function(unitID)
					return unitID, 0, 0
				end,
			},
			includes = {
				["modules/mcp_bridge/orders.lua"] = {
					give_orders = function(teamID, params)
						assert.are.equal(MY_TEAM, teamID)
						local results = {}
						for i, order in ipairs(params.orders) do
							given[#given + 1] = order
							local isKnown = order.command ~= "fly"
							results[i] = { ok = isKnown, error = not isKnown and "Unknown command: fly" or nil }
						end
						return { results = results }
					end,
				},
				["modules/mcp_bridge/queries.lua"] = {
					get_summary = function(teamID)
						milliseconds = milliseconds + secondsPerQuery * 1000
						return { team_id = teamID }
					end,
					get_unit = function(_, params)
						if params.unit_id ~= 1 then
							return nil, "Unit is not visible"
						end
						return { health = ("abc"):rep(2) }
					end,
				},
				["modules/mcp_bridge/standing_orders/troops.lua"] = {
					GetEnemies = function()
						return { 60, 50 }
					end,
					GetDefType = function()
						return { name = "armmex", range = 0, isMobile = false }
					end,
					GetDistance = function(unitID, x)
						return math.abs(unitID - x)
					end,
				},
			},
		})
		local Scripts = SpecEnv.include(env, "modules/mcp_bridge/scripts/runner.lua")
		local groups = {
			canScript = function()
				return canScript == nil, canScript
			end,
			isScripted = function(_, name)
				return isScripted[name] == true
			end,
			setScripted = function(_, name, value)
				isScripted[name] = value
			end,
			getScripted = function()
				return mine
			end,
			onScriptOrder = function() end,
		}
		scripts = Scripts.new(MY_TEAM, groups)
		scripts:connect(function(event)
			events[#events + 1] = event
		end)
	end)

	local function run(code, args, group)
		return scripts:run({ group = group or "army", code = code, args = args })
	end

	local function tick(frames)
		for _ = 1, frames or 1 do
			frame = frame + 1
			scripts:tick(frame, 2)
		end
	end

	local function failure(code)
		local result, err = run(code)
		assert.is_nil(result)
		return err
	end

	it("gives orders for its own units, and waits between them", function()
		assert.are.same(
			{ group = "army", state = "running" },
			run(
				[[
				give_orders({ command = "move", x = args.x, z = 1 })
				wait(1)
				give_orders({ { command = "stop", unit_ids = { 2, 99 } } })]],
				{ x = 5 }
			)
		)
		assert.are.same({ { command = "move", x = 5, z = 1, unit_ids = { 1, 2 } } }, given)
		tick(29)
		assert.are.equal(1, #given)
		tick(1)
		assert.are.same({ 2 }, given[2].unit_ids)
		assert.are.same({ { event = "script_ended", group = "army" } }, events)
		assert.is_false(isScripted.army)
	end)

	it("tells what is wrong, and in which line", function()
		assert.matches("script:2:", failure("local a = 1\nlocal b = = 2"))
		assert.matches("script:2: attempt to index", failure("local a\nlocal b = a.x"))
		assert.matches("script:1: get_unit: Unit is not visible", failure("get_unit({ unit_id = 9 })"))
		assert.matches("script:1: wait_for: there is no event dinner", failure('wait_for("dinner")'))
		assert.matches("no other group", failure('give_orders({ command = "stop", group = "b" })'))
		run("wait(1)\nerror('late')")
		tick(30)
		assert.are.same({ { event = "script_failed", group = "army", error = "script:2: late" } }, events)
		assert.are.same({ running = {} }, scripts:list())
	end)

	it("stops scripts that would freeze the game", function()
		for _, code in ipairs({
			"while true do end",
			"local t = {} while true do t[#t + 1] = {} end",
			"local s = 'x' while true do s = s .. s end",
			"local function f() return f() end f()",
		}) do
			assert.matches("without wait", failure(code))
		end
	end)

	it("keeps scripts from everything else", function()
		for _, name in ipairs({
			"Spring",
			"VFS",
			"io",
			"os",
			"debug",
			"_G",
			"require",
			"loadstring",
			"getfenv",
			"setfenv",
			"getmetatable",
			"setmetatable",
			"pcall",
			"coroutine",
			"WG",
			"GG",
		}) do
			assert.matches("ended", run("assert(" .. name .. " == nil)").state)
		end
		assert.matches("'rep'", failure("local s = ('x'):rep(1e9)"))
		assert.matches("'gsub'", failure("local s = ('x'):gsub('x', 'y')"))
		assert.matches("Lua source text", failure("\27Lua"))
		run("math.floor = nil string.format = nil my_units()[1] = 77")
		assert.are.equal("x1", ("x%d"):format(math.floor(1.5)))
		assert.are.same({ 1, 2 }, mine)
	end)

	it("lets the game use all of a text's methods while a script waits for its answer", function()
		assert.is_truthy(run("assert(get_unit({ unit_id = 1 }).health == 'abcabc')"))
		failure("error('x')")
		assert.are.equal("xx", ("x"):rep(2))
	end)

	it("wakes a script for the event that it waits for", function()
		run([[
			local news = wait_for("under_attack", 60)
			tell(news.name)
			tell(tostring(wait_for("under_attack", 1)))]])
		scripts:onEvent({ event = "enemy_spotted", name = "armflash" })
		tick(5)
		assert.are.same({}, events)
		scripts:onEvent({ event = "under_attack", name = "armllt" })
		tick(1)
		assert.are.equal("armllt", events[1].text)
		tick(30)
		assert.are.equal("nil", events[2].text)
	end)

	it("goes on in the next frame after slow queries, and shares the time", function()
		secondsPerQuery = 0.0015
		run("while true do get_summary() end")
		run("while true do get_summary() end", nil, "b")
		milliseconds = 0
		tick(1)
		assert.are.equal(3, milliseconds) -- one query each, and the second passes the limit
		run("while true do get_summary() end", nil, "c")
		milliseconds = 0
		tick(3)
		assert.are.equal(9, milliseconds)
		assert.are.equal(3, #scripts:list().running)
	end)

	it("limits orders and messages", function()
		run([[while true do give_orders({ command = "stop" }) end]])
		assert.are.equal(100, #given)
		tick(29)
		assert.are.equal(100, #given)
		tick(1)
		assert.are.equal(200, #given)
		run("while true do tell('hi') wait(1) end")
		tick(600)
		assert.are.equal(5, #events)
		tick(1400)
		assert.are.equal(10, #events)
	end)

	it("says why orders failed", function()
		run([[give_orders({ command = "fly" }) wait(100)]])
		assert.are.equal("Unknown command: fly", scripts:list().running[1].problem)
		mine = {}
		assert.is_nil(run([[give_orders({ command = "fly" }) wait(100)]]).problem)
	end)

	it("lists the enemies in sight, nearest first", function()
		run([[for _, e in ipairs(enemies_near(50, 0, 100)) do tell(e.unit_id .. (e.name or "?") .. e.distance) end]])
		assert.are.equal("50armmex0", events[1].text)
		assert.are.equal("60?10", events[2].text)
	end)

	it("replaces, stops and forgets scripts", function()
		run("while true do wait(1) tell('a') end")
		run("while true do wait(1) tell('b') end")
		tick(30)
		assert.are.equal("b", events[1].text)
		assert.are.same({ group = "army", state = "stopped" }, scripts:stop({ group = "army" }))
		tick(60)
		assert.are.equal(1, #events)
		assert.is_nil(scripts:stop({ group = "army" }))
		run("while true do wait(1) end")
		isScripted.army = nil -- the group was disbanded
		tick(60)
		assert.are.same({ running = {} }, scripts:list())
		canScript = "no such group"
		assert.are.equal("no such group", failure("wait(1)"))
	end)
end)
