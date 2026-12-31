import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";
import { Type } from "typebox";
import * as net from "node:net";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import * as crypto from "node:crypto";

/**
 * pi-nvim: Bridge between a running interactive pi session and Neovim.
 *
 * Repo: https://github.com/ADIX7/pi-nvim
 *
 * Protocol: newline-delimited JSON over a socket.
 *
 * Commands (nvim -> pi):
 *   { "type": "prompt", "message": "..." }
 *   { "type": "prompt", "message": "...", "images": [...] }
 *   { "type": "ping" }
 *   { "type": "attach", "cwd": "...", "nvim_pid": 123, "file": "...", "cursor_line": 4 }
 *   { "type": "editor_state", "file": "...", "cursor_line": 4, "modified": false }
 *   { "type": "annotations_cleared", "count": 3 }
 *   { "type": "waypoint_state", "index": 2, "total": 5, "file": "...", "line": 10, "label": "..." }
 *
 * Server-initiated requests (pi -> attached nvim clients):
 *   { "id": "<uuid>", "type": "request", "name": "set_annotation" | "clear_annotations" | "goto" | "set_waypoints" | "clear_waypoints", "args": {...} }
 *
 * Server-initiated pushes (pi -> attached nvim clients, no reply expected):
 *   { "type": "agent_status", "state": "working" | "idle" }
 *
 * Responses:
 *   { "ok": true }
 *   { "ok": true, "type": "pong" }
 *   { "ok": false, "error": "..." }
 *   { "id": "<uuid>", "ok": true, ... }   (reply to a server-initiated request)
 *
 * Unix: unix socket at /tmp/pi-nvim-sockets/<hash>-<pid>.sock and a .info
 * manifest next to each socket.
 * Windows: unix sockets don't exist, so bind a named pipe
 * \\.\pipe\pi-nvim-<hash>-<pid> instead. The manifest (.info) lives in
 * %TEMP%/pi-nvim-sockets together with a marker <hash>-<pid>.sock file so the
 * nvim side can stat for liveness; the JSON carries the connect address in
 * "socket". The nvim plugin computes the same dir from TEMP (see sockets_dir()).
 */

function cwdHash(cwd: string): string {
  return crypto.createHash("md5").update(cwd).digest("hex").slice(0, 12);
}

const IS_WIN = process.platform === "win32";
const SOCKETS_DIR = IS_WIN ? path.join(os.tmpdir(), "pi-nvim-sockets") : "/tmp/pi-nvim-sockets";

function socketBase(cwd: string): string {
  return `${cwdHash(cwd)}-${process.pid}`;
}

/** Path of the socket file (unix) or the liveness marker file (Windows). */
function socketFilePath(cwd: string): string {
  return path.join(SOCKETS_DIR, `${socketBase(cwd)}.sock`);
}

/** Actual listen address: a unix socket path or a Windows named pipe. */
function getSocketPath(cwd: string): string {
  return IS_WIN ? `\\\\.\\pipe\\pi-nvim-${socketBase(cwd)}` : socketFilePath(cwd);
}

const TOOL_NAME = "nvim_annotate";
const TOOL_GOTO_NAME = "nvim_goto";
const TOOL_WAYPOINTS_NAME = "nvim_waypoints";
const REQUEST_TIMEOUT_MS = 5000;

type EditorState = { file?: string; cursor_line?: number; modified?: boolean };

type NvimClient = {
  conn: net.Socket;
  cwd: string;
  pid?: number;
  state: EditorState;
  attachedAt: number;
};

type PendingRequest = {
  resolve: (resp: any) => void;
  reject: (err: Error) => void;
  timer: ReturnType<typeof setTimeout>;
};

/** Static guidance injected as a system-prompt section while nvim is attached. */
const NVIM_PROMPT_SECTION = [
  "One or more Neovim editors are connected to this session via pi-nvim.",
  "When you explain, describe, or review code that the user has open in Neovim, use the nvim_annotate tool to place a short virtual-text annotation on each line you describe, instead of (or in addition to) listing line numbers in your reply.",
  "Keep annotations short (one clause per line). Keep your chat reply as a brief narrative summary.",
  "Annotations persist across turns; only clear them with nvim_annotate action=clear_all when the user asks.",
  "When the user asks where something is, or wants to open a file in the editor, use the nvim_goto tool to open it and place the cursor there (find the line with grep first, or pass a pattern).",
  "When the user must visit several places in sequence — e.g. walking a call stack, or a definition together with its callers — push the whole ordered list in one nvim_waypoints call (label each entry); the user then steps through it with :PiWaypointNext / :PiWaypointPrev, and you are told where they are at the start of your next turn.",
].join(" ");

export default function (pi: ExtensionAPI) {
  let server: net.Server | null = null;
  let socketPath: string | null = null;
  let markerFile: string | null = null;

  // Persistent Neovim clients (connections that sent "attach").
  const clients = new Map<net.Socket, NvimClient>();
  // In-flight server-initiated requests awaiting an nvim reply.
  const pending = new Map<string, PendingRequest>();
  // One-shot reminder injected into the next agent turn after :PiClearVirtualText.
  let pendingClearReminder: string | null = null;
  // Focused file last injected as an editor context message (avoid spam).
  let lastInjectedFile: string | null = null;
  // Latest waypoint position pushed by nvim, and the last one injected into a
  // turn (dedupe: one reminder per position change, never mid-run).
  let lastWaypoint: {
    index: number;
    total: number;
    file?: string;
    line?: number;
    label?: string;
  } | null = null;
  let lastInjectedWaypoint: string | null = null;
  let sessionCwd: string | null = null;
  // Whether the agent loop is currently running (drives the nvim lualine spinner).
  let agentRunning = false;

  /** Push a message to every attached nvim client (fire and forget). */
  function broadcast(obj: any) {
    for (const c of clients.values()) {
      try {
        c.conn.write(JSON.stringify(obj) + "\n");
      } catch {}
    }
  }

  // --- Tool -----------------------------------------------------------------

  pi.registerTool({
    name: TOOL_NAME,
    label: "Neovim annotate",
    description:
      'Render (or clear) an inline virtual-text annotation next to a line in the user\'s Neovim editor. USE THIS whenever you explain, describe, or review code the user has open in Neovim: put the per-line explanation here with one call per line you describe, instead of listing line numbers in your reply. Annotations persist until cleared; action "clear" removes one by id, "clear_all" removes everything.',
    promptSnippet: "Show inline code annotations in the user's connected Neovim editor",
    promptGuidelines: [
      "Use nvim_annotate whenever you explain, describe, or review code that is open in Neovim: annotate each relevant line with one call per line, keeping each annotation short, and keep your chat reply a brief narrative summary.",
      "Use nvim_annotate with action clear_all only when the user asks to remove annotations.",
      "After the user clears annotations (a system reminder tells you), re-create annotations only if they ask for the explanation again.",
    ],
    defaultActive: false,
    parameters: Type.Object({
      action: Type.Optional(
        Type.String({
          description: 'What to do: "set" (default), "clear" (needs id), or "clear_all".',
          enum: ["set", "clear", "clear_all"],
        }),
      ),
      file: Type.Optional(
        Type.String({
          description:
            "Target file (absolute, or relative to the session cwd). Omit to target Neovim's currently focused buffer.",
        }),
      ),
      line: Type.Optional(
        Type.Number({ description: "1-based line number to annotate (required for set)." }),
      ),
      text: Type.Optional(
        Type.String({
          description: "Annotation text shown as virtual text (required for set). Keep it short.",
        }),
      ),
      col: Type.Optional(
        Type.Number({
          description: "1-based column for the annotation. Omit to append at end of line.",
        }),
      ),
      hl_group: Type.Optional(
        Type.String({
          description: "Neovim highlight group for the annotation (default: PiNvimVirtualText).",
        }),
      ),
      id: Type.Optional(
        Type.String({
          description:
            "Stable annotation id. Re-using the same id replaces the previous annotation; required for action=clear.",
        }),
      ),
    }),
    async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
      const result = (text: string, details: any = {}) => ({
        content: [{ type: "text" as const, text }],
        details,
      });

      if (clients.size === 0) {
        return result(
          "No Neovim editor is connected. Ask the user to open Neovim with the pi-nvim plugin (require('pi-nvim').setup()).",
        );
      }

      const action = params.action ?? "set";

      try {
        if (action === "clear_all") {
          const resp = await requestNvim("clear_annotations", { all: true });
          if (resp.ok === false) return result(`Neovim error: ${resp.error}`);
          return result(`Cleared ${resp.removed ?? resp.count ?? 0} annotations from Neovim.`, {
            action,
            removed: resp.removed ?? resp.count ?? 0,
          });
        }

        if (action === "clear") {
          if (!params.id) return result('action "clear" requires an id.');
          const resp = await requestNvim("clear_annotations", { id: params.id });
          if (resp.ok === false) return result(`Neovim error: ${resp.error}`);
          return result(`Cleared annotation ${params.id}; ${resp.remaining ?? 0} remain.`, {
            action,
            id: params.id,
            removed: resp.removed ?? 0,
            remaining: resp.remaining ?? 0,
          });
        }

        // action === "set"
        if (typeof params.line !== "number" || params.line < 1) {
          return result('action "set" requires a positive 1-based line number.');
        }
        if (!params.text) {
          return result('action "set" requires text.');
        }
        const file = params.file ? path.resolve(ctx.cwd, params.file) : undefined;
        const args: any = {
          file,
          line: params.line,
          text: params.text,
          col: params.col,
          hl_group: params.hl_group,
          id: params.id,
        };
        const resp = await requestNvim("set_annotation", args, file);
        if (resp.ok === false) return result(`Neovim error: ${resp.error}`);
        const shown = resp.file || file || "current buffer";
        return result(
          `Annotated ${shown}:${params.line} "${params.text}" (${resp.count ?? 1} annotations in that buffer now).`,
          { action, file: shown, line: params.line, count: resp.count ?? 1 },
        );
      } catch (e: any) {
        return result(`nvim_annotate failed: ${e.message}`);
      }
    },
  });

  pi.registerTool({
    name: TOOL_GOTO_NAME,
    label: "Neovim goto",
    description:
      "Open a file in the user's Neovim editor and move the cursor to a line (or the first match of a pattern). USE THIS when the user asks where something is, or asks to open/show a file in the editor. If the file is already open in one window, that window is focused; if it is open in several windows, an unsplit window showing only that file is used (or a new tab is opened).",
    promptSnippet: "Open a file and move the cursor in the user's connected Neovim editor",
    promptGuidelines: [
      "Use nvim_goto when the user asks where something is defined or wants to see a file in the editor: find the line with grep first, or pass pattern to search inside the file.",
    ],
    defaultActive: false,
    parameters: Type.Object({
      file: Type.String({
        description: "File to open (absolute, or relative to the session cwd).",
      }),
      line: Type.Optional(
        Type.Number({
          description:
            "1-based line number to move the cursor to. Omit to search for pattern, or go to the top of the file.",
        }),
      ),
      col: Type.Optional(
        Type.Number({
          description:
            "1-based column to move the cursor to (default: first non-blank character of the line).",
        }),
      ),
      pattern: Type.Optional(
        Type.String({
          description:
            "Search pattern (vim regex). Used when line is omitted: the cursor goes to the first match. Ignored when line is given.",
        }),
      ),
    }),
    async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
      const result = (text: string, details: any = {}) => ({
        content: [{ type: "text" as const, text }],
        details,
      });

      if (clients.size === 0) {
        return result(
          "No Neovim editor is connected. Ask the user to open Neovim with the pi-nvim plugin (require('pi-nvim').setup()).",
        );
      }
      if (!params.file) return result("nvim_goto requires a file.");
      if (typeof params.line === "number" && params.line < 1) {
        return result("line must be a positive 1-based number.");
      }
      if (typeof params.col === "number" && params.col < 1) {
        return result("col must be a positive 1-based number.");
      }
      const file = path.resolve(ctx.cwd, params.file);
      try {
        const resp = await requestNvim(
          "goto",
          {
            file,
            line: params.line,
            col: params.col,
            pattern: params.pattern,
          },
          file,
        );
        if (resp.ok === false) return result(`Neovim error: ${resp.error}`);
        const where = typeof resp.line === "number" ? `:${resp.line}` : "";
        return result(`Opened ${resp.file || file}${where} in Neovim.`, {
          file: resp.file || file,
          line: resp.line,
        });
      } catch (e: any) {
        return result(`nvim_goto failed: ${e.message}`);
      }
    },
  });

  pi.registerTool({
    name: TOOL_WAYPOINTS_NAME,
    label: "Neovim waypoints",
    description:
      "Push an ordered list of editor locations (waypoints) to the user's Neovim so they can step through them with :PiWaypointNext / :PiWaypointPrev. USE THIS when the user must visit several places in sequence — e.g. walking a call stack, or reviewing a definition together with its callers — instead of firing off many nvim_goto calls. Setting a list replaces the previous one and does not move the cursor; the user navigates at their own pace.",
    promptSnippet: "Push an ordered list of places for the user to step through in Neovim",
    promptGuidelines: [
      "When the user must visit several places in order (call stack, definition + callers, related files), push the whole list in ONE nvim_waypoints call with a short label per entry, rather than many nvim_goto calls.",
      "nvim_waypoints action clear when the list is no longer relevant, or when the user says they are done navigating.",
    ],
    defaultActive: false,
    parameters: Type.Object({
      action: Type.Optional(
        Type.String({
          description: 'What to do: "set" (default, replaces the list) or "clear".',
          enum: ["set", "clear"],
        }),
      ),
      locations: Type.Optional(
        Type.Array(
          Type.Object({
            file: Type.Optional(
              Type.String({
                description:
                  "File (absolute, or relative to the session cwd). Omit to navigate within Neovim's current buffer.",
              }),
            ),
            line: Type.Optional(
              Type.Number({
                description: "1-based line number. Either line or pattern is required.",
              }),
            ),
            col: Type.Optional(
              Type.Number({ description: "1-based column to place the cursor at." }),
            ),
            pattern: Type.Optional(
              Type.String({
                description: "Search pattern (vim regex), used when line is omitted.",
              }),
            ),
            label: Type.Optional(
              Type.String({
                description:
                  "Short label shown to the user while navigating (e.g. 'handleEvent (caller)').",
              }),
            ),
          }),
          { description: "Ordered waypoints; the first entry is the first place to visit." },
        ),
      ),
    }),
    async execute(_toolCallId, params, _signal, _onUpdate, ctx) {
      const result = (text: string, details: any = {}) => ({
        content: [{ type: "text" as const, text }],
        details,
      });

      if (clients.size === 0) {
        return result(
          "No Neovim editor is connected. Ask the user to open Neovim with the pi-nvim plugin (require('pi-nvim').setup()).",
        );
      }

      const action = params.action ?? "set";
      try {
        if (action === "clear") {
          const resp = await requestNvim("clear_waypoints", {});
          if (resp.ok === false) return result(`Neovim error: ${resp.error}`);
          lastWaypoint = null;
          lastInjectedWaypoint = null;
          return result(`Cleared ${resp.removed ?? 0} waypoints from Neovim.`, {
            action,
            removed: resp.removed ?? 0,
          });
        }

        // action === "set"
        const locs = params.locations;
        if (!Array.isArray(locs) || locs.length === 0) {
          return result('action "set" requires a non-empty locations array.');
        }
        const resolved = locs.map((loc: any, i: number) => {
          if (!loc || typeof loc !== "object") {
            throw new Error(`locations[${i}] must be an object`);
          }
          const hasLine = typeof loc.line === "number" && loc.line >= 1;
          const hasPattern = typeof loc.pattern === "string" && loc.pattern !== "";
          if (!hasLine && !hasPattern) {
            throw new Error(`locations[${i}] needs a line or a pattern`);
          }
          return {
            file: loc.file ? path.resolve(ctx.cwd, loc.file) : undefined,
            line: loc.line,
            col: loc.col,
            pattern: loc.pattern,
            label: loc.label,
          };
        });
        const resp = await requestNvim("set_waypoints", { locations: resolved }, resolved[0].file);
        if (resp.ok === false) return result(`Neovim error: ${resp.error}`);
        lastWaypoint = null;
        lastInjectedWaypoint = null;
        return result(
          `Pushed ${resp.count ?? resolved.length} waypoints to Neovim. The user steps through them with :PiWaypointNext / :PiWaypointPrev (clear with :PiWaypointClear or action "clear"). Tell them the commands when you push a list.`,
          { action, count: resp.count ?? resolved.length },
        );
      } catch (e: any) {
        return result(`nvim_waypoints failed: ${e.message}`);
      }
    },
  });

  // --- Client routing ---------------------------------------------------------

  /** Choose the client best placed to handle a request for `file`. */
  function pickClient(file?: string): NvimClient | undefined {
    let best: NvimClient | undefined;
    let bestScore = -1;
    for (const c of clients.values()) {
      let score = c.attachedAt / 1e15; // recency tie-breaker
      if (file) {
        if (c.state.file === file) score += 1000;
        if (file === c.cwd || file.startsWith(c.cwd + path.sep)) score += 100 + c.cwd.length;
      } else if (c.state.file) {
        score += 1000 + c.attachedAt / 1e12;
      }
      if (score > bestScore) {
        bestScore = score;
        best = c;
      }
    }
    return best;
  }

  /** Send a server-initiated request to the best client and await its reply. */
  function requestNvim(name: string, args: any, file?: string): Promise<any> {
    const client = pickClient(file);
    if (!client) return Promise.reject(new Error("no Neovim client connected"));
    const id = crypto.randomUUID();
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        pending.delete(id);
        reject(new Error(`Neovim did not respond to ${name} within ${REQUEST_TIMEOUT_MS / 1000}s`));
      }, REQUEST_TIMEOUT_MS);
      pending.set(id, { resolve, reject, timer });
      try {
        client.conn.write(JSON.stringify({ id, type: "request", name, args }) + "\n");
      } catch (e) {
        clearTimeout(timer);
        pending.delete(id);
        reject(e instanceof Error ? e : new Error(String(e)));
      }
    });
  }

  function removeClient(conn: net.Socket) {
    if (!clients.delete(conn)) return;
    syncToolActivation();
  }

  function rejectAllPending(reason: string) {
    for (const [, p] of pending) {
      clearTimeout(p.timer);
      p.reject(new Error(reason));
    }
    pending.clear();
  }

  /** Toggle the nvim tools' active state based on whether any nvim client is attached. */
  function syncToolActivation() {
    try {
      const active = pi.getActiveTools();
      const want = clients.size > 0;
      const tools = [TOOL_NAME, TOOL_GOTO_NAME, TOOL_WAYPOINTS_NAME];
      const next = want
        ? [...new Set([...active, ...tools])]
        : active.filter((n) => !tools.includes(n));
      if (next.length !== active.length || next.some((n, i) => n !== active[i])) {
        pi.setActiveTools(next);
      }
    } catch {}
  }

  // --- Socket server ----------------------------------------------------------

  pi.on("session_start", async (_event, ctx) => {
    // Headless sessions (subagent children, `pi -p`, JSON mode) must not bind
    // a socket: the nvim plugin connects to the newest socket for a cwd, so a
    // headless child would silently hijack prompts meant for the TUI session.
    if (!ctx.hasUI) return;
    const cwd = ctx.cwd;
    sessionCwd = cwd;
    // Ensure sockets directory exists
    try {
      fs.mkdirSync(SOCKETS_DIR, { recursive: true });
    } catch {}

    socketPath = getSocketPath(cwd);
    markerFile = socketFilePath(cwd);

    // Clean up stale socket/marker
    try {
      fs.unlinkSync(socketPath);
    } catch {}
    try {
      fs.unlinkSync(markerFile);
    } catch {}

    server = net.createServer((conn) => {
      let buffer = "";
      conn.on("data", (data) => {
        buffer += data.toString();
        let newlineIdx: number;
        while ((newlineIdx = buffer.indexOf("\n")) !== -1) {
          const line = buffer.slice(0, newlineIdx).trim();
          buffer = buffer.slice(newlineIdx + 1);
          if (!line) continue;
          handleMessage(line, conn, ctx);
        }
      });
      conn.on("close", () => removeClient(conn));
      conn.on("error", () => removeClient(conn));
    });

    server.listen(socketPath, () => {
      // Register in sockets directory for discovery
      try {
        fs.mkdirSync(SOCKETS_DIR, { recursive: true });
        // Windows: named pipes aren't visible in the filesystem, so leave a
        // marker file the nvim side can stat for liveness.
        if (IS_WIN) fs.writeFileSync(markerFile!, "");
        fs.writeFileSync(
          markerFile! + ".info",
          JSON.stringify({
            socket: socketPath,
            cwd,
            pid: process.pid,
            startedAt: new Date().toISOString(),
          }),
        );
      } catch {}
    });

    server.on("error", (err) => {
      ctx.ui.notify(`pi-nvim error: ${err.message}`, "error");
    });
  });

  function handleMessage(raw: string, conn: net.Socket, ctx: ExtensionContext) {
    let msg: any;
    try {
      msg = JSON.parse(raw);
    } catch (e: any) {
      respond(conn, { ok: false, error: `Parse error: ${e.message}` });
      return;
    }

    // Reply to a server-initiated request? Route it to the pending promise.
    if (typeof msg.id === "string" && pending.has(msg.id)) {
      const p = pending.get(msg.id)!;
      clearTimeout(p.timer);
      pending.delete(msg.id);
      p.resolve(msg);
      return;
    }

    if (msg.type === "ping") {
      respond(conn, { ok: true, type: "pong" });
      return;
    }

    if (msg.type === "attach") {
      clients.set(conn, {
        conn,
        cwd: typeof msg.cwd === "string" ? msg.cwd : (sessionCwd ?? ctx.cwd),
        pid: typeof msg.nvim_pid === "number" ? msg.nvim_pid : undefined,
        state: {
          file: typeof msg.file === "string" ? msg.file : undefined,
          cursor_line: typeof msg.cursor_line === "number" ? msg.cursor_line : undefined,
        },
        attachedAt: Date.now(),
      });
      syncToolActivation();
      respond(conn, { ok: true, type: "attached" });
      // Sync agent state so a client attaching mid-run shows the spinner.
      conn.write(
        JSON.stringify({ type: "agent_status", state: agentRunning ? "working" : "idle" }) + "\n",
      );
      return;
    }

    if (msg.type === "editor_state") {
      const client = clients.get(conn);
      if (client) {
        client.state = {
          file: typeof msg.file === "string" ? msg.file : undefined,
          cursor_line: typeof msg.cursor_line === "number" ? msg.cursor_line : undefined,
          modified: typeof msg.modified === "boolean" ? msg.modified : undefined,
        };
      }
      respond(conn, { ok: true });
      return;
    }

    if (msg.type === "annotations_cleared") {
      const count = typeof msg.count === "number" ? `${msg.count}` : "unknown";
      pendingClearReminder =
        `The user just cleared all nvim_annotate annotations from Neovim (:PiClearVirtualText, ${count} removed). ` +
        "Existing annotations no longer exist; re-create them only if the user asks.";
      respond(conn, { ok: true });
      return;
    }

    if (msg.type === "waypoint_state") {
      if (typeof msg.index === "number" && typeof msg.total === "number") {
        lastWaypoint = {
          index: msg.index,
          total: msg.total,
          file: typeof msg.file === "string" ? msg.file : undefined,
          line: typeof msg.line === "number" ? msg.line : undefined,
          label: typeof msg.label === "string" ? msg.label : undefined,
        };
      }
      respond(conn, { ok: true });
      return;
    }

    if (msg.type === "prompt" && typeof msg.message === "string") {
      // Exit kitty's scrollback viewer by switching to private screen mode
      // and back. This snaps to the bottom without clearing scrollback history.
      if (process.env.TERM === "xterm-kitty" && !process.env.TMUX) {
        process.stdout.write("\x1b[?1049h\x1b[?1049l");
      }
      // Only queue as a follow-up while a run is streaming. When idle, omit
      // deliverAs so the prompt starts a turn: omp treats an explicit
      // "followUp" as queue-only even when idle, so the message never runs.
      pi.sendUserMessage(msg.message, ctx.isIdle() ? undefined : { deliverAs: "followUp" });
      respond(conn, { ok: true });
      return;
    }

    respond(conn, { ok: false, error: `Unknown command type: ${msg.type}` });
  }

  // --- Agent activity -> nvim lualine spinner ---------------------------------

  pi.on("agent_start", async () => {
    agentRunning = true;
    broadcast({ type: "agent_status", state: "working" });
  });

  pi.on("agent_end", async () => {
    agentRunning = false;
    broadcast({ type: "agent_status", state: "idle" });
  });

  // --- Prompt injection while nvim is attached --------------------------------

  pi.on("before_agent_start", async (event, _ctx) => {
    const connected = clients.size > 0;

    // Static guidance section, present only while a client is attached.
    const sections = event.systemPromptOptions?.sections;
    if (sections) {
      if (connected) sections["nvim-editor"] = NVIM_PROMPT_SECTION;
      else delete sections["nvim-editor"];
    }

    const out: { message?: { customType: string; content: string; display: boolean } } = {};
    const parts: string[] = [];

    if (connected) {
      // Notify the model when focus moves to a different file (not on every
      // cursor move, to keep context lean).
      const client = pickClient();
      const file = client?.state.file;
      if (file && file !== lastInjectedFile) {
        lastInjectedFile = file;
        const line = client?.state.cursor_line;
        parts.push(
          `[editor] Neovim focus: ${file}${typeof line === "number" ? ` (cursor at line ${line})` : ""}`,
        );
      }
    } else {
      lastInjectedFile = null;
      lastWaypoint = null;
      lastInjectedWaypoint = null;
    }

    // Where the user is in the agent's waypoint list (once per position
    // change, at turn start — never mid-run).
    if (connected && lastWaypoint) {
      const key = `${lastWaypoint.index}/${lastWaypoint.total}`;
      if (key !== lastInjectedWaypoint) {
        lastInjectedWaypoint = key;
        const where = lastWaypoint.file
          ? ` (${lastWaypoint.file}${typeof lastWaypoint.line === "number" ? `:${lastWaypoint.line}` : ""})`
          : "";
        const label = lastWaypoint.label ? ` — ${lastWaypoint.label}` : "";
        parts.push(
          `[waypoints] The user is navigating a list of ${lastWaypoint.total} waypoints and is currently at ${lastWaypoint.index}/${lastWaypoint.total}${label}${where}.`,
        );
      }
    }

    if (pendingClearReminder) {
      parts.push(`[system reminder] ${pendingClearReminder}`);
      pendingClearReminder = null;
    }

    if (parts.length > 0) {
      out.message = { customType: "pi-nvim", content: parts.join("\n"), display: true };
    }
    return out.message ? out : undefined;
  });

  function respond(conn: net.Socket, obj: any) {
    try {
      conn.write(JSON.stringify(obj) + "\n");
    } catch {}
  }

  function cleanup() {
    if (server) {
      server.close();
      server = null;
    }
    for (const c of clients.values()) {
      try {
        c.conn.destroy();
      } catch {}
    }
    clients.clear();
    rejectAllPending("pi session shutting down");
    if (!socketPath) return;
    try {
      fs.unlinkSync(socketPath);
    } catch {}
    try {
      if (markerFile) fs.unlinkSync(markerFile);
    } catch {}
    try {
      if (markerFile) fs.unlinkSync(markerFile + ".info");
    } catch {}
  }

  pi.on("session_shutdown", async () => {
    cleanup();
  });

  // Also clean up on process exit
  process.on("exit", cleanup);

  pi.registerCommand("pi-nvim-info", {
    description: "Show pi-nvim socket path and connected editors",
    handler: async (_args, ctx) => {
      if (socketPath) {
        const list = [...clients.values()]
          .map((c) => `${c.cwd}${c.state.file ? ` (focus: ${c.state.file})` : ""}`)
          .join(", ");
        ctx.ui.notify(
          `Socket: ${socketPath}\nClients: ${clients.size > 0 ? list : "none attached"}`,
          "info",
        );
      } else {
        ctx.ui.notify("pi-nvim not active", "warning");
      }
    },
  });
}
