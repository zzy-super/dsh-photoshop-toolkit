const { entrypoints, host } = require("uxp");
const photoshop = require("photoshop");
const app = photoshop.app;
const core = photoshop.core;
const action = photoshop.action;

const BASE = "http://127.0.0.1:9412";
// stable id for this panel instance: the relay registers it on the first poll and
// drops it on unload (or after 20s without polls if the unload notice is lost).
const CLIENT_ID = "ps-" + Math.random().toString(36).slice(2, 8) + "-" + Date.now().toString(36).slice(-4);

const state = {
    connected: false,
    commands: 0,
    lastAt: null,
    lastError: null,
};

function log(msg) {
    try { console.log("[dsh-bridge] " + msg); } catch (e) {}
}

function ui() {
    const dot = document.getElementById("status");
    const info = document.getElementById("info");
    if (!dot || !info) { return; }
    dot.textContent = state.connected ? "●" : "○";
    dot.className = state.connected ? "ok" : "bad";
    info.innerHTML =
        "Photoshop <code>" + host.version + "</code><br>" +
        "bridge <code>" + (state.connected ? "live" : "waiting") + "</code><br>" +
        "client <code>" + CLIENT_ID + "</code><br>" +
        "commands <code>" + state.commands + "</code>" +
        (state.lastError ? "<br><span class=\"bad\">" + state.lastError + "</span>" : "");
}

function sleep(ms) {
    return new Promise((r) => setTimeout(r, ms));
}

async function runBatchPlay(cmd) {
    const descriptors = cmd.descriptors || [];
    if (cmd.modal === false) {
        return await action.batchPlay(descriptors, Object.assign({}, cmd.options || {}));
    }
    const options = Object.assign({ synchronousExecution: false, modalBehavior: "execute" }, cmd.options || {});
    let out = null;
    await core.executeAsModal(async () => {
        out = await action.batchPlay(descriptors, options);
    }, { commandName: cmd.commandName || "DSH Bridge" });
    return out;
}

async function handle(cmd) {
    switch (cmd.op) {
        case "ping":
            return { ok: true, data: "pong" };
        case "info":
            return {
                ok: true,
                data: {
                    version: app.version,
                    documents: app.documents.length,
                    active: app.documents.length ? app.activeDocument.title : null,
                    host: host.version,
                },
            };
        case "batchPlay":
            return { ok: true, data: await runBatchPlay(cmd) };
        case "cmd":
            return await runUxpCommand(cmd);
        case "state": {
            const doc = app.documents.length ? app.activeDocument : null;
            const out = {
                version: app.version,
                documents: app.documents.length,
                active: null,
            };
            if (doc) {
                out.active = {
                    title: doc.title,
                    width: doc.width,
                    height: doc.height,
                    resolution: doc.resolution,
                    mode: doc.mode,
                    layers: doc.layers.length,
                };
                out.layers = doc.layers.map((l) => ({ name: l.name, kind: l.kind, visible: l.visible, opacity: l.opacity }));
                try {
                    out.selection = doc.selection && doc.selection.bounds ? doc.selection.bounds : null;
                } catch (e) {
                    out.selection = null;
                }
            }
            return { ok: true, data: out };
        }
        default:
            return { ok: false, error: "unknown op: " + cmd.op };
    }
}

// Watchdog state. A command whose promise never settles leaves the loop parked
// in "await" forever; the event loop itself is still free, so a timer can notice
// and cut it loose. `generation` makes results from that stale iteration
// harmless once a fresh loop has taken over.
let generation = 0;
let busy = null;
const CMD_TIMEOUT_MS = 25000;

async function postResult(id, out) {
    try {
        await fetch(BASE + "/result", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ id, client: CLIENT_ID, ok: out.ok !== false, data: out.data, error: out.error }),
        });
    }
    catch (e) { /* the relay will time out on its own */ }
}

async function loop() {
    const gen = generation;
    try {
        const res = await fetch(BASE + "/next?client=" + encodeURIComponent(CLIENT_ID));
        state.connected = true;
        if (res.status === 204) {
            ui();
            return;
        }
        const cmd = await res.json();
        busy = { id: cmd.id, started: Date.now(), op: cmd.op };
        let out;
        try {
            out = await handle(cmd);
        } catch (e) {
            out = { ok: false, error: String((e && e.message) || e) };
        }
        busy = null;
        if (gen !== generation) { return; }   // the watchdog already gave up on this one
        state.commands++;
        state.lastAt = Date.now();
        state.lastError = out.ok === false ? out.error : null;
        log("cmd " + cmd.id + " op=" + cmd.op + " ok=" + (out.ok !== false) + (out.error ? " err=" + out.error : ""));
        ui();
        await postResult(cmd.id, out);
    } catch (e) {
        busy = null;
        state.connected = false;
        state.lastError = String((e && e.message) || e);
        ui();
        await sleep(900);
    } finally {
        if (gen === generation) { setTimeout(loop, 25); }
    }
}

/* ------------------------------------------------------------------ sentinel --
 * Mirrors the heartbeat/pid sentinel the workflow switch already uses for the
 * Blender and UE buttons: prove you are alive on a schedule, and let the
 * supervisor replace you when you stop.
 */
function startSentinel() {
    // heartbeat: tells the relay "I am alive even when idle"
    setInterval(async () => {
        try {
            await fetch(BASE + "/heartbeat", {
                method: "POST",
                headers: { "Content-Type": "application/json" },
                body: JSON.stringify({
                    client: CLIENT_ID,
                    busyMs: busy ? Date.now() - busy.started : 0,
                    busyOp: busy ? busy.op : null,
                    commands: state.commands,
                }),
            });
        }
        catch (e) { /* relay down; the relay side notices the gap */ }
    }, 5000);

    // watchdog: cut a wedged command loose and restart the poll loop
    setInterval(() => {
        if (!busy) { return; }
        const age = Date.now() - busy.started;
        if (age < CMD_TIMEOUT_MS) { return; }
        const stuck = busy;
        busy = null;
        generation++;
        state.lastError = "watchdog: " + stuck.op + " exceeded " + CMD_TIMEOUT_MS + "ms";
        log(state.lastError);
        ui();
        postResult(stuck.id, { ok: false, error: state.lastError });
        setTimeout(loop, 25);
    }, 2000);
}

/* ---------------------------------------------------------------- UXP host --
 * Commands implemented inside the panel. Unlike ExtendScript, this JS context is
 * persistent, so nothing is re-parsed per command - that is the whole point of
 * mirroring the toolkit here. Mutations go through batchPlay inside
 * executeAsModal; reads use the DOM directly.
 */

const constants = photoshop.constants;

function hexToRgb(hex) {
    const h = String(hex || "000000").replace(/^#/, "");
    const full = h.length === 3 ? h.split("").map((c) => c + c).join("") : h;
    const v = parseInt(full, 16) || 0;
    return { r: (v >> 16) & 255, g: (v >> 8) & 255, b: v & 255 };
}

async function bp(descriptors) {
    return await action.batchPlay(descriptors, { synchronousExecution: false, modalBehavior: "execute" });
}

async function inModal(fn, name) {
    let out;
    await core.executeAsModal(async () => { out = await fn(); }, { commandName: name || "DSH" });
    return out;
}

function docState(d) {
    return {
        name: d.title,
        width: Math.round(d.width),
        height: Math.round(d.height),
        resolution: d.resolution,
        mode: String(d.mode),
        layerCount: d.layers.length,
    };
}

// keep this in step with lib.jsx layerInfo: the panel is the fast path for
// `state`/`layers`, so a thin mapping here silently loses information
function layerInfo(l) {
    const o = { name: l.name, kind: String(l.kind), visible: l.visible, opacity: l.opacity };
    try {
        const b = l.bounds;
        if (b) {
            o.bounds = [b.left, b.top, b.right, b.bottom];
            o.size = [Math.round(b.right - b.left), Math.round(b.bottom - b.top)];
            o.position = [Math.round(b.left), Math.round(b.top)];
        }
    }
    catch (e) { /* groups and empty layers have no bounds */ }
    try {
        if (String(l.kind) === "text") {
            const t = l.textItem;
            o.text = t.contents;
            try { o.fontSize = t.size; } catch (e1) { }
            try { o.font = String(t.font); } catch (e2) { }
        }
        else if (String(l.kind) === "pixel" || String(l.kind) === "smartObject") {
            /* nothing extra */
        }
    }
    catch (e) { /* text API not available for this layer */ }
    return o;
}

const UXP_CMDS = {
    async state() {
        const doc = app.documents.length ? app.activeDocument : null;
        const out = { host: host.version, documents: app.documents.map(docState), active: null };
        if (doc) {
            out.active = docState(doc);
            out.active.layers = doc.layers.map(layerInfo);
            try {
                const b = doc.selection.bounds;
                out.selection = b ? { has: true, bounds: [b.left, b.top, b.right, b.bottom] } : { has: false };
            }
            catch (e) { out.selection = { has: false }; }
        }
        return out;
    },

    async layers() {
        const d = app.activeDocument;
        return { document: d.title, layers: d.layers.map(layerInfo) };
    },

    async select(p) {
        const d = app.activeDocument;
        await inModal(async () => {
            if (p.all) { d.selection.selectAll(); }
            else if (p.none) { d.selection.deselect(); }
            else {
                d.selection.selectRectangle({
                    top: Number(p.y1), left: Number(p.x1),
                    bottom: Number(p.y2), right: Number(p.x2),
                });
            }
        }, "DSH select");
        let bounds = null;
        try { const b = d.selection.bounds; bounds = b ? [b.left, b.top, b.right, b.bottom] : null; } catch (e) { bounds = null; }
        return { bounds };
    },

    async fill(p) {
        const c = hexToRgb(p.hex);
        await inModal(async () => await bp([{
            _obj: "fill",
            using: { _enum: "fillContents", _value: "color" },
            color: { _obj: "RGBColor", red: c.r, green: c.g, blue: c.b },
            opacity: { _unit: "percentUnit", _value: Number(p.opacity || 100) },
            mode: { _enum: "blendMode", _value: "normal" },
        }]), "DSH fill");
        return { filled: String(p.hex || "000000").toUpperCase() };
    },

    async filter(p) {
        const name = p.name || "gaussianBlur";
        if (name === "invert") {
            await inModal(async () => await bp([{ _obj: "invert" }]), "DSH invert");
            return { filter: "invert" };
        }
        if (name === "gaussianBlur") {
            const radius = Number(p.radius || 5);
            await inModal(async () => await bp([{ _obj: "gaussianBlur", radius: { _unit: "pixelsUnit", _value: radius } }]), "DSH blur");
            return { filter: "gaussianBlur", radius };
        }
        throw new Error("unsupported filter: " + name);
    },

    async mask(p) {
        const mode = p.mode || "revealAll";
        await inModal(async () => await bp([{
            _obj: "make",
            new: { _class: "channel" },
            at: { _ref: "channel", _enum: "channel", _value: "mask" },
            using: { _enum: "userMaskEnabled", _value: mode },
        }]), "DSH add layer mask");
        return { mode };
    },

    async flatten() {
        await inModal(async () => await bp([{ _obj: "flattenImage" }]), "DSH flatten");
        return { layerCount: app.activeDocument.layers.length };
    },

    async undo(p) {
        const steps = Number(p.steps || 1);
        await inModal(async () => {
            for (let i = 0; i < steps; i++) {
                await bp([{ _obj: "select", _target: [{ _ref: "historyState", _enum: "ordinal", _value: "backwardEnum" }] }]);
            }
        }, "DSH undo");
        return { steps };
    },

    async close(p) {
        const d = app.activeDocument;
        const title = d.title;
        await inModal(async () => {
            await d.close(p && p.save ? constants.SaveOptions.SAVECHANGES : constants.SaveOptions.DONOTSAVECHANGES);
        }, "DSH close");
        return { closed: title };
    },

    async batch(p) {
        const ops = p.ops || [];
        const results = [];
        let failed = 0;
        for (let i = 0; i < ops.length; i++) {
            const op = ops[i] || {};
            const fn = UXP_CMDS[op.cmd];
            if (!fn || op.cmd === "batch") {
                results.push({ index: i, cmd: op.cmd, ok: false, error: "not uxp-capable: " + op.cmd });
                failed++;
                continue;
            }
            try {
                const data = await fn(op.params || {});
                results.push({ index: i, cmd: op.cmd, ok: true, data, error: null });
            }
            catch (e) {
                results.push({ index: i, cmd: op.cmd, ok: false, error: String((e && e.message) || e) });
                failed++;
            }
        }
        return { total: results.length, failed, results };
    },
};

async function runUxpCommand(cmd) {
    const fn = UXP_CMDS[cmd.name];
    if (!fn) { return { ok: false, error: "unknown uxp command: " + cmd.name }; }
    try {
        return { ok: true, data: await fn(cmd.params || {}) };
    }
    catch (e) {
        return { ok: false, error: String((e && e.message) || e) };
    }
}

entrypoints.setup({
    panels: {
        dshBridgePanel: {
            show() {
                ui();
                if (!state.started) {
                    state.started = true;
                    startSentinel();
                    loop();
                }
            },
            hide() {},
        },
    },
});

// start immediately too: the plugin may load with the panel collapsed
if (!state.started) {
    state.started = true;
    startSentinel();
    setTimeout(loop, 200);
}

// tell the relay we are going away so it removes us from its registry at once
// (if this notice is lost the relay sweeps us after 20s without a poll)
try {
    const bye = () => {
        try {
            fetch(BASE + "/bye", {
                method: "POST",
                headers: { "Content-Type": "application/json" },
                body: JSON.stringify({ client: CLIENT_ID }),
            });
        }
        catch (e) {}
    };
    window.addEventListener("unload", bye);
    window.addEventListener("beforeunload", bye);
}
catch (e) {}
