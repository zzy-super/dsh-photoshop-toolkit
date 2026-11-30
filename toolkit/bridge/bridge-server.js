// DSH <-> Photoshop UXP bridge relay (persistent).
//
// Zero dependencies: node:http + long polling.
//
//   GET  /next?client=<id>   panel long-poll: returns a queued command or 204
//   POST /result             panel posts { id, ok, data, error }
//   POST /exec               caller posts { op, descriptors, timeoutMs } -> waits for result
//   POST /bye                panel says "I am unloading" { client }
//   GET  /health             { panel, clients, queue, ... }
//   GET  /clients            registered panels
//   GET  /queue              queued commands (inspection)
//   POST /purge              drop the persisted queue
//
// Persistence: the pending queue is written to bridge/state.json so commands
// survive a relay restart or a reboot. Entries carry a TTL and are dropped when
// stale, so a dead command can never be replayed days later.
//
// Run:  node bridge-server.js [port]

const http = require("node:http");
const fs = require("node:fs");
const path = require("node:path");
const { URL } = require("node:url");

const PORT = Number(process.argv[2] || 9412);
const HOLD_MS = 8000;
const CLIENT_TIMEOUT_MS = 20000;
const DEFAULT_TTL_MS = 5 * 60 * 1000;

const STATE_FILE = path.join(__dirname, "state.json");
const LOG_FILE = path.join(__dirname, "server.log");
const STALL_MS = 20000; // no heartbeat for this long => the panel is wedged
const LOG_PREFIX = "[dsh-ps-bridge]";

// tee console output to a file so the log survives running hidden (wscript / task)
(function teeConsole() {
    for (const level of ["log", "error"]) {
        const original = console[level].bind(console);
        console[level] = (...args) => {
            original(...args);
            try {
                if (fs.existsSync(LOG_FILE) && fs.statSync(LOG_FILE).size > 2 * 1024 * 1024) {
                    fs.writeFileSync(LOG_FILE, "");
                }
                const line = args
                    .map((a) => (typeof a === "string" ? a : (a && a.stack) || JSON.stringify(a)))
                    .join(" ");
                fs.appendFileSync(LOG_FILE, `${new Date().toISOString()} ${line}\n`);
            }
            catch (e) { /* logging must never break the relay */ }
        };
    }
}());

/** @type {{queue: Array, clients: Map<string, any>, pending: Map<number, any>}} */
const state = {
    queue: [],
    clients: new Map(),
    pending: new Map(),
    beats: new Map(), // client -> { at, busyMs, busyOp, commands }
};

let seq = 0;
let persistTimer = null;

/* ------------------------------------------------------------------ persist */

function loadState() {
    try {
        if (!fs.existsSync(STATE_FILE)) { return; }
        let text = fs.readFileSync(STATE_FILE, "utf8");
        if (text.charCodeAt(0) === 0xFEFF) { text = text.slice(1); } // tolerate a BOM
        const raw = JSON.parse(text);
        const now = Date.now();
        const kept = [];
        for (const cmd of (raw.queue || [])) {
            if (!cmd || typeof cmd.id !== "number") { continue; }
            const expiresAt = Number(cmd.expiresAt || 0);
            if (expiresAt && expiresAt < now) {
                console.log(`${LOG_PREFIX} dropping expired queued command ${cmd.id}`);
                continue;
            }
            kept.push(cmd);
            if (cmd.id > seq) { seq = cmd.id; }
        }
        state.queue = kept;
        console.log(`${LOG_PREFIX} restored ${kept.length} queued command(s) from state.json`);
    }
    catch (err) {
        console.error(`${LOG_PREFIX} could not read state.json:`, err.message);
    }
}

function writeStateNow() {
    try {
        const payload = JSON.stringify({ savedAt: Date.now(), queue: state.queue }, null, 2);
        const tmp = STATE_FILE + ".tmp";
        fs.writeFileSync(tmp, payload, "utf8");
        fs.renameSync(tmp, STATE_FILE);
    }
    catch (err) {
        console.error(`${LOG_PREFIX} could not write state.json:`, err.message);
    }
}

function persist() {
    if (persistTimer) { return; }
    persistTimer = setTimeout(() => {
        persistTimer = null;
        writeStateNow();
    }, 150);
}

/* ---------------------------------------------------------------- clients */

function touchClient(id) {
    if (!id) { return null; }
    let c = state.clients.get(id);
    if (!c) {
        c = { id, connectedAt: Date.now(), lastSeen: Date.now(), polls: 0 };
        state.clients.set(id, c);
        console.log(`${LOG_PREFIX} panel registered: ${id}`);
    }
    c.lastSeen = Date.now();
    return c;
}

function dropClient(id, reason) {
    const c = state.clients.get(id);
    if (!c) { return false; }
    state.clients.delete(id);
    console.log(`${LOG_PREFIX} panel unregistered: ${id} (${reason})`);
    return true;
}

function sweepClients() {
    const now = Date.now();
    for (const [id, c] of [...state.clients.entries()]) {
        // a client that is executing a command cannot poll; do not drop it mid-work
        if (c.busyUntil && c.busyUntil > now) { continue; }
        if (now - c.lastSeen > CLIENT_TIMEOUT_MS) {
            dropClient(id, "timeout");
        }
    }
}

function panelAlive() {
    sweepClients();
    return state.clients.size > 0;
}

function latestBeat() {
    let newest = null;
    for (const [id, b] of state.beats.entries()) {
        if (!state.clients.has(id)) { state.beats.delete(id); continue; }
        if (!newest || b.at > newest.at) { newest = b; }
    }
    if (!newest) { return null; }
    return {
        ageMs: Date.now() - newest.at,
        busyMs: newest.busyMs,
        busyOp: newest.busyOp,
        commands: newest.commands,
    };
}

/* ---------------------------------------------------------------- helpers */

function reply(res, status, body) {
    if (!res || typeof res.writeHead !== "function" || res.writableEnded) { return; }
    const text = JSON.stringify(body);
    res.writeHead(status, {
        "Content-Type": "application/json; charset=utf-8",
        "Content-Length": Buffer.byteLength(text),
        "Access-Control-Allow-Origin": "*",
    });
    res.end(text);
}

function readBody(req) {
    return new Promise((resolve, reject) => {
        let raw = "";
        req.setEncoding("utf8");
        req.on("data", (c) => { raw += c; });
        req.on("end", () => {
            if (!raw) { resolve({}); return; }
            try { resolve(JSON.parse(raw)); } catch (e) { reject(e); }
        });
        req.on("error", reject);
    });
}

const parked = []; // { res, client, timer }

function dispatchOne() {
    // hand one queued command to one parked poll
    while (parked.length > 0 && state.queue.length > 0) {
        const entry = parked.shift();
        clearTimeout(entry.timer);
        const cmd = state.queue.shift();
        persist();
        if (entry.client) {
            touchClient(entry.client);
            const c = state.clients.get(entry.client);
            if (c) { c.busyUntil = Date.now() + 120000; }
        }
        reply(entry.res, 200, cmd);
    }
}

/* ----------------------------------------------------------------- server */

const server = http.createServer(async (req, res) => {
    const url = new URL(req.url, "http://127.0.0.1");

    if (req.method === "OPTIONS") {
        res.writeHead(204, {
            "Access-Control-Allow-Origin": "*",
            "Access-Control-Allow-Methods": "GET,POST,OPTIONS",
            "Access-Control-Allow-Headers": "Content-Type",
        });
        res.end();
        return;
    }

    if (url.pathname === "/health") {
        sweepClients();
        const beat = latestBeat();
        reply(res, 200, {
            panel: state.clients.size > 0,
            clients: [...state.clients.values()].map((c) => ({
                id: c.id,
                connectedMs: Date.now() - c.connectedAt,
                lastSeenMs: Date.now() - c.lastSeen,
            })),
            beat,
            stalled: beat ? beat.ageMs > STALL_MS : state.clients.size > 0,
            queue: state.queue.length,
            pending: state.pending.size,
            persisted: fs.existsSync(STATE_FILE),
        });
        return;
    }

    if (url.pathname === "/clients") {
        sweepClients();
        reply(res, 200, { clients: [...state.clients.values()] });
        return;
    }

    if (url.pathname === "/queue") {
        reply(res, 200, {
            queue: state.queue.map((c) => ({
                id: c.id, op: c.op,
                enqueuedAt: c.enqueuedAt, expiresAt: c.expiresAt,
                ageMs: Date.now() - (c.enqueuedAt || 0),
            })),
        });
        return;
    }

    if (url.pathname === "/purge" && req.method === "POST") {
        const n = state.queue.length;
        state.queue = [];
        persist();
        reply(res, 200, { purged: n });
        return;
    }

    if (url.pathname === "/heartbeat" && req.method === "POST") {
        let body = {};
        try { body = await readBody(req); } catch (e) { /* ignore */ }
        const id = String(body.client || "");
        if (id) {
            touchClient(id);
            state.beats.set(id, {
                at: Date.now(),
                busyMs: Number(body.busyMs || 0),
                busyOp: body.busyOp || null,
                commands: Number(body.commands || 0),
            });
        }
        reply(res, 200, { ok: true });
        return;
    }

    if (url.pathname === "/bye" && req.method === "POST") {
        let body = {};
        try { body = await readBody(req); } catch (e) { /* ignore */ }
        const dropped = body.client ? dropClient(String(body.client), "panel unload") : false;
        if (body.client) { state.beats.delete(String(body.client)); }
        reply(res, 200, { ok: true, dropped });
        return;
    }

    if (url.pathname === "/next" && req.method === "GET") {
        const clientId = url.searchParams.get("client") || "";
        if (clientId) { touchClient(clientId); }

        if (state.queue.length > 0) {
            const cmd = state.queue.shift();
            persist();
            reply(res, 200, cmd);
            return;
        }

        const entry = { res, client: clientId, timer: null };
        entry.timer = setTimeout(() => {
            const i = parked.indexOf(entry);
            if (i >= 0) { parked.splice(i, 1); }
            if (!res.writableEnded) {
                res.writeHead(204, { "Access-Control-Allow-Origin": "*" });
                res.end();
            }
        }, HOLD_MS);
        parked.push(entry);
        res.on("close", () => {
            clearTimeout(entry.timer);
            const i = parked.indexOf(entry);
            if (i >= 0) { parked.splice(i, 1); }
        });
        return;
    }

    if (url.pathname === "/result" && req.method === "POST") {
        let body;
        try { body = await readBody(req); } catch (e) { reply(res, 400, { error: "bad json" }); return; }
        if (body.client) {
            touchClient(String(body.client));
            const c = state.clients.get(String(body.client));
            if (c) { c.busyUntil = 0; }
        }
        const slot = state.pending.get(body.id);
        if (slot) {
            clearTimeout(slot.timer);
            state.pending.delete(body.id);
            slot.resolve(body);
        }
        reply(res, 200, { ok: true });
        return;
    }

    if (url.pathname === "/exec" && req.method === "POST") {
        let body;
        try { body = await readBody(req); } catch (e) { reply(res, 400, { error: "bad json" }); return; }
        if (!panelAlive()) {
            reply(res, 503, { ok: false, error: "panel not connected (no poll in the last 20s)" });
            return;
        }
        const beat = latestBeat();
        if (beat && beat.ageMs > STALL_MS) {
            reply(res, 503, {
                ok: false,
                error: "panel stalled: no heartbeat for " + Math.round(beat.ageMs / 1000) + "s"
                    + (beat.busyOp ? " (stuck on " + beat.busyOp + ")" : ""),
            });
            return;
        }

        const id = ++seq;
        const ttl = Number(body.ttlMs || DEFAULT_TTL_MS);
        const cmd = Object.assign({}, body, {
            id,
            enqueuedAt: Date.now(),
            expiresAt: Date.now() + ttl,
        });
        delete cmd.timeoutMs;
        delete cmd.ttlMs;

        const timeoutMs = Number(body.timeoutMs || 20000);
        const promise = new Promise((resolve) => {
            const timer = setTimeout(() => {
                state.pending.delete(id);
                // The caller was just told it failed: leaving the command in the
                // queue lets the panel run it minutes later, so a "failed"
                // mutation would still land. Drop it and say so.
                const before = state.queue.length;
                state.queue = state.queue.filter((item) => item.id !== id);
                if (state.queue.length !== before) persist();
                resolve({ ok: false, error: "timeout waiting for panel", id, dropped: state.queue.length !== before });
            }, timeoutMs);
            state.pending.set(id, { resolve, timer });
        });

        state.queue.push(cmd);
        persist();
        dispatchOne();
        const result = await promise;
        reply(res, 200, Object.assign({ id }, result));
        return;
    }

    reply(res, 404, { error: "not found" });
});

/* ------------------------------------------------------------------- boot */

loadState();

server.listen(PORT, "127.0.0.1", () => {
    console.log(`${LOG_PREFIX} listening on http://127.0.0.1:${PORT}  (queue=${state.queue.length})`);
});

setInterval(() => sweepClients(), 5000).unref();

function shutdown(sig) {
    console.log(`${LOG_PREFIX} ${sig} received, flushing queue (${state.queue.length})`);
    writeStateNow();
    server.close(() => process.exit(0));
    setTimeout(() => process.exit(0), 800).unref();
}

process.on("SIGINT", () => shutdown("SIGINT"));
process.on("SIGTERM", () => shutdown("SIGTERM"));
process.on("uncaughtException", (err) => {
    console.error(`${LOG_PREFIX} uncaught:`, err && err.stack || err);
});
process.on("unhandledRejection", (err) => {
    console.error(`${LOG_PREFIX} unhandled rejection:`, err && err.stack || err);
});
