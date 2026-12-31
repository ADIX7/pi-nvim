--- Persistent reverse channel: keeps a live connection to the pi session
--- open so pi can push requests back into Neovim (e.g. nvim_annotate).
---
--- Protocol (newline-delimited JSON, mirrors index.ts):
---   nvim -> pi:  { type = "attach", cwd, nvim_pid, file, cursor_line }
---                { type = "editor_state", file, cursor_line, modified }
---                { type = "annotations_cleared", count }
---                { id, ok, ... }                        (reply to a request)
---   pi -> nvim:  { id, type = "request", name, args }

local M = {}

local ns = vim.api.nvim_create_namespace("pi-nvim")

--- Registered annotations: key -> annotation record.
--- Block annotations: { buf, line, text, hl, eol_mark, last_key }
--- Overlay annotations (col given): { buf, mark }
local annotations = {}
--- Next numeric extmark id to hand out (we map string ids onto these).
local next_mark_id = 1
--- Stable ordering key for annotations placed without an explicit id.
local last_key = 0

--- Waypoints: ordered list of locations pushed by the agent (nvim_waypoints).
--- Each entry: { file, line, col, pattern, label }.
---@type table[]
local waypoints = {}
--- Current waypoint index (1-based); 0 = not positioned yet.
local waypoint_idx = 0

--- Annotations on buf:line, oldest first.
---@param buf number
---@param line integer 1-based
---@return table[]
local function line_annotations(buf, line)
  local found = {}
  for _, a in pairs(annotations) do
    if a.text and a.buf == buf and a.line == line then
      table.insert(found, a)
    end
  end
  table.sort(found, function(x, y)
    return x.last_key < y.last_key
  end)
  return found
end

--- (Re)draw the EOL "●" markers for one line: one per annotation, capped at
--- three with a trailing "+" once more than three share the line.
local function redraw_eol_marks(buf, line)
  for _, a in pairs(annotations) do
    if a.eol_mark and a.buf == buf and a.line == line and vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_del_extmark, buf, ns, a.eol_mark)
    end
    if a.text and a.buf == buf and a.line == line then
      a.eol_mark = nil
    end
  end
  local list = line_annotations(buf, line)
  local n = #list
  if n == 0 or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local dots = string.rep("●", math.min(n, 3)) .. (n > 3 and "+" or "")
  local anchor_line = math.min(line - 1, math.max(vim.api.nvim_buf_line_count(buf) - 1, 0))
  local id = next_mark_id
  next_mark_id = next_mark_id + 1
  local ok = pcall(vim.api.nvim_buf_set_extmark, buf, ns, anchor_line, 0, {
    id = id,
    virt_text = { { " " .. dots, "PiNvimVirtualText" } },
    virt_text_pos = "eol",
  })
  if ok then
    for _, a in ipairs(list) do
      a.eol_mark = id
    end
  end
end

-- ---------------------------------------------------------------------------
-- Cursor-following detail float (ai-summary style)
-- ---------------------------------------------------------------------------

--- The one currently-visible detail float:
--- { win, buf, src_win, src_buf, line }
local float

local function close_float()
  if not float then
    return
  end
  if float.win and vim.api.nvim_win_is_valid(float.win) then
    pcall(vim.api.nvim_win_close, float.win, true)
  end
  float = nil
end

--- Markdown body for the annotations on buf:line.
---@param buf number
---@param line integer 1-based
---@return string[]
local function build_md(buf, line)
  local list = line_annotations(buf, line)
  local name = vim.api.nvim_buf_get_name(buf)
  local fname = name ~= "" and vim.fn.fnamemodify(name, ":t") or "[No name]"
  local header = ("pi: %s  L%d"):format(fname, line)
  if #list > 1 then
    header = header .. ("  (%d annotations)"):format(#list)
  end
  local md = { ("**%s**"):format(header) }
  for _, a in ipairs(list) do
    table.insert(md, "")
    for _, l in ipairs(vim.split(a.text, "\n", { plain = true })) do
      table.insert(md, l)
    end
  end
  return md
end

local function set_float_md(buf, line)
  vim.bo[float.buf].modifiable = true
  vim.api.nvim_buf_set_lines(float.buf, 0, -1, false, build_md(buf, line))
  vim.bo[float.buf].modifiable = false
  pcall(vim.api.nvim_win_set_cursor, float.win, { 1, 0 })
end

--- Follow the cursor: swap content when the line changes, close when it
--- leaves annotated lines or the source window/buffer goes away.
local function update_float()
  if not (float and float.win and vim.api.nvim_win_is_valid(float.win)) then
    close_float()
    return
  end
  if not vim.api.nvim_win_is_valid(float.src_win) or not vim.api.nvim_buf_is_valid(float.src_buf) then
    close_float()
    return
  end
  local buf = vim.api.nvim_win_get_buf(float.src_win)
  if buf ~= float.src_buf then
    close_float()
    return
  end
  local line = vim.api.nvim_win_get_cursor(float.src_win)[1]
  if line == float.line then
    return
  end
  if #line_annotations(buf, line) == 0 then
    close_float()
    return
  end
  float.line = line
  set_float_md(buf, line)
end

--- Re-render the visible float after annotations changed (set/clear); closes
--- it when its line no longer has any.
local function refresh_float()
  if not (float and float.win and vim.api.nvim_win_is_valid(float.win)) then
    return
  end
  if not vim.api.nvim_buf_is_valid(float.src_buf) then
    close_float()
    return
  end
  if #line_annotations(float.src_buf, float.line) == 0 then
    close_float()
    return
  end
  set_float_md(float.src_buf, float.line)
end

--- Open the detail float for the cursor's line; close when it has no
--- annotations. One float at a time, follows the cursor.
local function show_float()
  close_float()
  local buf = vim.api.nvim_get_current_buf()
  local win = vim.api.nvim_get_current_win()
  local line = vim.api.nvim_win_get_cursor(win)[1]
  if #line_annotations(buf, line) == 0 then
    return
  end

  local width = math.min(math.floor(vim.o.columns * 0.6), vim.o.columns - 4)
  -- Snapshot pre-existing relative windows so we can find the new float
  -- afterwards: with focusable=false the handles open_floating_preview
  -- returns are unreliable.
  local before = {}
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local ok, c = pcall(vim.api.nvim_win_get_config, w)
    if ok and c.relative ~= "" then
      before[w] = true
    end
  end

  vim.lsp.util.open_floating_preview(build_md(buf, line), "markdown", {
    title = " pi ",
    border = "rounded",
    wrap = true,
    focusable = false,
    -- open_floating_preview closes the preview on CursorMoved by default;
    -- the float must survive cursor moves (it follows them itself).
    close_events = {},
    max_width = width,
    max_height = math.floor(vim.o.lines * 0.6),
  })

  local fwin, fbuf
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local ok, c = pcall(vim.api.nvim_win_get_config, w)
    if ok and c.relative ~= "" and not before[w] then
      fwin, fbuf = w, vim.api.nvim_win_get_buf(w)
      break
    end
  end
  if not fwin then
    return
  end

  -- open_floating_preview shrinks to the longest line even with wrap; honor
  -- the configured width so long annotations wrap predictably.
  pcall(vim.api.nvim_win_set_width, fwin, width)
  vim.wo[fwin].winhl =
    "NormalFloat:PiNvimVirtualText,FloatBorder:PiNvimAnnotBorder,FloatTitle:PiNvimAnnotBorder"

  float = { win = fwin, buf = fbuf, src_win = win, src_buf = buf, line = line }
end

--- Drive the float from a cursor event: follow while one is open, otherwise
--- open it when the cursor lands on an annotated line.
local function on_cursor_moved()
  -- Drop stale state if the float window died externally, then re-evaluate.
  if float and not (float.win and vim.api.nvim_win_is_valid(float.win)) then
    close_float()
  end
  if float then
    update_float()
  else
    show_float()
  end
end

--- Latest editor state we pushed (to suppress no-op updates).

---@type uv_pipe_t|nil
local client = nil
---@type uv_timer_t|nil
local reconnect_timer = nil
--- Latest editor state we pushed (to suppress no-op updates).
local last_state = nil
--- Provided by init.lua: function returning the pi socket path or nil.
local get_socket_path = nil

--- Agent activity state pushed by pi (drives the lualine spinner).
--- @type { working: boolean, frame: integer }
local agent = { working = false, frame = 0 }
---@type uv_timer_t|nil
local spinner_timer = nil

local SPINNER_FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local SPINNER_INTERVAL_MS = 150

--- Re-render the lualine statusline (no-op when lualine isn't loaded).
local function refresh_lualine()
  if not package.loaded["lualine"] then
    return
  end
  local ok, lualine = pcall(require, "lualine")
  if ok and lualine and lualine.refresh then
    pcall(lualine.refresh)
  end
end

local function stop_spinner()
  if spinner_timer then
    pcall(function()
      spinner_timer:stop()
    end)
  end
end

local function start_spinner()
  if not spinner_timer then
    spinner_timer = vim.uv.new_timer()
  end
  spinner_timer:start(
    0,
    SPINNER_INTERVAL_MS,
    vim.schedule_wrap(function()
      if not agent.working then
        stop_spinner()
        return
      end
      agent.frame = agent.frame % #SPINNER_FRAMES + 1
      refresh_lualine()
    end)
  )
end

--- Update agent state from a pi push, restarting/stopping the spinner.
---@param state string|nil "working" | "idle"
local function set_agent_state(state)
  local working = state == "working"
  if working == agent.working then
    return
  end
  agent.working = working
  if working then
    start_spinner()
  else
    stop_spinner()
    refresh_lualine()
  end
end

local RECONNECT_INTERVAL_MS = 3000

-- ---------------------------------------------------------------------------
-- Annotation storage helpers
-- ---------------------------------------------------------------------------

local function buf_count(buf)
  local n = 0
  for _, a in pairs(annotations) do
    if a.buf == buf then
      n = n + 1
    end
  end
  return n
end

local function resolve_buf(args)
  if args.buf then
    -- Buffer pseudo-numbers (0 = current, -1 = last) must resolve to a real
    -- number so later buf == comparisons match.
    local b = args.buf
    if b <= 0 then
      b = vim.api.nvim_get_current_buf()
    end
    if not vim.api.nvim_buf_is_valid(b) then
      return nil, "buffer " .. tostring(args.buf) .. " is not valid"
    end
    return b, vim.api.nvim_buf_get_name(b)
  end
  if not args.file or args.file == "" then
    return vim.api.nvim_get_current_buf()
  end
  local abs = vim.fn.fnamemodify(args.file, ":p")
  local buf = vim.fn.bufnr(abs)
  if buf == -1 or not vim.api.nvim_buf_is_valid(buf) then
    return nil, "buffer not open in this editor: " .. tostring(abs)
  end
  return buf, abs
end

local function set_annotation(args, reply)
  if type(args.line) ~= "number" or args.line < 1 then
    reply({ ok = false, error = "line must be a 1-based number" })
    return
  end
  if type(args.text) ~= "string" or args.text == "" then
    reply({ ok = false, error = "text is required" })
    return
  end

  local buf, abs = resolve_buf(args)
  if not buf then
    reply({ ok = false, error = abs })
    return
  end
  local total = vim.api.nvim_buf_line_count(buf)
  if args.line > total then
    reply({
      ok = false,
      error = string.format("line %d out of range (buffer has %d lines)", args.line, total),
    })
    return
  end

  local key = args.id
  if key == nil then
    -- Unnamed annotations get a fresh key each time (never replace).
    key = "__anon_" .. next_mark_id
  end

  last_key = last_key + 1
  local existing = annotations[key]

  if args.col then
    -- Overlay mode: stamp text over the line at the given column (inline,
    -- unchanged from the original behaviour).
    if existing and existing.mark and vim.api.nvim_buf_is_valid(existing.buf) then
      pcall(vim.api.nvim_buf_del_extmark, existing.buf, ns, existing.mark)
    end
    if existing and existing.eol_mark and vim.api.nvim_buf_is_valid(existing.buf) then
      pcall(vim.api.nvim_buf_del_extmark, existing.buf, ns, existing.eol_mark)
    end
    local mark_id = next_mark_id
    next_mark_id = next_mark_id + 1
    vim.api.nvim_buf_set_extmark(buf, ns, args.line - 1, args.col - 1, {
      id = mark_id,
      virt_text = { { args.text, args.hl_group or "PiNvimVirtualText" } },
      virt_text_pos = "overlay",
    })
    annotations[key] = { buf = buf, mark = mark_id }
    reply({ ok = true, file = abs, count = buf_count(buf) })
    return
  end

  -- Block mode: drop the old marks if this id is being re-anchored.
  local old_buf, old_line
  if existing then
    old_buf, old_line = existing.buf, existing.line
    if existing.mark and vim.api.nvim_buf_is_valid(existing.buf) then
      pcall(vim.api.nvim_buf_del_extmark, existing.buf, ns, existing.mark)
    end
    if existing.eol_mark and vim.api.nvim_buf_is_valid(existing.buf) then
      pcall(vim.api.nvim_buf_del_extmark, existing.buf, ns, existing.eol_mark)
    end
  end

  annotations[key] = {
    buf = buf,
    line = args.line,
    text = args.text,
    hl = args.hl_group or "PiNvimVirtualText",
    eol_mark = nil,
    last_key = existing and existing.last_key or last_key,
  }
  if existing then
    -- Re-anchored: keep insertion order stable unless the line moved.
    if existing.buf ~= buf or existing.line ~= args.line then
      annotations[key].last_key = last_key
    end
  end

  redraw_eol_marks(buf, args.line)
  if old_buf and old_line and (old_buf ~= buf or old_line ~= args.line) then
    redraw_eol_marks(old_buf, old_line) -- dots thin out on the line we left
  end
  -- Show/update the detail float immediately if it should be visible.
  vim.schedule(function()
    if float then
      refresh_float()
    else
      show_float()
    end
  end)

  reply({ ok = true, file = abs, count = buf_count(buf) })
end

local function clear_annotations(args, reply)
  local removed = 0
  local function count_all()
    local n = 0
    for _ in pairs(annotations) do
      n = n + 1
    end
    return n
  end
  local function delete_marks(a)
    if a.mark and vim.api.nvim_buf_is_valid(a.buf) then
      pcall(vim.api.nvim_buf_del_extmark, a.buf, ns, a.mark)
    end
    if a.eol_mark and vim.api.nvim_buf_is_valid(a.buf) then
      pcall(vim.api.nvim_buf_del_extmark, a.buf, ns, a.eol_mark)
    end
  end

  if args.all then
    close_float()
    for key, a in pairs(annotations) do
      delete_marks(a)
      annotations[key] = nil
      removed = removed + 1
    end
  elseif args.id then
    local a = annotations[args.id]
    if a then
      local buf_, line_ = a.buf, a.line
      delete_marks(a)
      annotations[args.id] = nil
      removed = 1
      if a.text then
        redraw_eol_marks(buf_, line_)
      end
      vim.schedule(refresh_float)
    end
    reply({ ok = true, removed = removed, remaining = count_all() })
    return
  else
    reply({ ok = false, error = "clear needs id or all" })
    return
  end
  reply({ ok = true, removed = removed, remaining = count_all() })
end

--- Clear every annotation locally (used by :PiClearVirtualText).
--- @return integer  number removed
function M.clear_all_local()
  local removed = 0
  close_float()
  for key, a in pairs(annotations) do
    if a.mark and vim.api.nvim_buf_is_valid(a.buf) then
      pcall(vim.api.nvim_buf_del_extmark, a.buf, ns, a.mark)
    end
    if a.eol_mark and vim.api.nvim_buf_is_valid(a.buf) then
      pcall(vim.api.nvim_buf_del_extmark, a.buf, ns, a.eol_mark)
    end
    annotations[key] = nil
    removed = removed + 1
  end
  return removed
end

--- Manually place an annotation (same storage as agent-placed ones).
--- @param buf number|nil  buffer number (default: current)
--- @param line number  1-based line
--- @param text string
--- @param opts table|nil  { col = number, hl_group = string, id = string }
function M.virtual_text(buf, line, text, opts)
  opts = opts or {}
  local result = nil
  set_annotation({
    buf = buf,
    line = line,
    text = text,
    col = opts.col,
    hl_group = opts.hl_group,
    id = opts.id,
  }, function(resp)
    result = resp
  end)
  return result
end

--- Move to `args.file` at `args.line`/`args.col` (or the first match of
--- `args.pattern`). `args.file` is optional: without it we stay in the current
--- buffer/window. Window choice: the window already showing the file if there
--- is exactly one; if it is shown in several windows, a window that is the
--- only one in its tabpage (no splits); otherwise a new tab. If the file is
--- not displayed anywhere, edit it in the current window.
---@return boolean ok
---@return string|nil err
---@return string|nil file
---@return integer|nil line
local function goto_target(args)
  local abs = nil
  if type(args.file) == "string" and args.file ~= "" then
    abs = vim.fn.fnamemodify(args.file, ":p")
    if vim.fn.filereadable(abs) == 0 then
      return false, "file not found: " .. abs, nil, nil
    end
  end

  local buf = nil
  if abs then
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_get_name(b) ~= "" then
        if vim.fn.fnamemodify(vim.api.nvim_buf_get_name(b), ":p") == abs then
          buf = b
          break
        end
      end
    end
  end
  local wins = {}
  if buf then
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
        table.insert(wins, win)
      end
    end
  end

  if abs then
    if #wins == 1 then
      vim.api.nvim_set_current_win(wins[1])
    elseif #wins > 1 then
      local sole = nil
      for _, win in ipairs(wins) do
        local tab = vim.api.nvim_win_get_tabpage(win)
        if tab and #vim.api.nvim_tabpage_list_wins(tab) == 1 then
          sole = win
          break
        end
      end
      if sole then
        vim.api.nvim_set_current_win(sole)
      else
        vim.cmd("tabnew " .. vim.fn.fnameescape(abs))
      end
    else
      vim.cmd("edit " .. vim.fn.fnameescape(abs))
    end
  end

  local line
  if type(args.line) == "number" and args.line >= 1 then
    line = math.min(args.line, vim.api.nvim_buf_line_count(0))
  elseif type(args.pattern) == "string" and args.pattern ~= "" then
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    local found = vim.fn.search(args.pattern, "W")
    if found == 0 then
      return false, "pattern not found in " .. tostring(abs) .. ": " .. args.pattern, nil, nil
    end
    line = found
  else
    line = 1
  end

  local text = vim.api.nvim_buf_get_lines(0, line - 1, line, false)[1] or ""
  local col
  if type(args.col) == "number" and args.col >= 1 then
    col = math.min(args.col, #text + 1)
  else
    col = (text:find("%S") or 1)
  end
  vim.api.nvim_win_set_cursor(0, { line, col - 1 })
  vim.cmd("keepjumps normal! zz")
  return true, nil, abs or vim.api.nvim_buf_get_name(0), line
end

local function goto_file(args, reply)
  if type(args.file) ~= "string" or args.file == "" then
    reply({ ok = false, error = "file is required" })
    return
  end
  local ok, err, file, line = goto_target(args)
  if not ok then
    reply({ ok = false, error = err })
    return
  end
  reply({ ok = true, file = file, line = line })
end

-- ---------------------------------------------------------------------------
-- Waypoints: ordered list of locations pushed by the agent (nvim_waypoints)
-- ---------------------------------------------------------------------------

--- Jump to waypoint `idx` (1-based), notify, and tell pi where we landed.
local function jump_waypoint(idx)
  local entry = waypoints[idx]
  if not entry then
    return
  end
  local ok, err, file, line = goto_target(entry)
  if not ok then
    vim.notify(string.format("Waypoint %d/%d failed: %s", idx, #waypoints, err), vim.log.levels.WARN)
    return
  end
  waypoint_idx = idx
  local shown = (file and file ~= "") and file or "current buffer"
  if line then
    shown = shown .. ":" .. line
  end
  local label = entry.label and (" — " .. entry.label) or ""
  vim.notify(string.format("Waypoint %d/%d: %s%s", idx, #waypoints, shown, label), vim.log.levels.INFO)
  M.write({
    type = "waypoint_state",
    index = idx,
    total = #waypoints,
    file = file,
    line = line,
    label = entry.label,
  })
end

--- Go to the next waypoint (clamped at the last one).
function M.nav_next()
  if #waypoints == 0 then
    vim.notify("No waypoints: ask pi to push some (nvim_waypoints).", vim.log.levels.INFO)
    return
  end
  if waypoint_idx >= #waypoints then
    vim.notify("At last waypoint", vim.log.levels.INFO)
    return
  end
  jump_waypoint(waypoint_idx + 1)
end

--- Go to the previous waypoint (clamped at the first one).
function M.nav_prev()
  if #waypoints == 0 then
    vim.notify("No waypoints: ask pi to push some (nvim_waypoints).", vim.log.levels.INFO)
    return
  end
  if waypoint_idx <= 1 then
    vim.notify("At first waypoint", vim.log.levels.INFO)
    return
  end
  jump_waypoint(waypoint_idx - 1)
end

--- Empty the waypoint list.
--- @return integer number of waypoints removed
function M.nav_clear()
  local removed = #waypoints
  waypoints = {}
  waypoint_idx = 0
  return removed
end

local function set_waypoints(args, reply)
  local locs = args.locations
  if type(locs) ~= "table" or #locs == 0 then
    reply({ ok = false, error = "locations must be a non-empty array" })
    return
  end
  local cleaned = {}
  for i, loc in ipairs(locs) do
    if type(loc) ~= "table" then
      reply({ ok = false, error = "locations[" .. i .. "] must be an object" })
      return
    end
    local has_line = type(loc.line) == "number" and loc.line >= 1
    local has_pattern = type(loc.pattern) == "string" and loc.pattern ~= ""
    if not (has_line or has_pattern) then
      reply({ ok = false, error = "locations[" .. i .. "] needs line or pattern" })
      return
    end
    cleaned[i] = {
      file = loc.file,
      line = loc.line,
      col = loc.col,
      pattern = loc.pattern,
      label = loc.label,
    }
  end
  waypoints = cleaned -- setting replaces the previous list; no auto-jump
  waypoint_idx = 0
  reply({ ok = true, count = #cleaned })
end

local function clear_waypoints(_args, reply)
  local removed = #waypoints
  waypoints = {}
  waypoint_idx = 0
  reply({ ok = true, removed = removed })
end

-- ---------------------------------------------------------------------------
-- Request dispatch
-- ---------------------------------------------------------------------------

local handlers = {
  set_annotation = set_annotation,
  clear_annotations = clear_annotations,
  goto = goto_file,
  set_waypoints = set_waypoints,
  clear_waypoints = clear_waypoints,
}

local function dispatch(msg)
  if msg.type ~= "request" or type(msg.id) ~= "string" then
    return
  end
  local handler = msg.name and handlers[msg.name]
  if not handler then
    M.write({ id = msg.id, ok = false, error = "unknown request: " .. tostring(msg.name) })
    return
  end
  local done = false
  local function reply(resp)
    if done then
      return
    end
    done = true
    resp = resp or {}
    resp.id = msg.id
    resp.ok = resp.ok ~= false
    M.write(resp)
  end
  local ok, err = pcall(handler, msg.args or {}, reply)
  if not ok then
    reply({ ok = false, error = tostring(err) })
  end
end

-- ---------------------------------------------------------------------------
-- Connection
-- ---------------------------------------------------------------------------

function M.write(tbl)
  if not client then
    return false
  end
  local ok, encoded = pcall(vim.json.encode, tbl)
  if not ok then
    return false
  end
  pcall(function()
    client:write(encoded .. "\n")
  end)
  return true
end

local function current_state()
  local buf = vim.api.nvim_get_current_buf()
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" then
    return nil
  end
  local cursor = vim.api.nvim_win_get_cursor(0)
  return {
    file = name,
    cursor_line = cursor and cursor[1] or nil,
    modified = vim.bo[buf].modified and true or false,
  }
end

--- Push editor state to pi if it changed since the last push.
function M.push_state(force)
  if not client then
    return
  end
  local ok, state = pcall(current_state)
  if not ok or not state then
    return
  end
  local changed =
    not last_state or last_state.file ~= state.file or last_state.cursor_line ~= state.cursor_line
  if not force and not changed then
    return
  end
  last_state = state
  M.write({ type = "editor_state", file = state.file, cursor_line = state.cursor_line, modified = state.modified })
end

--- Deferred wrappers: libuv callbacks run in a fast event context where
--- nvim_get_current_buf() and friends are forbidden (E5560).
function M.push_state_scheduled()
  vim.schedule(function()
    M.push_state(true)
  end)
end

local function send_attach()
  local state = nil
  pcall(function()
    state = current_state()
  end)
  M.write({
    type = "attach",
    cwd = vim.uv.cwd(),
    nvim_pid = vim.fn.getpid(),
    file = state and state.file,
    cursor_line = state and state.cursor_line,
  })
end

local function send_attach_scheduled()
  vim.schedule(send_attach)
end

local function on_disconnect()
  if client then
    pcall(function()
      client:read_stop()
    end)
    pcall(function()
      client:close()
    end)
    client = nil
  end
  last_state = nil
  -- No live pi session: the agent can't be working, and the connected icon
  -- must disappear.
  set_agent_state("idle")
  refresh_lualine()
end

local function on_line(line)
  if line == "" then
    return
  end
  local ok, msg = pcall(vim.json.decode, line)
  if not (ok and type(msg) == "table") then
    return
  end
  if msg.type == "agent_status" then
    set_agent_state(msg.state)
    return
  end
  dispatch(msg)
end

local function try_connect()
  if client or not get_socket_path then
    return
  end
  local ok, sock = pcall(get_socket_path)
  if not ok or not sock then
    return
  end

  local pipe = vim.uv.new_pipe(false)
  if not pipe then
    return
  end
  pipe:connect(sock, function(err)
    if err then
      pcall(function()
        pipe:close()
      end)
      return
    end
    client = pipe
    vim.schedule(refresh_lualine) -- connected icon appears in lualine
    local buf = ""
    pipe:read_start(function(read_err, data)
      if read_err or not data then
        vim.schedule(on_disconnect)
        return
      end
      buf = buf .. data
      while true do
        local nl = buf:find("\n", 1, true)
        if not nl then
          break
        end
        local line = buf:sub(1, nl - 1)
        buf = buf:sub(nl + 1)
        if line ~= "" then
          vim.schedule(function()
            on_line(line)
          end)
        end
      end
    end)
    send_attach_scheduled()
    M.push_state_scheduled()
  end)
end

local autocmds_installed = false
local function install_autocmds()
  if autocmds_installed then
    return
  end
  autocmds_installed = true
  local group = vim.api.nvim_create_augroup("PiNvimRpc", { clear = true })
  vim.api.nvim_create_autocmd({ "CursorHold", "CursorHoldI", "BufEnter", "BufWritePost" }, {
    group = group,
    callback = function()
      M.push_state(false)
    end,
  })
  -- Cursor-following detail float: opens when the cursor lands on an
  -- annotated line, follows the cursor, closes elsewhere.
  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "BufWinEnter" }, {
    group = group,
    callback = function()
      vim.schedule(on_cursor_moved)
    end,
  })
end

--- Start the persistent connection loop.
--- @param opts table  { get_socket_path = fun(): string|nil }
function M.start(opts)
  get_socket_path = opts and opts.get_socket_path
  install_autocmds()
  if reconnect_timer then
    try_connect()
    return
  end
  reconnect_timer = vim.uv.new_timer()
  reconnect_timer:start(
    500,
    RECONNECT_INTERVAL_MS,
    vim.schedule_wrap(function()
      try_connect()
    end)
  )
end

--- Tell pi that the user cleared all annotations (:PiClearVirtualText).
--- @param count number
function M.notify_cleared(count)
  M.write({ type = "annotations_cleared", count = count })
end

function M.is_connected()
  return client ~= nil
end

--- Current agent activity for the lualine component.
--- @return { working: boolean, connected: boolean, symbol: string|nil }
function M.agent_status()
  return {
    working = agent.working,
    connected = client ~= nil,
    symbol = agent.working and SPINNER_FRAMES[agent.frame == 0 and 1 or agent.frame] or nil,
  }
end

return M
