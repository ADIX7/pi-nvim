--- Lualine component: renders a spinner while the connected pi agent is working.
---
--- Usage (in your lualine config):
---   lualine_c = {
---     { function() return require("pi-nvim.lualine").status() end,
---       hl = "PiNvimSpinner" },
---   }
---
--- The component renders an empty string when the agent is idle, so the
--- section is invisible until pi starts a run.

local M = {}

--- Spinner frame while the agent runs, empty string when idle/disconnected.
--- @return string
function M.status()
  local s = require("pi-nvim.rpc").agent_status()
  if not s.working then
    return ""
  end
  return s.symbol or "⠋"
end

return M
