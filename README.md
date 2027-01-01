# LazyTesla for the Omarchy bar

Your Tesla's battery in the [Omarchy](https://omarchy.org) bar, and lock, climate,
charging and windows one click away, in your theme's colors. It is a front end for
[lazytesla](https://github.com/alexx-avdeev/lazytesla): the widget holds no keys and
talks to no server itself, it runs the `lazytesla` command.

![The car icon and battery percent in the Omarchy bar, with the card for two cars open below it (sample data)](docs/screenshot.png)

## Before you install

The widget needs a working lazytesla:

1. Install it so the `lazytesla` command exists (`~/.cargo/bin` is searched):

   ```bash
   cargo install --git https://github.com/alexx-avdeev/lazytesla
   ```

2. Put your `TESLA_*` settings in `~/.config/lazytesla/config.env`, so lazytesla works
   from any directory. See the lazytesla README for the variables.
3. Run `lazytesla` once in a terminal and sign in.

`lazytesla status` should now print JSON with your cars.

## Install

```bash
omarchy plugin add https://github.com/alexx-avdeev/omarchy-lazytesla-widget.git --enable
```

If the icon doesn't appear, run `omarchy-restart-shell`.

## How to use it

| Action | What it does |
|---|---|
| Left click the car | Opens the card with every car. Click anywhere else to close it |
| Middle click | Refreshes now |
| Right click | Opens the lazytesla terminal UI |

The bar shows one car's battery percent, with a bolt and the time left while it charges,
and turns to your theme's urgent color when the battery is low and the car isn't charging.

Each car on the card has its battery, range and charge limit, what the charger is
doing, temperatures, and whether it is locked and closed. A line of small print adds
any door or trunk left open, tire pressures (in the unit the car uses, with a warning
when the car flags one as low), the odometer, and a software update that is waiting.
The buttons under it:

- **Lock / Unlock**, **Climate on / off**, **Sentry on / off**, **Vent / Close windows**
- **Start / Stop charging**, when the car is plugged in
- **− / +** step the charge limit by 5%; it is sent when you stop clicking
- A second **− / +** steps the charging current by 1 A while the car is plugged in, next
  to what the charger is delivering (power, current, time to full)
- **Open / Close charge port**; with a cable plugged in it becomes **Unlock cable**
- **Comfort** opens a panel for that car:
  - **Seat heat**, one button per heated seat. A click steps it the way the Tesla app
    does: off, high, medium, low, off. It is sent when you stop clicking.
  - **Steering wheel** heat and **Max defrost**
  - **Keep climate on**: Off, Keep, Dog or Camp
  - **Overheat protection**: Off, On, and Fan only where the car supports it
- **Wake**, when the car is asleep

After a command the widget reads the car right away, then again 20 seconds and a minute
later, because a car takes a while to act (a new charging current ramps in).

Unlock and Vent open the car, so they ask "Sure?" and need a second click. So does
Unlock cable while the car is charging, because it ends the charge.

## Notifications

The widget compares each read of a car with the one before and sends a desktop
notification when:

- charging finishes
- charging stops before the limit (not when you stopped it from the widget)
- the car flags a tire as low
- a software update is ready to install
- the car has stayed unlocked, or with a door, trunk or window open, for ten minutes
  with nobody in it

A notification stays on screen until you dismiss it, so one that arrives while the screen
is locked is still there when you come back.

The first read after the bar starts only sets the baseline. A sleeping car is read from
what it last told Tesla, so news about it arrives when the car next reports, and no
sooner than the refresh interval. Hidden cars send nothing.

## Reorder and hide cars

The button at the top right of the card opens **Organize cars**. There, the arrows move
a car up or down and the eye hides or shows it. Changes are saved as you make them.

- The first car that isn't hidden is the one in the bar, unless the `vehicle` setting
  names another.
- A hidden car is left out of the card and the bar. Nothing is sent to it.
- The card says how many cars are hidden, so one can't go missing.

## Sleeping cars and cost

Checking on a Tesla can wake it and drain its battery, and Tesla bills Fleet API use.
So the widget is careful:

- The status check never wakes a car. A car that is online is read directly. A sleeping
  car shows what it last reported to Tesla, marked "As of 40m ago" with the time it
  reported it.
- It checks every 15 minutes, when you open the card if the last check is more than a
  minute old, on a middle click, and after one of the buttons.
- With several monitors the bar runs one copy of the widget on each. They share one
  check between them, so a second screen does not double what Tesla bills.
- Whatever asks, no more than ten checks start in any minute.
- A car is woken only when you press **Wake** or one of the buttons that sends it a
  command.

## Settings

```bash
omarchy bar set alexx-avdeev.lazytesla refreshIntervalSec 1800   # 300 to 3600
omarchy bar set alexx-avdeev.lazytesla vehicle "Model Y"         # name or VIN for the bar
omarchy bar set alexx-avdeev.lazytesla lowBatteryPercent 20
omarchy bar set alexx-avdeev.lazytesla showTimeToFull false      # hide the time left in the bar
omarchy bar set alexx-avdeev.lazytesla notifications false       # no notifications at all
omarchy bar set alexx-avdeev.lazytesla notifyLeftOpen false      # keep the rest, drop "left open"
omarchy bar set alexx-avdeev.lazytesla lazyteslaPath /path/to/lazytesla
omarchy bar set alexx-avdeev.lazytesla vehicleOrder "VIN1,VIN2"   # what Organize cars saves
omarchy bar set alexx-avdeev.lazytesla hiddenVehicles "VIN2"
```

## Update and remove

```bash
omarchy plugin update alexx-avdeev.lazytesla
omarchy plugin remove alexx-avdeev.lazytesla
```

## Development

`BarWidget.qml`, `manifest.json` and `i18n/` (English and Russian) are the whole widget.
To work on it, link the repo in as the installed plugin:

```bash
ln -s "$PWD" ~/.config/omarchy/plugins/alexx-avdeev.lazytesla
```

The shell does not notice edits made through the link: run `omarchy-restart-shell`
after each change.

## License

MIT, see [LICENSE](LICENSE).
