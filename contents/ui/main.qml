import QtQuick
import QtQuick.Layouts
import QtQuick.LocalStorage
import org.kde.plasma.core as PlasmaCore
import org.kde.plasma.plasmoid
import org.kde.plasma.components as PlasmaComponents3
import org.kde.kirigami as Kirigami

PlasmoidItem {
    id: root

    toolTipMainText: ""
    toolTipSubText: ""

    Plasmoid.backgroundHints: PlasmaCore.Types.NoBackground

    preferredRepresentation: Plasmoid.formFactor === PlasmaCore.Types.Planar ? fullRepresentation : compactRepresentation
    compactRepresentation: compactView
    fullRepresentation: fullView

    readonly property string webUiUrl: (plasmoid.configuration.webUiUrl || "http://localhost:8080").toString().trim().replace(/\/+$/, "")
    readonly property string username: plasmoid.configuration.username || ""
    readonly property string password: plasmoid.configuration.password !== undefined ? plasmoid.configuration.password : ""
    readonly property int updateInterval: Math.max(1, plasmoid.configuration.updateInterval || 4)

    property string selectedTimeframe: plasmoid.configuration.selectedTimeframe || "3h"

    readonly property int dlMaxMbps: plasmoid.configuration.dlMaxMbps || 50
    readonly property int upMaxKbps: plasmoid.configuration.upMaxKbps || 2000
    readonly property bool showDataUsage: plasmoid.configuration.showDataUsage !== undefined ? plasmoid.configuration.showDataUsage : true

    readonly property int configuredUpKbps: (root.upMaxKbps && root.upMaxKbps > 0) ? root.upMaxKbps : 2000
    readonly property int configuredDlMbps: (root.dlMaxMbps && root.dlMaxMbps > 0) ? root.dlMaxMbps : 50

    readonly property color bgColor: plasmoid.configuration.bgColor || "#000000"
    readonly property real bgOpacity: plasmoid.configuration.bgOpacity !== undefined ? plasmoid.configuration.bgOpacity : 0.05
    readonly property int cornerRadius: plasmoid.configuration.cornerRadius !== undefined ? plasmoid.configuration.cornerRadius : 8

    readonly property color dlColor: plasmoid.configuration.dlColor || "#2ecc71"
    readonly property color upColor: plasmoid.configuration.upColor || "#ff3b30"
    readonly property color textColor: plasmoid.configuration.textColor || "#fbfbfb"
    readonly property string iconName: plasmoid.configuration.iconName || "qbittorrent"
    readonly property color iconColor: plasmoid.configuration.iconColor || "#ffffff"
    readonly property bool useIconColor: plasmoid.configuration.useIconColor !== undefined ? plasmoid.configuration.useIconColor : false
    readonly property int configuredIconSize: plasmoid.configuration.iconSize || 22
    readonly property var effectiveIconSource: (root.iconName.endsWith(".svg") && !root.iconName.includes("/"))
        ? Qt.resolvedUrl("../icons/" + root.iconName)
        : root.iconName

    property var historyStore: []
    property int historyVersion: 0
    property bool historyLoaded: false
    property bool historyDirty: false
    property bool dbTableInitialized: false
    property real lastSavedDl: -1
    property real lastSavedUp: -1

    property real currentDlSpeed: 0
    property real currentUpSpeed: 0

    property real sessionDlBytes: 0
    property real sessionUpBytes: 0
    property real lifetimeDlBytes: (plasmoid.configuration.alltimeDl !== undefined && plasmoid.configuration.alltimeDl >= 0) ? plasmoid.configuration.alltimeDl : 0
    property real lifetimeUpBytes: (plasmoid.configuration.alltimeUp !== undefined && plasmoid.configuration.alltimeUp >= 0) ? plasmoid.configuration.alltimeUp : 0
    property real prevSessionDl: -1
    property real prevSessionUp: -1
    property real lastFetchTime: 0

    property real timeframeDlBytes: 0
    property real timeframeUpBytes: 0

    property string statusText: ""
    property string sidCookie: ""
    property bool isLoggingIn: false
    property bool isFetching: false
    property bool destroying: false
    property var activeLoginReq: null
    property var activeStatsReq: null
    property int authFailures: 0
    property real nextAllowedAuthTime: 0
    property int offlineFailures: 0
    property real nextAllowedFetchTime: 0

    function authBackoffMs(failures) {
        var steps = [5000, 15000, 60000, 300000];
        return steps[Math.min(Math.max(0, failures - 1), steps.length - 1)];
    }

    function offlineBackoffMs(failures) {
        var steps = [5000, 15000, 30000, 60000, 120000];
        return steps[Math.min(Math.max(0, failures - 1), steps.length - 1)];
    }

    function abortActiveRequests() {
        var loginReq = root.activeLoginReq;
        root.activeLoginReq = null;
        if (loginReq) {
            try { loginReq.abort(); } catch (e) {}
        }
        var statsReq = root.activeStatsReq;
        root.activeStatsReq = null;
        if (statsReq) {
            try { statsReq.abort(); } catch (e) {}
        }
        root.isLoggingIn = false;
        root.isFetching = false;
    }

    function openHistoryDb() {
        var db = LocalStorage.openDatabaseSync("qbittorrentgraph_history", "1.0", "qBittorrent Graph History", 4000000);
        if (!root.dbTableInitialized) {
            db.transaction(function(tx) {
                tx.executeSql("CREATE TABLE IF NOT EXISTS history(id TEXT PRIMARY KEY, samples TEXT, updated_at INTEGER)");
            });
            root.dbTableInitialized = true;
        }
        return db;
    }

    function writeHistoryDb(serialized) {
        try {
            var db = openHistoryDb();
            var key = String(Plasmoid.id || "default");
            db.transaction(function(tx) {
                tx.executeSql("INSERT OR REPLACE INTO history(id, samples, updated_at) VALUES (?, ?, ?)", [key, serialized, Date.now()]);
            });
            return true;
        } catch (e) {
            console.warn("qbittorrentgraph: SQLite write failed", e);
            return false;
        }
    }

    function readHistoryDb() {
        try {
            var db = openHistoryDb();
            var key = String(Plasmoid.id || "default");
            var result = "";
            db.transaction(function(tx) {
                var rs = tx.executeSql("SELECT samples FROM history WHERE id = ?", [key]);
                if (rs.rows.length > 0) {
                    result = rs.rows.item(0).samples || "";
                }
            });
            return result;
        } catch (e) {
            console.warn("qbittorrentgraph: SQLite read failed", e);
            return null;
        }
    }

    function updateTimeframeStats() {
        var now = Date.now();
        var rangeMs = 3 * 3600000;
        if (root.selectedTimeframe === "12h") rangeMs = 12 * 3600000;
        else if (root.selectedTimeframe === "24h") rangeMs = 24 * 3600000;
        else if (root.selectedTimeframe === "7d") rangeMs = 7 * 24 * 3600000;

        var startTime = now - rangeMs;
        var cutoff24h = now - 24 * 3600000;
        var cutoff3h = now - 3 * 3600000;
        var store = root.historyStore || [];
        var rawSamples = [];
        for (var k = 0; k < store.length; k++) {
            var item = store[k];
            if (item && item.t >= startTime) {
                rawSamples.push(item);
            }
        }

        if (rawSamples.length === 0) {
            timeframeDlBytes = 0;
            timeframeUpBytes = 0;
            return;
        }

        var totalDl = 0;
        var totalUp = 0;
        var nominalLiveDt = Math.min(12, Math.max(1, root.updateInterval));
        for (var i = 0; i < rawSamples.length; i++) {
            var sample = rawSamples[i];
            var rawDt = 0;
            if (i === 0) {
                rawDt = (rawSamples.length > 1) ? Math.max(0.5, (rawSamples[1].t - sample.t) / 1000) : Math.max(1, root.updateInterval);
            } else {
                rawDt = Math.max(0.5, (sample.t - rawSamples[i - 1].t) / 1000);
            }

            var isCompacted = (sample.n !== undefined && sample.n > 1);
            var tierWidth = 15;
            if (sample.t < cutoff24h) {
                tierWidth = 1800;
            } else if (sample.t < cutoff3h) {
                tierWidth = 180;
            }

            var dt = rawDt;
            if (sample.t >= cutoff3h && !isCompacted) {
                if (dt > 60) {
                    dt = nominalLiveDt;
                }
            } else if (dt > tierWidth * 1.5) {
                dt = tierWidth;
            }

            totalDl += sample.dl * dt;
            totalUp += sample.up * dt;
        }

        timeframeDlBytes = totalDl;
        timeframeUpBytes = totalUp;
    }

    function formatSpeed(bytesPerSec) {
        if (bytesPerSec >= 1048576 * 1024) return (bytesPerSec / (1048576 * 1024)).toFixed(1) + " GiB/s";
        if (bytesPerSec >= 1048576) return (bytesPerSec / 1048576).toFixed(1) + " MiB/s";
        if (bytesPerSec >= 1024) return (bytesPerSec / 1024).toFixed(1) + " KiB/s";
        return bytesPerSec.toFixed(0) + " B/s";
    }

    function formatBytes(bytes) {
        if (bytes >= 1099511627776) return (bytes / 1099511627776).toFixed(1) + " TiB";
        if (bytes >= 1073741824) return (bytes / 1073741824).toFixed(1) + " GiB";
        if (bytes >= 1048576) return (bytes / 1048576).toFixed(1) + " MiB";
        if (bytes >= 1024) return (bytes / 1024).toFixed(1) + " KiB";
        return bytes.toFixed(0) + " B";
    }

    function saveLifetimeStats() {
        if (root.historyLoaded && root.historyDirty && root.historyStore && root.historyStore.length > 0) {
            var serialized = JSON.stringify(root.historyStore);
            if (writeHistoryDb(serialized)) {
                root.historyDirty = false;
                if (plasmoid.configuration.historyCache && plasmoid.configuration.historyCache.length > 0) {
                    plasmoid.configuration.historyCache = "";
                }
            }
        }
        if (root.lifetimeDlBytes !== root.lastSavedDl) {
            plasmoid.configuration.alltimeDl = root.lifetimeDlBytes;
            root.lastSavedDl = root.lifetimeDlBytes;
        }
        if (root.lifetimeUpBytes !== root.lastSavedUp) {
            plasmoid.configuration.alltimeUp = root.lifetimeUpBytes;
            root.lastSavedUp = root.lifetimeUpBytes;
        }
    }

    Component.onCompleted: {
        root.lastSavedDl = root.lifetimeDlBytes;
        root.lastSavedUp = root.lifetimeUpBytes;
        try {
            var legacyCache = plasmoid.configuration.historyCache;
            var rawCache = readHistoryDb();
            var dbReadOk = (rawCache !== null);
            var migratedFromLegacy = false;
            if ((!rawCache || rawCache.length <= 5) && legacyCache && legacyCache.length > 5) {
                rawCache = legacyCache;
                migratedFromLegacy = true;
            }
            if (rawCache && rawCache.length > 5) {
                var loaded = JSON.parse(rawCache);
                if (Array.isArray(loaded) && loaded.length > 0) {
                    var now = Date.now();
                    var cutoff7d = now - (7 * 24 * 60 * 60 * 1000);
                    var valid = loaded.filter(function(item) {
                        return item && item.t >= cutoff7d;
                    });
                    if (valid.length > 0) {
                        root.historyStore = valid;
                        root.historyVersion++;
                        updateTimeframeStats();
                    }
                    if (migratedFromLegacy && writeHistoryDb(JSON.stringify(valid))) {
                        plasmoid.configuration.historyCache = "";
                        dbReadOk = true;
                    }
                }
            }
            root.historyLoaded = dbReadOk;
        } catch (e) {
            console.warn("qbittorrentgraph: failed to parse history cache", e);
            root.historyLoaded = false;
        }
    }

    function doLogin(callback) {
        if (root.destroying || root.isLoggingIn) return;
        var now = Date.now();
        if (now < root.nextAllowedAuthTime) {
            if (callback) callback(false);
            return;
        }
        root.isLoggingIn = true;

        var req = new XMLHttpRequest();
        var finished = false;
        root.activeLoginReq = req;
        req.timeout = 5000;
        req.withCredentials = true;
        req.open("POST", root.webUiUrl + "/api/v2/auth/login");
        req.setRequestHeader("Content-Type", "application/x-www-form-urlencoded");

        function finishLogin(ok, errText) {
            if (finished) return;
            finished = true;
            if (root.activeLoginReq === req) root.activeLoginReq = null;
            root.isLoggingIn = false;
            if (root.destroying) return;

            if (ok) {
                root.authFailures = 0;
                root.nextAllowedAuthTime = 0;
                root.offlineFailures = 0;
                root.nextAllowedFetchTime = 0;
                root.statusText = "";
                if (callback) callback(true);
            } else {
                root.sidCookie = "";
                root.authFailures++;
                root.nextAllowedAuthTime = Date.now() + authBackoffMs(root.authFailures);
                root.statusText = errText;
                if (callback) callback(false);
            }
        }

        req.onerror = function() {
            finishLogin(false, "Connection failed");
        };
        req.ontimeout = function() {
            finishLogin(false, "Auth timeout");
        };
        req.onreadystatechange = function() {
            if (finished || req.readyState !== XMLHttpRequest.DONE) return;
            if (req.status === 0) {
                finishLogin(false, "Connection failed");
                return;
            }

            var text = req.responseText ? req.responseText.trim() : "";
            var allHeaders = req.getAllResponseHeaders() || "";
            var headerLines = [];
            var directCookie = req.getResponseHeader("Set-Cookie") || req.getResponseHeader("set-cookie");
            if (directCookie) headerLines.push(directCookie);
            var re = /^Set-Cookie:\s*([^\r\n]+)/gim;
            var m;
            while ((m = re.exec(allHeaders)) !== null) {
                headerLines.push(m[1]);
            }
            var foundSid = "";
            for (var h = 0; h < headerLines.length; h++) {
                var sidMatch = headerLines[h].match(/(?:QBT_)?SID(?:_\d+)?=[^;,\r\n]+/i);
                if (sidMatch) {
                    foundSid = sidMatch[0];
                    break;
                }
            }

            if (req.status === 200 && text === "Ok.") {
                if (foundSid) root.sidCookie = foundSid;
                finishLogin(true, "");
            } else if (req.status === 204) {
                if (foundSid) root.sidCookie = foundSid;
                finishLogin(true, "");
            } else if (req.status === 200) {
                finishLogin(false, text === "Fails." ? "Auth failed (bad credentials)" : "Auth rejected");
            } else {
                finishLogin(false, "Auth Error (" + req.status + ")");
            }
        };
        var body = "username=" + encodeURIComponent(username) + "&password=" + encodeURIComponent(password);
        req.send(body);
    }

    function fetchStats(force) {
        if (root.destroying || root.isFetching || root.isLoggingIn) return;
        var nowCheck = Date.now();
        if (!force) {
            if (nowCheck < root.nextAllowedAuthTime || nowCheck < root.nextAllowedFetchTime) {
                return;
            }
        }
        root.isFetching = true;

        var req = new XMLHttpRequest();
        var finished = false;
        root.activeStatsReq = req;
        req.timeout = 5000;
        req.withCredentials = true;
        req.open("GET", root.webUiUrl + "/api/v2/transfer/info");
        if (root.sidCookie !== "") {
            req.setRequestHeader("Cookie", root.sidCookie);
        }

        function finishOffline(errText) {
            if (finished) return;
            finished = true;
            if (root.activeStatsReq === req) root.activeStatsReq = null;
            root.isFetching = false;
            if (root.destroying) return;
            root.offlineFailures++;
            root.nextAllowedFetchTime = Date.now() + offlineBackoffMs(root.offlineFailures);
            root.statusText = errText;
        }

        req.onerror = function() {
            finishOffline("Offline / unreachable");
        };
        req.ontimeout = function() {
            finishOffline("Request timeout");
        };
        req.onreadystatechange = function() {
            if (finished || req.readyState !== XMLHttpRequest.DONE) return;
            if (req.status === 0) {
                finishOffline("Offline / unreachable");
                return;
            }
            finished = true;
            if (root.activeStatsReq === req) root.activeStatsReq = null;
            root.isFetching = false;
            if (root.destroying) return;

            if (req.status === 200) {
                try {
                    var parsedData = JSON.parse(req.responseText);
                    var rawDl = (parsedData && parsedData.dl_info_speed !== undefined) ? parsedData.dl_info_speed : 0;
                    var rawUp = (parsedData && parsedData.up_info_speed !== undefined) ? parsedData.up_info_speed : 0;

                    var newSessDl = (parsedData && parsedData.dl_info_data !== undefined) ? parsedData.dl_info_data : 0;
                    var newSessUp = (parsedData && parsedData.up_info_data !== undefined) ? parsedData.up_info_data : 0;

                    sessionDlBytes = newSessDl;
                    sessionUpBytes = newSessUp;

                    var now = Date.now();
                    var calcDl = 0, calcUp = 0;

                    if (prevSessionDl >= 0 && lastFetchTime > 0) {
                        var deltaDl = newSessDl >= prevSessionDl ? (newSessDl - prevSessionDl) : newSessDl;
                        var deltaUp = newSessUp >= prevSessionUp ? (newSessUp - prevSessionUp) : newSessUp;
                        var rawDt = Math.max(0.5, (now - lastFetchTime) / 1000);
                        var clampedDt = Math.min(rawDt, Math.max(60, root.updateInterval * 4));

                        calcDl = deltaDl / clampedDt;
                        calcUp = deltaUp / clampedDt;

                        if (deltaDl > 0 || deltaUp > 0) {
                            lifetimeDlBytes += deltaDl;
                            lifetimeUpBytes += deltaUp;
                        }
                    } else {
                        if (lifetimeDlBytes === 0) lifetimeDlBytes = newSessDl;
                        if (lifetimeUpBytes === 0) lifetimeUpBytes = newSessUp;
                    }

                    prevSessionDl = newSessDl;
                    prevSessionUp = newSessUp;
                    lastFetchTime = now;

                    currentDlSpeed = (rawDl > 0) ? rawDl : calcDl;
                    currentUpSpeed = (rawUp > 0) ? rawUp : calcUp;

                    root.authFailures = 0;
                    root.nextAllowedAuthTime = 0;
                    root.offlineFailures = 0;
                    root.nextAllowedFetchTime = 0;
                    root.statusText = "";

                    var store = root.historyStore;
                    if (!Array.isArray(store)) {
                        store = [];
                        root.historyStore = store;
                    }
                    store.push({ t: now, dl: currentDlSpeed, up: currentUpSpeed });

                    // Stratified retention tuned below threshold (~1420 max samples) so compaction only runs periodically
                    if (store.length > 1600) {
                        var cutoff7d = now - (7 * 24 * 60 * 60 * 1000);
                        var cutoff24h = now - (24 * 60 * 60 * 1000);
                        var cutoff3h = now - (3 * 60 * 60 * 1000);
                        var compacted = [];
                        var lastT = 0;
                        for (var s = 0; s < store.length; s++) {
                            var pt = store[s];
                            if (!pt || pt.t < cutoff7d) continue;

                            var minGap = 15000; // 15s for last 3h (<= 720 pts)
                            if (pt.t < cutoff24h) {
                                minGap = 1800000; // 30m for 1d - 7d (<= 288 pts)
                            } else if (pt.t < cutoff3h) {
                                minGap = 180000; // 3m for 3h - 24h (<= 420 pts)
                            }

                            var ptN = (pt.n !== undefined && pt.n > 0) ? pt.n : 1;
                            if ((pt.t - lastT >= minGap) || (s === store.length - 1)) {
                                var entry = { t: pt.t, dl: pt.dl, up: pt.up };
                                if (ptN > 1) entry.n = ptN;
                                compacted.push(entry);
                                lastT = pt.t;
                            } else if (compacted.length > 0) {
                                var prevPt = compacted[compacted.length - 1];
                                var prevN = (prevPt.n !== undefined && prevPt.n > 0) ? prevPt.n : 1;
                                var totalN = prevN + ptN;
                                prevPt.dl = (prevPt.dl * prevN + pt.dl * ptN) / totalN;
                                prevPt.up = (prevPt.up * prevN + pt.up * ptN) / totalN;
                                prevPt.n = totalN;
                            }
                        }
                        if (compacted.length > 1450) {
                            compacted = compacted.slice(compacted.length - 1450);
                        }
                        root.historyStore = compacted;
                    }

                    root.historyDirty = true;
                    root.historyVersion++;
                } catch (e) {
                    root.statusText = "Parse Error";
                }
            } else if (req.status === 403 || req.status === 401) {
                root.sidCookie = "";
                if (Date.now() >= root.nextAllowedAuthTime) {
                    doLogin(function(success) {
                        if (success) fetchStats(true);
                    });
                } else {
                    root.statusText = "Auth cooling down";
                }
            } else {
                root.offlineFailures++;
                root.nextAllowedFetchTime = Date.now() + offlineBackoffMs(root.offlineFailures);
                root.statusText = "HTTP " + req.status;
            }
        };
        req.send();
    }

    function renderSmoothGraph(ctx, samples, valueGetter, maxVal, color, isFill, fillOpacity, canvasWidth, canvasHeight) {
        if (!samples || samples.length === 0) return;

        var pts = [];
        for (var i = 0; i < samples.length; i++) {
            var val = Math.max(0, valueGetter(samples[i]));
            var norm = Math.min(1.0, val / maxVal);
            var x = (samples.length === 1) ? 0 : (i / (samples.length - 1)) * canvasWidth;
            var y = canvasHeight - (norm * (canvasHeight - 6)) - 3;
            pts.push({ x: x, y: y });
        }

        ctx.beginPath();
        if (isFill) {
            ctx.moveTo(0, canvasHeight);
            ctx.lineTo(pts[0].x, pts[0].y);
        } else {
            ctx.moveTo(pts[0].x, pts[0].y);
        }

        if (pts.length === 1) {
            ctx.lineTo(canvasWidth, pts[0].y);
        } else {
            var tension = 0.15;
            for (var j = 0; j < pts.length - 1; j++) {
                var p0 = pts[j === 0 ? 0 : j - 1];
                var p1 = pts[j];
                var p2 = pts[j + 1];
                var p3 = pts[j + 2 >= pts.length ? j + 1 : j + 2];

                var cp1x = p1.x + (p2.x - p0.x) * tension;
                var cp1y = Math.max(3, Math.min(canvasHeight - 3, p1.y + (p2.y - p0.y) * tension));
                var cp2x = p2.x - (p3.x - p1.x) * tension;
                var cp2y = Math.max(3, Math.min(canvasHeight - 3, p2.y - (p3.y - p1.y) * tension));

                ctx.bezierCurveTo(cp1x, cp1y, cp2x, cp2y, p2.x, p2.y);
            }
        }

        if (isFill) {
            ctx.lineTo(canvasWidth, canvasHeight);
            ctx.closePath();
            ctx.fillStyle = Qt.rgba(color.r, color.g, color.b, fillOpacity);
            ctx.fill();
        } else {
            ctx.strokeStyle = color;
            ctx.lineWidth = 1.5;
            ctx.stroke();
        }
    }

    onExpandedChanged: {
        if (root.expanded) {
            root.offlineFailures = 0;
            root.nextAllowedFetchTime = 0;
            updateTimeframeStats();
            fetchStats(Date.now() >= root.nextAllowedAuthTime);
        }
    }
    onHistoryVersionChanged: {
        if (root.expanded || plasmoid.location === PlasmaCore.Types.Floating) {
            updateTimeframeStats();
        }
    }
    onSelectedTimeframeChanged: updateTimeframeStats()

    Connections {
        target: plasmoid.configuration
        function onWebUiUrlChanged() {
            root.abortActiveRequests();
            root.sidCookie = "";
            root.authFailures = 0;
            root.nextAllowedAuthTime = 0;
            root.offlineFailures = 0;
            root.nextAllowedFetchTime = 0;
            root.fetchStats(true);
        }
        function onUsernameChanged() {
            root.abortActiveRequests();
            root.sidCookie = "";
            root.authFailures = 0;
            root.nextAllowedAuthTime = 0;
            root.offlineFailures = 0;
            root.nextAllowedFetchTime = 0;
            root.fetchStats(true);
        }
        function onPasswordChanged() {
            root.abortActiveRequests();
            root.sidCookie = "";
            root.authFailures = 0;
            root.nextAllowedAuthTime = 0;
            root.offlineFailures = 0;
            root.nextAllowedFetchTime = 0;
            root.fetchStats(true);
        }
    }

    Timer {
        interval: (root.expanded ? Math.max(1, root.updateInterval) : 12) * 1000
        running: true
        repeat: true
        triggeredOnStart: true
        onTriggered: fetchStats(false)
    }

    Timer {
        interval: 600000
        running: true
        repeat: true
        onTriggered: saveLifetimeStats()
    }

    Component.onDestruction: {
        root.destroying = true;
        abortActiveRequests();
        saveLifetimeStats();
    }

    // --- COMPACT REPRESENTATION (Static Selectable Icon) ---
    Component {
        id: compactView
        Item {
            id: compactRoot
            Layout.minimumWidth: root.configuredIconSize
            Layout.preferredWidth: root.configuredIconSize
            Layout.minimumHeight: root.configuredIconSize
            Layout.preferredHeight: root.configuredIconSize

            Kirigami.Icon {
                anchors.centerIn: parent
                width: root.configuredIconSize
                height: root.configuredIconSize
                roundToIconSize: false
                source: root.effectiveIconSource
                isMask: root.useIconColor
                color: root.iconColor
            }

            MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                onClicked: {
                    root.expanded = !root.expanded;
                }
            }
        }
    }

    // --- FULL REPRESENTATION (Desktop View & Panel Click Popup Graph) ---
    Component {
        id: fullView
        Item {
            id: fullRep
            Layout.minimumWidth: 420
            Layout.preferredWidth: 480
            Layout.minimumHeight: root.showDataUsage ? 220 : 190
            Layout.preferredHeight: root.showDataUsage ? 245 : 215

            Rectangle {
                id: customBg
                anchors.fill: parent
                color: root.bgColor
                opacity: root.bgOpacity
                radius: root.cornerRadius
            }

            ColumnLayout {
                anchors.fill: parent
                anchors.margins: 8
                spacing: 6

                // Header Container with Centered Buttons, Timeframe Stats & Left/Right Labels
                RowLayout {
                    Layout.fillWidth: true
                    spacing: 6

                    // Download Speed Label (Left)
                    PlasmaComponents3.Label {
                        Layout.alignment: Qt.AlignVCenter
                        Layout.minimumWidth: 90
                        horizontalAlignment: Text.AlignLeft
                        text: "↓ " + formatSpeed(currentDlSpeed)
                        color: root.dlColor
                        font.bold: true
                        font.pixelSize: 13
                    }

                    Item { Layout.fillWidth: true }

                    // Centered Column: Timeframe Selector Buttons & Transferred Data Underneath
                    ColumnLayout {
                        Layout.alignment: Qt.AlignCenter
                        spacing: 5

                        // Timeframe Selector Buttons (3h, 12h, 24h, 7d)
                        RowLayout {
                            Layout.alignment: Qt.AlignHCenter
                            spacing: 4

                            Repeater {
                                model: ["3h", "12h", "24h", "7d"]
                                delegate: Rectangle {
                                    readonly property color themeText: Kirigami.Theme.textColor
                                    readonly property bool selected: root.selectedTimeframe === modelData
                                    Layout.preferredWidth: 36
                                    Layout.preferredHeight: 20
                                    radius: 3
                                    color: selected ? Qt.rgba(themeText.r, themeText.g, themeText.b, 0.22) : Qt.rgba(themeText.r, themeText.g, themeText.b, 0.08)
                                    border.color: selected ? themeText : Qt.rgba(themeText.r, themeText.g, themeText.b, 0.18)
                                    border.width: 1

                                    Text {
                                        anchors.centerIn: parent
                                        text: modelData
                                        color: parent.selected ? parent.themeText : Qt.rgba(parent.themeText.r, parent.themeText.g, parent.themeText.b, 0.65)
                                        font.pixelSize: 11
                                        font.bold: parent.selected
                                    }

                                    MouseArea {
                                        anchors.fill: parent
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: {
                                            root.selectedTimeframe = modelData;
                                            plasmoid.configuration.selectedTimeframe = modelData;
                                        }
                                    }
                                }
                            }
                        }

                        // Timeframe Transferred Data (Centered Directly Under Buttons)
                        RowLayout {
                            Layout.alignment: Qt.AlignHCenter
                            spacing: 8

                            PlasmaComponents3.Label {
                                text: "↓ " + root.formatBytes(root.timeframeDlBytes)
                                color: root.dlColor
                                font.pixelSize: 11
                                font.bold: true
                            }

                            PlasmaComponents3.Label {
                                text: "↑ " + root.formatBytes(root.timeframeUpBytes)
                                color: root.upColor
                                font.pixelSize: 11
                                font.bold: true
                            }
                        }
                    }

                    Item { Layout.fillWidth: true }

                    // Upload Speed Label (Right)
                    PlasmaComponents3.Label {
                        Layout.alignment: Qt.AlignVCenter
                        Layout.minimumWidth: 90
                        horizontalAlignment: Text.AlignRight
                        text: "↑ " + formatSpeed(currentUpSpeed)
                        color: root.upColor
                        font.bold: true
                        font.pixelSize: 13
                    }
                }

                // Main Smooth Curve Graph Canvas
                Item {
                    Layout.fillWidth: true
                    Layout.fillHeight: true

                    Canvas {
                        id: fullCanvas
                        anchors.fill: parent

                        Connections {
                            target: root
                            function onHistoryVersionChanged() {
                                if (root.expanded || plasmoid.location === PlasmaCore.Types.Floating) {
                                    fullCanvas.requestPaint();
                                }
                            }
                            function onExpandedChanged() {
                                if (root.expanded) {
                                    fullCanvas.requestPaint();
                                }
                            }
                            function onSelectedTimeframeChanged() {
                                if (root.expanded || plasmoid.location === PlasmaCore.Types.Floating) {
                                    fullCanvas.requestPaint();
                                }
                            }
                        }

                        Connections {
                            target: plasmoid.configuration
                            function onDlColorChanged() { Qt.callLater(fullCanvas.requestPaint); }
                            function onUpColorChanged() { Qt.callLater(fullCanvas.requestPaint); }
                            function onTextColorChanged() { Qt.callLater(fullCanvas.requestPaint); }
                            function onDlMaxMbpsChanged() { Qt.callLater(fullCanvas.requestPaint); }
                            function onUpMaxKbpsChanged() { Qt.callLater(fullCanvas.requestPaint); }
                            function onUseIconColorChanged() { Qt.callLater(fullCanvas.requestPaint); }
                            function onIconColorChanged() { Qt.callLater(fullCanvas.requestPaint); }
                            function onBgOpacityChanged() { Qt.callLater(fullCanvas.requestPaint); }
                        }

                        onPaint: {
                            var ctx = getContext("2d");
                            ctx.clearRect(0, 0, width, height);

                            var now = Date.now();
                            var rangeMs = 3 * 3600000;
                            var numDividers = 3;
                            if (root.selectedTimeframe === "12h") {
                                rangeMs = 12 * 3600000;
                                numDividers = 6;
                            } else if (root.selectedTimeframe === "24h") {
                                rangeMs = 24 * 3600000;
                                numDividers = 8;
                            } else if (root.selectedTimeframe === "7d") {
                                rangeMs = 7 * 24 * 3600000;
                                numDividers = 7;
                            }

                            var startTime = now - rangeMs;

                            ctx.strokeStyle = root.textColor;
                            ctx.globalAlpha = 0.08;
                            ctx.lineWidth = 1;
                            for (var d = 1; d < numDividers; d++) {
                                var dx = (d / numDividers) * width;
                                ctx.beginPath();
                                ctx.moveTo(dx, 0);
                                ctx.lineTo(dx, height);
                                ctx.stroke();
                            }
                            ctx.globalAlpha = 1.0;

                            var store = root.historyStore || [];
                            if (store.length === 0) return;

                            var maxDlScale = (root.configuredDlMbps * 1048576);
                            var maxUpScale = (root.configuredUpKbps * 1024);

                            var numBuckets = Math.min(100, Math.max(30, Math.floor(width / 4)));
                            var bucketWidthMs = rangeMs / numBuckets;
                            var sumDl = new Array(numBuckets);
                            var sumUp = new Array(numBuckets);
                            var counts = new Array(numBuckets);
                            for (var z = 0; z < numBuckets; z++) {
                                sumDl[z] = 0;
                                sumUp[z] = 0;
                                counts[z] = 0;
                            }

                            var anyInRange = false;
                            for (var idx = 0; idx < store.length; idx++) {
                                var pt = store[idx];
                                if (!pt || pt.t < startTime || pt.t > now) continue;
                                var bIdx = Math.min(numBuckets - 1, Math.max(0, Math.floor((pt.t - startTime) / bucketWidthMs)));
                                sumDl[bIdx] += pt.dl;
                                sumUp[bIdx] += pt.up;
                                counts[bIdx]++;
                                anyInRange = true;
                            }
                            if (!anyInRange) return;

                            var samples = [];
                            for (var b = 0; b < numBuckets; b++) {
                                if (counts[b] > 0) {
                                    samples.push({
                                        avgDl: sumDl[b] / counts[b],
                                        avgUp: sumUp[b] / counts[b]
                                    });
                                } else {
                                    samples.push({ avgDl: 0, avgUp: 0 });
                                }
                            }

                            root.renderSmoothGraph(ctx, samples, function(s){ return s.avgDl; }, maxDlScale, root.dlColor, true, 0.15, width, height);
                            root.renderSmoothGraph(ctx, samples, function(s){ return s.avgDl; }, maxDlScale, root.dlColor, false, 0.0, width, height);

                            root.renderSmoothGraph(ctx, samples, function(s){ return s.avgUp; }, maxUpScale, root.upColor, true, 0.15, width, height);
                            root.renderSmoothGraph(ctx, samples, function(s){ return s.avgUp; }, maxUpScale, root.upColor, false, 0.0, width, height);
                        }
                    }
                }

                PlasmaComponents3.Label {
                    visible: root.statusText !== ""
                    Layout.fillWidth: true
                    horizontalAlignment: Text.AlignHCenter
                    text: root.statusText
                    color: Kirigami.Theme.negativeTextColor
                    font.pixelSize: 11
                    elide: Text.ElideRight
                }

                // Data Usage Footer Panel
                RowLayout {
                    visible: root.showDataUsage
                    Layout.fillWidth: true
                    implicitHeight: 20

                    Row {
                        spacing: 5
                        PlasmaComponents3.Label {
                            text: "Session:"
                            color: root.textColor
                            opacity: 0.6
                            font.pixelSize: 12
                        }
                        PlasmaComponents3.Label {
                            text: "↓ " + root.formatBytes(root.sessionDlBytes)
                            color: root.dlColor
                            font.pixelSize: 12
                            font.bold: true
                        }
                        PlasmaComponents3.Label {
                            text: "↑ " + root.formatBytes(root.sessionUpBytes)
                            color: root.upColor
                            font.pixelSize: 12
                            font.bold: true
                        }
                    }

                    Item { Layout.fillWidth: true }

                    Row {
                        spacing: 5
                        PlasmaComponents3.Label {
                            text: "Lifetime:"
                            color: root.textColor
                            opacity: 0.6
                            font.pixelSize: 12
                        }
                        PlasmaComponents3.Label {
                            text: "↓ " + root.formatBytes(root.lifetimeDlBytes)
                            color: root.dlColor
                            font.pixelSize: 12
                            font.bold: true
                        }
                        PlasmaComponents3.Label {
                            text: "↑ " + root.formatBytes(root.lifetimeUpBytes)
                            color: root.upColor
                            font.pixelSize: 12
                            font.bold: true
                        }
                    }
                }
            }
        }
    }
}
