--- Lualine component: spinner while the connected pi agent is working, a
--- static icon while connected but idle, nothing when disconnected.
---
--- Usage (in your lualine config):
---   lualine_c = {
---     { function() return require("pi-nvim.lualine").status() end,
---       hl = function()
---         return require("pi-nvim.rpc").agent_status().working and "PiNvimSpinner" or "PiNvimIdle"
---       end },
---   }
---
--- Customize the icons (after setup()):
---   require("pi-nvim").config.lualine = { connected_icon = "󰚩" }

local M = {}

--- Spinner frame while the agent runs, connected icon when idle, "" when
--- there is no live pi connection.
--- @return string
function M.status()
  local s = require("pi-nvim.rpc").agent_status()
  if s.working then
    return s.symbol or "⠋"
  end
  if s.connected then
    local ok, pi = pcall(require, "pi-nvim")
    local cfg = ok and pi.config and pi.config.lualine or nil
    return (cfg and cfg.connected_icon) or "●"
  end
  return ""
end

return M
