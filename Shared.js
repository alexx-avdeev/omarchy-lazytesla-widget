.pragma library

// What every instance of the widget shares. The bar builds one widget per monitor. With
// this, they make one status read between them instead of one each (Tesla bills reads),
// a change is news only once, and a stop asked for on one screen is known on the others.

// When a widget began the status read now in flight, or 0.
var readStarted = 0
// When the last read finished, and what it returned (null when it failed to parse).
var lastRead = 0
var lastData = null
// When a widget last took the periodic read on itself.
var lastAutoRead = 0
// Each widget's function for taking in a finished read.
var listeners = []

function subscribe(listener) { listeners.push(listener) }
function unsubscribe(listener) { listeners = listeners.filter(function(l) { return l !== listener }) }

// A read that never reports back (its widget went away with its monitor) stops counting.
function reading(now) { return readStarted > 0 && now - readStarted < 60000 }
// When the recent reads began. No more than ten start in any minute, whatever asks.
var recentReads = []
function beginRead(now) {
  recentReads = recentReads.filter(function(t) { return now - t < 60000 })
  if (recentReads.length >= 10) return false
  recentReads.push(now)
  readStarted = now
  return true
}

// Hands a finished read to every widget. One that can no longer take it is dropped.
function publish(data, now) {
  readStarted = 0
  lastRead = now
  lastData = data
  listeners = listeners.filter(function(listener) {
    try { listener(data, now); return true } catch (e) { return false }
  })
}

// True for the one widget that should make the periodic read that is now due.
function claimAutoRead(now, periodMs) {
  if (now - lastAutoRead < periodMs - 2000) return false
  lastAutoRead = now
  return true
}

// What the last read, by any instance, said about each car, by VIN.
var seen = {}
// When a widget was last told to stop a car's charging, by VIN.
var userStopped = {}

function setSeen(next) { seen = next }
function markStopped(vin, when) { userStopped[vin] = when }
function clearStopped(vin) { delete userStopped[vin] }
