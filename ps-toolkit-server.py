#!/usr/bin/env python3
"""ps-toolkit-server.py - DSH MCP server exposing the Photoshop toolkit as tools.

Speaks MCP over stdio (newline-delimited JSON-RPC) and shells out to
ps-toolkit/ps.ps1, which owns the COM/ExtendScript + UXP bridge details.

The switch owns this server's lifecycle: selecting the Photoshop segment puts
@local/ps-toolkit into dsh.profile.bundles, which makes DSH spawn this process;
switching away removes the bundle and the process dies with it. The relay and
the resident COM session are started/stopped by the same switch call.
"""
import base64
import difflib
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import threading
import time

for _s in (sys.stdin, sys.stdout, sys.stderr):
    try:
        _s.reconfigure(encoding="utf-8", errors="replace")
    except Exception:  # noqa: BLE001
        pass

HERE = os.path.dirname(os.path.abspath(__file__))
TOOLKIT = os.environ.get("DSH_PS_TOOLKIT") or os.path.join(HERE, "toolkit")
WORKSPACE = os.environ.get("DSH_PS_WORKSPACE") or os.path.dirname(TOOLKIT)
PS1 = os.path.join(TOOLKIT, "ps.ps1")
PROFILE = os.environ.get("DSH_PS_PROFILE", "desktop")
SHELL = os.environ.get("DSH_PS_SHELL", "powershell")
BRIDGE_URL = os.environ.get("DSH_PS_BRIDGE_URL", "http://127.0.0.1:9412")
SWITCH_URL = os.environ.get("DSH_PS_SWITCH_URL", "http://127.0.0.1:8713")
SESSION_PORT = int(os.environ.get("DSH_PS_SESSION_PORT", "9413"))
BORN = int(time.time())
BASELINE_DIR = os.path.join(TOOLKIT, "baselines")
TOOLOUT_DIR = os.path.join(TOOLKIT, "out", "toolout")
MAX_CHARS = 7000

SERVER_INFO = {"name": "ps-toolkit", "version": "1.2.1"}
PROTOCOL = "2025-06-18"


# A long-lived server keeps running the code it started with, so "I fixed it" and
# "the tool uses it" are different facts. mtime+size tells them apart for free.
def build_id(path):
    try:
        st = os.stat(path)
        return f"{int(st.st_mtime)}-{st.st_size}"
    except OSError:
        return "unknown"


BUILD = build_id(__file__)


def toolkit_build():
    """The command library is re-read by ps.ps1 on every call, so its build id is
    the one that actually describes the behaviour behind these tools."""
    return build_id(os.path.join(TOOLKIT, "lib.jsx"))


def known_commands():
    """Valid ps.ps1 command names, parsed locally so a typo costs 10 ms instead of
    a full PowerShell round trip (same idea as the UE symbol pre-check)."""
    names = set()
    try:
        with open(os.path.join(TOOLKIT, "lib.jsx"), encoding="utf-8") as fh:
            names |= set(re.findall(r"DSH\.cmd\.([A-Za-z]+)\s*=\s*function", fh.read()))
    except OSError:
        pass
    try:
        with open(os.path.join(TOOLKIT, "ps.ps1"), encoding="utf-8-sig") as fh:
            names |= set(re.findall(r"(?m)^\s+'([A-Za-z_]+)'\s*\{", fh.read()))
    except OSError:
        pass
    return names


# ps.ps1 dispatches these three in its bridge-only branch ("uxp","mask","live")
# instead of a switch case, so the switch scrape above never sees them. Without
# this the pre-check rejects `mask` - the panel-only feature the docs advertise.
KNOWN = known_commands() | {"mask", "uxp", "live"}


def trim(text, tag):
    """Keep tool results out of the context budget: full text goes to disk."""
    if len(text) <= MAX_CHARS:
        return text
    try:
        os.makedirs(TOOLOUT_DIR, exist_ok=True)
        path = os.path.join(TOOLOUT_DIR, f"{tag}-{int(time.time())}.txt")
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(text)
        files = sorted(
            (os.path.join(TOOLOUT_DIR, f) for f in os.listdir(TOOLOUT_DIR)),
            key=lambda p: os.path.getmtime(p), reverse=True)
        for old in files[200:]:
            try:
                os.remove(old)
            except OSError:
                pass
        return text[:MAX_CHARS] + f"\n... truncated ({len(text)} chars). full: {path}"
    except OSError:
        return text[:MAX_CHARS] + "\n... truncated"



def _heartbeat():
    try:
        path = os.path.join(tempfile.gettempdir(), "dsh-ps-toolkit-" + PROFILE + ".alive")
        with open(path, "w", encoding="utf-8") as fh:
            json.dump({"pid": os.getpid(), "at": int(time.time()), "born": BORN}, fh)
    except Exception:  # noqa: BLE001
        pass


def _decode(raw):
    for enc in ("utf-8", "gbk"):
        try:
            return raw.decode(enc)
        except Exception:  # noqa: BLE001
            continue
    return raw.decode("utf-8", "replace")


def run_ps(command, params=None, timeout=240, extra=None):
    """Invoke ps.ps1 and return its stdout text (one JSON line).

    Parameters travel in a temp file: Windows strips the double quotes out of a
    JSON literal handed to powershell.exe on the command line, which used to
    arrive as `{width:320,...}` and fail to parse."""
    args = [SHELL, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", PS1,
            "-ToolkitDir", TOOLKIT, "-Command", str(command), "-Json"]
    tmp = None
    if params:
        fd, tmp = tempfile.mkstemp(prefix="dsh-ps-args-", suffix=".json")
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(params, fh, ensure_ascii=False)
        args += ["-ArgsFile", tmp]
    if extra:
        args += list(extra)
    try:
        proc = subprocess.run(args, capture_output=True, timeout=timeout)
    finally:
        if tmp:
            try:
                os.remove(tmp)
            except OSError:
                pass
    out = _decode(proc.stdout or b"")
    err = _decode(proc.stderr or b"")
    if proc.returncode != 0 or not out.strip():
        detail = (out.strip() + "\n" + err.strip()).strip()
        raise RuntimeError(detail or ("ps.ps1 exited with " + str(proc.returncode)))
    return out.strip()


def http_json(url, timeout=5):
    import urllib.request
    with urllib.request.urlopen(url, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8", "replace"))


def port_open(port, host="127.0.0.1"):
    try:
        with socket.create_connection((host, port), timeout=1.5):
            return True
    except OSError:
        return False


def thumb_b64(path, max_side=1024):
    try:
        from PIL import Image
    except Exception:  # noqa: BLE001
        return None
    try:
        img = Image.open(path).convert("RGB")
        img.thumbnail((max_side, max_side))
        buf = tempfile.SpooledTemporaryFile()
        img.save(buf, format="PNG")
        buf.seek(0)
        return base64.b64encode(buf.read()).decode("ascii")
    except Exception:  # noqa: BLE001
        return None


def snapshot_layers():
    """Structural snapshot: what the document is made of, not what it looks like."""
    payload = json.loads(run_ps("layers", timeout=90))
    data = payload.get("data") or {}
    layers = data.get("layers") or []
    norm = []
    for L in layers:
        norm.append({
            "name": L.get("name"),
            "kind": L.get("kind"),
            "position": L.get("position"),
            "size": L.get("size"),
            "text": L.get("text"),
            "visible": L.get("visible"),
            "opacity": L.get("opacity"),
        })
    return {"document": data.get("document"), "layers": norm}


def diff_layers(base, cur):
    """Say 'Title moved (+12, 0)', not '3.4% of pixels changed'."""
    b = {L["name"]: L for L in base}
    c = {L["name"]: L for L in cur}
    changes = []
    for name in sorted(set(b) & set(c)):
        bl, cl = b[name], c[name]
        if bl.get("kind") != cl.get("kind"):
            changes.append(f"{name}: kind {bl.get('kind')} -> {cl.get('kind')}")
        if bl.get("text") != cl.get("text"):
            changes.append(f"{name}: text {bl.get('text')!r} -> {cl.get('text')!r}")
        bp, cp = bl.get("position") or [0, 0], cl.get("position") or [0, 0]
        dx, dy = cp[0] - bp[0], cp[1] - bp[1]
        if abs(dx) > 0.5 or abs(dy) > 0.5:
            changes.append(f"{name}: moved ({dx:+.0f}, {dy:+.0f})")
        bs, cs = bl.get("size") or [0, 0], cl.get("size") or [0, 0]
        dw, dh = cs[0] - bs[0], cs[1] - bs[1]
        if abs(dw) > 0.5 or abs(dh) > 0.5:
            changes.append(f"{name}: resized ({dw:+.0f}, {dh:+.0f})")
        if bool(bl.get("visible")) != bool(cl.get("visible")):
            changes.append(f"{name}: visible -> {cl.get('visible')}")
        if bl.get("opacity") != cl.get("opacity"):
            changes.append(f"{name}: opacity {bl.get('opacity')} -> {cl.get('opacity')}")
    for name in sorted(set(c) - set(b)):
        changes.append(f"{name}: added ({c[name].get('kind')})")
    for name in sorted(set(b) - set(c)):
        changes.append(f"{name}: removed")
    return changes


def baseline_path(name):
    safe = re.sub(r"[^A-Za-z0-9_.-]", "_", name)
    return os.path.join(BASELINE_DIR, safe + ".json")


def list_baselines():
    if not os.path.isdir(BASELINE_DIR):
        return []
    out = []
    for fname in sorted(os.listdir(BASELINE_DIR)):
        if not fname.endswith(".json"):
            continue
        path = os.path.join(BASELINE_DIR, fname)
        try:
            with open(path, encoding="utf-8") as fh:
                doc = json.load(fh)
        except (OSError, json.JSONDecodeError):
            continue
        out.append({
            "name": fname[:-5],
            "at": doc.get("at"),
            "document": doc.get("document"),
            "layers": len(doc.get("layers") or []),
            "mtime": int(os.path.getmtime(path)),
        })
    return sorted(out, key=lambda d: d["mtime"], reverse=True)


def channel_stats(png_path):
    """Real per-channel data, not one derived luma.

    Photoshop hands back a rendered RGBA image, so the alpha channel and the RGB
    separations are genuine passes (the earlier version collapsed everything into
    luminance). Edge energy stays derived - it is a measurement of the render,
    not a separate render."""
    try:
        from PIL import Image, ImageFilter
    except Exception:  # noqa: BLE001
        return None
    try:
        img = Image.open(png_path)
    except Exception:  # noqa: BLE001
        return None
    rgb = img.convert("RGB")
    channels = {}
    for name, idx in (("r", 0), ("g", 1), ("b", 2)):
        band = rgb.getchannel(idx)
        hist = band.histogram()
        total = sum(hist) or 1
        channels[name] = round(sum(i * v for i, v in enumerate(hist)) / total, 2)
    luma = rgb.convert("L")
    hist = luma.histogram()
    total = sum(hist) or 1
    bins = [round(sum(hist[i * 32:(i + 1) * 32]) / total, 4) for i in range(8)]
    edges = luma.filter(ImageFilter.FIND_EDGES).histogram()
    etotal = sum(edges) or 1
    energy = sum(i * v for i, v in enumerate(edges)) / etotal
    alpha = None
    if "A" in img.getbands():
        a = img.getchannel("A").histogram()
        alpha = round(sum(a[9:]) / (sum(a) or 1), 4)
    # material signature: saturation survives a lighting change far better than
    # luma does, so it separates "relit" from "repainted"
    small = rgb.resize((96, 96))
    px = list(small.getdata())
    sat = sum((max(p) - min(p)) for p in px) / (len(px) * 255.0) if px else 0.0
    return {
        "channels": channels,
        "luma_mean": round(sum(i * v for i, v in enumerate(hist)) / total, 2),
        "luma_bins": bins,
        "edge_energy": round(energy, 2),
        "sat_mean": round(sat, 4),
        "alpha_coverage": alpha,
    }


def compare_channels(base, cur):
    """Name the kind of change instead of reporting a percentage."""
    out = []
    if not base or not cur:
        return out
    base_ch = base.get("channels") or {}
    cur_ch = cur.get("channels") or {}
    colour_named = False
    if base_ch and cur_ch:
        deltas = {k: round(cur_ch[k] - base_ch[k], 1) for k in base_ch if k in cur_ch}
        spread = max(deltas.values()) - min(deltas.values()) if deltas else 0
        detail = ", ".join(f"{k.upper()}{v:+.0f}" for k, v in deltas.items())
        if spread >= 6:
            out.append(f"colour shift: {detail}")
            colour_named = True
        elif max((abs(v) for v in deltas.values()), default=0) > 3:
            out.append(f"brightness: {detail}")
            colour_named = True
    dl = abs(cur["luma_mean"] - base["luma_mean"])
    dbins = sum(abs(a - b) for a, b in zip(base["luma_bins"], cur["luma_bins"])) / 2.0
    # only repeat the luma story when the per-channel one did not already explain it
    if (dl > 4 or dbins > 0.12) and not colour_named:
        out.append(f"lighting: luma {base['luma_mean']} -> {cur['luma_mean']} (hist distance {dbins:.2f})")
    de = cur["edge_energy"] / (base["edge_energy"] or 1)
    if de > 1.15 or de < 0.87:
        out.append(f"detail/geometry: edge energy x{de:.2f}")
    bsat, csat = base.get("sat_mean"), cur.get("sat_mean")
    if bsat is not None and csat is not None and abs(csat - bsat) > 0.03:
        out.append(f"material/saturation: {bsat} -> {csat}")
    if base.get("alpha_coverage") is not None and cur.get("alpha_coverage") is not None:
        da = abs(cur["alpha_coverage"] - base["alpha_coverage"])
        if da > 0.01:
            out.append(f"shape: alpha coverage {base['alpha_coverage']} -> {cur['alpha_coverage']}")
    return out


def approve_baseline(name, png=True):
    os.makedirs(BASELINE_DIR, exist_ok=True)
    snap = snapshot_layers()
    record = {
        "name": name,
        "at": time.strftime("%Y-%m-%d %H:%M:%S"),
        "document": snap["document"],
        "layers": snap["layers"],
    }
    with open(baseline_path(name), "w", encoding="utf-8") as fh:
        json.dump(record, fh, ensure_ascii=False, indent=2)
    png_path = None
    channels = None
    if png:
        png_path = os.path.join(BASELINE_DIR, re.sub(r"[^A-Za-z0-9_.-]", "_", name) + ".png")
        run_ps("export", {"path": png_path, "format": "png"}, timeout=180)
        channels = channel_stats(png_path)
        if channels:
            record["channels"] = channels
            with open(baseline_path(name), "w", encoding="utf-8") as fh:
                json.dump(record, fh, ensure_ascii=False, indent=2)
    return {"approved": name, "layers": len(record["layers"]), "png": png_path,
            "channels": channels}


def digest_text(text, style="errors"):
    """Small-model tier: compress a long result locally before it enters context.

    `errors` is a pure regex pass (no model, ~100 ms, never invents anything);
    `summary` uses the local 1B model and degrades to the original text when no
    service is running. This tier only compresses - it never decides."""
    script = os.path.join(WORKSPACE, "scripts", "llm-small.py")
    if not os.path.exists(script):
        return text
    fd, tmp = tempfile.mkstemp(prefix="dsh-ps-digest-", suffix=".txt")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(text)
        proc = subprocess.run([sys.executable, script, "digest", "--file", tmp, "--style", style],
                              capture_output=True, timeout=180)
        out = _decode(proc.stdout or b"").strip()
        if proc.returncode == 0 and out:
            return f"[digest:{style}]\n{out}\n--- (raw {len(text)} chars, style={style})"
        return text
    except Exception:  # noqa: BLE001
        return text
    finally:
        try:
            os.remove(tmp)
        except OSError:
            pass


# --------------------------------------------------------------------------- tools
TOOLS = [
    {
        "name": "ps_status",
        "description": (
            "Photoshop bridge health in one call: switch mode, relay port 9412, "
            "UXP panel connection, resident COM session port 9413, and the active "
            "document summary. Call this first; everything else assumes it is healthy."),
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "ps_run",
        "description": (
            "Run any ps-toolkit command and return its JSON. This is the general "
            "escape hatch: state, layers, new, open, close, export, preview, select, "
            "fill, text, textedit, adjust, pixeladjust, filter, resize, transform, "
            "canvas, layer, layerprops, clip, group, style, selchannel, colorselect, "
            "colormask, place, so, asset, textfrom, batch, batchfiles, ocr, read, "
            "analyze, diff, sample, assert, transaction, ai, out, eval, snapshot, "
            "restore, mask. Pass the same keys the command documents."),
        "inputSchema": {
            "type": "object",
            "properties": {
                "command": {"type": "string", "description": "Command name, e.g. 'text' or 'pixeladjust'"},
                "params": {"type": "object", "description": "Command parameters as an object"},
                "timeout": {"type": "integer", "default": 240, "description": "Seconds"},
                "digest": {"type": "boolean", "default": False,
                           "description": "Compress the result with the local small model before returning it"},
                "style": {"type": "string", "enum": ["errors", "summary"], "default": "errors",
                          "description": "errors = regex failure lines (no model); summary = local 1B"},
            },
            "required": ["command"],
        },
    },
    {
        "name": "ps_state",
        "description": "Current document and layer tree (size, mode, layers with position/size/text).",
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "ps_shot",
        "description": (
            "Screenshot the Photoshop window so you can see the canvas, panels and any "
            "dialog. Returns the PNG path plus an inline preview."),
        "inputSchema": {
            "type": "object",
            "properties": {
                "path": {"type": "string", "description": "Optional output PNG path"},
            },
        },
    },
    {
        "name": "ps_analyze",
        "description": (
            "Measure an image file: mean/median luminance, standard deviation, "
            "sharpness (Laplacian variance), shadow/highlight clipping, dominant "
            "colours, content bounding box. Pass two paths to diff them."),
        "inputSchema": {
            "type": "object",
            "properties": {
                "path": {"type": "string", "description": "Image path"},
                "path2": {"type": "string", "description": "Optional second image for a diff"},
            },
            "required": ["path"],
        },
    },
    {
        "name": "ps_assert",
        "description": (
            "Declarative checks over a rendered image. Conditions: minLum, maxLum, "
            "minStd, minSharpness, maxShadowClip, maxHighlightClip, notBlank, color, "
            "before+minChangedPct/maxChangedPct, text (OCR), point+pixelColor+tolerance. "
            "Returns every check with expected vs actual."),
        "inputSchema": {
            "type": "object",
            "properties": {
                "path": {"type": "string"},
                "conditions": {"type": "object", "description": "Condition map, e.g. {\"minSharpness\": 50}"},
            },
            "required": ["path", "conditions"],
        },
    },
    {
        "name": "ps_transaction",
        "description": (
            "Apply a batch of operations atomically: snapshot, apply, preview, run "
            "assertions, and roll back if any check fails. Returns applied / "
            "rolledBack / failed / per-check results. Use for anything destructive."),
        "inputSchema": {
            "type": "object",
            "properties": {
                "ops": {"type": "array", "description": "Batch ops: [{cmd, params}, ...]"},
                "assert": {"type": "object", "description": "Assertion conditions"},
                "path": {"type": "string", "description": "Preview PNG path (optional)"},
            },
            "required": ["ops"],
        },
    },
    {
        "name": "ps_baseline",
        "description": (
            "Approve / list / prune approved layer snapshots. A baseline is the only "
            "thing ps_judge compares against, so drift across sessions is detectable."),
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {"type": "string", "enum": ["approve", "list", "prune"], "default": "list"},
                "name": {"type": "string", "description": "Baseline name (for approve)"},
                "png": {"type": "boolean", "description": "Also export a PNG next to it (pixel fallback)"},
                "keep": {"type": "integer", "default": 20, "description": "How many to keep when pruning"},
            },
            "required": ["action"],
        },
    },
    {
        "name": "ps_recipe",
        "description": (
            "Run a saved recipe: a named, parameterised command sequence stored as "
            "JSON in ps-toolkit/recipes. Built-ins: 'cover' (1080 square card) and "
            "'series' (export 1080/720/480). Pass vars to override defaults."),
        "inputSchema": {
            "type": "object",
            "properties": {
                "name": {"type": "string", "description": "Recipe name, e.g. 'cover'"},
                "vars": {"type": "object", "description": "Placeholder values, e.g. {\"title\": \"HELLO\"}"},
                "timeout": {"type": "integer", "default": 300},
            },
            "required": ["name"],
        },
    },
    {
        "name": "ps_judge",
        "description": (
            "Structure-first verdict: compares the current layer tree against an "
            "approved baseline and names the change ('Title moved (+12, 0)'), the way "
            "ue_judge reports actor transforms. Only when the structure is unchanged "
            "does it fall back to a pixel diff against the baseline PNG. "
            "Verdict: 0 ok / 2 differs (a missing reference or a failed analyze is returned as an error, not as 3)."),
        "inputSchema": {
            "type": "object",
            "properties": {
                "baseline": {"type": "string", "description": "Baseline name"},
                "pixel": {"type": "boolean", "default": False,
                          "description": "Also diff pixels when the structure matches"},
                "channels": {"type": "boolean", "default": False,
                             "description": "Compare derived channels (luma / edge energy / alpha) to name the kind of change"},
                "allow": {"type": "string", "description": "Comma-separated layer names whose changes are expected"},
            },
            "required": ["baseline"],
        },
    },
]


def judge(baseline_name, pixel=False, allow="", channels=False):
    path = baseline_path(baseline_name)
    if not os.path.exists(path):
        raise RuntimeError(f"no baseline '{baseline_name}'; run ps_baseline approve first")
    with open(path, encoding="utf-8") as fh:
        base = json.load(fh)
    cur = snapshot_layers()
    changes = diff_layers(base.get("layers") or [], cur.get("layers") or [])
    allow_set = {a.strip() for a in (allow or "").split(",") if a.strip()}
    if allow_set:
        changes = [c for c in changes if c.split(":")[0] not in allow_set]

    lines = [f"baseline: {baseline_name} ({base.get('at')})",
             f"document: {cur.get('document')} (baseline was {base.get('document')})"]
    if changes:
        lines.append(f"STRUCTURE DIFFERS ({len(changes)}):")
        lines.extend("  " + c for c in changes)
        lines.append("verdict: 2 (differs)")
        return "\n".join(lines), 2

    lines.append("structure: identical")
    base_png = os.path.join(BASELINE_DIR, re.sub(r"[^A-Za-z0-9_.-]", "_", baseline_name) + ".png")
    if channels:
        base_ch = base.get("channels")
        if base_ch and os.path.exists(base_png):
            cur_png = os.path.join(TOOLKIT, "out", "judge-current.png")
            run_ps("export", {"path": cur_png, "format": "png"}, timeout=180)
            moved = compare_channels(base_ch, channel_stats(cur_png) or {})
            lines.append("channels: " + ("identical" if not moved else f"{len(moved)} moved"))
            lines.extend("  " + m for m in moved)
            if moved:
                lines.append("verdict: 2 (channels differ)")
                return "\n".join(lines), 2
        else:
            lines.append("channels: skipped (baseline has no channel snapshot)")
    if pixel:
        if os.path.exists(base_png):
            cur_png = os.path.join(TOOLKIT, "out", "judge-current.png")
            run_ps("export", {"path": cur_png, "format": "png"}, timeout=180)
            out = run_ps("diff", {"a": base_png, "b": cur_png}, timeout=180)
            # `diff` returns the analysis object bare (no {ok,cmd,data} wrapper)
            payload = json.loads(out)
            info = payload.get("data") if isinstance(payload, dict) and "data" in payload else payload
            info = info or {}
            pct = info.get("changed_pct")
            lines.append(f"pixels: changed {pct}%")
            if pct is not None and pct > 0.5:
                lines.append("verdict: 2 (pixels differ)")
                return "\n".join(lines), 2
        else:
            lines.append("pixels: skipped (no baseline PNG)")
    lines.append("verdict: 0 (ok)")
    return "\n".join(lines), 0


def call_tool(name, args):
    if name == "ps_status":
        out = {}
        try:
            out["switch"] = http_json(SWITCH_URL + "/state")
        except Exception as exc:  # noqa: BLE001
            out["switch"] = {"error": str(exc)}
        try:
            out["relay"] = http_json(BRIDGE_URL + "/health")
        except Exception as exc:  # noqa: BLE001
            out["relay"] = {"error": str(exc)}
        out["sessionPort"] = {"port": SESSION_PORT, "listening": port_open(SESSION_PORT)}
        # Sentinel line: which build is answering, and is the chain alive end to end
        out["build"] = {
            "server": BUILD,
            "toolkit": toolkit_build(),
            "pid": os.getpid(),
            "born": BORN,
            "knownCommands": len(KNOWN),
        }
        relay_ok = isinstance(out.get("relay"), dict) and not out["relay"].get("error")
        panel_ok = bool(out.get("relay", {}).get("panel"))
        session_ok = bool(out["sessionPort"]["listening"])
        out["sentry"] = {
            "relay": relay_ok,
            "panel": panel_ok,
            "session": session_ok,
            "verdict": "ok" if (relay_ok and session_ok and panel_ok) else "degraded",
            "note": ("" if panel_ok else
                     "panel offline: mask / colorselect / ai subject need the UXP panel; "
                     "select the Photoshop segment again or run bridge.ps1 restart"),
        }
        try:
            out["document"] = json.loads(run_ps("state", timeout=60))
        except Exception as exc:  # noqa: BLE001
            out["document"] = {"error": str(exc)}
        return json.dumps(out, ensure_ascii=False, indent=2)

    if name == "ps_run":
        command = (args.get("command") or "").strip()
        if not command:
            raise RuntimeError("command is required")
        # Hands: reject a typo here (10 ms + closest match) instead of paying a
        # whole PowerShell round trip to learn the same thing.
        if KNOWN and command not in KNOWN:
            close = difflib.get_close_matches(command, sorted(KNOWN), n=3, cutoff=0.55)
            hint = ("; did you mean " + ", ".join(repr(c) for c in close)) if close else ""
            raise RuntimeError(f"unknown command {command!r}{hint}")
        text = run_ps(command, args.get("params") or {},
                      timeout=int(args.get("timeout") or 240))
        if args.get("digest"):
            text = digest_text(text, args.get("style") or "errors")
        return trim(text, "ps-run-" + command)

    if name == "ps_state":
        return trim(run_ps("state", timeout=60), "ps-state")

    if name == "ps_baseline":
        action = (args.get("action") or "list").lower()
        if action == "approve":
            bname = args.get("name")
            if not bname:
                raise RuntimeError("approve needs a name")
            return json.dumps(approve_baseline(bname, bool(args.get("png"))), ensure_ascii=False)
        if action == "list":
            return json.dumps({"baselines": list_baselines()}, ensure_ascii=False, indent=2)
        if action == "prune":
            keep = int(args.get("keep") or 20)
            items = list_baselines()
            removed = []
            for item in items[keep:]:
                for p in (baseline_path(item["name"]),
                          os.path.join(BASELINE_DIR, re.sub(r"[^A-Za-z0-9_.-]", "_", item["name"]) + ".png")):
                    try:
                        os.remove(p)
                        removed.append(os.path.basename(p))
                    except OSError:
                        pass
            return json.dumps({"kept": min(keep, len(items)), "removed": removed}, ensure_ascii=False)
        raise RuntimeError("action must be approve | list | prune")

    if name == "ps_judge":
        text, code = judge(args.get("baseline"), bool(args.get("pixel")),
                           args.get("allow") or "", bool(args.get("channels")))
        return trim(f"[exit {code}]\n{text}", "ps-judge")

    if name == "ps_recipe":
        rname = (args.get("name") or "").strip()
        if not rname:
            raise RuntimeError("recipe name is required")
        params = {"name": rname}
        if args.get("vars"):
            params["vars"] = args["vars"]
        text = run_ps("recipe", params, timeout=int(args.get("timeout") or 300))
        payload = json.loads(text)
        data = payload.get("data") or {}
        # a recipe may declare "baseline": approve it only after the guard passed
        target = data.get("baseline")
        if payload.get("ok") and target:
            try:
                data["baselineApproved"] = approve_baseline(target)
            except Exception as exc:  # noqa: BLE001
                data["baselineApproved"] = {"error": str(exc)}
            payload["data"] = data
            text = json.dumps(payload, ensure_ascii=False)
        return trim(text, "ps-recipe-" + rname)

    if name == "ps_shot":
        params = {}
        if args.get("path"):
            params["path"] = args["path"]
        text = run_ps("shot", params or None, timeout=120)
        try:
            path = json.loads(text).get("data", {}).get("path") or ""
        except Exception:  # noqa: BLE001
            path = ""
        return {"text": text, "image": path}

    if name == "ps_analyze":
        if args.get("path2"):
            return run_ps("diff", {"a": args.get("path"), "b": args.get("path2")}, timeout=180)
        return run_ps("analyze", {"path": args.get("path")}, timeout=180)

    if name == "ps_assert":
        params = dict(args.get("conditions") or {})
        params["path"] = args.get("path")
        return run_ps("assert", params, timeout=180)

    if name == "ps_transaction":
        params = {"ops": args.get("ops") or []}
        if args.get("assert"):
            params["assert"] = args["assert"]
        if args.get("path"):
            params["path"] = args["path"]
        return run_ps("transaction", params, timeout=300)

    raise RuntimeError("unknown tool: " + str(name))


def send(obj):
    _heartbeat()
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def main():
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except json.JSONDecodeError:
            continue
        method = msg.get("method")
        mid = msg.get("id")
        if method == "initialize":
            send({"jsonrpc": "2.0", "id": mid, "result": {
                "protocolVersion": PROTOCOL,
                "capabilities": {"tools": {}},
                "serverInfo": SERVER_INFO}})
        elif method == "notifications/initialized":
            continue
        elif method == "tools/list":
            send({"jsonrpc": "2.0", "id": mid, "result": {"tools": TOOLS}})
        elif method == "tools/call":
            params = msg.get("params") or {}
            name = params.get("name")
            try:
                result = call_tool(name, params.get("arguments") or {})
                if isinstance(result, dict) and result.get("image"):
                    path = result["image"]
                    blocks = [{"type": "text", "text": result["text"]}]
                    thumb = thumb_b64(path) if os.path.exists(path) else None
                    if thumb:
                        blocks.insert(0, {"type": "image", "data": thumb, "mimeType": "image/png"})
                    send({"jsonrpc": "2.0", "id": mid, "result": {"content": blocks}})
                else:
                    send({"jsonrpc": "2.0", "id": mid, "result": {
                        "content": [{"type": "text", "text": str(result)}]}})
            except Exception as exc:  # noqa: BLE001
                send({"jsonrpc": "2.0", "id": mid, "result": {
                    "content": [{"type": "text", "text": "error: " + str(exc)}],
                    "isError": True}})
        elif method == "ping":
            send({"jsonrpc": "2.0", "id": mid, "result": {}})
        elif mid is not None:
            send({"jsonrpc": "2.0", "id": mid,
                  "error": {"code": -32601, "message": "unknown method " + str(method)}})


if __name__ == "__main__":
    threading.Thread(target=_heartbeat, daemon=True).start()
    main()
