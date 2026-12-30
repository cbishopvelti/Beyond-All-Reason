local SpecEnv = VFS.Include("spec/support/spec_env.lua")

describe("MCP bridge connection", function()
	local server ---@type table<string, any> what the far end does, and what it was sent
	local clientsMade ---@type integer
	local lines ---@type string[]
	local opened, closed ---@type integer, integer
	local connection ---@type McpConnection

	local function newClient()
		clientsMade = clientsMade + 1
		return {
			settimeout = function() end,
			connect = function()
				return nil, "timeout"
			end,
			getpeername = function()
				return server.accepts and "127.0.0.1" or nil
			end,
			send = function(_, data)
				local taken = math.min(#data, server.sendWindow)
				server.received = server.received .. data:sub(1, taken)
				if taken < #data then
					return nil, "timeout", taken
				end
				return taken
			end,
			receive = function()
				local data = server.outgoing
				server.outgoing = ""
				return nil, server.hungUp and "closed" or "timeout", data
			end,
			close = function() end,
		}
	end

	before_each(function()
		server = { accepts = true, writable = true, sendWindow = 1e6, received = "", outgoing = "", hungUp = false }
		clientsMade, lines, opened, closed = 0, {}, 0, 0
		local env = SpecEnv.new({
			socket = {
				tcp = newClient,
				select = function(_, writable)
					return {}, server.writable and writable or {}
				end,
			},
		})
		local Connection = SpecEnv.include(env, "modules/mcp_bridge/connection.lua")
		connection = Connection.new(1, {
			onOpen = function()
				opened = opened + 1
			end,
			onLine = function(line)
				lines[#lines + 1] = line
			end,
			onClose = function()
				closed = closed + 1
			end,
		})
	end)

	local function connect()
		connection:update(0)
		connection:update(0)
	end

	it("opens once the server accepts", function()
		connect()
		assert.equal(1, opened)
	end)

	it("tries again some seconds after a refusal, without reporting an open or a close", function()
		server.accepts = false
		connect()
		connection:update(0.1)
		assert.equal(1, clientsMade)

		server.accepts = true
		connection:update(5)
		connection:update(0)
		assert.equal(2, clientsMade)
		assert.equal(1, opened)
		assert.equal(0, closed)
	end)

	it("gives up on an attempt that never resolves", function()
		server.writable = false
		connect()
		connection:update(10)
		server.writable = true
		connection:update(10)
		connection:update(0)
		assert.equal(2, clientsMade)
		assert.equal(1, opened)
	end)

	it("splits what arrives into lines, whatever the packets were", function()
		connect()
		server.outgoing = "one\ntw"
		connection:update(0)
		server.outgoing = "o\nthree\n"
		connection:update(0)
		assert.same({ "one", "two", "three" }, lines)
	end)

	it("sends the rest later when the socket takes only part of a line", function()
		connect()
		server.sendWindow = 4
		connection:send("abcdefg")
		assert.equal("abcd", server.received)
		connection:update(0)
		assert.equal("abcdefg\n", server.received)
	end)

	it("delivers the last lines before it reports the server gone", function()
		connect()
		server.outgoing, server.hungUp = "bye\n", true
		connection:update(0)
		assert.same({ "bye" }, lines)
		assert.equal(1, closed)
	end)

	it("closes on a line that never ends", function()
		connect()
		server.outgoing = string.rep("x", 1024 * 1024 + 1)
		connection:update(0)
		assert.equal(1, closed)
		assert.same({}, lines)
	end)
end)
