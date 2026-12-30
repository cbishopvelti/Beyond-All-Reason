-- A line-based, non-blocking TCP client. The engine restricts Lua listeners, so the game dials the server.

local HOST = "127.0.0.1"
local RETRY_SECONDS = 3
local CONNECT_TIMEOUT_SECONDS = 5
local MAX_LINE_BYTES = 1024 * 1024
local ALREADY_CONNECTED = "already connected"

---@class McpConnection
---@field private port integer
---@field private callbacks McpConnectionCallbacks
---@field private client table?
---@field private open boolean
---@field private wait number seconds until the next attempt, or until this one is given up
---@field private inbound string[]
---@field private inboundBytes integer
---@field private outbound string
local Connection = {}
Connection.__index = Connection

---@class McpConnectionCallbacks
---@field onOpen fun()
---@field onLine fun(line: string)
---@field onClose fun()

---@param port integer
---@param callbacks McpConnectionCallbacks
---@return McpConnection
function Connection.new(port, callbacks)
	return setmetatable({
		port = port,
		callbacks = callbacks,
		client = nil,
		open = false,
		wait = 0,
		inbound = {},
		inboundBytes = 0,
		outbound = "",
	}, Connection)
end

function Connection:close()
	local wasOpen = self.open
	if self.client then
		self.client:close()
	end
	self.client = nil
	self.open = false
	self.wait = RETRY_SECONDS
	self.inbound = {}
	self.inboundBytes = 0
	self.outbound = ""
	if wasOpen then
		self.callbacks.onClose()
	end
end

---@private
function Connection:dial()
	local client = socket.tcp()
	if not client then
		self.wait = RETRY_SECONDS
		return
	end
	client:settimeout(0)
	self.client = client
	self.wait = CONNECT_TIMEOUT_SECONDS
	local connected, err = client:connect(HOST, self.port)
	if not connected and err ~= "timeout" and err ~= ALREADY_CONNECTED then
		self:close()
	end
end

---@private
function Connection:finishDialing()
	local _, writable = socket.select(nil, { self.client }, 0)
	if not writable or not writable[1] then
		if self.wait <= 0 then
			self:close()
		end
		return
	end
	-- a refused connection also turns writable, but has no peer
	if not self.client:getpeername() then
		self:close()
		return
	end
	self.open = true
	self.callbacks.onOpen()
end

---@private
function Connection:flush()
	if self.outbound == "" then
		return
	end
	local lastByte, err, partialByte = self.client:send(self.outbound)
	self.outbound = self.outbound:sub((lastByte or partialByte or 0) + 1)
	if err and err ~= "timeout" then
		self:close()
	end
end

---@private
function Connection:receive()
	local data, err, partial = self.client:receive("*a")
	data = data or partial or ""
	while self.open and data ~= "" do
		local lineEnd = data:find("\n", 1, true)
		local piece = lineEnd and data:sub(1, lineEnd - 1) or data
		self.inbound[#self.inbound + 1] = piece
		self.inboundBytes = self.inboundBytes + #piece
		if self.inboundBytes > MAX_LINE_BYTES then
			self:close()
			return
		end
		if not lineEnd then
			break
		end
		local line = table.concat(self.inbound)
		self.inbound = {}
		self.inboundBytes = 0
		data = data:sub(lineEnd + 1)
		self.callbacks.onLine(line)
	end
	if self.open and err and err ~= "timeout" then
		self:close()
	end
end

---@param line string without the newline
function Connection:send(line)
	if self.open then
		self.outbound = self.outbound .. line .. "\n"
		self:flush()
	end
end

---@param deltaTime number seconds since the last call
function Connection:update(deltaTime)
	self.wait = self.wait - deltaTime
	if not self.client then
		if self.wait <= 0 then
			self:dial()
		end
	elseif not self.open then
		self:finishDialing()
	else
		self:flush()
		if self.open then
			self:receive()
		end
	end
end

return Connection
