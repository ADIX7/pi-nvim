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

--- Registered annotations: key -> { buf = bufnr, mark = extmark_id }
local annotations = {}
--- Next numeric extmark id to hand out (we map string ids onto these).
local next_mark_id = 1

---@type uv_pipe_t|nil
local client = nil
---@type uv_timer_t|nil
local reconnect_timer = nil
--- Latest editor state we pushed (to suppress no-op updates).
local last_state = nil
--- Provided by init.lua: function returning the pi socket path or nil.
local get_socket_path = nil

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
    if not vim.api.nvim_buf_is_valid(args.buf) then
      return nil, "buffer " .. tostring(args.buf) .. " is not valid"
    end
    return args.buf, vim.api.nvim_buf_get_name(args.buf)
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

  local existing = annotations[key]
  local mark_id
  if existing then
    -- Same id re-anchored (possibly to another buffer): drop the old mark.
    if vim.api.nvim_buf_is_valid(existing.buf) then
      pcall(vim.api.nvim_buf_del_extmark, existing.buf, ns, existing.mark)
    end
    mark_id = existing.mark
  else
    mark_id = next_mark_id
    next_mark_id = next_mark_id + 1
  end

  local text = args.text
  local pos = args.col and "overlay" or "eol"
  if pos == "eol" and not text:find("^%s") then
    text = "  " .. text -- don't butt up against the line content
  end

  local hl = args.hl_group or "PiNvimVirtualText"
  local opts = {
    id = mark_id,
    virt_text = { { text, hl } },
    virt_text_pos = pos,
  }
  -- Anchor column is a positional arg (ignored by eol placement).
  local anchor_col = args.col and (args.col - 1) or 0
  vim.api.nvim_buf_set_extmark(buf, ns, args.line - 1, anchor_col, opts)
  annotations[key] = { buf = buf, mark = mark_id }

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
  if args.all then
    for key in pairs(annotations) do
      local a = annotations[key]
      if vim.api.nvim_buf_is_valid(a.buf) then
        pcall(vim.api.nvim_buf_del_extmark, a.buf, ns, a.mark)
      end
      annotations[key] = nil
      removed = removed + 1
    end
  elseif args.id then
    local a = annotations[args.id]
    if a then
      if vim.api.nvim_buf_is_valid(a.buf) then
        pcall(vim.api.nvim_buf_del_extmark, a.buf, ns, a.mark)
      end
      annotations[args.id] = nil
      removed = 1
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
  for key in pairs(annotations) do
    local a = annotations[key]
    if vim.api.nvim_buf_is_valid(a.buf) then
      pcall(vim.api.nvim_buf_del_extmark, a.buf, ns, a.mark)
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

-- ---------------------------------------------------------------------------
-- Request dispatch
-- ---------------------------------------------------------------------------

local handlers = {
  set_annotation = set_annotation,
  clear_annotations = clear_annotations,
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
end

local function on_line(line)
  if line == "" then
    return
  end
  local ok, msg = pcall(vim.json.decode, line)
  if ok and type(msg) == "table" then
    dispatch(msg)
  end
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

return M
