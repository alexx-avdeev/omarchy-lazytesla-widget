import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Shared.js" as Shared

// Tesla status and controls. The bar shows a car and one vehicle's battery; a
// click opens a card with every vehicle and buttons for lock, climate, charging
// and windows.
//
// All of it goes through the lazytesla command (github.com/alexx-avdeev/lazytesla):
// `lazytesla status` on a timer, which never wakes a sleeping car, and
// `lazytesla run <vin> <command>` / `lazytesla wake <vin>` when a button is pressed.
BarWidget {
  id: root
  moduleName: "alexx-avdeev.lazytesla"
  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  property var snapshot: null
  property string errorKey: ""
  property bool popupOpen: false
  property double lastFetch: 0
  // Ticks once a minute while the card is open so "5m ago" stays true.
  property double now: Date.now()

  // The command in flight, and what it last said.
  property string busyVin: ""
  property string messageVin: ""
  property string message: ""
  property bool messageIsError: false
  // "<vin>/<command>" of the button waiting for its second click.
  property string confirming: ""
  // Charge limit being stepped to, before it is sent.
  property string limitVin: ""
  property int limitTarget: 0
  // Charging current being stepped to, before it is sent.
  property string ampsVin: ""
  property int ampsTarget: 0
  // The car whose comfort panel is open.
  property string comfortVin: ""
  // Seat heat levels being clicked to, by seat, before they are sent.
  property string seatVin: ""
  property var seatPending: ({})
  // Commands waiting for the one in flight: lazytesla runs one at a time.
  property var queue: []

  readonly property bool ready: snapshot !== null && snapshot.ok === true
  // Every car lazytesla reported, in the user's order; `vehicles` leaves out the hidden ones.
  readonly property var knownVehicles: ready && Array.isArray(snapshot.vehicles)
    ? snapshot.vehicles.slice(0, 12).filter(function(v) { return v && root.validVin(v.vin) }) : []
  readonly property var orderedVehicles: sortVehicles(knownVehicles, orderList)
  readonly property var vehicles: orderedVehicles.filter(function(v) { return root.hiddenList.indexOf(v.vin) < 0 })

  // Order and hidden cars live in the widget's settings as comma-separated VINs. A change
  // made on the card shows at once from the override, then arrives back through settings.
  property bool organizing: false
  property var orderOverride: null
  property var hiddenOverride: null
  readonly property var orderList: orderOverride !== null ? orderOverride : vinList(root.settings && root.settings.vehicleOrder)
  readonly property var hiddenList: hiddenOverride !== null ? hiddenOverride : vinList(root.settings && root.settings.hiddenVehicles)
  onSettingsChanged: { orderOverride = null; hiddenOverride = null }
  // Set when a command is handed to the runner, which only reports `running` a moment later.
  property bool sending: false
  readonly property bool busy: sending || runner.running
  readonly property int refreshSec: clampSetting("refreshIntervalSec", 300, 3600, 900)
  readonly property int lowBattery: clampSetting("lowBatteryPercent", 5, 50, 20)
  readonly property string binary: {
    var p = String((root.settings && root.settings.lazyteslaPath) || "").trim()
    return p !== "" ? p : "lazytesla"
  }
  readonly property var barVehicle: pickVehicle()
  readonly property int barBattery: batteryOf(barVehicle)
  readonly property bool barCharging: barVehicle !== null && barVehicle.details
    && barVehicle.details.charging_state === "Charging"
  // Desktop notifications, decided from what changed between two reads of a car.
  readonly property bool notifyOn: !root.settings || root.settings.notifications !== false
  readonly property bool notifyLeftOpen: !root.settings || root.settings.notifyLeftOpen !== false
  property string notifier: "omarchy-notification-send"
  // How long a car has to stay unlocked or open, with nobody in it, before that is news.
  property int leftOpenMs: 600000
  readonly property bool showTimeToFull: !root.settings || root.settings.showTimeToFull !== false
  // Minutes until the bar's car is charged, or 0 when it isn't charging or doesn't say.
  readonly property int barMinutesLeft: {
    if (!barCharging) return 0
    var left = Number(barVehicle.details.minutes_to_full_charge)
    return isFinite(left) && left > 0 ? Math.min(Math.round(left), 5999) : 0
  }

  readonly property bool opened: popupOpen
  function open() { popupOpen = true; refreshIfStale() }
  function close() { popupOpen = false; confirming = ""; organizing = false; comfortVin = "" }

  function vinList(value) {
    return String(value || "").toUpperCase().split(/[\s,]+/).filter(function(vin, i, all) {
      return root.validVin(vin) && all.indexOf(vin) === i
    }).slice(0, 32)
  }

  // Cars named in `order` first, in that order; the rest keep the order Tesla gave them.
  function sortVehicles(list, order) {
    var rank = function(v) { var i = order.indexOf(v.vin); return i < 0 ? order.length : i }
    return list.map(function(v, i) { return { v: v, i: i } })
      .sort(function(a, b) { return rank(a.v) - rank(b.v) || a.i - b.i })
      .map(function(entry) { return entry.v })
  }

  // Saves a list of VINs to this widget's settings. Every value is a checked VIN,
  // and they go to the command as one argument.
  function saveList(key, list) {
    Quickshell.execDetached(["omarchy", "bar", "set", "alexx-avdeev.lazytesla", key, list.join(",")])
  }

  function setHidden(vin, hide) {
    if (!validVin(vin)) return
    var list = root.hiddenList.filter(function(v) { return v !== vin })
    if (hide) list.push(vin)
    root.hiddenOverride = list
    saveList("hiddenVehicles", list)
  }

  function moveVehicle(vin, delta) {
    var list = root.orderedVehicles.map(function(v) { return v.vin })
    var from = list.indexOf(vin)
    var to = from + delta
    if (from < 0 || to < 0 || to >= list.length) return
    list.splice(to, 0, list.splice(from, 1)[0])
    root.orderOverride = list
    saveList("vehicleOrder", list)
  }

  function clampSetting(key, min, max, fallback) {
    var v = Number(root.settings && root.settings[key])
    return Math.max(min, Math.min(max, isFinite(v) && v > 0 ? Math.round(v) : fallback))
  }

  // Runs lazytesla, also looking in ~/.cargo/bin, which the shell's PATH may lack.
  // The binary and its arguments are passed as arguments, never pasted into the script.
  function lazytesla(args) {
    var script = 'bin=$(command -v -- "$1" 2>/dev/null) || bin=; '
      + '[ -n "$bin" ] || { [ -x "$HOME/.cargo/bin/$1" ] && bin="$HOME/.cargo/bin/$1"; }; '
      + '[ -n "$bin" ] || { printf \'%s\\n\' \'{"ok":false,"event":"finished","error":"missing"}\'; exit 0; }; '
      + 'shift; exec "$bin" "$@"'
    return ["sh", "-c", script, "sh", root.binary].concat(args)
  }

  // A different binary answers differently: ask again, after any read in flight.
  property bool refreshAgain: false
  onBinaryChanged: refresh(true)

  // `lazytesla status` reads a car that is online directly, and answers for a sleeping
  // one from what it last told Tesla. It never wakes a car.
  // The widgets on every monitor share one read. While one is in flight, here or on
  // another screen, `again` asks for a new one once it lands, for when it may predate
  // what prompted this.
  function refresh(again) {
    if (fetcher.running || Shared.reading(Date.now())) { if (again === true) refreshAgain = true; return }
    // Tesla bills reads: whatever asks, there is a ceiling on how often one is made. A
    // read refused here that had to be new stays wanted, and is made after the next one.
    if (!Shared.beginRead(Date.now())) { if (again === true) refreshAgain = true; return }
    refreshAgain = false
    fetcher.command = lazytesla(["status"])
    fetcher.running = true
  }

  // Makes the read that was asked for while another was in flight, if it is still wanted.
  function retry() { if (root.refreshAgain) refresh(true) }

  // Takes in a finished read, this widget's own or another monitor's.
  function applyRead(data, when) {
    root.lastFetch = when
    root.now = Date.now()
    if (data && data.ok === true) { root.snapshot = data; root.errorKey = "" }
    else {
      var known = ["missing", "config", "noauth", "auth", "offline"]
      root.errorKey = data && known.indexOf(data.error) >= 0 ? data.error : "other"
      // Keep the last good status when only the network failed.
      if (root.errorKey !== "offline") root.snapshot = null
    }
    // The read after the seat commands shows their result: stop showing the targets.
    if (!root.busy && root.queue.length === 0 && !seatTimer.running) { root.seatVin = ""; root.seatPending = ({}) }
    if (root.refreshAgain) Qt.callLater(root.retry)
  }

  // One function object, made once, so the one unsubscribed is the one subscribed.
  readonly property var readListener: function(data, when) { root.applyRead(data, when) }

  // The periodic read is due one interval after the last one any widget made.
  function armPoll() {
    var period = root.refreshSec * 1000
    pollTimer.interval = Math.max(1000, Math.min(period, Shared.lastAutoRead + period - Date.now()))
    pollTimer.restart()
  }
  onRefreshSecChanged: armPoll()

  // Opening the card refreshes, but not more than once a minute: reads are billed.
  function refreshIfStale() { if (Date.now() - lastFetch > 60000) refresh() }

  function validVin(vin) { return /^[A-Z0-9]{17}$/.test(String(vin || "")) }

  function send(vin, args, text) {
    if (root.busy || !validVin(vin)) return
    root.confirming = ""
    root.busyVin = vin
    root.messageVin = vin
    root.message = text || ""
    root.messageIsError = false
    root.sending = true
    // A stop the user asked for isn't news, on this screen's widget or another's.
    if (args.indexOf("charge-stop") >= 0 || args.indexOf("charge-port-open") >= 0) Shared.markStopped(vin, Date.now())
    runner.command = lazytesla(args)
    runner.running = true
  }

  // `extra` is one argument or a list of them.
  function runCommand(vin, command, extra) {
    var more = extra === undefined ? [] : (Array.isArray(extra) ? extra : [extra]).map(String)
    send(vin, ["run", vin, command].concat(more), "")
  }

  // Run a command now, or after the ones already going.
  function enqueue(vin, command, extra) {
    root.queue = root.queue.concat([{ vin: vin, command: command, extra: extra }])
    drain()
  }

  function drain() {
    if (root.busy || root.queue.length === 0) return
    var next = root.queue[0]
    root.queue = root.queue.slice(1)
    runCommand(next.vin, next.command, next.extra)
  }

  // The Tesla app's order: off, high, medium, low, off.
  function stepSeat(vin, seat, level) {
    var pending = root.seatVin === vin ? Object.assign({}, root.seatPending) : {}
    var current = seat in pending ? pending[seat] : level
    pending[seat] = current <= 0 ? 3 : current - 1
    root.seatVin = vin
    root.seatPending = pending
    seatTimer.restart()
  }

  // Unlocking and venting open the car, so they take two clicks.
  function confirmThenRun(vin, command) {
    var key = vin + "/" + command
    if (root.confirming === key) { runCommand(vin, command) }
    else { root.confirming = key; confirmTimer.restart() }
  }

  function handleLine(line) {
    var data = null
    try { data = JSON.parse(line) } catch (e) { return }
    if (!data || typeof data !== "object") return
    if (data.event === "status") {
      root.message = clip(data.message, 160)
      return
    }
    // The last line of `run`, or the only line of `wake`.
    if (data.ok === true) {
      root.messageIsError = false
      root.message = data.event === "finished" ? clip(data.message, 160) : strings.t("woke")
    } else {
      root.messageIsError = true
      var left = Number(data.charge_limit_left_at)
      if (data.error === "missing" || data.error === "config" || data.error === "noauth" || data.error === "auth" || data.error === "offline")
        root.message = strings.t("error." + data.error)
      else if (isFinite(left) && left > 0)
        root.message = strings.t("failed.limit").arg(Commons.I18n.formatNumber(left))
      else
        root.message = clip(data.message, 200) || strings.t("failed")
    }
  }

  function clip(value, length) { return String(value === undefined || value === null ? "" : value).slice(0, length) }

  // Text handed to a tooltip we don't own: nothing in it may read as markup.
  function plain(value) { return clip(value, 60).replace(/[<>&]/g, " ") }

  function pickVehicle() {
    if (root.vehicles.length === 0) return null
    var want = String((root.settings && root.settings.vehicle) || "").trim().toLowerCase()
    if (want !== "") {
      for (var i = 0; i < root.vehicles.length; i++) {
        var v = root.vehicles[i]
        if (String(v.vin).toLowerCase() === want || String(v.display_name).toLowerCase() === want) return v
      }
    }
    return root.vehicles[0]
  }

  // Battery percent, or -1 when it isn't known.
  function batteryOf(vehicle) {
    if (!vehicle || !vehicle.details) return -1
    var level = Number(vehicle.details.battery_level)
    return vehicle.details.battery_level !== null && isFinite(level) ? Math.max(0, Math.min(100, Math.round(level))) : -1
  }

  function ago(iso) {
    var t = Date.parse(String(iso || ""))
    if (!isFinite(t)) return ""
    var minutes = Math.max(0, Math.floor((root.now - t) / 60000))
    if (minutes < 1) return ""
    if (minutes < 60) return strings.t("ago.m").arg(Commons.I18n.formatNumber(minutes))
    var hours = Math.floor(minutes / 60)
    if (hours < 48) return strings.t("ago.h").arg(Commons.I18n.formatNumber(hours))
    return strings.t("ago.d").arg(Commons.I18n.formatNumber(Math.floor(hours / 24)))
  }

  // lazytesla has already converted temperatures to the unit the car's screen uses.
  function temperature(value, unit) {
    var t = Number(value)
    if (value === null || value === undefined || !isFinite(t)) return "–"
    return Commons.I18n.formatNumber(Math.round(t)) + (unit === "F" ? "°F" : "°C")
  }

  function chargingText(details) {
    var s = String(details.charging_state || "")
    if (s === "") return ""
    var rate = Number(details.charge_rate)
    if (s === "Charging" && isFinite(rate) && rate > 0)
      return strings.t("charging.Charging.rate").arg(Commons.I18n.formatNumber(Math.round(rate)))
    var known = ["Charging", "Complete", "Disconnected", "Stopped", "NoPower", "Starting"]
    return strings.t(known.indexOf(s) >= 0 ? "charging." + s : "charging.unknown")
  }

  function duration(minutes) {
    var h = Math.floor(minutes / 60), m = minutes % 60
    if (h === 0) return strings.t("dur.m").arg(Commons.I18n.formatNumber(m))
    if (m === 0) return strings.t("dur.h").arg(Commons.I18n.formatNumber(h))
    return strings.t("dur.hm").arg(Commons.I18n.formatNumber(h)).arg(Commons.I18n.formatNumber(m))
  }

  // A duration short enough for the bar: "1h 35m".
  function shortDuration(minutes) {
    var h = Math.floor(minutes / 60), m = minutes % 60
    if (h === 0) return strings.t("short.m").arg(Commons.I18n.formatNumber(m))
    if (m === 0) return strings.t("short.h").arg(Commons.I18n.formatNumber(h))
    return strings.t("short.hm").arg(Commons.I18n.formatNumber(h)).arg(Commons.I18n.formatNumber(m))
  }

  // The doors and trunks that are open, by the keys of their names.
  function openClosures(details) {
    var fields = [["driver_front_door_open", "df"], ["passenger_front_door_open", "pf"], ["driver_rear_door_open", "dr"],
      ["passenger_rear_door_open", "pr"], ["frunk_open", "ft"], ["trunk_open", "rt"]]
    return fields.filter(function(f) { return details[f[0]] === true }).map(function(f) { return f[1] })
  }

  // "41 · 42 · 41 · 42 psi" in the unit the car displays, or "" when a pressure is missing.
  function tiresText(details) {
    var bar = String(details.tire_pressure_units || "").toLowerCase() === "bar"
    var values = []
    var fields = ["tire_pressure_fl", "tire_pressure_fr", "tire_pressure_rl", "tire_pressure_rr"]
    for (var i = 0; i < fields.length; i++) {
      var p = Number(details[fields[i]])
      if (!root.known(details[fields[i]]) || !isFinite(p) || p <= 0 || p > 10) return ""
      values.push(bar ? Commons.I18n.formatNumber(p, 1) : Commons.I18n.formatNumber(Math.round(p * 14.5037738)))
    }
    return strings.t(bar ? "tires.bar" : "tires.psi").arg(values.join(" · "))
  }

  // The software update that is waiting, or "" when there is none.
  function updateText(details) {
    var status = String(details.software_update_status || "")
    if (status === "") return ""
    var keys = { "available": "available", "scheduled": "scheduled", "downloading": "downloading",
      "downloading_wifi_wait": "wifi", "installing": "installing" }
    var key = keys[status] || "other"
    var percent = Number(key === "installing" ? details.software_update_install_percent : details.software_update_download_percent)
    var text = strings.t("update." + key).arg(root.clip(details.software_update_version, 24))
    if (key === "downloading" || key === "installing")
      text = text.arg(Commons.I18n.formatNumber(isFinite(percent) ? Math.max(0, Math.min(100, Math.round(percent))) : 0))
    return text.replace(/\s+/g, " ").trim()
  }

  // What the charger is delivering, as separate facts: "7 kW · 32 A · 1 h 35 min to full".
  function chargerText(details) {
    var parts = []
    var power = Number(details.charger_power)
    if (isFinite(power) && power > 0) parts.push(strings.t("charger.power").arg(Commons.I18n.formatNumber(Math.round(power))))
    var amps = Number(details.charger_actual_current)
    if (isFinite(amps) && amps > 0) parts.push(strings.t("amps").arg(Commons.I18n.formatNumber(amps)))
    var left = Number(details.minutes_to_full_charge)
    if (isFinite(left) && left > 0) parts.push(strings.t("charger.left").arg(duration(Math.round(left))))
    return parts.join(" · ")
  }

  // lazytesla's name for a seat's heater level in a car's details.
  function seatField(seat) {
    return ({ "front-left": "seat_heater_left", "front-right": "seat_heater_right", "rear-left": "seat_heater_rear_left",
      "rear-center": "seat_heater_rear_center", "rear-right": "seat_heater_rear_right" })[seat] || ""
  }

  function known(value) { return value !== null && value !== undefined }

  function windowsOpen(details) {
    return [details.fd_window, details.fp_window, details.rd_window, details.rp_window].some(function(w) { return Number(w) > 0 })
  }

  // Unlocked, an open door or trunk, open windows: what an empty car should not be.
  // A sleeping car's "someone is in it" is left over from its last report: nobody is.
  function leftOpenIssues(details, asleep) {
    if (!root.known(details.user_present) || (details.user_present !== false && !asleep)) return []
    var issues = []
    if (details.locked === false) issues.push(strings.t("notify.unlocked"))
    var open = openClosures(details)
    if (open.length > 0)
      issues.push(strings.t("closure.open").arg(open.map(function(key) { return strings.t("closure." + key) }).join(", ")))
    if (windowsOpen(details)) issues.push(strings.t("notify.windows"))
    return issues
  }

  // The notifier takes its options before the headline, so text that came from Tesla (a
  // car's name, a version) must not read as an option or as markup.
  function notifyText(value) { return clip(value, 160).replace(/[<>&]/g, " ").replace(/^[\s-]+/, "") }

  function notify(vehicle, headlineKey, body) {
    var name = notifyText(clip(vehicle.display_name, 40)) || strings.t("title")
    // Sticky: news about a car can arrive while the screen is locked, and must still be
    // there when the user is back.
    Quickshell.execDetached([root.notifier, "--app-name", "LazyTesla", "-g", "\u{F0B6C}", "-u", "normal", "--sticky",
      notifyText(strings.t(headlineKey).arg(name)), notifyText(body) || " "])
  }

  // Compares each car with what the previous read said and tells the user what changed.
  // The first read of a car only sets the baseline. The previous read may be another
  // monitor's widget's: the state is shared, so each change is told once.
  function checkNotifications(data) {
    var list = Array.isArray(data.vehicles) ? data.vehicles.slice(0, 12) : []
    var next = {}
    var now = Date.now()
    for (var i = 0; i < list.length; i++) {
      var v = list[i]
      if (!v || !root.validVin(v.vin)) continue
      var prev = Shared.seen[v.vin] || null
      // A hidden car is forgotten, so the first read after it is shown again is a new baseline.
      if (root.hiddenList.indexOf(v.vin) >= 0) continue
      if (!v.details) { if (prev) next[v.vin] = prev; continue }
      var d = v.details
      var issues = leftOpenIssues(d, String(v.state) === "asleep")
      var cur = {
        charging: String(d.charging_state || ""),
        tireLow: d.tire_pressure_warning === true,
        update: String(d.software_update_status || "") === "available" ? clip(d.software_update_version, 24) || "?" : "",
        open: issues.length > 0,
        since: issues.length === 0 ? 0 : (prev && prev.open ? prev.since : now),
        told: issues.length > 0 && prev !== null && prev.open && prev.told
      }
      if (root.notifyOn && prev) {
        var level = Commons.I18n.formatNumber(batteryOf(v))
        var wasCharging = prev.charging === "Charging" || prev.charging === "Starting"
        // The car can take a while to report a stop the user asked for, but not half an hour.
        var askedToStop = now - (Number(Shared.userStopped[v.vin]) || 0) < 1800000
        if (wasCharging && cur.charging === "Complete")
          notify(v, "notify.chargeDone", strings.t("notify.chargeDone.body").arg(level))
        else if (wasCharging && (cur.charging === "Stopped" || cur.charging === "NoPower") && !askedToStop)
          notify(v, "notify.chargeStopped", strings.t("notify.chargeStopped.body").arg(level)
            .arg(Commons.I18n.formatNumber(Number(d.charge_limit_soc) || 0)))
        if (cur.tireLow && !prev.tireLow) notify(v, "notify.tires", tiresText(d))
        if (cur.update !== "" && cur.update !== prev.update)
          notify(v, "notify.update", strings.t("notify.update.body").arg(cur.update))
      }
      if (root.notifyOn && root.notifyLeftOpen && cur.open && !cur.told && now - cur.since >= root.leftOpenMs) {
        notify(v, "notify.leftOpen", issues.join(" · "))
        cur.told = true
      }
      if (cur.charging !== "Charging" && cur.charging !== "Starting") Shared.clearStopped(v.vin)
      next[v.vin] = cur
    }
    Shared.setSeen(next)
  }

  Component.onCompleted: {
    Shared.subscribe(root.readListener)
    // A widget that starts after another (a monitor plugged in) begins with what is known.
    if (Shared.lastRead > 0 && Date.now() - Shared.lastRead < root.refreshSec * 1000) applyRead(Shared.lastData, Shared.lastRead)
    else if (Shared.claimAutoRead(Date.now(), root.refreshSec * 1000)) refresh()
    armPoll()
  }
  Component.onDestruction: Shared.unsubscribe(root.readListener)

  Timer {
    id: pollTimer
    onTriggered: {
      if (Shared.claimAutoRead(Date.now(), root.refreshSec * 1000)) root.refresh()
      root.armPoll()
    }
  }

  Timer {
    interval: 60000
    running: root.popupOpen
    repeat: true
    triggeredOnStart: true
    onTriggered: root.now = Date.now()
  }

  Timer { id: confirmTimer; interval: 4000; onTriggered: root.confirming = "" }

  // Sends the stepped charge limit once the clicking stops.
  Timer {
    id: limitTimer
    interval: 1200
    onTriggered: {
      if (root.busy) { restart(); return }
      var vin = root.limitVin
      root.limitVin = ""
      root.runCommand(vin, "charge-limit", root.limitTarget)
    }
  }

  // Sends the seat heat levels once the clicking stops, one command per changed seat.
  Timer {
    id: seatTimer
    interval: 1200
    onTriggered: {
      var vin = root.seatVin
      var car = root.knownVehicles.filter(function(v) { return v.vin === vin })[0]
      var details = car && car.details ? car.details : {}
      for (var seat in root.seatPending) {
        if (Number(details[root.seatField(seat)]) !== root.seatPending[seat])
          root.enqueue(vin, "seat-heat", [seat, root.seatPending[seat]])
      }
      if (!root.busy) { root.seatVin = ""; root.seatPending = ({}) }
    }
  }

  // The same for the stepped charging current.
  Timer {
    id: ampsTimer
    interval: 1200
    onTriggered: {
      if (root.busy) { restart(); return }
      var vin = root.ampsVin
      root.ampsVin = ""
      root.runCommand(vin, "charge-amps", root.ampsTarget)
    }
  }

  Process {
    id: fetcher
    onRunningChanged: if (!running) root.retry()
    stdout: StdioCollector {
      onStreamFinished: {
        var data = null
        try { data = JSON.parse(text) } catch (e) { data = null }
        if (data && data.ok === true) root.checkNotifications(data)
        Shared.publish(data, Date.now())
      }
    }
  }

  Process {
    id: runner
    stdout: SplitParser { onRead: function(line) { root.handleLine(line) } }
    onRunningChanged: {
      if (running) return
      root.sending = false
      root.busyVin = ""
      // Start the next one after this handler: a Process can't be restarted from inside it.
      if (root.queue.length > 0) { Qt.callLater(root.drain); return }
      // The car is awake now, so this read shows what the command did.
      root.refresh(true)
      settleTimer.left = 2
      settleTimer.interval = 20000
      settleTimer.restart()
    }
  }

  // A car takes up to a minute to act on a command (a new charging current ramps in),
  // so the read right after it can still show the old numbers. Read twice more.
  Timer {
    id: settleTimer
    property int left: 0
    onTriggered: {
      root.refresh()
      left--
      if (left > 0) { interval = 40000; restart() }
    }
  }

  Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.barBattery >= 0
      ? (root.barCharging ? "\u{F0B6C} \u{F140B}" : "\u{F0B6C} ") + Commons.I18n.formatNumber(root.barBattery) + "%"
        + (root.showTimeToFull && root.barMinutesLeft > 0 ? " " + root.shortDuration(root.barMinutesLeft) : "")
      : "\u{F0B6C}"
    active: root.barBattery >= 0 && root.barBattery <= root.lowBattery && !root.barCharging
    tooltipText: root.popupOpen ? "" : (root.barVehicle !== null && root.barBattery >= 0
      ? strings.t("tooltip.vehicle").arg(root.plain(root.barVehicle.display_name)).arg(Commons.I18n.formatNumber(root.barBattery))
        + (root.barMinutesLeft > 0 ? " · " + strings.t("charger.left").arg(root.duration(root.barMinutesLeft)) : "")
      : strings.t("tooltip"))
    onPressed: function(mouseButton) {
      if (mouseButton === Qt.MiddleButton) root.refresh()
      else if (mouseButton === Qt.RightButton) {
        Quickshell.execDetached(["omarchy-launch-tui", root.binary])
        root.close()
      } else {
        root.popupOpen = !root.popupOpen
        if (root.popupOpen) root.refreshIfStale()
        else { root.confirming = ""; root.organizing = false }
      }
    }
  }

  component Label: Text {
    textFormat: Text.PlainText
    color: Commons.Color.popups.text
    font.family: Style.font.family
    font.pixelSize: Style.font.body
  }

  component Tag: Rectangle {
    property string label
    property color tint: Commons.Color.muted
    width: tagText.implicitWidth + Style.space(12)
    height: tagText.implicitHeight + Style.space(2)
    radius: height / 2
    color: Qt.rgba(tint.r, tint.g, tint.b, 0.16)
    border.width: 1
    border.color: Qt.rgba(tint.r, tint.g, tint.b, 0.5)
    Label {
      id: tagText
      anchors.centerIn: parent
      text: parent.label
      color: parent.tint
      font.pixelSize: Style.font.caption
    }
  }

  component Stat: Column {
    property string title
    property string value
    property bool alert: false
    spacing: Style.space(2)
    Label { text: parent.title; opacity: 0.65; font.pixelSize: Style.font.caption }
    Label { text: parent.value; font.bold: true; color: parent.alert ? Commons.Color.warning : Commons.Color.popups.text }
  }

  // An action button that is only its icon until the pointer is on it, when it opens to
  // show its label. Its label is always one of the widget's own strings.
  component HoverButton: Item {
    id: hover
    property string label
    property string iconText
    // Open without the pointer, for a label that must be read ("Sure?").
    property bool forceOpen: false
    // Drawn in the accent color: the thing this button controls is on.
    property bool lit: false
    property color foreground: lit ? Commons.Color.accent : Commons.Color.popups.text
    readonly property bool opened: forceOpen || inner.hot
    signal clicked()
    implicitWidth: inner.implicitWidth
    implicitHeight: inner.implicitHeight
    width: implicitWidth
    height: implicitHeight
    clip: true
    opacity: enabled ? 1 : 0.45
    Behavior on width {
      NumberAnimation {
        duration: Style.duration(hover.opened ? 160 : 110)
        easing.type: Easing.Bezier
        easing.bezierCurve: Style.easeOut
      }
    }
    Button {
      id: inner
      bordered: true
      foreground: hover.foreground
      iconText: hover.iconText
      text: hover.opened ? hover.label : ""
      onClicked: hover.clicked()
    }
  }

  component Action: HoverButton {
    property string vin
    property string command
    property bool needsConfirm: false
    property string actionLabel
    readonly property bool asking: root.confirming === vin + "/" + command
    enabled: !root.busy
    forceOpen: asking
    foreground: asking ? Commons.Color.urgent : lit ? Commons.Color.accent : Commons.Color.popups.text
    label: asking ? strings.t("action.confirm") : actionLabel
    onClicked: needsConfirm ? root.confirmThenRun(vin, command) : root.runCommand(vin, command)
  }

  // One of a few named values, as a row of buttons with the current one marked.
  component Choice: Row {
    id: choice
    property var options: []   // [{ value, label }], the labels the widget's own strings
    property string current
    signal picked(string value)
    spacing: Style.space(4)
    Repeater {
      model: choice.options
      Button {
        required property var modelData
        bordered: true
        enabled: !root.busy
        opacity: enabled ? 1 : 0.45
        selected: modelData.value === choice.current
        foreground: selected ? Commons.Color.accent : Commons.Color.popups.text
        text: modelData.label
        onClicked: if (!selected) choice.picked(modelData.value)
      }
    }
  }

  // A titled line of the comfort panel.
  component ComfortLine: Item {
    property string title
    default property alias content: slot.data
    width: parent ? parent.width : 0
    height: Math.max(lineTitle.implicitHeight, slot.height)
    Label { id: lineTitle; anchors.verticalCenter: parent.verticalCenter; opacity: 0.7; text: parent.title }
    Row { id: slot; anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter; spacing: Style.space(4) }
  }

  // − value +, for a number that is sent once the clicking stops.
  component Stepper: Row {
    id: stepper
    property string label
    property bool pending: false
    property int stepBy: 1
    signal step(int delta)
    spacing: Style.space(4)
    Button {
      bordered: true
      enabled: !root.busy
      opacity: enabled ? 1 : 0.45
      foreground: Commons.Color.popups.text
      iconText: "\u{F0374}"
      onClicked: stepper.step(-stepper.stepBy)
    }
    Label {
      anchors.verticalCenter: parent.verticalCenter
      width: Style.space(76)
      horizontalAlignment: Text.AlignHCenter
      font.bold: stepper.pending
      color: stepper.pending ? Commons.Color.accent : Commons.Color.popups.text
      text: stepper.label
    }
    Button {
      bordered: true
      enabled: !root.busy
      opacity: enabled ? 1 : 0.45
      foreground: Commons.Color.popups.text
      iconText: "\u{F0415}"
      onClicked: stepper.step(stepper.stepBy)
    }
  }

  component IconButton: Button {
    bordered: true
    opacity: enabled ? 1 : 0.35
    foreground: Commons.Color.popups.text
  }

  // One car while organizing: move it up or down, show or hide it.
  component OrganizeRow: Item {
    id: row
    property var vehicle: ({})
    property int position: 0
    readonly property string vin: String(vehicle.vin || "")
    readonly property bool hidden: root.hiddenList.indexOf(vin) >= 0
    height: rowButtons.height

    Column {
      anchors.verticalCenter: parent.verticalCenter
      width: parent.width - rowButtons.width - Style.space(12)
      spacing: Style.space(2)
      opacity: row.hidden ? 0.45 : 1
      Label {
        width: parent.width
        elide: Text.ElideRight
        font.bold: true
        text: root.clip(row.vehicle.display_name, 40)
      }
      Label {
        width: parent.width
        elide: Text.ElideRight
        font.pixelSize: Style.font.caption
        opacity: 0.65
        text: row.hidden ? strings.t("organize.hidden") : "…" + row.vin.slice(-6)
      }
    }

    Row {
      id: rowButtons
      anchors.right: parent.right
      spacing: Style.space(4)
      IconButton {
        iconText: "\u{F0143}"
        tooltipText: strings.t("organize.up")
        enabled: row.position > 0
        onClicked: root.moveVehicle(row.vin, -1)
      }
      IconButton {
        iconText: "\u{F0140}"
        tooltipText: strings.t("organize.down")
        enabled: row.position < root.orderedVehicles.length - 1
        onClicked: root.moveVehicle(row.vin, 1)
      }
      IconButton {
        iconText: row.hidden ? "\u{F0209}" : "\u{F0208}"
        tooltipText: row.hidden ? strings.t("organize.show") : strings.t("organize.hide")
        onClicked: root.setHidden(row.vin, !row.hidden)
      }
    }
  }

  // Battery level as a bar, with a notch at the charge limit.
  component BatteryBar: Item {
    property int level: 0
    property int limit: 0
    property bool charging: false
    height: Style.space(8)
    Rectangle {
      anchors.fill: parent
      radius: height / 2
      color: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.1)
    }
    Rectangle {
      width: Math.max(height, parent.width * parent.level / 100)
      height: parent.height
      radius: height / 2
      visible: parent.level > 0
      color: parent.level <= root.lowBattery && !parent.charging ? Commons.Color.urgent : Commons.Color.accent
      Behavior on width { NumberAnimation { duration: Style.duration(180); easing.type: Easing.OutCubic } }
    }
    Rectangle {
      visible: parent.limit > 0 && parent.limit < 100
      x: parent.width * parent.limit / 100 - width / 2
      y: -Style.space(2)
      width: 2
      height: parent.height + Style.space(4)
      color: Commons.Color.popups.text
      opacity: 0.6
    }
  }

  component VehicleCard: Column {
    id: card
    property var vehicle: ({})
    readonly property string vin: String(vehicle.vin || "")
    readonly property var details: vehicle.details || null
    readonly property bool online: vehicle.state === "online"
    readonly property int battery: root.batteryOf(vehicle)
    readonly property int limit: details && details.charge_limit_soc !== null ? Number(details.charge_limit_soc) || 0 : 0
    readonly property int shownLimit: root.limitVin === vin ? root.limitTarget : limit
    readonly property int amps: details ? Number(details.charging_amps) || 0 : 0
    readonly property int shownAmps: root.ampsVin === vin ? root.ampsTarget : amps
    readonly property bool portKnown: details !== null && (details.charge_port_door_open === true || details.charge_port_door_open === false)
    readonly property bool pluggedIn: details !== null && String(details.charging_state || "") !== ""
      && details.charging_state !== "Disconnected"
    readonly property bool charging: details !== null && (details.charging_state === "Charging" || details.charging_state === "Starting")
    readonly property bool windowsOpen: details !== null && root.windowsOpen(details)
    // An older lazytesla reports none of the comfort state: no panel then.
    readonly property bool comfortKnown: details !== null && root.known(details.climate_keeper_mode)
    readonly property bool comfortOpen: comfortKnown && root.comfortVin === vin
    readonly property var seats: ["front-left", "front-right", "rear-left", "rear-center", "rear-right"].filter(function(seat) {
      return details !== null && root.known(details[root.seatField(seat)])
    })
    readonly property bool wheelOn: details !== null && details.steering_wheel_heater === true
    readonly property bool defrostOn: details !== null && Number(details.defrost_mode) >= 2
    readonly property string keeper: details ? String(details.climate_keeper_mode || "off").toLowerCase() : "off"
    readonly property string overheat: details ? ({ "on": "on", "fanonly": "fan" })[String(details.cabin_overheat_protection || "").toLowerCase()] || "off" : "off"
    readonly property bool comfortOn: wheelOn || defrostOn || keeper !== "off" || seats.some(function(seat) { return seatLevel(seat) > 0 })
    spacing: Style.space(8)

    function seatLevel(seat) {
      if (root.seatVin === vin && seat in root.seatPending) return root.seatPending[seat]
      return details ? Math.max(0, Math.min(3, Number(details[root.seatField(seat)]) || 0)) : 0
    }

    function stepLimit(delta) {
      if (root.busy || limit <= 0) return
      var min = Number(details.charge_limit_soc_min) || 50
      var max = Number(details.charge_limit_soc_max) || 100
      var next = Math.max(min, Math.min(max, shownLimit + delta))
      if (next === limit) { root.limitVin = ""; limitTimer.stop(); return }
      root.limitVin = vin
      root.limitTarget = next
      limitTimer.restart()
    }

    function stepAmps(delta) {
      if (root.busy || amps <= 0) return
      // lazytesla offers 5 A up to what the connection allows.
      var max = Number(details.charging_amps_max) >= 5 ? Number(details.charging_amps_max) : 48
      var next = Math.max(5, Math.min(max, shownAmps + delta))
      if (next === amps) { root.ampsVin = ""; ampsTimer.stop(); return }
      root.ampsVin = vin
      root.ampsTarget = next
      ampsTimer.restart()
    }

    Item {
      width: parent.width
      height: Math.max(nameRow.height, age.implicitHeight)
      Row {
        id: nameRow
        spacing: Style.space(8)
        Label {
          text: root.clip(card.vehicle.display_name, 40)
          font.pixelSize: Style.font.subtitle
          font.bold: true
        }
        Tag {
          anchors.verticalCenter: parent.verticalCenter
          label: card.vehicle.in_service ? strings.t("state.service")
            : card.online ? strings.t("state.online")
            : card.vehicle.state === "asleep" ? strings.t("state.asleep") : strings.t("state.offline")
          tint: card.online && !card.vehicle.in_service ? Commons.Color.accent : Commons.Color.muted
        }
      }
      Label {
        id: age
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        visible: card.details !== null && !card.vehicle.details_fresh && text !== ""
        font.pixelSize: Style.font.caption
        opacity: 0.6
        text: {
          var a = card.details ? root.ago(card.details.fetched_at) : ""
          return a === "" ? "" : strings.t("asOf").arg(a)
        }
      }
    }

    Label {
      visible: card.details === null
      width: parent.width
      wrapMode: Text.Wrap
      opacity: 0.7
      text: strings.t("noDetails")
    }

    Column {
      visible: card.details !== null
      width: parent.width
      spacing: Style.space(6)

      Item {
        width: parent.width
        height: levelText.implicitHeight
        Row {
          spacing: Style.space(8)
          Label {
            id: levelText
            text: card.battery >= 0 ? strings.t("battery").arg(Commons.I18n.formatNumber(card.battery)) : "–"
            font.pixelSize: Style.font.subtitle
            font.bold: true
          }
          Label {
            anchors.baseline: levelText.baseline
            visible: card.details !== null && Number(card.details.battery_range) > 0
            opacity: 0.7
            text: card.details ? strings.t("range.mi").arg(Commons.I18n.formatNumber(Math.round(Number(card.details.battery_range) || 0))) : ""
          }
        }
        Label {
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          opacity: 0.8
          color: card.charging ? Commons.Color.accent : Commons.Color.popups.text
          text: card.details ? root.chargingText(card.details) : ""
        }
      }

      BatteryBar {
        width: parent.width
        level: Math.max(0, card.battery)
        limit: card.shownLimit
        charging: card.charging
      }

      Item {
        width: parent.width
        height: limitRow.height
        Row {
          spacing: Style.space(18)
          anchors.verticalCenter: parent.verticalCenter
          Stat { title: strings.t("inside"); value: card.details ? root.temperature(card.details.inside_temp, card.details.temperature_units) : "" }
          Stat { title: strings.t("outside"); value: card.details ? root.temperature(card.details.outside_temp, card.details.temperature_units) : "" }
          Stat { title: strings.t("climate"); value: card.details && card.details.climate_on ? strings.t("on") : strings.t("off") }
          Stat {
            title: strings.t("doors")
            alert: card.details !== null && card.details.locked === false
            value: card.details && card.details.locked === false ? strings.t("unlocked") : strings.t("locked")
          }
          Stat {
            title: strings.t("windows")
            alert: card.windowsOpen
            value: card.windowsOpen ? strings.t("open") : strings.t("closed")
          }
          Stat {
            visible: card.details !== null && card.details.sentry_mode !== null && card.details.sentry_mode !== undefined
            title: strings.t("sentry")
            value: card.details && card.details.sentry_mode === true ? strings.t("on") : strings.t("off")
          }
        }
        Stepper {
          id: limitRow
          visible: card.limit > 0
          anchors.right: parent.right
          stepBy: 5
          pending: root.limitVin === card.vin
          label: strings.t("limit").arg(Commons.I18n.formatNumber(card.shownLimit))
          onStep: function(delta) { card.stepLimit(delta) }
        }
      }

      // Charging current, and what the charger is delivering. Only while plugged in.
      Item {
        visible: card.pluggedIn && card.amps > 0
        width: parent.width
        height: ampsRow.height
        Label {
          anchors.left: parent.left
          anchors.right: ampsRow.left
          anchors.rightMargin: Style.space(8)
          anchors.verticalCenter: parent.verticalCenter
          elide: Text.ElideRight
          opacity: 0.8
          text: card.details && card.charging ? root.chargerText(card.details) : ""
        }
        Stepper {
          id: ampsRow
          anchors.right: parent.right
          pending: root.ampsVin === card.vin
          label: strings.t("amps").arg(Commons.I18n.formatNumber(card.shownAmps))
          onStep: function(delta) { card.stepAmps(delta) }
        }
      }

      // Things to read, not to change: what is open, tires, odometer, a waiting update.
      Flow {
        id: facts
        readonly property var open: card.details ? root.openClosures(card.details) : []
        readonly property string tires: card.details ? root.tiresText(card.details) : ""
        readonly property real odometer: card.details && root.known(card.details.odometer) ? Number(card.details.odometer) || 0 : 0
        readonly property string update: card.details ? root.updateText(card.details) : ""
        visible: open.length > 0 || tires !== "" || odometer > 0 || update !== ""
        width: parent.width
        spacing: Style.space(4)
        Label {
          visible: facts.open.length > 0
          width: Math.min(implicitWidth, facts.width)
          elide: Text.ElideRight
          rightPadding: Style.space(10)
          font.pixelSize: Style.font.caption
          color: Commons.Color.warning
          text: strings.t("closure.open").arg(facts.open.map(function(key) { return strings.t("closure." + key) }).join(", "))
        }
        Label {
          visible: facts.tires !== ""
          rightPadding: Style.space(10)
          font.pixelSize: Style.font.caption
          readonly property bool low: card.details !== null && card.details.tire_pressure_warning === true
          color: low ? Commons.Color.warning : Commons.Color.popups.text
          opacity: low ? 1 : 0.7
          text: low ? strings.t("tires.low").arg(facts.tires) : facts.tires
        }
        Label {
          visible: facts.odometer > 0
          rightPadding: Style.space(10)
          font.pixelSize: Style.font.caption
          opacity: 0.7
          text: strings.t("odometer.mi").arg(Math.round(facts.odometer).toLocaleString(Qt.locale(Commons.I18n.formatLocale), "f", 0))
        }
        Label {
          visible: facts.update !== ""
          width: Math.min(implicitWidth, facts.width)
          elide: Text.ElideRight
          font.pixelSize: Style.font.caption
          color: Commons.Color.accent
          text: facts.update
        }
      }
    }

    Flow {
      width: parent.width
      spacing: Style.space(6)

      HoverButton {
        visible: !card.online
        enabled: !root.busy
        label: strings.t("action.wake")
        iconText: "\u{F0904}"
        onClicked: root.send(card.vin, ["wake", card.vin], strings.t("waking"))
      }
      Action {
        vin: card.vin
        readonly property bool unlock: card.details !== null && card.details.locked !== false
        command: unlock ? "unlock" : "lock"
        needsConfirm: unlock
        actionLabel: unlock ? strings.t("action.unlock") : strings.t("action.lock")
        iconText: unlock ? "\u{F0FC6}" : "\u{F033E}"
      }
      Action {
        vin: card.vin
        readonly property bool on: card.details !== null && card.details.climate_on === true
        command: on ? "climate-off" : "climate-on"
        lit: on
        actionLabel: on ? strings.t("action.climateOff") : strings.t("action.climateOn")
        iconText: on ? "\u{F081D}" : "\u{F0210}"
      }
      Action {
        visible: card.pluggedIn
        vin: card.vin
        command: card.charging ? "charge-stop" : "charge-start"
        lit: card.charging
        actionLabel: card.charging ? strings.t("action.chargeStop") : strings.t("action.chargeStart")
        iconText: "\u{F05F1}"
      }
      HoverButton {
        visible: card.comfortKnown
        lit: card.comfortOn
        forceOpen: card.comfortOpen
        label: strings.t("comfort")
        iconText: "\u{F0FA6}"
        onClicked: root.comfortVin = card.comfortOpen ? "" : card.vin
      }
      // With a cable in, "open" unlocks the connector, which also ends a charge.
      Action {
        visible: card.portKnown
        vin: card.vin
        readonly property bool close: !card.pluggedIn && card.details !== null && card.details.charge_port_door_open === true
        command: close ? "charge-port-close" : "charge-port-open"
        needsConfirm: card.charging
        actionLabel: card.pluggedIn ? strings.t("action.unlockCable") : close ? strings.t("action.portClose") : strings.t("action.portOpen")
        iconText: "\u{F151C}"
      }
      Action {
        vin: card.vin
        readonly property bool on: card.details !== null && card.details.sentry_mode === true
        command: on ? "sentry-off" : "sentry-on"
        lit: on
        actionLabel: on ? strings.t("action.sentryOff") : strings.t("action.sentryOn")
        iconText: "\u{F0F83}"
      }
      Action {
        vin: card.vin
        command: card.windowsOpen ? "close-windows" : "vent-windows"
        needsConfirm: !card.windowsOpen
        actionLabel: card.windowsOpen ? strings.t("action.closeWindows") : strings.t("action.vent")
        iconText: card.windowsOpen ? "\u{F11DB}" : "\u{F11DC}"
      }
    }

    Column {
      visible: card.comfortOpen
      width: parent.width
      spacing: Style.space(6)

      ComfortLine {
        visible: card.seats.length > 0
        title: strings.t("comfort.seats")
        Repeater {
          model: card.seats
          Button {
            required property string modelData
            readonly property int level: card.seatLevel(modelData)
            readonly property bool pending: root.seatVin === card.vin && modelData in root.seatPending
            bordered: true
            selected: level > 0
            foreground: level > 0 || pending ? Commons.Color.accent : Commons.Color.popups.text
            tooltipText: strings.t("seat." + modelData)
            text: strings.t("seat.short." + modelData) + " " + "●".repeat(level) + "○".repeat(3 - level)
            onClicked: root.stepSeat(card.vin, modelData, level)
          }
        }
      }
      ComfortLine {
        title: strings.t("comfort.heat")
        Action {
          visible: card.details !== null && root.known(card.details.steering_wheel_heater)
          vin: card.vin
          command: card.wheelOn ? "wheel-heat-off" : "wheel-heat-on"
          lit: card.wheelOn
          forceOpen: true
          actionLabel: strings.t("comfort.wheel")
          iconText: "\u{F04D4}"
        }
        Action {
          vin: card.vin
          command: card.defrostOn ? "defrost-off" : "defrost-on"
          lit: card.defrostOn
          forceOpen: true
          actionLabel: strings.t("comfort.defrost")
          iconText: "\u{F0D61}"
        }
      }
      ComfortLine {
        title: strings.t("comfort.keeper")
        Choice {
          current: card.keeper
          options: [
            { value: "off", label: strings.t("off") },
            { value: "keep", label: strings.t("keeper.keep") },
            { value: "dog", label: strings.t("keeper.dog") },
            { value: "camp", label: strings.t("keeper.camp") }
          ]
          onPicked: function(value) { root.runCommand(card.vin, "climate-keeper", value) }
        }
      }
      ComfortLine {
        title: strings.t("comfort.overheat")
        Choice {
          current: card.overheat
          options: [
            { value: "off", label: strings.t("off") },
            { value: "on", label: strings.t("on") }
          ].concat(card.details !== null && (card.details.supports_fan_only_cabin_overheat_protection === true || card.overheat === "fan")
            ? [{ value: "fan", label: strings.t("overheat.fan") }] : [])
          onPicked: function(value) { root.runCommand(card.vin, "overheat-protection", value) }
        }
      }
      Label {
        visible: card.details !== null && card.details.climate_on !== true
        width: parent.width
        wrapMode: Text.Wrap
        font.pixelSize: Style.font.caption
        opacity: 0.6
        text: strings.t("comfort.needsClimate")
      }
    }

    Label {
      visible: root.messageVin === card.vin && root.message !== ""
      width: parent.width
      wrapMode: Text.Wrap
      maximumLineCount: 3
      elide: Text.ElideRight
      font.pixelSize: Style.font.caption
      color: root.messageIsError ? Commons.Color.urgent : Commons.Color.popups.text
      opacity: root.messageIsError ? 1 : 0.8
      text: root.message
    }
  }

  PopupCard {
    id: popup
    anchorItem: root
    bar: root.bar
    owner: root
    open: root.popupOpen
    contentWidth: popup.fittedContentWidth(Style.space(580))
    contentHeight: popup.fittedContentHeight(column.implicitHeight)

    Column {
      id: column
      width: parent.width
      spacing: Style.space(12)

      Item {
        width: parent.width
        height: Math.max(heading.implicitHeight, organizeButton.height)
        Label {
          id: heading
          anchors.verticalCenter: parent.verticalCenter
          text: root.organizing ? strings.t("organize.title") : strings.t("title")
          font.pixelSize: Style.font.subtitle
          font.bold: true
        }
        Label {
          anchors.right: organizeButton.visible ? organizeButton.left : parent.right
          anchors.rightMargin: organizeButton.visible ? Style.space(10) : 0
          anchors.verticalCenter: parent.verticalCenter
          visible: root.ready && !root.organizing
          font.pixelSize: Style.font.caption
          opacity: 0.6
          text: {
            if (!root.ready) return ""
            var a = root.ago(root.snapshot.fetched_at)
            return a === "" ? strings.t("updated.now") : strings.t("updated").arg(a)
          }
        }
        IconButton {
          id: organizeButton
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          visible: root.knownVehicles.length > 0
          iconText: root.organizing ? "\u{F012C}" : "\u{F062E}"
          text: root.organizing ? strings.t("organize.done") : ""
          tooltipText: root.organizing ? "" : strings.t("organize.tooltip")
          onClicked: { root.organizing = !root.organizing; root.confirming = "" }
        }
      }

      Label {
        visible: !root.ready || root.errorKey !== ""
        width: parent.width
        wrapMode: Text.Wrap
        opacity: 0.8
        text: root.errorKey !== "" ? strings.t("error." + root.errorKey) : strings.t("loading")
      }

      Label {
        visible: root.organizing
        width: parent.width
        wrapMode: Text.Wrap
        font.pixelSize: Style.font.caption
        opacity: 0.65
        text: strings.t("organize.hint")
      }

      Repeater {
        model: root.organizing ? root.orderedVehicles : []
        OrganizeRow { width: column.width; vehicle: modelData; position: index }
      }

      Repeater {
        model: root.organizing ? [] : root.vehicles
        Column {
          width: column.width
          spacing: Style.space(12)
          Rectangle {
            visible: index > 0
            width: parent.width
            height: 1
            color: Qt.rgba(Commons.Color.popups.text.r, Commons.Color.popups.text.g, Commons.Color.popups.text.b, 0.1)
          }
          VehicleCard { width: parent.width; vehicle: modelData }
        }
      }

      Label {
        readonly property int count: root.knownVehicles.length - root.vehicles.length
        visible: !root.organizing && count > 0
        width: parent.width
        wrapMode: Text.Wrap
        font.pixelSize: Style.font.caption
        opacity: 0.6
        text: root.vehicles.length === 0 ? strings.t("organize.allHidden")
          : strings.tn("organize.count", count).arg(Commons.I18n.formatNumber(count))
      }
    }
  }
}
