-- What a group does by itself between the client's calls. Runs in the gadget's unsynced half, once a second, as the
-- group's team.

return {
	KINDS = {
		retreat = require("modules/mcp_bridge/standing_orders/retreat"),
		defend = require("modules/mcp_bridge/standing_orders/defend"),
		attack_when_gathered = require("modules/mcp_bridge/standing_orders/attack"),
		rebuild = require("modules/mcp_bridge/standing_orders/rebuild"),
		claim_metal = require("modules/mcp_bridge/standing_orders/claim_metal"),
	}, ---@type table<string, McpStandingOrder>
	-- The first has first call on a unit.
	SEQUENCE = { "retreat", "defend", "attack_when_gathered", "rebuild", "claim_metal" },
}
