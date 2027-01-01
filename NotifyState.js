.pragma library

// What every instance of the widget knows about notifications. The bar builds one widget
// per monitor, and each polls on its own; with this shared, a change is news only once,
// and a stop asked for on one screen is known on the others.

// What the last read, by any instance, said about each car, by VIN.
var seen = {}
// When a widget was last told to stop a car's charging, by VIN.
var userStopped = {}

function setSeen(next) { seen = next }
function markStopped(vin, when) { userStopped[vin] = when }
function clearStopped(vin) { delete userStopped[vin] }
