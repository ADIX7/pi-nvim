# pi-nvim

Bridge between [pi](https://github.com/badlogic/pi) coding agent and Neovim. Run pi in one terminal pane and Neovim in another — send files, selections, and prompts from Neovim directly into your running pi session, and let the pi agent annotate your code in return.

![demo](./demo/demo.gif)

## How it works

The repo contains two components:

1. **Pi extension** (`index.ts`) — opens a unix socket when pi starts. External tools can send JSON messages to inject prompts into the active pi session. The Neovim plugin keeps a persistent connection open on that socket, which the extension uses to push data back into the editor (an `nvim_annotate` tool renders virtual text via the LLM).
2. **Neovim plugin** (`lua/pi-nvim/`) — connects to that socket via libuv. Sends context from your editor to pi, and serves annotation requests from pi.

Discovery is automatic: the extension writes socket info to `/tmp/pi-nvim-sockets/`, and the Neovim plugin scans that directory, preferring sessions matching your cwd.

On Windows, unix sockets don't exist, so the extension binds a named pipe (`\\.\pipe\pi-nvim-*`) and writes the manifests into `%TEMP%/pi-nvim-sockets/` instead — the plugin reads the actual connect address from the manifest's `socket` field. Unix behavior is unchanged.

## Install

### Pi side

```bash
pi install npm:@adix7/pi-nvim
```

Or add to `~/.pi/agent/settings.json`:

```json
{
  "packages": ["https://github.com/ADIX7/pi-nvim"]
}
```

Then `/reload` in pi.

### Neovim side

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{ "ADIX7/pi-nvim" }
```

Then in your config:

```lua
require("pi-nvim").setup()
```

Options (defaults):

```lua
require("pi-nvim").setup({
  socket_path = nil, -- auto-discover
  set_default_keymaps = true,
})
```

## Usage

Start pi in one terminal. Start Neovim in another. The pi extension automatically opens a socket on session start.

### Commands

| Command | Description |
|---|---|
| `:Pi` | Open the Send to pi dialog (works in normal and visual mode) |
| `:PiSend` | Type a prompt and send to pi |
| `:PiSendFile` | Send current file path + prompt |
| `:PiSendSelection` | Send visual selection + prompt |
| `:PiSendBuffer` | Send entire buffer + prompt |
| `:PiPing` | Check if pi is reachable |
| `:PiSessions` | List/switch between running pi sessions |
| `:PiClearVirtualText` | Remove all agent annotations and notify pi |
| `:PiWaypointNext` | Jump to the next waypoint pushed by the agent |
| `:PiWaypointPrev` | Jump to the previous waypoint pushed by the agent |
| `:PiWaypointClear` | Clear the waypoint list |

### Default keybindings

`<leader>p` is mapped to `:Pi` in both normal and visual mode by default.

To disable the default mappings:

```lua
require("pi-nvim").setup({
  set_default_keymaps = false,
})
```

### The `:Pi` dialog

Opens a floating window in the center of the screen:

- Shows the current **file name** (always sent)
- If you had a **visual selection**, it shows the line range and sends the selected text
- If no selection, you can press **Tab** to toggle sending the **entire buffer**
- Type a prompt and press **Enter** to send (or just Enter with no prompt)
- Press **Esc** or **Ctrl-C** to cancel

### Additional keybindings

```lua
vim.keymap.set("n", "<leader>pp", ":PiSend<CR>")
vim.keymap.set("n", "<leader>pf", ":PiSendFile<CR>")
vim.keymap.set("v", "<leader>ps", ":PiSendSelection<CR>")
vim.keymap.set("n", "<leader>pb", ":PiSendBuffer<CR>")
vim.keymap.set("n", "<leader>pi", ":PiPing<CR>")
```

## Agent → Neovim: annotations while pi explains code

When Neovim is connected, the pi agent gets an `nvim_annotate` tool that renders
agent descriptions in your open buffers. The tool only
exists while at least one Neovim client is attached — with no editor connected,
pi doesn't see it at all.

Annotations appear as a floating preview that **follows your cursor**: when
the cursor lands on an annotated line, a rounded float opens with the full
annotation text; it moves with the cursor and closes on lines without
annotations. Lines that have hidden annotations show a `●` marker at end of
line (one dot per annotation, capped at `●●●+`). Multiple annotations on the
same line are shown together in the float.

Try prompts like:

- "Explain this function" → the agent annotates the relevant lines in your editor
- "Show descriptions for lines 10-20" → one annotation per line
- "What does this regex do?" → annotations on the interesting parts

How it works:

- The plugin keeps a persistent connection to the pi socket and sends its
  focused file and cursor position as `editor_state` updates. The agent sees
  which file you are looking at and can target it without you naming it.
- Annotations are Neovim extmarks: they survive edits and never modify your file.
- Annotations persist across turns. Clear them yourself with `:PiClearVirtualText`
  — pi is told they were cleared at the start of its next turn — or ask the
  agent to clear them (`clear_all`) or individual ones by `id`.

Annotations render in an amber-tinted float (`DiagnosticVirtualTextWarn`):
text in `PiNvimVirtualText` (also the tint of the `●` markers), border and
title in `PiNvimAnnotBorder`. To customize the look (set these after
`setup()`):

```lua
vim.api.nvim_set_hl(0, "PiNvimVirtualText", { link = "DiagnosticVirtualTextInfo" }) -- float text + ● markers
vim.api.nvim_set_hl(0, "PiNvimAnnotBorder", { link = "DiagnosticVirtualTextInfo" }) -- float border/title
```

## Agent → Neovim: navigating with `nvim_goto`

When Neovim is connected, the pi agent also gets an `nvim_goto` tool: it opens
a file in your editor and moves the cursor to a line (or the first match of a
pattern), so "where is the auth middleware?" lands you on the code. Window
choice: if the file is already open in one window, that window is focused; if
it is open in several windows, an unsplit window showing only that file is
used (a new tab is opened if there is none); otherwise the file is edited in
the current window.

Place annotations manually (same storage as agent annotations):

```lua
require("pi-nvim").virtual_text(0, 42, "a variable", { id = "note1" })          -- detail float when the cursor is on line 42
require("pi-nvim").virtual_text(0, 42, "overlay", { col = 5 })                    -- inline overlay at col 5
```

## Agent → Neovim: stepping through places with `nvim_waypoints`

When you have to visit several places in sequence — walking a call stack, or
reviewing a definition together with its callers — the agent can push them as
an ordered list of **waypoints** (`nvim_waypoints`, one call for the whole
list, each entry labelled) instead of firing off many `nvim_goto` calls.

Stepping through the list:

| Command | Description |
|---|---|
| `:PiWaypointNext` | Jump to the next waypoint |
| `:PiWaypointPrev` | Jump to the previous waypoint |
| `:PiWaypointClear` | Empty the waypoint list |

Each jump notifies you where you are (`Waypoint 2/5: src/rpc.lua:120 — caller`)
and reuses the same window choice as `nvim_goto`. Setting a list replaces the
previous one and does **not** move the cursor; the first `:PiWaypointNext`
takes you to the first entry, and stepping stops (clamps) at both ends.

Also available as Lua functions:

```lua
require("pi-nvim").nav_next()  -- next waypoint
require("pi-nvim").nav_prev()  -- previous waypoint
require("pi-nvim").nav_clear() -- empty the list
```

At the start of its next turn the agent is told where you are in the list
(`[waypoints] ... at 3/7`), so it can pick up the conversation from there —
but it is never interrupted mid-run.

## Protocol

The socket accepts newline-delimited JSON:

```json
{"type": "prompt", "message": "your prompt here"}
{"type": "ping"}
```

Responses:

```json
{"ok": true}
{"ok": true, "type": "pong"}
{"ok": false, "error": "..."}
```

This means you can also send prompts from any tool:

```bash
echo '{"type":"prompt","message":"hello"}' | socat - UNIX-CONNECT:/tmp/pi-nvim-sockets/<hash>.sock
```

For the reverse direction, the Neovim plugin opens a persistent connection and
registers itself:

```json
{"type": "attach", "cwd": "/proj", "nvim_pid": 1234, "file": "/proj/main.ts", "cursor_line": 10}
{"type": "editor_state", "file": "/proj/main.ts", "cursor_line": 12, "modified": false}
{"type": "annotations_cleared", "count": 3}
{"type": "waypoint_state", "index": 2, "total": 5, "file": "/proj/main.ts", "line": 10, "label": "caller"}
```

On attached connections pi can then send requests, which Neovim replies to with
the same `id`:

```json
{"id": "<uuid>", "type": "request", "name": "set_annotation", "args": {"file": "...", "line": 2, "text": "...", "col": 5, "hl_group": "...", "id": "..."}}
{"id": "<uuid>", "type": "request", "name": "clear_annotations", "args": {"all": true}}
{"id": "<uuid>", "type": "request", "name": "goto", "args": {"file": "/proj/main.ts", "line": 2, "col": 5}}
{"id": "<uuid>", "type": "request", "name": "set_waypoints", "args": {"locations": [{"file": "/proj/main.ts", "line": 3, "label": "caller"}]}}
{"id": "<uuid>", "type": "request", "name": "clear_waypoints", "args": {}}
{"id": "<uuid>", "ok": true, "file": "/proj/main.ts", "count": 1}
```

Pi also pushes agent activity to attached clients (no reply expected):

```json
{"type": "agent_status", "state": "working"}
{"type": "agent_status", "state": "idle"}
```

## Lualine: agent status

Add the built-in component to your lualine config: it renders a braille
spinner while the connected pi session is running a turn, a static connected
icon (`●`) while connected but idle, and nothing when no pi session is
attached:

```lua
-- ... in your lualine setup:
require("lualine").setup({
  sections = {
    lualine_c = {
      "filename",
      {
        function()
          return require("pi-nvim.lualine").status()
        end,
        hl = function()
          return require("pi-nvim.rpc").agent_status().working and "PiNvimSpinner" or "PiNvimIdle"
        end,
      },
    },
  },
})
```

The spinner animates at ~150ms and refreshes lualine only while working. The
highlight groups `PiNvimSpinner` (links `DiagnosticInfo`) and `PiNvimIdle`
(links `Comment`) are `default = true`, so your theme/overrides win; you can
also pass `color = { fg = "..." }` on the component instead.

Customize the connected icon (e.g. a Nerd Font glyph):

```lua
require("pi-nvim").setup({ lualine = { connected_icon = "󰚩" } })
```


## License

MIT
