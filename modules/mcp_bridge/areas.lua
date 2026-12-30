-- Gathers units or features into areas, because an LLM pays for every row it reads.

local unitKinds = require("modules/mcp_bridge/unit_kinds")

local UNIT_RADIUS = 1000 -- elmos
local FEATURE_RADIUS = 400
local UNKNOWN_UNIT = "unknown"
local NO_ORDER = "none"

---@class McpAreaOptions
---@field limit integer how many areas to give
---@field isNearestFirst boolean the rows are sorted, so keep their sequence; otherwise the largest area comes first

---@param rows table[] each with `x` and `z`
---@param radius number how far a row may be from the first one of its area
---@param options McpAreaOptions
---@return table[][] areas
---@return true? truncated
local function gather(rows, radius, options)
	local areas = {}
	for _, row in ipairs(rows) do
		local home
		for _, area in ipairs(areas) do
			if math.distance2dSquared(row.x, row.z, area[1].x, area[1].z) <= radius * radius then
				home = area
				break
			end
		end
		if home then
			home[#home + 1] = row
		else
			areas[#areas + 1] = { row }
		end
	end
	if not options.isNearestFirst then
		table.sort(areas, function(a, b)
			if #a ~= #b then
				return #a > #b
			end
			return a[1].x < b[1].x or (a[1].x == b[1].x and a[1].z < b[1].z)
		end)
	end
	local isTruncated = #areas > options.limit or nil
	for i = #areas, options.limit + 1, -1 do
		areas[i] = nil
	end
	return areas, isTruncated
end

---@param rows table[]
---@param key string
---@return number
local function sum(rows, key)
	local total = 0.0
	for _, row in ipairs(rows) do
		total = total + (row[key] or 0)
	end
	return total
end

---@param rows table[]
---@return { x: integer, z: integer }
local function getCentre(rows)
	return {
		x = math.floor(sum(rows, "x") / #rows + 0.5),
		z = math.floor(sum(rows, "z") / #rows + 0.5),
	}
end

---@param counts table<string, integer>?
---@param key string
---@return table<string, integer>
local function count(counts, key)
	counts = counts or {}
	counts[key] = (counts[key] or 0) + 1
	return counts
end

---Whether the unit can be sent somewhere or told to build.
---@param unitDefID UnitDefID
---@return boolean
local function takesOrders(unitDefID)
	return unitKinds.GetKind(unitDefID) == "factory" or UnitDefs[unitDefID].speed > 0
end

---@class McpUnitAreaOptions : McpAreaOptions
---@field isOwn boolean own units that take orders come with their IDs and orders
---@field withIDs boolean every unit comes with its ID

---@param rows table[] as list_units gives them
---@param options McpUnitAreaOptions
---@return table[]
---@return true? truncated
local function describeUnits(rows, options)
	local described = {}
	local areas, isTruncated = gather(rows, UNIT_RADIUS, options)
	for i, area in ipairs(areas) do
		local entry = getCentre(area) ---@type table<string, any>
		local units = {}
		local health, healthRows = 0.0, 0
		for _, row in ipairs(area) do
			local name = row.name or UNKNOWN_UNIT
			local isOrdered = options.isOwn and takesOrders(UnitDefNames[name].id)
			if options.withIDs or isOrdered then
				units[name] = units[name] or {}
				table.insert(units[name], row.unit_id)
			else
				count(units, name)
			end
			if row.build_progress then
				entry.unfinished = count(entry.unfinished, name)
			elseif row.name then
				health, healthRows = health + (row.health or 1), healthRows + 1
				if isOrdered then
					entry.orders = count(entry.orders, row.order or NO_ORDER)
				end
			end
		end
		entry.units = units
		local meanHealth = healthRows > 0 and math.floor(health / healthRows * 100 + 0.5) / 100 or 1
		if meanHealth < 1 then
			entry.health = meanHealth
		end
		described[i] = entry
	end
	return described, isTruncated
end

---@param rows table[] as list_features gives them
---@param options McpAreaOptions
---@return table[]
---@return true? truncated
local function describeFeatures(rows, options)
	local described = {}
	local areas, isTruncated = gather(rows, FEATURE_RADIUS, options)
	for i, area in ipairs(areas) do
		local entry = getCentre(area) ---@type table<string, any>
		entry.count = #area
		entry.metal = math.floor(sum(area, "metal") + 0.5)
		entry.energy = math.floor(sum(area, "energy") + 0.5)
		local reach = 0.0
		for _, row in ipairs(area) do
			reach = math.max(reach, math.distance2d(row.x, row.z, entry.x, entry.z))
			if row.resurrectable then
				entry.wrecks = count(entry.wrecks, row.resurrectable)
			end
		end
		entry.radius = math.ceil(reach) + 1 -- an order for this circle takes in every feature
		described[i] = entry
	end
	return described, isTruncated
end

return {
	DescribeUnits = describeUnits,
	DescribeFeatures = describeFeatures,
}
