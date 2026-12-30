-- Where the team's builders have buildings queued. Queueing a building that overlaps one already in the same queue
-- makes the engine cancel the queued one, so the LLM must not be led into it.

local getFootprintSize = BAR.Utilities.GetFootprintSize

local CONFIRM_SECONDS = 3 -- an order takes a moment to travel to the simulation and show up in the queue

---@class McpBuildSite
---@field defID UnitDefID
---@field x number
---@field z number
---@field facing integer

-- in WG because every file that includes this one gets its own copy
---@type table<UnitID, { site: McpBuildSite, expires: integer }[]>
local unconfirmed = table.ensureTable(WG, "mcpUnconfirmedBuildSites")

---@param unitID UnitID
---@param sites McpBuildSite[] receives the unit's sites
local function addSites(unitID, sites)
	for _, command in ipairs(Spring.GetUnitCommands(unitID, -1) or {}) do
		local params = command.params
		if command.id < 0 and params[3] then
			sites[#sites + 1] = { defID = -command.id, x = params[1], z = params[3], facing = params[4] or 0 }
		end
	end
	local frame = Spring.GetGameFrame()
	for _, entry in ipairs(unconfirmed[unitID] or {}) do
		if frame < entry.expires then
			sites[#sites + 1] = entry.site
		end
	end
end

local BuildSites = {}

---@param unitIDs UnitID[]
---@return McpBuildSite[]
function BuildSites.GetQueued(unitIDs)
	local sites = {}
	for _, unitID in ipairs(unitIDs) do
		addSites(unitID, sites)
	end
	return sites
end

---@param sites McpBuildSite[]
---@param candidate McpBuildSite
---@return McpBuildSite? site the first one that the candidate overlaps
function BuildSites.FindOverlap(sites, candidate)
	local width, depth = getFootprintSize(UnitDefs[candidate.defID], candidate.facing)
	for _, site in ipairs(sites) do
		local siteWidth, siteDepth = getFootprintSize(UnitDefs[site.defID], site.facing)
		if
			math.abs(site.x - candidate.x) < (width + siteWidth) / 2
			and math.abs(site.z - candidate.z) < (depth + siteDepth) / 2
		then
			return site
		end
	end
end

---@param unitIDs UnitID[]
---@param site McpBuildSite
function BuildSites.Remember(unitIDs, site)
	local expires = Spring.GetGameFrame() + CONFIRM_SECONDS * Game.gameSpeed
	for _, unitID in ipairs(unitIDs) do
		local entries = table.ensureTable(unconfirmed, unitID)
		entries[#entries + 1] = { site = site, expires = expires }
	end
end

---For an order that replaces the queue.
---@param unitIDs UnitID[]
function BuildSites.Forget(unitIDs)
	for _, unitID in ipairs(unitIDs) do
		unconfirmed[unitID] = nil
	end
end

return BuildSites
