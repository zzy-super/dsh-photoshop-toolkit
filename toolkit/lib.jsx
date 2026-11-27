#target photoshop
// DSH <-> Photoshop toolkit library.
// Loaded by ps.ps1 via a generated wrapper that defines DSH_ARGS, then calls run().

var DSH = {};

DSH.esc = function (s) {
    s = String(s);
    var out = "";
    for (var i = 0; i < s.length; i++) {
        var c = s.charAt(i); var code = s.charCodeAt(i);
        if (c === '"') { out += '\\"'; } else if (c === '\\') { out += '\\\\'; }
        else if (c === '\n') { out += '\\n'; } else if (c === '\r') { out += '\\r'; }
        else if (c === '\t') { out += '\\t'; } else if (code < 32) { out += ' '; }
        else { out += c; }
    }
    return '"' + out + '"';
};

DSH.isArray = function (v) { return Object.prototype.toString.call(v) === '[object Array]'; };

DSH.toJson = function (v, depth) {
    depth = depth || 0;
    if (depth > 8) { return '"<deep>"'; }
    if (v === null || v === undefined) { return 'null'; }
    var t = typeof v;
    if (t === 'number') { return isFinite(v) ? String(v) : 'null'; }
    if (t === 'boolean') { return v ? 'true' : 'false'; }
    if (t === 'string') { return DSH.esc(v); }
    if (t === 'function') { return '"<fn>"'; }
    var i, parts = [];
    if (DSH.isArray(v)) {
        for (i = 0; i < v.length; i++) { parts.push(DSH.toJson(v[i], depth + 1)); }
        return '[' + parts.join(',') + ']';
    }
    for (var k in v) {
        if (k === 'parent') { continue; }
        var val;
        try { val = v[k]; } catch (e) { continue; }
        if (typeof val === 'function') { continue; }
        parts.push(DSH.esc(k) + ':' + DSH.toJson(val, depth + 1));
    }
    return '{' + parts.join(',') + '}';
};

// create the whole parent chain for an output File/Folder
DSH.ensureDir = function (folder) {
    if (!folder || folder.exists) { return; }
    var chain = [];
    var cur = folder;
    while (cur && !cur.exists) { chain.push(cur); cur = cur.parent; }
    for (var i = chain.length - 1; i >= 0; i--) { chain[i].create(); }
};

DSH.px = function (u) { try { return u.as('px'); } catch (e) { return null; } };
DSH.s2t = function (s) { return stringIDToTypeID(s); };
DSH.c2t = function (s) { return charIDToTypeID(s); };

DSH.layerInfo = function (l, depth) {
    var o = {};
    try { o.name = l.name; } catch (e) { o.name = '?'; }
    try { o.type = l.typename; } catch (e) {}
    try { o.kind = String(l.kind); } catch (e) { o.kind = null; }
    try { o.visible = l.visible; } catch (e) {}
    try { o.opacity = l.opacity; } catch (e) {}
    try { o.blendMode = String(l.blendMode); } catch (e) {}
    try { o.text = (l.typename === 'ArtLayer' && l.kind === LayerKind.TEXT) ? l.textItem.contents : null; } catch (e) {}
    // richer: bounds, position and text typography - three channels the first
    // version of this probe did not surface
    try {
        var b = l.bounds;
        o.bounds = [DSH.px(b[0]), DSH.px(b[1]), DSH.px(b[2]), DSH.px(b[3])];
        o.size = [DSH.px(b[2]) - DSH.px(b[0]), DSH.px(b[3]) - DSH.px(b[1])];
        o.position = [DSH.px(b[0]), DSH.px(b[1])];
    } catch (e) { o.bounds = null; }
    try {
        if (l.kind === LayerKind.TEXT) {
            o.font = String(l.textItem.font);
            o.fontSize = l.textItem.size ? l.textItem.size.as("px") : null;
            o.textColor = l.textItem.color ? l.textItem.color.rgb.hexValue : null;
            o.justification = String(l.textItem.justification);
        }
    } catch (e) {}
    try {
        if (l.typename === 'LayerSet' && depth < 3) {
            o.children = [];
            for (var i = 0; i < l.layers.length; i++) { o.children.push(DSH.layerInfo(l.layers[i], depth + 1)); }
        }
    } catch (e) {}
    return o;
};

DSH.docInfo = function (d) {
    var o = {};
    try { o.name = d.name; } catch (e) {}
    try { o.saved = d.saved; } catch (e) {}
    try { o.mode = String(d.mode); } catch (e) {}
    try { o.bits = String(d.bitsPerChannel); } catch (e) {}
    try { o.width = DSH.px(d.width); } catch (e) {}
    try { o.height = DSH.px(d.height); } catch (e) {}
    try { o.resolution = d.resolution; } catch (e) {}
    try { o.profile = d.colorProfileName; } catch (e) {}
    try { o.layerCount = d.layers.length; } catch (e) {}
    try { o.path = d.path.fsName; } catch (e) { o.path = null; }
    try { o.historyCount = d.historyStates.length; } catch (e) {}
    return o;
};

DSH.activeDoc = function () {
    var d = null;
    try { d = app.activeDocument; } catch (e) { d = null; }
    return d;
};

/* ---------------- commands ---------------- */

DSH.cmd = {};

DSH.cmd.state = function (a) {
    var out = {
        app: { name: app.name, version: app.version, locale: String(app.locale) },
        prefs: {
            rulerUnits: String(app.preferences.rulerUnits),
            typeUnits: String(app.preferences.typeUnits),
            displayDialogs: String(app.displayDialogs)
        },
        color: { fg: app.foregroundColor.rgb.hexValue, bg: app.backgroundColor.rgb.hexValue },
        documents: []
    };
    try { out.tool = String(app.currentTool); } catch (e) { out.tool = null; }
    for (var i = 0; i < app.documents.length; i++) { out.documents.push(DSH.docInfo(app.documents[i])); }

    var d = DSH.activeDoc();
    if (d) {
        out.active = DSH.docInfo(d);
        out.active.layers = [];
        for (var j = 0; j < d.layers.length; j++) { out.active.layers.push(DSH.layerInfo(d.layers[j], 0)); }
        try { out.active.activeLayer = d.activeLayer.name; } catch (e) {}
        try {
            var b = d.selection.bounds;
            out.selection = { has: true, bounds: [DSH.px(b[0]), DSH.px(b[1]), DSH.px(b[2]), DSH.px(b[3])] };
        } catch (e) { out.selection = { has: false }; }
        try {
            out.history = [];
            var hs = d.historyStates;
            var from = Math.max(0, hs.length - 10);
            for (var h = from; h < hs.length; h++) { out.history.push(hs[h].name); }
        } catch (e) {}
    } else {
        out.active = null; out.selection = null;
    }
    return out;
};

DSH.cmd.layers = function (a) {
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var out = [];
    for (var i = 0; i < d.layers.length; i++) { out.push(DSH.layerInfo(d.layers[i], 0)); }
    return { document: d.name, layers: out };
};

DSH.cmd.new = function (a) {
    var w = a.width || 1000, h = a.height || 1000;
    var d = app.documents.add(w, h, a.resolution || 72, a.name || "untitled",
        NewDocumentMode.RGB, a.transparent ? DocumentFill.TRANSPARENT : DocumentFill.WHITE);
    return DSH.docInfo(d);
};

DSH.cmd.open = function (a) {
    var d = app.open(new File(a.path));
    return DSH.docInfo(d);
};

DSH.cmd.close = function (a) {
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var name = d.name;
    if (a && a.save) { d.close(SaveOptions.SAVECHANGES); } else { d.close(SaveOptions.DONOTSAVECHANGES); }
    return { closed: name };
};

DSH.cmd.export = function (a) {
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var f = new File(a.path);
    DSH.ensureDir(f.parent);
    var fmt = (a.format || "png").toLowerCase();
    if (fmt === "png") { d.saveAs(f, new PNGSaveOptions(), true, Extension.LOWERCASE); }
    else if (fmt === "jpg" || fmt === "jpeg") {
        var jo = new JPEGSaveOptions();
        jo.quality = a.quality || 9;
        d.saveAs(f, jo, true, Extension.LOWERCASE);
    } else if (fmt === "psd") {
        var po = new PhotoshopSaveOptions();
        po.layers = true;
        d.saveAs(f, po, (a && a.transparency) ? true : false, Extension.LOWERCASE);
    } else if (fmt === "tiff" || fmt === "tif") {
        d.saveAs(f, new TiffSaveOptions(), true, Extension.LOWERCASE);
    } else { throw new Error("unsupported format: " + fmt); }
    return { path: f.fsName, exists: f.exists, bytes: f.length };
};

DSH.cmd.preview = function (a) {
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var maxSize = a.maxSize || 512;
    var copy = d.duplicate("dsh-preview");
    try {
        var w = DSH.px(copy.width), h = DSH.px(copy.height);
        if (w > maxSize || h > maxSize) {
            if (w >= h) { copy.resizeImage(UnitValue(maxSize, "px"), null, 72, ResampleMethod.BICUBIC); }
            else { copy.resizeImage(null, UnitValue(maxSize, "px"), 72, ResampleMethod.BICUBIC); }
        }
        copy.flatten();
        var f = new File(a.path);
        DSH.ensureDir(f.parent);
        copy.saveAs(f, new PNGSaveOptions(), true, Extension.LOWERCASE);
        return { path: f.fsName, exists: f.exists, bytes: f.length };
    } finally {
        try { copy.close(SaveOptions.DONOTSAVECHANGES); } catch (e) {}
    }
};

DSH.cmd.select = function (a) {
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var how = "none";
    if (a.all) { d.selection.selectAll(); how = "all"; }
    else if (a.none) { d.selection.deselect(); return { selected: "none" }; }
    else if (a.x1 !== undefined && a.x2 !== undefined && a.y1 !== undefined && a.y2 !== undefined) {
        d.selection.select([
            [UnitValue(a.x1, "px"), UnitValue(a.y1, "px")],
            [UnitValue(a.x2, "px"), UnitValue(a.y1, "px")],
            [UnitValue(a.x2, "px"), UnitValue(a.y2, "px")],
            [UnitValue(a.x1, "px"), UnitValue(a.y2, "px")]
        ]);
        how = "rect";
    } else {
        how = "current";
    }
    // modifiers, in the order that matches what a person would do by hand
    if (a.feather) { d.selection.feather(UnitValue(Number(a.feather), "px")); how += "+feather"; }
    if (a.expand) { d.selection.expand(UnitValue(Number(a.expand), "px")); how += "+expand"; }
    if (a.contract) { d.selection.contract(UnitValue(Number(a.contract), "px")); how += "+contract"; }
    if (a.smooth) { d.selection.smooth(UnitValue(Number(a.smooth), "px")); how += "+smooth"; }
    if (a.invert) { try { d.selection.invert(); } catch (e) { executeAction(DSH.c2t("Invs"), undefined, DialogModes.NO); } how += "+invert"; }
    var b = d.selection.bounds;
    return { selected: how, bounds: [DSH.px(b[0]), DSH.px(b[1]), DSH.px(b[2]), DSH.px(b[3])] };
};

DSH.cmd.fill = function (a) {
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var c = new SolidColor();
    c.rgb.hexValue = a.hex || "000000";
    d.selection.fill(c, a.mode ? a.mode : ColorBlendMode.NORMAL, a.opacity || 100);
    return { filled: c.rgb.hexValue };
};

DSH.cmd.text = function (a) {
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var t = d.artLayers.add();
    t.name = a.name || "text";
    t.kind = LayerKind.TEXT;
    t.textItem.contents = a.contents || "text";
    if (a.size) { t.textItem.size = UnitValue(a.size, "px"); }
    if (a.font) { try { t.textItem.font = a.font; } catch (e) {} }
    var c = new SolidColor();
    c.rgb.hexValue = a.hex || "FFFFFF";
    t.textItem.color = c;
    t.textItem.position = [UnitValue(a.x || 0, "px"), UnitValue(a.y || 0, "px")];
    return { layer: t.name, contents: t.textItem.contents, font: String(t.textItem.font), size: a.size || null };
};

DSH.cmd.adjust = function (a) {
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var kind = a.kind || "brightnessEvent";
    var using = new ActionDescriptor();
    var settings = new ActionDescriptor();
    var hasSettings = false;

    // Values must travel inside the make descriptor: a later `set` on an
    // adjustment layer is refused by this build ("command set not available").
    if (kind === "brightnessEvent") {
        if (a.brightness !== undefined && a.brightness !== null) { settings.putInteger(DSH.s2t("brightness"), Number(a.brightness)); hasSettings = true; }
        if (a.contrast !== undefined && a.contrast !== null) { settings.putInteger(DSH.s2t("contrast"), Number(a.contrast)); hasSettings = true; }
    } else if (kind === "hueSaturationEvent") {
        if (a.hue !== undefined && a.hue !== null) { settings.putInteger(DSH.c2t("H   "), Number(a.hue)); hasSettings = true; }
        if (a.saturation !== undefined && a.saturation !== null) { settings.putInteger(DSH.c2t("Strt"), Number(a.saturation)); hasSettings = true; }
        if (a.lightness !== undefined && a.lightness !== null) { settings.putInteger(DSH.c2t("Lght"), Number(a.lightness)); hasSettings = true; }
        if (a.colorize) { settings.putBoolean(DSH.s2t("colorize"), true); hasSettings = true; }
    } else if (kind === "levelsEvent" || kind === "curvesEvent") {
        throw new Error("levels/curves need a different descriptor; use brightnessEvent or hueSaturationEvent");
    }

    if (hasSettings) {
        using.putObject(DSH.c2t("type"), DSH.s2t(kind), settings);
    } else {
        using.putClass(DSH.c2t("type"), DSH.s2t(kind));
    }

    var empty = new ActionDescriptor();
    var ref = new ActionReference();
    ref.putClass(DSH.s2t("adjustmentLayer"));
    empty.putReference(DSH.c2t("null"), ref);
    empty.putObject(DSH.c2t("Usng"), DSH.s2t("adjustmentLayer"), using);
    executeAction(DSH.c2t("Mk  "), empty, DialogModes.NO);

    return {
        layer: d.activeLayer.name, kind: kind,
        brightness: a.brightness, contrast: a.contrast,
        hue: a.hue, saturation: a.saturation, lightness: a.lightness
    };
};

DSH.cmd.filter = function (a) {
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var name = (a.name || "gaussianBlur");
    if (name === "gaussianBlur") {
        var desc = new ActionDescriptor();
        desc.putUnitDouble(DSH.c2t("Rds "), DSH.c2t("#Pxl"), a.radius || 5);
        executeAction(DSH.s2t("gaussianBlur"), desc, DialogModes.NO);
        return { filter: "gaussianBlur", radius: a.radius || 5 };
    }
    if (name === "invert") {
        executeAction(DSH.c2t("Invr"), undefined, DialogModes.NO);
        return { filter: "invert" };
    }
    throw new Error("unsupported filter: " + name);
};

DSH.cmd.resize = function (a) {
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var before = [DSH.px(d.width), DSH.px(d.height)];
    if (a.canvas) {
        d.resizeCanvas(a.width ? UnitValue(a.width, "px") : null,
            a.height ? UnitValue(a.height, "px") : null, AnchorPosition.MIDDLECENTER);
    } else {
        d.resizeImage(a.width ? UnitValue(a.width, "px") : null,
            a.height ? UnitValue(a.height, "px") : null, a.resolution || 72, ResampleMethod.BICUBIC);
    }
    return { before: before, after: [DSH.px(d.width), DSH.px(d.height)] };
};

DSH.cmd.transform = function (a) {
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var l = d.activeLayer;
    // the background layer is locked; transforms are unavailable until unlocked
    try { if (l.isBackgroundLayer) { l.isBackgroundLayer = false; } } catch (e) {}
    if (a.resizePct) { l.resize(a.resizePct, a.resizePct, AnchorPosition.MIDDLECENTER); }
    if (a.translateX || a.translateY) { l.translate(a.translateX || 0, a.translateY || 0); }
    if (a.rotate) { l.rotate(a.rotate, AnchorPosition.MIDDLECENTER); }
    return { layer: d.activeLayer.name, unlocked: true };
};

DSH.cmd.undo = function (a) {
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var steps = a.steps || 1;
    var hs = d.historyStates;
    var target = hs.length - 1 - steps;
    if (target < 0) { target = 0; }
    d.activeHistoryState = hs[target];
    return { state: hs[target].name, remaining: d.historyStates.length };
};

DSH.cmd.flatten = function (a) {
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    d.flatten();
    return { layerCount: d.layers.length };
};

DSH.cmd.cut = function (a) {
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    d.selection.cut();
    d.selection.deselect();
    return { cut: true };
};

DSH.cmd.maskState = function (a) {
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var l = d.activeLayer;
    var has = null;
    try {
        var r = new ActionReference();
        r.putProperty(DSH.c2t("Prpr"), DSH.s2t("hasUserMask"));
        r.putEnumerated(DSH.c2t("Lyr "), DSH.c2t("Ordn"), DSH.c2t("Trgt"));
        has = executeActionGet(r).getBoolean(DSH.s2t("hasUserMask"));
    } catch (e) {
        has = "unreadable: " + e.message;
    }
    return { layer: l.name, hasUserMask: has, layerCount: d.layers.length };
};

DSH.cmd.layerprops = function (a) {
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var l = d.activeLayer;
    if (a.name) { l.name = a.name; }
    if (a.unlock) {
        // a locked Background layer rejects layer effects; converting it to a
        // normal layer is the DOM equivalent of double-clicking the lock icon
        try { l.isBackgroundLayer = false; } catch (eU) {}
    }
    if (a.visible !== undefined) { l.visible = !!a.visible; }
    if (a.opacity !== undefined) { l.opacity = Number(a.opacity); }
    if (a.mode) {
        var m = BlendMode[String(a.mode).toUpperCase()];
        if (m === undefined) { throw new Error("unknown blend mode: " + a.mode); }
        l.blendMode = m;
    }
    return { layer: l.name, visible: l.visible, opacity: Math.round(l.opacity), blendMode: String(l.blendMode) };
};

DSH.cmd.clip = function (a) {
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var l = d.activeLayer;
    l.grouped = (a.on === false) ? false : true;   // grouped == clipping mask
    return { layer: l.name, clipping: l.grouped };
};

DSH.cmd.group = function (a) {
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var g = d.layerSets.add();
    g.name = a.name || "Group";
    var moved = [];
    if (a.layers) {
        var want = a.layers;
        if (typeof want === "string") { want = [want]; }
        for (var i = 0; i < want.length; i++) {
            for (var j = 0; j < d.layers.length; j++) {
                var cand = d.layers[j];
                if (cand !== g && cand.name === want[i]) {
                    cand.move(g, ElementPlacement.INSIDE);
                    moved.push(want[i]);
                    break;
                }
            }
        }
    }
    return { group: g.name, children: g.layers.length, moved: moved };
};

DSH.cmd.textedit = function (a) {
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var l = d.activeLayer;
    if (l.kind !== LayerKind.TEXT) { throw new Error("active layer is not a text layer: " + l.name); }
    var t = l.textItem;
    if (a.contents !== undefined) { t.contents = a.contents; }
    if (a.size) { t.size = UnitValue(Number(a.size), "px"); }
    if (a.font) { try { t.font = a.font; } catch (e) {} }
    if (a.hex) { var c = new SolidColor(); c.rgb.hexValue = a.hex; t.color = c; }
    if (a.x !== undefined && a.y !== undefined) {
        t.position = [UnitValue(Number(a.x), "px"), UnitValue(Number(a.y), "px")];
    }
    return { layer: l.name, contents: t.contents, size: t.size.as("px"), font: String(t.font) };
};

DSH.cmd.colormask = function (a) {
    // Bring a transparent-PNG mask into the document as a temporary layer. Its
    // transparency becomes the selection (done through the UXP panel, because
    // ExtendScript is not allowed to run that `set` command).
    var target = DSH.activeDoc();
    if (!target) { throw new Error("no active document"); }
    var maskDoc = app.open(new File(a.path));
    var dup = maskDoc.layers[0].duplicate(target, ElementPlacement.PLACEATBEGINNING);
    maskDoc.close(SaveOptions.DONOTSAVECHANGES);
    app.activeDocument = target;
    target.activeLayer = dup;
    return { document: target.name, tempLayer: dup.name };
};

DSH.cmd.removelayer = function (a) {
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    for (var i = 0; i < d.layers.length; i++) {
        if (d.layers[i].name === a.name) { d.layers[i].remove(); return { removed: a.name }; }
    }
    return { removed: null };
};

DSH.cmd.so = function (a) {
    // smart object lifecycle: make -> replace / edit / export contents
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var op = a.op || "make";
    if (op === "make") {
        executeAction(DSH.s2t("newPlacedLayer"), undefined, DialogModes.NO);
        return { layer: d.activeLayer.name, kind: String(d.activeLayer.kind) };
    }
    if (op === "replace") {
        if (!a.path) { throw new Error("replace needs a path"); }
        var file = new File(a.path);
        if (!file.exists) { throw new Error("file not found: " + a.path); }
        var desc = new ActionDescriptor();
        desc.putPath(DSH.c2t("null"), file);
        executeAction(DSH.s2t("placedLayerReplaceContents"), desc, DialogModes.NO);
        return { replaced: file.fsName, layer: d.activeLayer.name };
    }
    if (op === "edit") {
        executeAction(DSH.s2t("placedLayerEditContents"), undefined, DialogModes.NO);
        return { opened: app.activeDocument.name };
    }
    if (op === "export") {
        if (!a.path) { throw new Error("export needs a path"); }
        var out = new File(a.path);
        var desc2 = new ActionDescriptor();
        desc2.putPath(DSH.c2t("null"), out);
        executeAction(DSH.s2t("placedLayerExportContents"), desc2, DialogModes.NO);
        return { exported: out.fsName, exists: out.exists, bytes: out.exists ? out.length : 0 };
    }
    throw new Error("unknown op: " + op);
};

DSH.cmd.place = function (a) {
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    if (!a.path) { throw new Error("place needs a path"); }
    var file = new File(a.path);
    if (!file.exists) { throw new Error("file not found: " + a.path); }
    var desc = new ActionDescriptor();
    desc.putPath(DSH.c2t("null"), file);
    executeAction(DSH.s2t("placeEvent"), desc, DialogModes.NO);
    return { layer: d.activeLayer.name, kind: String(d.activeLayer.kind) };
};

DSH.cmd.generative = function (a) {
    // Generative Fill needs an active selection AND an Adobe sign-in. Without a
    // session Photoshop refuses at the service call; the error is surfaced as-is.
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var hasSel = false;
    try { d.selection.bounds; hasSel = true; } catch (e) { hasSel = false; }
    if (!hasSel) { throw new Error("generative fill needs an active selection"); }
    var desc = new ActionDescriptor();
    if (a.prompt) { desc.putString(DSH.s2t("prompt"), a.prompt); }
    try {
        executeAction(DSH.s2t("generativeFill"), desc, DialogModes.NO);
        return { ok: true, prompt: a.prompt || null };
    } catch (e) {
        throw new Error("generative fill refused: " + e.message + " (Adobe sign-in / credits)");
    }
};

DSH.cmd.neural = function (a) {
    // Neural Filters live behind the same account gate. Listing them is not
    // exposed to scripting; applying one is attempted and the refusal returned.
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var desc = new ActionDescriptor();
    if (a.filter) { desc.putString(DSH.s2t("filterID"), a.filter); }
    try {
        executeAction(DSH.s2t("neuralGallery"), desc, DialogModes.NO);
        return { ok: true, filter: a.filter || null };
    } catch (e) {
        throw new Error("neural filter refused: " + e.message + " (Adobe sign-in)");
    }
};

DSH.cmd.selchannel = function (a) {
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var op = a.op || "save";
    if (op === "list") {
        var names = [];
        for (var i = 0; i < d.channels.length; i++) { names.push(d.channels[i].name); }
        return { channels: names };
    }
    if (op === "save") {
        var ch = d.channels.add();
        ch.name = a.name || ("Selection " + (d.channels.length));
        var type = SelectionType.REPLACE;
        if (a.add) { type = SelectionType.EXTEND; }
        if (a.subtract) { type = SelectionType.DIMINISH; }
        if (a.intersect) { type = SelectionType.INTERSECT; }
        d.selection.store(ch, type);
        return { saved: ch.name, channels: d.channels.length };
    }
    if (op === "load") {
        var target = null;
        if (a.name) {
            for (var j = 0; j < d.channels.length; j++) {
                if (d.channels[j].name === a.name) { target = d.channels[j]; break; }
            }
        }
        if (!target) { throw new Error("channel not found: " + a.name); }
        var lt = SelectionType.REPLACE;
        if (a.add) { lt = SelectionType.EXTEND; }
        if (a.subtract) { lt = SelectionType.DIMINISH; }
        d.selection.load(target, lt);
        var b = null;
        try { b = d.selection.bounds; } catch (e) { b = null; }
        return { loaded: target.name, bounds: b ? [DSH.px(b[0]), DSH.px(b[1]), DSH.px(b[2]), DSH.px(b[3])] : null };
    }
    if (op === "delete") {
        for (var k = 0; k < d.channels.length; k++) {
            if (d.channels[k].name === a.name) { d.channels[k].remove(); return { deleted: a.name }; }
        }
        throw new Error("channel not found: " + a.name);
    }
    throw new Error("unknown op: " + op);
};

DSH.cmd.style = function (a) {
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    // every `setd` replaces the whole Lfx descriptor, so effects must be sent
    // together: accept either a single {type:...} or {effects:[{type:...}, ...]}
    var specs = a.effects ? a.effects : [a];
    if (typeof specs === "string") { specs = [a]; }
    if (!specs.length) { throw new Error("no effects given"); }

    var lfx = new ActionDescriptor();
    lfx.putUnitDouble(DSH.c2t("Scl "), DSH.c2t("#Prc"), 100);
    var applied = [];

    for (var i = 0; i < specs.length; i++) {
        var spec = specs[i] || {};
        var kind = (spec.type || "stroke").toLowerCase();
        var shade = spec.hex || "FFFFFF";
        var color = new ActionDescriptor();
        color.putDouble(DSH.c2t("Rd  "), parseInt(shade.substr(0, 2), 16));
        color.putDouble(DSH.c2t("Grn "), parseInt(shade.substr(2, 2), 16));
        color.putDouble(DSH.c2t("Bl  "), parseInt(shade.substr(4, 2), 16));

        if (kind === "stroke") {
            var fr = new ActionDescriptor();
            fr.putBoolean(DSH.c2t("enab"), true);
            fr.putBoolean(DSH.s2t("present"), true);
            fr.putBoolean(DSH.s2t("showInDialog"), true);
            fr.putEnumerated(DSH.c2t("Styl"), DSH.c2t("FStl"), DSH.c2t(spec.position === "inside" ? "InsF" : (spec.position === "center" ? "CtrF" : "OutF")));
            fr.putEnumerated(DSH.c2t("PntT"), DSH.c2t("FrFl"), DSH.c2t("SClr"));
            fr.putEnumerated(DSH.c2t("Md  "), DSH.c2t("BlnM"), DSH.c2t("Nrml"));
            fr.putUnitDouble(DSH.c2t("Opct"), DSH.c2t("#Prc"), Number(spec.opacity || 100));
            fr.putUnitDouble(DSH.c2t("Sz  "), DSH.c2t("#Pxl"), Number(spec.size || 3));
            fr.putObject(DSH.c2t("Clr "), DSH.c2t("RGBC"), color);
            lfx.putObject(DSH.c2t("FrFX"), DSH.c2t("FrFX"), fr);
        } else if (kind === "coloroverlay" || kind === "overlay") {
            var so = new ActionDescriptor();
            so.putBoolean(DSH.c2t("enab"), true);
            so.putBoolean(DSH.s2t("present"), true);
            so.putBoolean(DSH.s2t("showInDialog"), true);
            so.putEnumerated(DSH.c2t("Md  "), DSH.c2t("BlnM"), DSH.c2t("Nrml"));
            so.putUnitDouble(DSH.c2t("Opct"), DSH.c2t("#Prc"), Number(spec.opacity || 100));
            so.putObject(DSH.c2t("Clr "), DSH.c2t("RGBC"), color);
            lfx.putObject(DSH.c2t("SoFi"), DSH.c2t("SoFi"), so);
        } else if (kind === "glow") {
            var og = new ActionDescriptor();
            og.putBoolean(DSH.c2t("enab"), true);
            og.putBoolean(DSH.s2t("present"), true);
            og.putBoolean(DSH.s2t("showInDialog"), true);
            og.putEnumerated(DSH.c2t("Md  "), DSH.c2t("BlnM"), DSH.c2t("Nrml"));
            og.putUnitDouble(DSH.c2t("Opct"), DSH.c2t("#Prc"), Number(spec.opacity || 75));
            og.putUnitDouble(DSH.c2t("Ckmt"), DSH.c2t("#Pxl"), 0);
            og.putUnitDouble(DSH.c2t("blur"), DSH.c2t("#Pxl"), Number(spec.size || 8));
            og.putUnitDouble(DSH.c2t("Nose"), DSH.c2t("#Prc"), 0);
            og.putBoolean(DSH.c2t("AntA"), false);
            og.putObject(DSH.c2t("Clr "), DSH.c2t("RGBC"), color);
            lfx.putObject(DSH.c2t("OrGl"), DSH.c2t("OrGl"), og);
        } else if (kind === "shadow") {
            var ds = new ActionDescriptor();
            ds.putBoolean(DSH.c2t("enab"), true);
            ds.putBoolean(DSH.c2t("uglg"), false);
            ds.putUnitDouble(DSH.c2t("lagl"), DSH.c2t("#Ang"), Number(spec.angle || 120));
            ds.putUnitDouble(DSH.c2t("Dstn"), DSH.c2t("#Pxl"), Number(spec.distance || 5));
            ds.putUnitDouble(DSH.c2t("Ckmt"), DSH.c2t("#Pxl"), 0);
            ds.putUnitDouble(DSH.c2t("blur"), DSH.c2t("#Pxl"), Number(spec.size || 8));
            ds.putUnitDouble(DSH.c2t("Nose"), DSH.c2t("#Prc"), Number(spec.opacity || 35));
            ds.putObject(DSH.c2t("Clr "), DSH.c2t("RGBC"), color);
            ds.putBoolean(DSH.c2t("AntA"), false);
            ds.putBoolean(DSH.c2t("Algn"), true);
            lfx.putObject(DSH.c2t("DrSh"), DSH.c2t("DrSh"), ds);
        } else if (kind === "innerglow") {
            var ig = new ActionDescriptor();
            ig.putBoolean(DSH.c2t("enab"), true);
            ig.putBoolean(DSH.s2t("present"), true);
            ig.putBoolean(DSH.s2t("showInDialog"), true);
            ig.putEnumerated(DSH.c2t("Md  "), DSH.c2t("BlnM"), DSH.c2t("Nrml"));
            ig.putUnitDouble(DSH.c2t("Opct"), DSH.c2t("#Prc"), Number(spec.opacity || 75));
            ig.putUnitDouble(DSH.c2t("Ckmt"), DSH.c2t("#Pxl"), 0);
            ig.putUnitDouble(DSH.c2t("blur"), DSH.c2t("#Pxl"), Number(spec.size || 8));
            ig.putUnitDouble(DSH.c2t("Nose"), DSH.c2t("#Prc"), 0);
            ig.putBoolean(DSH.c2t("AntA"), false);
            // glow source: Splt = edge, CtrC = centre
            ig.putEnumerated(DSH.c2t("glwT"), DSH.c2t("BETE"), DSH.c2t(spec.source === "center" ? "CtrC" : "Splt"));
            ig.putObject(DSH.c2t("Clr "), DSH.c2t("RGBC"), color);
            lfx.putObject(DSH.c2t("IrGl"), DSH.c2t("IrGl"), ig);
        } else if (kind === "gradientoverlay" || kind === "gradient") {
            var shade2 = spec.hex2 || "FFFFFF";
            var color2 = new ActionDescriptor();
            color2.putDouble(DSH.c2t("Rd  "), parseInt(shade2.substr(0, 2), 16));
            color2.putDouble(DSH.c2t("Grn "), parseInt(shade2.substr(2, 2), 16));
            color2.putDouble(DSH.c2t("Bl  "), parseInt(shade2.substr(4, 2), 16));

            var grad = new ActionDescriptor();
            grad.putString(DSH.c2t("Nm  "), spec.name || "dsh gradient");
            grad.putEnumerated(DSH.c2t("GrdF"), DSH.c2t("GrdF"), DSH.c2t("CstS"));
            grad.putDouble(DSH.c2t("Intr"), 4096);

            var stops = new ActionList();
            var s1 = new ActionDescriptor();
            s1.putObject(DSH.c2t("Clr "), DSH.c2t("RGBC"), color);
            s1.putEnumerated(DSH.c2t("Type"), DSH.c2t("Clry"), DSH.c2t("UsrS"));
            s1.putInteger(DSH.c2t("Lctn"), 0);
            s1.putInteger(DSH.c2t("Mdpn"), 50);
            stops.putObject(DSH.c2t("Clrt"), s1);
            var s2 = new ActionDescriptor();
            s2.putObject(DSH.c2t("Clr "), DSH.c2t("RGBC"), color2);
            s2.putEnumerated(DSH.c2t("Type"), DSH.c2t("Clry"), DSH.c2t("UsrS"));
            s2.putInteger(DSH.c2t("Lctn"), 4096);
            s2.putInteger(DSH.c2t("Mdpn"), 50);
            stops.putObject(DSH.c2t("Clrt"), s2);
            grad.putList(DSH.c2t("Clrs"), stops);

            var trs = new ActionList();
            var t1 = new ActionDescriptor();
            t1.putUnitDouble(DSH.c2t("Opct"), DSH.c2t("#Prc"), 100);
            t1.putInteger(DSH.c2t("Lctn"), 0);
            t1.putInteger(DSH.c2t("Mdpn"), 50);
            trs.putObject(DSH.c2t("TrnS"), t1);
            var t2 = new ActionDescriptor();
            t2.putUnitDouble(DSH.c2t("Opct"), DSH.c2t("#Prc"), 100);
            t2.putInteger(DSH.c2t("Lctn"), 4096);
            t2.putInteger(DSH.c2t("Mdpn"), 50);
            trs.putObject(DSH.c2t("TrnS"), t2);
            grad.putList(DSH.c2t("Trns"), trs);

            var gf = new ActionDescriptor();
            gf.putBoolean(DSH.c2t("enab"), true);
            gf.putBoolean(DSH.s2t("present"), true);
            gf.putBoolean(DSH.s2t("showInDialog"), true);
            gf.putEnumerated(DSH.c2t("Md  "), DSH.c2t("BlnM"), DSH.c2t("Nrml"));
            gf.putUnitDouble(DSH.c2t("Opct"), DSH.c2t("#Prc"), Number(spec.opacity || 100));
            gf.putEnumerated(DSH.c2t("Type"), DSH.c2t("GrdT"), DSH.c2t(spec.style === "radial" ? "Rdl " : "Lnr "));
            gf.putUnitDouble(DSH.c2t("Angl"), DSH.c2t("#Ang"), Number(spec.angle || 90));
            gf.putUnitDouble(DSH.c2t("Scl "), DSH.c2t("#Prc"), Number(spec.scale || 100));
            gf.putBoolean(DSH.c2t("Algn"), true);
            gf.putObject(DSH.c2t("Grad"), DSH.c2t("Grdn"), grad);
            lfx.putObject(DSH.c2t("GrFl"), DSH.c2t("GrFl"), gf);
        } else if (kind === "bevel" || kind === "emboss") {
            var be = new ActionDescriptor();
            be.putBoolean(DSH.c2t("enab"), true);
            be.putBoolean(DSH.s2t("present"), true);
            be.putBoolean(DSH.s2t("showInDialog"), true);
            be.putEnumerated(DSH.c2t("Styl"), DSH.c2t("BESl"), DSH.c2t(spec.bevelStyle === "emboss" ? "Embs" : "InrB"));
            be.putEnumerated(DSH.c2t("hglT"), DSH.c2t("BESs"), DSH.c2t("SAmb"));
            be.putUnitDouble(DSH.c2t("Angl"), DSH.c2t("#Ang"), Number(spec.angle || 120));
            be.putUnitDouble(DSH.c2t("Scl "), DSH.c2t("#Prc"), Number(spec.size || 100));
            be.putUnitDouble(DSH.c2t("Dpth"), DSH.c2t("#Prc"), Number(spec.depth || 100));
            be.putBoolean(DSH.c2t("uglg"), false);
            be.putUnitDouble(DSH.c2t("lagl"), DSH.c2t("#Ang"), 120);
            be.putUnitDouble(DSH.c2t("Lald"), DSH.c2t("#Prc"), 40);
            be.putUnitDouble(DSH.c2t("hglO"), DSH.c2t("#Prc"), 75);
            be.putUnitDouble(DSH.c2t("sdwO"), DSH.c2t("#Prc"), 75);
            be.putBoolean(DSH.c2t("AntA"), false);
            lfx.putObject(DSH.c2t("ebbl"), DSH.c2t("ebbl"), be);
        } else {
            throw new Error("unknown style type: " + kind);
        }
        applied.push(kind);
    }

    var desc = new ActionDescriptor();
    var ref = new ActionReference();
    ref.putProperty(DSH.c2t("Prpr"), DSH.c2t("Lefx"));
    ref.putEnumerated(DSH.c2t("Lyr "), DSH.c2t("Ordn"), DSH.c2t("Trgt"));
    desc.putReference(DSH.c2t("null"), ref);
    desc.putObject(DSH.c2t("T   "), DSH.c2t("Lefx"), lfx);
    executeAction(DSH.c2t("setd"), desc, DialogModes.NO);
    return { layer: d.activeLayer.name, effects: applied };
};

DSH.cmd.canvas = function (a) {
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var before = [DSH.px(d.width), DSH.px(d.height)];
    var op = (a.op || "crop").toLowerCase();
    if (op === "crop") {
        // crop through a temporary selection: ExtendScript has no Bounds constructor
        if (a.selection) {
            d.crop(d.selection.bounds);
        } else {
            d.selection.select([
                [UnitValue(Number(a.x1), "px"), UnitValue(Number(a.y1), "px")],
                [UnitValue(Number(a.x2), "px"), UnitValue(Number(a.y1), "px")],
                [UnitValue(Number(a.x2), "px"), UnitValue(Number(a.y2), "px")],
                [UnitValue(Number(a.x1), "px"), UnitValue(Number(a.y2), "px")]
            ]);
            d.crop(d.selection.bounds);
            try { d.selection.deselect(); } catch (e) {}
        }
        return { op: "crop", before: before, after: [DSH.px(d.width), DSH.px(d.height)] };
    }
    if (op === "trim") {
        // not supported by this build: every trim() signature returns an
        // "invalid argument" error, even with TrimType.TRANSPARENT
        throw new Error("trim is not available in this Photoshop build");
    }
    if (op === "rotate") {
        d.rotateCanvas(Number(a.degrees || 90));
        return { op: "rotate", degrees: Number(a.degrees || 90), after: [DSH.px(d.width), DSH.px(d.height)] };
    }
    if (op === "flip") {
        var dir = String(a.direction || "horizontal").toLowerCase();
        d.flipCanvas(dir === "vertical" ? Direction.VERTICAL : Direction.HORIZONTAL);
        return { op: "flip", direction: dir };
    }
    if (op === "resize") {
        d.resizeImage(a.width ? UnitValue(Number(a.width), "px") : null,
            a.height ? UnitValue(Number(a.height), "px") : null, 72, ResampleMethod.BICUBIC);
        return { op: "resize", after: [DSH.px(d.width), DSH.px(d.height)] };
    }
    throw new Error("unknown canvas op: " + op);
};

DSH.pickLayer = function (d, a) {
    if (a && a.name) {
        for (var i = 0; i < d.layers.length; i++) {
            if (d.layers[i].name === a.name) { return d.layers[i]; }
        }
        throw new Error("layer not found: " + a.name);
    }
    if (a && a.index !== undefined && a.index !== null) { return d.layers[Number(a.index)]; }
    if (a && a.bottom) { return d.layers[d.layers.length - 1]; }
    if (a && a.top) { return d.layers[0]; }
    return d.activeLayer;
};

DSH.cmd.pixeladjust = function (a) {
    // Destructive pixel adjustments. The adjustment-LAYER route for levels and
    // curves is closed in this build (values are dropped or `set` is refused),
    // but the DOM exposes the classic destructive versions, which do work.
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var l = DSH.pickLayer(d, a);
    d.activeLayer = l;
    var op = (a.op || "levels").toLowerCase();
    var name = l.name;

    if (op === "levels") {
        var black = (a.black !== undefined) ? Number(a.black) : 0;
        var white = (a.white !== undefined) ? Number(a.white) : 255;
        var gamma = (a.gamma !== undefined) ? Number(a.gamma) : 1.0;
        var outBlack = (a.outBlack !== undefined) ? Number(a.outBlack) : 0;
        var outWhite = (a.outWhite !== undefined) ? Number(a.outWhite) : 255;
        l.adjustLevels(black, white, gamma, outBlack, outWhite);
        return { layer: name, op: "levels", black: black, white: white, gamma: gamma };
    }
    if (op === "curves") {
        var pts = a.points || [];
        if (!pts.length) { throw new Error("curves needs points: [[in,out],...]"); }
        if (typeof pts[0] !== "object") {
            var paired = [];
            for (var i = 0; i + 1 < pts.length; i += 2) { paired.push([Number(pts[i]), Number(pts[i + 1])]); }
            pts = paired;
        }
        l.adjustCurves(pts);
        return { layer: name, op: "curves", points: pts.length };
    }
    if (op === "brightness") {
        l.adjustBrightnessContrast(Number(a.brightness || 0), Number(a.contrast || 0));
        return { layer: name, op: "brightness", brightness: Number(a.brightness || 0), contrast: Number(a.contrast || 0) };
    }
    if (op === "hue") {
        throw new Error("this build has no layer.adjustHueSaturation; use the `adjust` command (adjustment layer) instead");
    }
    if (op === "autolevels") {
        l.autoLevels();
        return { layer: name, op: "autoLevels" };
    }
    if (op === "autocontrast") {
        l.autoContrast();
        return { layer: name, op: "autoContrast" };
    }
    if (op === "equalize") {
        l.equalize();
        return { layer: name, op: "equalize" };
    }
    if (op === "unsharp") {
        l.applyUnSharpMask(Number(a.amount || 100), Number(a.radius || 1.0), Number(a.threshold || 0));
        return { layer: name, op: "unsharp", amount: Number(a.amount || 100), radius: Number(a.radius || 1.0) };
    }
    if (op === "blur") {
        l.applyGaussianBlur(Number(a.radius || 2.0));
        return { layer: name, op: "blur", radius: Number(a.radius || 2.0) };
    }
    if (op === "desaturate") {
        l.desaturate();
        return { layer: name, op: "desaturate" };
    }
    throw new Error("unknown pixeladjust op: " + op);
};

DSH.cmd.out = function (a) {
    // Output paths that are not "export a raster image": PDF decks, vector
    // outlines, ICC conversion and channel separation.
    var d = DSH.activeDoc();
    var op = (a.op || "").toLowerCase();

    if (op === "pdf") {
        var files = [];
        var list = a.files || [];
        for (var i = 0; i < list.length; i++) {
            var f = new File(String(list[i]));
            if (f.exists) { files.push(f); }
        }
        if (!files.length) { throw new Error("pdf needs existing files: [path, ...]"); }
        var target = new File(String(a.path));
        if (target.exists) { target.remove(); }
        app.makePDFPresentation(files, target);
        return {
            op: "pdf", path: target.fsName, pages: files.length,
            exists: target.exists, bytes: target.exists ? target.length : 0
        };
    }

    if (op === "vector") {
        if (!d) { throw new Error("no active document"); }
        var tol = Number(a.tolerance || 2.0);
        var wp = d.selection.makeWorkPath(tol);
        var pi = d.pathItems[d.pathItems.length - 1];
        var subs = [];
        for (var s = 0; s < pi.subPathItems.length; s++) {
            var sp = pi.subPathItems[s];
            var pts = [];
            for (var k = 0; k < sp.pathPoints.length; k++) {
                var an = sp.pathPoints[k].anchor;
                pts.push([Math.round(Number(an[0]) * 100) / 100, Math.round(Number(an[1]) * 100) / 100]);
            }
            subs.push({ closed: sp.closed, points: pts });
        }
        return {
            op: "vector", name: pi.name, subpaths: subs,
            width: DSH.px(d.width), height: DSH.px(d.height)
        };
    }

    if (op === "svg") {
        if (!d) { throw new Error("no active document"); }
        if (!a.path) { throw new Error("svg needs a path"); }
        var tol2 = Number(a.tolerance || 2.0);
        d.selection.makeWorkPath(tol2);
        var item = d.pathItems[d.pathItems.length - 1];
        var w = DSH.px(d.width);
        var h = DSH.px(d.height);
        var parts = [];
        parts.push('<svg xmlns="http://www.w3.org/2000/svg" width="' + w + '" height="' + h +
            '" viewBox="0 0 ' + w + ' ' + h + '">');
        var count = 0;
        for (var s2 = 0; s2 < item.subPathItems.length; s2++) {
            var sub = item.subPathItems[s2];
            var segs = [];
            for (var k2 = 0; k2 < sub.pathPoints.length; k2++) {
                var a2 = sub.pathPoints[k2].anchor;
                segs.push((k2 === 0 ? "M" : "L") + " " + Math.round(Number(a2[0]) * 100) / 100 +
                    " " + Math.round(Number(a2[1]) * 100) / 100);
            }
            var fill = a.fill || "none";
            var stroke = a.stroke || "black";
            // SVG needs "#RRGGBB"; bare hex from our own commands must be fixed up
            if (fill !== "none" && fill.charAt(0) !== "#" && fill.indexOf("rgb") !== 0) { fill = "#" + fill; }
            if (stroke !== "none" && stroke.charAt(0) !== "#" && stroke.indexOf("rgb") !== 0) { stroke = "#" + stroke; }
            var sw = (a.strokeWidth !== undefined) ? Number(a.strokeWidth) : 2;
            parts.push('<path d="' + segs.join(" ") + (sub.closed ? " Z" : "") +
                '" fill="' + fill + '" stroke="' + stroke + '" stroke-width="' + sw + '"/>');
            count++;
        }
        parts.push("</svg>");
        var out = new File(String(a.path));
        out.encoding = "UTF-8";
        out.open("w");
        out.write(parts.join("\n"));
        out.close();
        return { op: "svg", path: out.fsName, paths: count, exists: out.exists, bytes: out.exists ? out.length : 0 };
    }

    if (op === "profile") {
        if (!d) { throw new Error("no active document"); }
        var before = d.colorProfileName;
        d.convertProfile(String(a.profile || "sRGB IEC61966-2.1"), Intent.RELATIVECOLORIMETRIC, true, true);
        return { op: "profile", before: before, after: d.colorProfileName };
    }

    if (op === "channelsplit") {
        if (!d) { throw new Error("no active document"); }
        var docs = d.splitChannels();
        var exported = [];
        var dir = String(a.dir || "");
        for (var j = 0; j < docs.length; j++) {
            var doc = docs[j];
            if (dir) {
                var png = new PNGSaveOptions();
                var dest = new File(dir + "/" + doc.name + ".png");
                DSH.ensureDir(dest.parent);
                doc.saveAs(dest, png, true, Extension.LOWERCASE);
                exported.push(dest.fsName);
            }
            doc.close(SaveOptions.DONOTSAVECHANGES);
        }
        return { op: "channelsplit", channels: docs.length, exported: exported };
    }

    throw new Error("unknown out op: " + op);
};

DSH.cmd.aiop = function (a) {
    // On-device Sensei actions. These run WITHOUT an Adobe sign-in, but only
    // through ExtendScript executeAction: the same event through UXP batchPlay
    // is accepted and then silently does nothing.
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var op = (a.op || "subject").toLowerCase();
    var eventId = null;
    if (op === "subject") { eventId = "autoCutout"; }
    else if (op === "removebg") { eventId = "removeBackground"; }
    else { throw new Error("unknown aiop: " + op); }

    executeAction(DSH.s2t(eventId), undefined, DialogModes.NO);
    var bounds = null;
    try {
        var b = d.selection.bounds;
        bounds = [DSH.px(b[0]), DSH.px(b[1]), DSH.px(b[2]), DSH.px(b[3])];
    } catch (e) { bounds = null; }
    return { op: op, event: eventId, bounds: bounds };
};

DSH.cmd.addlayer = function (a) {
    // recipes need an empty layer to draw on: painting on the background would be
    // covered whenever that layer carries a fill-affecting layer style
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var l = d.artLayers.add();
    l.name = a.name || "Layer";
    try { if (a.kind === "normal") { l.kind = LayerKind.NORMAL; } } catch (e) {}
    return { layer: l.name, index: 0 };
};

DSH.cmd.passes = function (a) {
    // Real channel passes instead of one derived luma: duplicate the document,
    // split the duplicate into R/G/B + transparency (+ mask when present) and
    // export each as its own PNG. The original document is never touched.
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    if (!a.dir) { throw new Error("passes needs a dir"); }
    var base = a.name || "pass";
    var dup = d.duplicate(a.name ? (a.name + "-passes") : "passes");
    var docs = dup.splitChannels();
    var files = [];
    for (var i = 0; i < docs.length; i++) {
        var doc = docs[i];
        var f = new File(a.dir + "/" + base + "-" + (i + 1) + ".png");
        DSH.ensureDir(f.parent);
        var o = new PNGSaveOptions();
        doc.saveAs(f, o, true, Extension.LOWERCASE);
        files.push({ index: i + 1, name: doc.name, path: f.fsName, bytes: f.length });
        doc.close(SaveOptions.DONOTSAVECHANGES);
    }
    try { dup.close(SaveOptions.DONOTSAVECHANGES); } catch (eDup) {}
    return { count: files.length, files: files };
};

DSH.cmd.layer = function (a) {
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var target = null;
    if (a.name) {
        for (var i = 0; i < d.layers.length; i++) {
            if (d.layers[i].name === a.name) { target = d.layers[i]; break; }
        }
    } else if (a.index !== undefined && a.index !== null) {
        target = d.layers[Number(a.index)];
    } else if (a.bottom) {
        target = d.layers[d.layers.length - 1];
    } else if (a.top) {
        target = d.layers[0];
    }
    if (!target) { throw new Error("layer not found: " + (a.name || a.index)); }
    d.activeLayer = target;
    var kind = null;
    try { kind = String(target.kind); } catch (e) {}
    return { active: target.name, kind: kind, index: d.layers.length - 1 - (function () {
        for (var i = 0; i < d.layers.length; i++) { if (d.layers[i] === target) { return i; } }
        return -1;
    }()) };
};

DSH.cmd.snapshot = function (a) {
    var d = DSH.activeDoc();
    if (!d) { throw new Error("no active document"); }
    var f = new File(a.path);
    DSH.ensureDir(f.parent);
    var o = new PhotoshopSaveOptions();
    o.layers = true;
    d.saveAs(f, o, true, Extension.LOWERCASE);
    // Remember where we are in history: restoring by jumping back keeps the
    // document object (and therefore its name), instead of reopening the PSD.
    var idx = null;
    var hname = null;
    try {
        var hs = d.historyStates;
        idx = hs.length - 1;
        hname = hs[idx].name;
    } catch (e) { idx = null; }
    return {
        path: f.fsName, exists: f.exists, bytes: f.length, document: d.name,
        historyIndex: idx, historyName: hname
    };
};

DSH.cmd.restore = function (a) {
    var d = DSH.activeDoc();
    // Preferred: jump back in history. Same document object, same name, no
    // stray "dsh-txn-<guid>.psd" window left behind.
    if (d && a.historyIndex !== undefined && a.historyIndex !== null) {
        var sameDoc = (!a.document) || (d.name === a.document);
        if (sameDoc) {
            try {
                var hs = d.historyStates;
                var idx = Number(a.historyIndex);
                if (idx >= 0 && idx < hs.length &&
                    (!a.historyName || hs[idx].name === a.historyName)) {
                    d.activeHistoryState = hs[idx];
                    return {
                        mode: "history", document: d.name, state: hs[idx].name,
                        layers: d.layers.length, historyCount: d.historyStates.length
                    };
                }
            } catch (e) { /* fall through to reopening the file */ }
        }
    }
    var closed = null;
    if (d) {
        closed = d.name;
        try { d.close(SaveOptions.DONOTSAVECHANGES); } catch (e2) {}
    }
    var nd = app.open(new File(a.path));
    return { mode: "file", closed: closed, opened: nd.name, layers: nd.layers.length };
};

DSH.cmd.maskstate = DSH.cmd.maskState;

DSH.cmd.batch = function (a) {
    var ops = a.ops || [];
    var results = [];
    var failed = 0;
    var stopped = false;
    for (var i = 0; i < ops.length; i++) {
        var op = ops[i] || {};
        var rec = { index: i, cmd: op.cmd, ok: true, data: null, error: null };
        if (stopped) {
            rec.ok = false;
            rec.error = "skipped (previous op failed and stopOnError is set)";
            failed++;
            results.push(rec);
            continue;
        }
        try {
            var fn = DSH.cmd[op.cmd];
            if (!fn) { throw new Error("unknown command: " + op.cmd); }
            if (op.cmd === "batch") { throw new Error("batch cannot nest"); }
            rec.data = fn(op.params || {});
        } catch (e) {
            rec.ok = false;
            rec.error = (e.message || String(e)) + (e.line ? (" @line " + e.line) : "");
            failed++;
            if (a.stopOnError) { stopped = true; }
        }
        results.push(rec);
    }
    return { total: results.length, failed: failed, results: results };
};

DSH.cmd.eval = function (a) {
    var out;
    try {
        // expression form:  { jsx = "app.documents.length" }
        out = (new Function("return (" + a.jsx + ");"))();
    } catch (e1) {
        // statement form:  { jsx = "var n = 1; return n + 1;" }
        out = (new Function(a.jsx))();
    }
    return { result: String(out) };
};

/* ---------------- dispatcher ---------------- */

function run() {
    var out = { ok: true, cmd: DSH_ARGS.cmd, data: null, error: null };
    var oldUnits = null;
    try {
        app.displayDialogs = DialogModes.NO;
        oldUnits = app.preferences.rulerUnits;
        app.preferences.rulerUnits = Units.PIXELS;
        var f = DSH.cmd[DSH_ARGS.cmd];
        if (!f) { throw new Error("unknown command: " + DSH_ARGS.cmd); }
        out.data = f(DSH_ARGS.args || {});
    } catch (e) {
        out.ok = false;
        out.error = (e.message || String(e)) + (e.line ? (" @line " + e.line) : "");
    } finally {
        try { if (oldUnits !== null) { app.preferences.rulerUnits = oldUnits; } } catch (e2) {}
    }
    try {
        if (DSH_OUT) {
            var fo = new File(DSH_OUT);
            fo.encoding = "UTF8";
            fo.open("w");
            fo.write(DSH.toJson(out));
            fo.close();
        }
    } catch (e3) {}
    return DSH.toJson(out);
}

run();

