import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.plasma.components as PlasmaComponents
import org.kde.plasma.plasma5support as P5Support

// Device controls + equalizer for Soundcore gear (Liberty 5 family),
// AirPods and the QCY H3 Pro. Values write through to the buds' own
// memory (QCY settings are also remembered locally for the UI) so
// settings stick when the buds are undocked. Control availability is
// driven by the model database (device-control quirk), not by name
// strings: apple -> maid-airpods, qcy -> maid-qcy, soundcore ->
// maid-soundcore.
// Host-agnostic root: Kirigami.ScrollablePage works both inside the
// stock Plasma config dialog (PageRow) and inside Maid BT's own
// standalone settings window. KCM.SimpleKCM renders blank in that
// plain-Window context, which is why hosts were broken in 1.0.2.
Kirigami.ScrollablePage {
    id: page

    // install.sh rewrites @HOME@; a system install leaves a bare
    // command name that resolves through PATH.
    property string configTool: "@HOME@/.local/bin/maid-bt-config"
    property string modelTool: "@HOME@/.local/bin/maid-watcher"
    property string soundTool: "@HOME@/.local/bin/maid-soundcore"
    property string airpodsTool: "@HOME@/.local/bin/maid-airpods"
    property string qcyTool: "@HOME@/.local/bin/maid-qcy"
    property bool isAirPods: false
    property bool isQCY: false
    // hard cap: L2CAP/RFCOMM/BlueZ reads have their own deadline, this
    // one also covers a wedged daemon so the page never hangs on "Talking…"
    property string infoCmd: "timeout 15 " + (isAirPods ? airpodsTool : (isQCY ? qcyTool : soundTool)) + " info --json"

    property var values: ({})
    property bool supported: false
    property bool busy: false
    property string statusText: ""
    property string detailText: ""
    property var deviceState: null
    property var eqBands: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
    property var modelCandidates: []
    property int modelCandidateIndex: 0
    readonly property var bandNames: ["31", "62", "125", "250", "500",
                                      "1k", "2k", "4k", "8k", "16k"]
    readonly property var ancModes: [
        { key: "normal", label: "Off" },
        { key: "transparency", label: "Transparent" },
        { key: "vocal", label: "Vocal" },
        { key: "noise", label: "Noise cancel" }
    ]
    readonly property var airpodsModes: [
        { key: "off", label: "Off" },
        { key: "transparency", label: "Transparent" },
        { key: "adaptive", label: "Adaptive" },
        { key: "anc", label: "Noise cancel" }
    ]
    readonly property var qcyAncModes: [
        { key: "off", label: "Off" },
        { key: "adaptive", label: "Adaptive" },
        { key: "indoor", label: "Indoor" },
        { key: "commuting", label: "Commuting" },
        { key: "noisy", label: "Noisy" },
        { key: "anti-wind", label: "Anti-wind" },
        { key: "transparency", label: "Transparency" }
    ]
    readonly property var qcyBandNames: ["32", "64", "125", "250", "500",
                                         "1k", "2k", "4k", "8k", "16k"]
    readonly property var qcyEqPresets: ["default", "bass", "pop", "rock",
                                         "soft", "classic"]
    readonly property var soundcoreEqPresets: ["flat", "bass-boost",
                                               "vocal", "treble-boost"]

    function modeChecked(modelData) {
        if (!page.deviceState)
            return false;
        if (page.isQCY)
            return page.deviceState.anc_mode === modelData.key;
        if (page.isAirPods)
            return page.deviceState.noise_mode === modelData.key;
        const anc = page.deviceState.anc;
        if (!anc)
            return false;
        if (modelData.key === "vocal")
            return anc.ambient === "transparency" && anc.transparency === "vocal";
        if (modelData.key === "transparency")
            return anc.ambient === "transparency" && anc.transparency !== "vocal";
        return anc.ambient === modelData.key;
    }

    function shQuote(s) {
        return "'" + String(s).replace(/'/g, "'\''") + "'";
    }

    function load() {
        statusText = "Reading…";
        detailText = "";
        execSource.connectSource(configTool + " get");
    }

    function checkSupport() {
        supported = false;
        const seen = {};
        const candidates = [];
        function addCandidate(v) {
            const s = String(v || "").trim();
            if (s === "" || seen[s])
                return;
            seen[s] = true;
            candidates.push(s);
        }
        // prefer the currently connected headset, then configured names
        addCandidate(values.active_name);
        addCandidate(values.name);
        addCandidate(values.short);
        // common case: config stores generic brand "Soundcore" while BT alias is "soundcore <model>"
        if (values.name && values.name.toLowerCase() === "soundcore" && values.short)
            addCandidate("soundcore " + values.short);
        modelCandidates = candidates;
        modelCandidateIndex = 0;
        if (modelCandidates.length === 0) {
            statusText = "Pick your earbuds on the Earbuds page first.";
            return;
        }
        tryNextModelCandidate();
    }

    function tryNextModelCandidate() {
        if (modelCandidateIndex >= modelCandidates.length) {
            supported = false;
            isAirPods = false;
            isQCY = false;
            busy = false;
            statusText = "This model is not in Maid BT's database yet (or not recognized for device control).";
            detailText = "Set the earbud name to the exact model name in Earbuds settings, then retry.";
            return;
        }
        const n = modelCandidates[modelCandidateIndex];
        modelCandidateIndex += 1;
        // argv style: maid-watcher model <name> (main() joins words)
        execSource.connectSource(modelTool + " model " + shQuote(n));
    }

    function refreshDevice() {
        busy = true;
        statusText = "Talking to the buds…";
        detailText = "";
        execSource.connectSource(infoCmd);
    }

    function applyAnc(mode) {
        busy = true;
        statusText = "Applying " + mode + "…";
        if (page.isQCY)
            execSource.connectSource("timeout 20 " + qcyTool + " anc " + shQuote(mode));
        else if (page.isAirPods)
            execSource.connectSource("timeout 20 " + airpodsTool + " mode " + shQuote(mode));
        else
            execSource.connectSource("timeout 20 " + soundTool + " anc " + shQuote(mode));
    }

    function applyQcyToggle(cmd, on) {
        if (busy)
            return;
        busy = true;
        statusText = "Updating " + cmd + "…";
        detailText = "";
        execSource.connectSource("timeout 20 " + qcyTool + " " + cmd + " "
                                 + (on ? "on" : "off"));
    }

    function applyQcyBalance(value) {
        if (busy)
            return;
        busy = true;
        statusText = "Setting balance…";
        detailText = "";
        execSource.connectSource("timeout 20 " + qcyTool + " balance "
                                 + Math.round(value));
    }

    function applyQcyAutoOff(minutes) {
        if (busy)
            return;
        busy = true;
        statusText = "Setting auto power off…";
        detailText = "";
        execSource.connectSource("timeout 20 " + qcyTool + " auto-off "
                                 + Math.round(minutes));
    }

    function applyQcyFind() {
        if (busy)
            return;
        busy = true;
        statusText = "Playing find tone…";
        detailText = "";
        execSource.connectSource("timeout 20 " + qcyTool + " find");
    }

    function autoOffLabel(minutes) {
        return minutes === 0 ? "No timer" : (minutes + "m");
    }

    function applyConversation(on) {
        if (busy)
            return;
        busy = true;
        statusText = on ? "Enabling conversation awareness…" : "Disabling conversation awareness…";
        detailText = "";
        execSource.connectSource("timeout 20 " + airpodsTool + " conversation "
                                 + (on ? "on" : "off"));
    }

    function applyAdaptive(level) {
        if (busy)
            return;
        busy = true;
        statusText = "Setting adaptive noise…";
        detailText = "";
        execSource.connectSource("timeout 20 " + airpodsTool + " adaptive "
                                 + Math.round(level));
    }

    function applyEqPreset(p) {
        busy = true;
        statusText = "Applying " + p + " EQ…";
        if (page.isQCY)
            execSource.connectSource("timeout 20 " + qcyTool + " eq " + shQuote(p));
        else
            execSource.connectSource("timeout 20 " + soundTool + " eq " + shQuote(p));
    }

    function applyEqCustom() {
        busy = true;
        statusText = "Applying custom EQ…";
        if (page.isQCY) {
            const gains = [];
            for (let i = 0; i < 10; ++i)
                gains.push(String(Math.max(-8, Math.min(8, Math.round(eqBands[i])))));
            execSource.connectSource("timeout 20 " + qcyTool + " eq-gains "
                                     + shQuote(gains.join(",")));
            return;
        }
        const dB = [];
        for (let i = 0; i < 10; ++i)
            dB.push(String(Math.round(eqBands[i])));
        execSource.connectSource("timeout 20 " + soundTool + " eq custom " + dB.map(shQuote).join(" "));
    }

    function applyGaming(on) {
        if (busy)
            return;
        busy = true;
        statusText = on ? "Enabling gaming mode…" : "Disabling gaming mode…";
        detailText = "";
        execSource.connectSource("timeout 20 " + soundTool + " gaming "
                                 + (on ? "on" : "off"));
    }

    function parseState(out, err) {
        let st;
        try {
            st = JSON.parse(out);
        } catch (e) {
            // maid-soundcore already speaks plainly; surface its line and
            // keep the page usable offline with a retry hint
            const plain = err.replace(/^could not talk to the buds:\s*/, "");
            statusText = plain !== "" ? plain : "Could not read the buds' state.";
            detailText = "Press Refresh once the buds are powered on and out of the case.";
            busy = false;
            return;
        }
        deviceState = st;
        busy = false;
        statusText = "";
        const fmtBatt = v => (v === null || v === undefined) ? "?" : (v + "%");
        if (st.protocol === "qcy" || st.anc_mode !== undefined) {
            page.isQCY = true;
            page.isAirPods = false;
            for (let i = 0; i < 10; ++i) {
                const v = st.eq && st.eq[i];
                eqBands[i] = (v === null || v === undefined) ? 0 : v;
            }
            detailText = "QCY H3 Pro  ·  JieLi RCSP";
            return;
        }
        page.isQCY = false;
        if (st.protocol === "airpods" || st.noise_mode !== undefined) {
            page.isAirPods = true;
            const b = st.battery || {};
            const solo = b.headphone !== null && b.headphone !== undefined
                && (b.left === null || b.left === undefined)
                && (b.right === null || b.right === undefined);
            detailText = (st.name ? st.name + "  ·  " : "")
                + (solo
                   ? fmtBatt(b.headphone)
                   : "L " + fmtBatt(b.left) + " / R " + fmtBatt(b.right)
                     + " / case " + fmtBatt(b.case))
                + (st.firmware ? "  ·  firmware " + st.firmware : "");
            return;
        }
        for (let i = 0; i < 10; ++i) {
            const v = st.eq && st.eq[i];
            eqBands[i] = (v === null || v === undefined) ? 0 : v;
        }
        detailText = "Firmware " + (st.firmware || "?")
            + "  ·  L " + (st.battery && st.battery.left) + "% / R "
            + (st.battery && st.battery.right) + "% / case "
            + (st.battery && st.battery.case) + "%"
            + (st.dual_connection ? "  ·  dual connection on" : "");
    }

    onSupportedChanged: {
        if (supported)
            refreshDevice();
    }

    Component.onCompleted: load()

    P5Support.DataSource {
        id: execSource
        engine: "executable"
        connectedSources: []

        onNewData: (sourceName, data) => {
            const out = String(data["stdout"] || "").trim();
            const err = String(data["stderr"] || "").trim();
            const src = sourceName;

            if (src === page.configTool + " get") {
                if (out.charAt(0) === "{") {
                    try {
                        page.values = JSON.parse(out);
                        page.checkSupport();
                    } catch (e) {
                        page.statusText = "Could not read the Maid BT settings.";
                    }
                } else {
                    page.statusText = "maid-bt-config not found - reinstall Maid BT.";
                }
            } else if (src.indexOf(" model ") !== -1) {
                // line: "<name> -> <brand> <model>  quirks: a, b, c"
                const hasControl = out.indexOf("device-control") >= 0;
                const isApple = out.indexOf("-> apple ") >= 0;
                const isQcy = out.indexOf("-> qcy ") >= 0;
                const notFound = out.indexOf("not in the model database") !== -1;
                if (hasControl) {
                    page.isAirPods = isApple;
                    page.isQCY = isQcy;
                    page.supported = true;
                    page.statusText = "";
                    page.detailText = "";
                } else if (page.modelCandidateIndex < page.modelCandidates.length && (notFound || out === "")) {
                    // try next candidate name before declaring unsupported
                    page.tryNextModelCandidate();
                } else {
                    page.supported = false;
                    page.isAirPods = false;
                    page.isQCY = false;
                    page.busy = false;
                    page.statusText = notFound
                        ? "This model is not in Maid BT's database yet - tell Maidware the name so it can be added."
                        : (out === "" ? "Could not reach the model database." : "Device control is not available for this model.");
                    page.detailText = notFound ? "Tip: set the earbud name to the exact model (e.g. 'soundcore Liberty 5') in Earbuds settings." : "";
                }
            } else if (src.indexOf(" info --json") !== -1) {
                page.busy = false;
                page.parseState(out, err);
            } else if (src.indexOf(" anc ") !== -1
                       || src.indexOf(" mode ") !== -1
                       || src.indexOf(" conversation ") !== -1
                       || src.indexOf(" adaptive ") !== -1
                       || src.indexOf(" eq ") !== -1
                       || src.indexOf(" eq-gains ") !== -1
                       || src.indexOf(" gaming ") !== -1
                       || src.indexOf(" game ") !== -1
                       || src.indexOf(" ldac ") !== -1
                       || src.indexOf(" multipoint ") !== -1
                       || src.indexOf(" balance ") !== -1
                       || src.indexOf(" auto-off ") !== -1
                       || src.indexOf(" disconnect-power-off ") !== -1
                       || src.indexOf(" find") !== -1) {
                if (err !== "" || out === "") {
                    page.statusText = err || out
                        || "Could not change the buds' settings.";
                    page.busy = false;
                } else {
                    page.refreshDevice(); // verify + refresh numbers
                }
            }
            execSource.disconnectSource(src);
        }
    }

    Kirigami.FormLayout {
        // bind to the page root, not the contentItem: ScrollablePage
        // centers narrower children, which pushed the whole form into a
        // floating column instead of filling the pane
        width: page.width
        wideMode: false

        RowLayout {
            Layout.fillWidth: true
            PlasmaComponents.Label {
                text: page.supported
                      ? "These controls are written into the earbuds and stay there."
                      : "Not a supported device"
                font.bold: true
                Layout.fillWidth: true
                wrapMode: Text.WordWrap
            }
            PlasmaComponents.Button {
                icon.name: "view-refresh"
                visible: page.supported
                text: "Refresh"
                onClicked: page.refreshDevice()
            }
        }

        PlasmaComponents.Label {
            visible: page.statusText !== ""
            text: page.statusText
            color: page.busy ? Kirigami.Theme.textColor
                             : Kirigami.Theme.negativeTextColor
            Layout.fillWidth: true
            wrapMode: Text.WordWrap
        }

        PlasmaComponents.Label {
            visible: page.detailText !== ""
            text: page.detailText
            font: Kirigami.Theme.smallFont
            opacity: 0.8
            Layout.fillWidth: true
            wrapMode: Text.WordWrap
        }

        PlasmaComponents.Label {
            visible: !page.supported
            text: "Supported: AirPods, Soundcore and QCY H3 Pro with vendor "
                  + "device control (model database: device-control). "
                  + "Protocol knowledge comes from the open source LibrePods "
                  + "(AirPods AAP), OpenSCQ30 (Soundcore) and QCYctl "
                  + "(QCY H3 Pro BLE RCSP) projects; Maid BT speaks them natively."
            font: Kirigami.Theme.smallFont
            opacity: 0.7
            Layout.fillWidth: true
            wrapMode: Text.WordWrap
        }

        Kirigami.Separator {
            visible: page.supported
        }

        PlasmaComponents.Label {
            visible: page.supported
            text: "Noise controls"
            font.bold: true
            Kirigami.FormData.isSection: true
        }

        QQC2.ButtonGroup {
            id: modeGroup
        }

        GridLayout {
            visible: page.supported
            columns: 4
            Layout.fillWidth: true
            Kirigami.FormData.label: "Mode:"

            Repeater {
                model: page.isQCY ? page.qcyAncModes
                                  : (page.isAirPods ? page.airpodsModes : page.ancModes)
                PlasmaComponents.Button {
                    required property var modelData
                    checkable: true
                    autoExclusive: false
                    QQC2.ButtonGroup.group: modeGroup
                    enabled: !page.busy
                    text: modelData.label
                    checked: page.modeChecked(modelData)
                    Layout.fillWidth: true
                    onClicked: page.applyAnc(modelData.key)
                }
            }
        }

        RowLayout {
            visible: page.supported && !page.isAirPods && !page.isQCY
                     && page.deviceState && page.deviceState.anc
                     && page.deviceState.anc.ambient === "noise"
            Kirigami.FormData.label: "Strength:"
            PlasmaComponents.Slider {
                id: strengthSlider
                from: 0
                to: 5
                stepSize: 1
                value: page.deviceState && page.deviceState.anc
                       ? page.deviceState.anc.nc_manual_strength : 5
                Layout.fillWidth: true
                // QQC2.Slider has no onReleased signal; fire once on press
                // end (applies the settled position, not dragging spam).
                onPressedChanged: if (!pressed)
                    page.applyAnc("noise manual " + Math.round(value))
            }
            PlasmaComponents.Label {
                text: strengthSlider.value + "/5"
                Layout.preferredWidth: 40
            }
        }

        Kirigami.Separator {
            visible: page.supported && page.isQCY
        }

        PlasmaComponents.Label {
            visible: page.supported && page.isQCY
            text: "QCY H3 Pro"
            font.bold: true
            Kirigami.FormData.isSection: true
        }

        RowLayout {
            visible: page.supported && page.isQCY && page.deviceState
            Kirigami.FormData.label: "Game mode:"
            QQC2.Switch {
                enabled: !page.busy
                checked: page.deviceState && page.deviceState.gaming_mode === true
                onCheckedChanged: {
                    if (page.busy || !page.deviceState)
                        return;
                    if ((page.deviceState.gaming_mode === true) === checked)
                        return;
                    page.applyQcyToggle("game", checked);
                }
            }
            PlasmaComponents.Label {
                text: "lower latency for games"
                font: Kirigami.Theme.smallFont
                opacity: 0.75
                Layout.fillWidth: true
                wrapMode: Text.WordWrap
            }
        }

        RowLayout {
            visible: page.supported && page.isQCY && page.deviceState
            Kirigami.FormData.label: "LDAC:"
            QQC2.Switch {
                enabled: !page.busy
                checked: page.deviceState && page.deviceState.ldac === true
                onCheckedChanged: {
                    if (page.busy || !page.deviceState)
                        return;
                    if ((page.deviceState.ldac === true) === checked)
                        return;
                    page.applyQcyToggle("ldac", checked);
                }
            }
            PlasmaComponents.Label {
                text: "high-quality audio (turns multipoint off)"
                font: Kirigami.Theme.smallFont
                opacity: 0.75
                Layout.fillWidth: true
                wrapMode: Text.WordWrap
            }
        }

        RowLayout {
            visible: page.supported && page.isQCY && page.deviceState
            Kirigami.FormData.label: "Multipoint:"
            QQC2.Switch {
                enabled: !page.busy
                checked: page.deviceState && page.deviceState.multipoint === true
                onCheckedChanged: {
                    if (page.busy || !page.deviceState)
                        return;
                    if ((page.deviceState.multipoint === true) === checked)
                        return;
                    page.applyQcyToggle("multipoint", checked);
                }
            }
            PlasmaComponents.Label {
                text: "two devices at once (turns LDAC off)"
                font: Kirigami.Theme.smallFont
                opacity: 0.75
                Layout.fillWidth: true
                wrapMode: Text.WordWrap
            }
        }

        RowLayout {
            visible: page.supported && page.isQCY && page.deviceState
            Kirigami.FormData.label: "Power off on disconnect:"
            QQC2.Switch {
                enabled: !page.busy
                checked: page.deviceState && page.deviceState.disconnect_power_off === true
                onCheckedChanged: {
                    if (page.busy || !page.deviceState)
                        return;
                    if ((page.deviceState.disconnect_power_off === true) === checked)
                        return;
                    page.applyQcyToggle("disconnect-power-off", checked);
                }
            }
        }

        RowLayout {
            visible: page.supported && page.isQCY && page.deviceState
            Kirigami.FormData.label: "Balance:"
            PlasmaComponents.Slider {
                id: qcyBalanceSlider
                from: 0
                to: 100
                stepSize: 1
                value: page.deviceState && page.deviceState.balance !== undefined
                       && page.deviceState.balance !== null
                       ? page.deviceState.balance : 50
                Layout.fillWidth: true
                onPressedChanged: if (!pressed)
                    page.applyQcyBalance(Math.round(value))
            }
            PlasmaComponents.Label {
                text: Math.round(qcyBalanceSlider.value) + "/100"
                Layout.preferredWidth: 55
            }
        }

        RowLayout {
            visible: page.supported && page.isQCY && page.deviceState
            Kirigami.FormData.label: "Auto power off:"
            Repeater {
                model: [0, 15, 30, 60, 90]
                PlasmaComponents.Button {
                    required property int modelData
                    checkable: true
                    autoExclusive: false
                    enabled: !page.busy
                    text: page.autoOffLabel(modelData)
                    checked: page.deviceState
                             && page.deviceState.auto_off_minutes === modelData
                    onClicked: page.applyQcyAutoOff(modelData)
                }
            }
        }

        PlasmaComponents.Button {
            visible: page.supported && page.isQCY && page.deviceState
            text: "Find headset"
            icon.name: "audio-speakers"
            enabled: !page.busy
            onClicked: page.applyQcyFind()
        }

        PlasmaComponents.Label {
            visible: page.supported && page.isQCY
            text: "QCY H3 Pro settings are sent over the JieLi RCSP BLE "
                  + "control channel; the controls above remember the last "
                  + "applied values locally."
            font: Kirigami.Theme.smallFont
            opacity: 0.7
            Layout.fillWidth: true
            wrapMode: Text.WordWrap
        }

        Kirigami.Separator {
            visible: page.supported && page.isAirPods
        }

        PlasmaComponents.Label {
            visible: page.supported && page.isAirPods
            text: "AirPods"
            font.bold: true
            Kirigami.FormData.isSection: true
        }

        RowLayout {
            visible: page.supported && page.isAirPods && page.deviceState
            Kirigami.FormData.label: "Conversation awareness:"
            QQC2.Switch {
                id: conversationSwitch
                enabled: !page.busy
                checked: page.deviceState && page.deviceState.conversation_awareness === true
                onCheckedChanged: {
                    if (page.busy || !page.deviceState)
                        return;
                    if ((page.deviceState.conversation_awareness === true) === checked)
                        return;
                    page.applyConversation(checked);
                }
            }
            PlasmaComponents.Label {
                text: "lowers media volume when you start speaking"
                font: Kirigami.Theme.smallFont
                opacity: 0.75
                Layout.fillWidth: true
                wrapMode: Text.WordWrap
            }
        }

        RowLayout {
            visible: page.supported && page.isAirPods && page.deviceState
            Kirigami.FormData.label: "Adaptive noise:"
            PlasmaComponents.Slider {
                id: adaptiveSlider
                from: 0
                to: 100
                stepSize: 1
                value: page.deviceState && page.deviceState.adaptive_noise !== null
                       && page.deviceState.adaptive_noise !== undefined
                       ? page.deviceState.adaptive_noise : 50
                Layout.fillWidth: true
                onPressedChanged: if (!pressed)
                    page.applyAdaptive(Math.round(value))
            }
            PlasmaComponents.Label {
                text: Math.round(adaptiveSlider.value) + "/100"
                Layout.preferredWidth: 55
            }
        }

        PlasmaComponents.Label {
            visible: page.supported && page.isAirPods
            text: "0 passes more noise through, 100 blocks more. "
                  + "AirPods controls are stored in the buds; the wire "
                  + "protocol knowledge comes from the open source LibrePods "
                  + "project; Maid BT speaks it natively."
            font: Kirigami.Theme.smallFont
            opacity: 0.7
            Layout.fillWidth: true
            wrapMode: Text.WordWrap
        }

        Kirigami.Separator {
            visible: page.supported && !page.isAirPods && !page.isQCY
        }

        PlasmaComponents.Label {
            visible: page.supported && !page.isAirPods && !page.isQCY
            text: "Low latency"
            font.bold: true
            Kirigami.FormData.isSection: true
        }

        RowLayout {
            visible: page.supported && !page.isAirPods && !page.isQCY
                     && page.deviceState
                     && page.deviceState.gaming_mode !== undefined
            Kirigami.FormData.label: "Gaming mode:"
            QQC2.Switch {
                id: gamingSwitch
                enabled: !page.busy
                checked: page.deviceState && page.deviceState.gaming_mode === true
                onCheckedChanged: {
                    if (page.busy || !page.deviceState)
                        return;
                    if (page.deviceState.gaming_mode === checked)
                        return;
                    page.applyGaming(checked);
                }
            }
            PlasmaComponents.Label {
                text: "lower delay for games (more battery)"
                font: Kirigami.Theme.smallFont
                opacity: 0.75
                Layout.fillWidth: true
                wrapMode: Text.WordWrap
            }
        }

        Kirigami.Separator {
            visible: page.supported && !page.isAirPods
        }

        PlasmaComponents.Label {
            visible: page.supported && !page.isAirPods
            text: "Equalizer (stays in the buds)"
            font.bold: true
            Kirigami.FormData.isSection: true
        }

        RowLayout {
            visible: page.supported && !page.isAirPods
            spacing: 4
            Repeater {
                model: page.isQCY ? page.qcyBandNames : page.bandNames
                Item {
                    required property string modelData
                    required property int index
                    Layout.fillWidth: true
                    Layout.preferredHeight: 130
                    PlasmaComponents.Slider {
                        id: bandSlider
                        anchors.horizontalCenter: parent.horizontalCenter
                        orientation: Qt.Vertical
                        height: 100
                        from: page.isQCY ? -8 : -12
                        to: page.isQCY ? 8 : 12
                        stepSize: 1
                        value: page.eqBands[index] ?? 0
                        enabled: !page.busy
                        onMoved: {
                            const next = page.eqBands.slice();
                            next[index] = Math.round(value);
                            page.eqBands = next;
                        }
                    }
                    PlasmaComponents.Label {
                        anchors.bottom: parent.bottom
                        anchors.horizontalCenter: parent.horizontalCenter
                        text: Math.round(bandSlider.value) > 0
                              ? "+" + Math.round(bandSlider.value)
                              : String(Math.round(bandSlider.value))
                        font: Kirigami.Theme.smallFont
                    }
                    PlasmaComponents.Label {
                        anchors.top: parent.top
                        anchors.horizontalCenter: parent.horizontalCenter
                        text: modelData
                        font: Kirigami.Theme.smallFont
                        opacity: 0.7
                    }
                }
            }
        }

        PlasmaComponents.Button {
            visible: page.supported && !page.isAirPods
            text: "Apply custom EQ"
            icon.name: "dialog-ok"
            enabled: !page.busy
            onClicked: page.applyEqCustom()
        }

        RowLayout {
            visible: page.supported && !page.isAirPods
            spacing: 6
            Repeater {
                model: page.isQCY ? page.qcyEqPresets : page.soundcoreEqPresets
                PlasmaComponents.Button {
                    required property string modelData
                    enabled: !page.busy
                    text: modelData
                    onClicked: page.applyEqPreset(modelData)
                }
            }
        }

        PlasmaComponents.Label {
            visible: page.supported && !page.isAirPods
            text: page.isQCY
                  ? "EQ curve values (10-band, -8..+8 dB) are written into "
                    + "the QCY H3 Pro; presets match the QCYctl mapping."
                  : "EQ curve values live in the earbuds' own memory. "
                    + "Custom curves here do NOT switch between the buds' "
                    + "hearaware presets automatically - fine tune again in "
                    + "the Soundcore app only if you need its extra presets."
            font: Kirigami.Theme.smallFont
            opacity: 0.7
            Layout.fillWidth: true
            wrapMode: Text.WordWrap
        }
    }
}
