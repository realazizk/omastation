(function() {
    "use strict";

    var BUS_NAME = "__BUS_NAME__";
    var OBJ_PATH = "__OBJ_PATH__";
    var IFACE = "org.omastation.KWinBridge";
    var MAXIMIZE_AREA = 2;

    var stopped = false;
    var attached = {};
    var maxModes = {};
    var notifyInFlight = false;
    var notifyDirty = false;
    var lastSentJson = "";

    function isManageable(w) {
        if (!w) return false;
        try {
            // KWin keeps closed windows in workspace.windowList() with deleted === true.
            if (w.deleted || w.specialWindow || w.desktopWindow || w.dock || w.popupWindow ||
                w.splash || w.notification || w.onScreenDisplay || w.tooltip ||
                w.criticalNotification || w.appletPopup) {
                return false;
            }
            return true;
        } catch (e) {
            return false;
        }
    }

    function windowUuid(w) {
        try {
            return String(w.internalId);
        } catch (e) {
            return "";
        }
    }

    function isRdpOutputName(name) {
        if (!name || typeof name !== "string") return false;
        return name.indexOf("Virtual-RDP-") === 0 || name.indexOf("RDP-") === 0;
    }

    function readMaximizeMode(w) {
        try {
            if (typeof w.maximizeMode === "number") return w.maximizeMode;
            if (typeof w.maximizeMode === "function") {
                var m = w.maximizeMode();
                if (typeof m === "number") return m;
            }
        } catch (e) {}
        return -1;
    }

    function isWindowMaximized(w, uuid) {
        var mode = readMaximizeMode(w);
        if (mode >= 0) {
            maxModes[uuid] = mode;
            return mode === 3;
        }
        return maxModes[uuid] === 3;
    }

    function recordMaximizeEvent(w, uuid, a, b, c) {
        var direct = readMaximizeMode(w);
        if (direct >= 0) {
            maxModes[uuid] = direct;
            return;
        }
        if (typeof a === "number") {
            maxModes[uuid] = a;
        } else if (typeof b === "number") {
            maxModes[uuid] = b;
        } else if (typeof a === "boolean" && typeof b === "boolean") {
            maxModes[uuid] = (a ? 1 : 0) | (b ? 2 : 0);
        } else if (typeof b === "boolean" && typeof c === "boolean") {
            maxModes[uuid] = (b ? 1 : 0) | (c ? 2 : 0);
        }
    }

    function findWindow(uuid) {
        if (!uuid) return null;
        var list = workspace.windowList();
        for (var i = 0; i < list.length; i++) {
            var w = list[i];
            if (w && !w.deleted && windowUuid(w) === uuid) return w;
        }
        return null;
    }

    function findScreen(name) {
        if (!name) return null;
        var screens = workspace.screens || [];
        for (var i = 0; i < screens.length; i++) {
            var s = screens[i];
            if (s && s.name === name) return s;
        }
        return null;
    }

    function findDesktop(id) {
        if (!id) return null;
        var desktops = workspace.desktops || [];
        for (var i = 0; i < desktops.length; i++) {
            var d = desktops[i];
            if (d && String(d.id) === id) return d;
        }
        return null;
    }

    function moveWindowToScreen(w, targetScreen) {
        if (!w || !targetScreen) return false;
        try {
            if (typeof workspace.sendClientToScreen === "function") {
                workspace.sendClientToScreen(w, targetScreen);
                return true;
            }
        } catch (e) {}
        try {
            var fg = w.frameGeometry;
            var sg = targetScreen.geometry;
            if (!fg || !sg) return false;
            var srcG = (w.output && w.output.geometry) ? w.output.geometry : null;
            var relX = srcG ? (fg.x - srcG.x) : 0;
            var relY = srcG ? (fg.y - srcG.y) : 0;
            var newW = Math.min(Math.round(fg.width), Math.round(sg.width));
            var newH = Math.min(Math.round(fg.height), Math.round(sg.height));
            var maxX = sg.x + Math.max(0, sg.width - newW);
            var maxY = sg.y + Math.max(0, sg.height - newH);
            var newX = Math.max(sg.x, Math.min(sg.x + relX, maxX));
            var newY = Math.max(sg.y, Math.min(sg.y + relY, maxY));
            w.frameGeometry = {
                x: Math.round(newX),
                y: Math.round(newY),
                width: Math.round(newW),
                height: Math.round(newH)
            };
            return true;
        } catch (e) {
            return false;
        }
    }

    function serializeWindow(w, stackIdx) {
        var uuid = windowUuid(w);
        var fg = w.frameGeometry || { x: 0, y: 0, width: 0, height: 0 };
        var dIds = [];
        try {
            var wds = w.desktops || [];
            for (var j = 0; j < wds.length; j++) {
                if (wds[j] && wds[j].id !== undefined && wds[j].id !== null) {
                    dIds.push(String(wds[j].id));
                }
            }
        } catch (e) {}
        var outName = "";
        try {
            if (w.output && w.output.name) outName = String(w.output.name);
        } catch (e) {}
        var floating = true;
        try {
            if (w.tile) floating = false;
        } catch (e) {}
        var isXwayland = false;
        try {
            if (typeof w.xwayland === "boolean") {
                isXwayland = w.xwayland;
            } else if (typeof w.x11Window === "boolean") {
                isXwayland = w.x11Window;
            }
        } catch (e) {}
        var excl = false;
        try {
            excl = Boolean(w.excludeFromCapture);
        } catch (e) {}
        var onAll = false;
        try {
            onAll = Boolean(w.onAllDesktops) || dIds.length === 0;
        } catch (e) {}

        return {
            uuid: uuid,
            caption: String(w.caption || ""),
            resourceClass: String(w.resourceClass || ""),
            resourceName: String(w.resourceName || ""),
            pid: (typeof w.pid === "number") ? Math.round(w.pid) : 0,
            x: Math.round(fg.x),
            y: Math.round(fg.y),
            width: Math.round(fg.width),
            height: Math.round(fg.height),
            outputName: outName,
            desktopIds: dIds,
            minimized: Boolean(w.minimized),
            maximized: isWindowMaximized(w, uuid),
            fullScreen: Boolean(w.fullScreen),
            keepAbove: Boolean(w.keepAbove),
            floating: floating,
            xwayland: isXwayland,
            excludeFromCapture: excl,
            normalWindow: Boolean(w.normalWindow),
            skipTaskbar: Boolean(w.skipTaskbar),
            onAllDesktops: onAll,
            stackIndex: stackIdx
        };
    }

    function buildSnapshot() {
        var curDesktop = null;
        try {
            curDesktop = workspace.currentDesktop || null;
        } catch (e) {}
        var curDesktopId = (curDesktop && curDesktop.id !== undefined && curDesktop.id !== null)
            ? String(curDesktop.id) : "";

        var screens = [];
        var rawScreens = workspace.screens || [];
        for (var i = 0; i < rawScreens.length; i++) {
            var s = rawScreens[i];
            if (!s) continue;
            var g = s.geometry || { x: 0, y: 0, width: 0, height: 0 };
            var dpr = (typeof s.devicePixelRatio === "number" && s.devicePixelRatio > 0)
                ? s.devicePixelRatio : 1.0;
            var area = null;
            try {
                if (curDesktop) {
                    area = workspace.clientArea(MAXIMIZE_AREA, s, curDesktop);
                }
            } catch (e) {}
            if (!area || area.width <= 0 || area.height <= 0) {
                area = g;
            }
            screens.push({
                name: String(s.name || ""),
                x: Math.round(g.x),
                y: Math.round(g.y),
                width: Math.round(g.width),
                height: Math.round(g.height),
                scale: dpr,
                maxX: Math.round(area.x),
                maxY: Math.round(area.y),
                maxW: Math.round(area.width),
                maxH: Math.round(area.height)
            });
        }

        var windows = [];
        var seen = {};
        var order = [];
        try {
            order = workspace.stackingOrder || [];
        } catch (e) {}
        for (var j = 0; j < order.length; j++) {
            var sw = order[j];
            if (!isManageable(sw)) continue;
            var suuid = windowUuid(sw);
            if (!suuid || seen[suuid]) continue;
            seen[suuid] = true;
            windows.push(serializeWindow(sw, windows.length));
        }
        var all = [];
        try {
            all = workspace.windowList() || [];
        } catch (e) {}
        for (var k = 0; k < all.length; k++) {
            var aw = all[k];
            if (!isManageable(aw)) continue;
            var auuid = windowUuid(aw);
            if (!auuid || seen[auuid]) continue;
            seen[auuid] = true;
            windows.push(serializeWindow(aw, windows.length));
        }

        var activeUuid = "";
        try {
            var act = workspace.activeWindow;
            if (act && isManageable(act)) {
                activeUuid = windowUuid(act);
            }
        } catch (e) {}

        return {
            screens: screens,
            windows: windows,
            activeUuid: activeUuid,
            currentDesktopId: curDesktopId
        };
    }

    function scheduleNotify() {
        if (stopped) return;
        if (notifyInFlight) {
            notifyDirty = true;
            return;
        }
        var json = "";
        try {
            json = JSON.stringify(buildSnapshot());
        } catch (e) {
            return;
        }
        if (json === lastSentJson) return;
        lastSentJson = json;
        notifyInFlight = true;
        notifyDirty = false;
        try {
            callDBus(BUS_NAME, OBJ_PATH, IFACE, "Notify", json, function() {
                notifyInFlight = false;
                if (!stopped && notifyDirty) {
                    notifyDirty = false;
                    scheduleNotify();
                }
            });
        } catch (e) {
            notifyInFlight = false;
        }
    }

    function connectSignal(sig, fn) {
        try {
            if (sig && typeof sig.connect === "function") {
                sig.connect(fn);
            }
        } catch (e) {}
    }

    function attachWindow(w) {
        if (!isManageable(w)) return;
        var uuid = windowUuid(w);
        if (!uuid || attached[uuid]) return;
        attached[uuid] = true;

        var initMode = readMaximizeMode(w);
        if (initMode >= 0) maxModes[uuid] = initMode;

        connectSignal(w.captionChanged, scheduleNotify);
        connectSignal(w.frameGeometryChanged, scheduleNotify);
        connectSignal(w.minimizedChanged, scheduleNotify);
        connectSignal(w.fullScreenChanged, scheduleNotify);
        connectSignal(w.maximizedChanged, function(a, b, c) {
            recordMaximizeEvent(w, uuid, a, b, c);
            scheduleNotify();
        });
        connectSignal(w.outputChanged, scheduleNotify);
        connectSignal(w.keepAboveChanged, scheduleNotify);
        connectSignal(w.desktopsChanged, scheduleNotify);
        connectSignal(w.excludeFromCaptureChanged, scheduleNotify);
        connectSignal(w.closed, function() {
            delete attached[uuid];
            delete maxModes[uuid];
            scheduleNotify();
        });
    }

    function detachWindow(w) {
        if (!w) return;
        var uuid = windowUuid(w);
        if (uuid) {
            delete attached[uuid];
            delete maxModes[uuid];
        }
    }

    function handleMoveToOutputs(cmd) {
        var mapByFrom = {};
        var mapping = cmd.mapping || [];
        for (var i = 0; i < mapping.length; i++) {
            var item = mapping[i];
            if (item && item.fromOutput && item.toOutput) {
                var target = findScreen(item.toOutput);
                if (target) mapByFrom[item.fromOutput] = target;
            }
        }
        var defaultScreen = cmd.defaultTarget ? findScreen(cmd.defaultTarget) : null;
        var moved = 0;
        var list = workspace.windowList() || [];
        for (var j = 0; j < list.length; j++) {
            var w = list[j];
            if (!isManageable(w)) continue;
            var curOut = (w.output && w.output.name) ? String(w.output.name) : "";
            var dest = null;
            if (mapByFrom[curOut]) {
                dest = mapByFrom[curOut];
            } else if (!isRdpOutputName(curOut) && defaultScreen) {
                dest = defaultScreen;
            }
            if (dest && dest.name !== curOut) {
                if (moveWindowToScreen(w, dest)) moved++;
            }
        }
        scheduleNotify();
        return JSON.stringify({ ok: true, moved: moved });
    }

    function handleRestoreWindows(cmd) {
        var items = cmd.items || [];
        var restored = 0;
        for (var i = 0; i < items.length; i++) {
            var item = items[i];
            if (!item || !item.uuid) continue;
            var w = findWindow(item.uuid);
            if (!w) continue;
            if (item.outputName) {
                var target = findScreen(item.outputName);
                var curOut = (w.output && w.output.name) ? String(w.output.name) : "";
                if (target && target.name !== curOut) {
                    moveWindowToScreen(w, target);
                }
            }
            if (item.desktopIds && item.desktopIds.length !== undefined) {
                try {
                    if (item.desktopIds.length === 0) {
                        if ("onAllDesktops" in w) {
                            w.onAllDesktops = true;
                        } else {
                            w.desktops = [];
                        }
                    } else {
                        var matched = [];
                        for (var d = 0; d < item.desktopIds.length; d++) {
                            var obj = findDesktop(String(item.desktopIds[d]));
                            if (obj) matched.push(obj);
                        }
                        if (matched.length > 0) {
                            w.desktops = matched;
                        }
                    }
                } catch (e) {}
            }
            try {
                if (typeof item.minimized === "boolean") w.minimized = item.minimized;
                if (typeof item.fullScreen === "boolean") w.fullScreen = item.fullScreen;
                if (typeof item.keepAbove === "boolean") w.keepAbove = item.keepAbove;
                if (typeof item.excludeFromCapture === "boolean") w.excludeFromCapture = item.excludeFromCapture;
            } catch (e) {}
            restored++;
        }
        if (cmd.currentDesktopId) {
            var curDesk = findDesktop(String(cmd.currentDesktopId));
            if (curDesk) {
                try {
                    workspace.currentDesktop = curDesk;
                } catch (e) {}
            }
        }
        scheduleNotify();
        return JSON.stringify({ ok: true, restored: restored });
    }

    function handleCommand(cmdJson) {
        var cmd;
        try {
            cmd = JSON.parse(cmdJson);
        } catch (e) {
            return { id: 0, seq: 0, replyJson: null, stop: false };
        }
        if (!cmd || typeof cmd !== "object") {
            return { id: 0, seq: 0, replyJson: null, stop: false };
        }
        var id = (typeof cmd.id === "number") ? cmd.id : 0;
        var seq = (typeof cmd.seq === "number") ? cmd.seq : 0;
        var op = cmd.op;

        if (op === "stop") {
            return { id: id, seq: seq, replyJson: null, stop: true };
        }
        if (op === "noop") {
            return { id: 0, seq: seq, replyJson: null, stop: false };
        }
        if (op === "snapshot") {
            var snapJson = JSON.stringify(buildSnapshot());
            lastSentJson = snapJson;
            return { id: id, seq: seq, replyJson: snapJson, stop: false };
        }
        if (op === "move_to_outputs") {
            return { id: id, seq: seq, replyJson: handleMoveToOutputs(cmd), stop: false };
        }
        if (op === "restore_windows") {
            return { id: id, seq: seq, replyJson: handleRestoreWindows(cmd), stop: false };
        }

        var w = findWindow(cmd.uuid);
        if (!w) {
            return { id: id, seq: seq, replyJson: JSON.stringify({ ok: false, error: "not_found" }), stop: false };
        }

        try {
            if (op === "set_geometry") {
                w.frameGeometry = {
                    x: Math.round(cmd.x),
                    y: Math.round(cmd.y),
                    width: Math.max(1, Math.round(cmd.width)),
                    height: Math.max(1, Math.round(cmd.height))
                };
                if (readMaximizeMode(w) < 0) maxModes[cmd.uuid] = 0;
                scheduleNotify();
                return { id: id, seq: seq, replyJson: JSON.stringify({ ok: true }), stop: false };
            }
            if (op === "activate") {
                if (w.minimized) w.minimized = false;
                try {
                    var wds = w.desktops || [];
                    var cur = workspace.currentDesktop;
                    if (wds.length > 0 && cur) {
                        var onCurrent = false;
                        for (var di = 0; di < wds.length; di++) {
                            if (wds[di] && String(wds[di].id) === String(cur.id)) {
                                onCurrent = true;
                                break;
                            }
                        }
                        if (!onCurrent) workspace.currentDesktop = wds[0];
                    }
                } catch (e) {}
                workspace.activeWindow = w;
                scheduleNotify();
                return { id: id, seq: seq, replyJson: JSON.stringify({ ok: true }), stop: false };
            }
            if (op === "minimize") {
                w.minimized = Boolean(cmd.minimized);
                scheduleNotify();
                return { id: id, seq: seq, replyJson: JSON.stringify({ ok: true }), stop: false };
            }
            if (op === "maximize") {
                var wantMax = Boolean(cmd.maximize);
                if (wantMax && w.minimized) w.minimized = false;
                if (typeof w.setMaximize === "function") {
                    w.setMaximize(wantMax, wantMax);
                    maxModes[cmd.uuid] = wantMax ? 3 : 0;
                } else if (typeof workspace.slotWindowMaximize === "function") {
                    if (isWindowMaximized(w, cmd.uuid) !== wantMax) {
                        workspace.activeWindow = w;
                        workspace.slotWindowMaximize();
                    }
                    maxModes[cmd.uuid] = wantMax ? 3 : 0;
                }
                scheduleNotify();
                return { id: id, seq: seq, replyJson: JSON.stringify({ ok: true }), stop: false };
            }
            if (op === "fullscreen") {
                w.fullScreen = Boolean(cmd.fullScreen);
                scheduleNotify();
                return { id: id, seq: seq, replyJson: JSON.stringify({ ok: true }), stop: false };
            }
            if (op === "keep_above") {
                w.keepAbove = Boolean(cmd.keepAbove);
                scheduleNotify();
                return { id: id, seq: seq, replyJson: JSON.stringify({ ok: true }), stop: false };
            }
            if (op === "close") {
                w.closeWindow();
                scheduleNotify();
                return { id: id, seq: seq, replyJson: JSON.stringify({ ok: true }), stop: false };
            }
            if (op === "set_exclude_capture") {
                w.excludeFromCapture = Boolean(cmd.exclude);
                scheduleNotify();
                return { id: id, seq: seq, replyJson: JSON.stringify({ ok: true }), stop: false };
            }
            return { id: id, seq: seq, replyJson: JSON.stringify({ ok: false, error: "unknown_op" }), stop: false };
        } catch (e) {
            return { id: id, seq: seq, replyJson: JSON.stringify({ ok: false, error: String(e) }), stop: false };
        }
    }

    function pollNext(seq) {
        if (stopped) return;
        try {
            callDBus(BUS_NAME, OBJ_PATH, IFACE, "NextCommand", seq, function(cmdJson) {
                if (stopped) return;
                if (!cmdJson || typeof cmdJson !== "string") {
                    stopped = true;
                    return;
                }
                var res = handleCommand(cmdJson);
                if (res && res.stop) {
                    stopped = true;
                    return;
                }
                if (res && res.replyJson !== null && res.replyJson !== undefined && res.id > 0) {
                    try {
                        callDBus(BUS_NAME, OBJ_PATH, IFACE, "CommandReply", res.id, String(res.replyJson));
                    } catch (e) {}
                }
                pollNext(res && typeof res.seq === "number" ? res.seq : seq);
            });
        } catch (e) {
            stopped = true;
        }
    }

    function startBridge() {
        var existing = workspace.windowList() || [];
        for (var i = 0; i < existing.length; i++) {
            attachWindow(existing[i]);
        }

        connectSignal(workspace.windowAdded, function(w) {
            attachWindow(w);
            scheduleNotify();
        });
        connectSignal(workspace.windowRemoved, function(w) {
            detachWindow(w);
            scheduleNotify();
        });
        connectSignal(workspace.windowActivated, scheduleNotify);
        connectSignal(workspace.stackingOrderChanged, scheduleNotify);
        connectSignal(workspace.screensChanged, scheduleNotify);
        connectSignal(workspace.currentDesktopChanged, scheduleNotify);
        connectSignal(workspace.windowMaximizeStateChanged, function(w, h, v) {
            if (!w) return;
            var uuid = windowUuid(w);
            if (uuid) maxModes[uuid] = (h ? 1 : 0) | (v ? 2 : 0);
            scheduleNotify();
        });

        scheduleNotify();
        pollNext(0);
    }

    if (typeof workspace !== "undefined" && typeof callDBus === "function") {
        startBridge();
    }
})();
