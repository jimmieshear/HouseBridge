# HouseBridge

<img src="Resources/AppIcon-source.png" alt="HouseBridge icon" width="128" align="right">

A native macOS menu bar app and CLI that turns Lutron Caseta Pico remotes and switches and UniFi Protect cameras and sensors into triggers for Philips Hue lights, scenes, and rooms. It can also publish the Protect motion, contact, leak and doorbell sensors to Apple Home as a HomeKit bridge, so it can replace Homebridge for that. It has no VM and no third-party packages. All behavior lives in one YAML file.

```yaml
rules:
  - name: Front porch on when a person is seen
    when: { unifi: Front Camera, event: person, state: start }
    between: ["18:00", "06:00"]
    then:
      - action: light
        room: Front Porch
        on: true
```

See [`config.yaml`](config.yaml) for a full example.

## Requirements

- macOS 15+
- Swift 6 toolchain (to build from source)
- A Lutron Caseta Smart Bridge, a Hue bridge, and/or a UniFi Protect console on your local network

## Install

```sh
swift build --disable-sandbox     # builds housebridgectl + the menu bar app
./scripts/bundle.sh               # builds a universal HouseBridge.app (+ .zip)
```

Run `swift test --disable-sandbox` for the unit tests.

## Setup

1. `housebridgectl init` creates `~/.config/housebridge/config.yaml`. Edit the device IPs.
2. **Hue:** `housebridgectl pair-hue`, then press the bridge's link button.
3. **Lutron:** `housebridgectl pair-lutron <bridge-ip>`, then press the small button on the back of the bridge. It writes `ca.pem`, `cert.pem` and `key.pem` to `~/.config/housebridge/lutron` (`--out <dir>` to change; one folder per bridge). Point `lutron.certs_dir` at that folder, or name the files with `ca:`, `cert:`, and `key:`. Existing PEM files (e.g. from Home Assistant) work too.
4. **UniFi:** create a *local* user, set `unifi.username`, then run `housebridgectl set-unifi-password`. The password is stored in the macOS Keychain.
5. **HomeKit (optional):** add a `homekit:` section (see `config.yaml`), run `housebridgectl homekit` for the setup code, start HouseBridge, then in Home.app choose Add Accessory → More options and enter the code (the menu bar app also shows a QR code). Cameras and sensors appear as accessories of one bridge.
6. `housebridgectl list lutron|hue|unifi` shows the exact device names to use in rules.
7. `housebridgectl validate`, then `housebridgectl run --dry-run`, then `housebridgectl run`. The menu bar app reloads the config live.

## Rules

Each rule has a `when:` trigger and a list of `then:` actions.

| | Options |
|---|---|
| **Triggers** | `at` (a 24-hour time, `sunrise` or `sunset`; see below), `pico` (button + gesture: `tap`, `double_tap`, `hold`, …), `switch` (on/off), `unifi` (`motion`, `person`, `vehicle`, `package`, … with `start`/`clear`) |
| **Actions** | `light`, `toggle`, `scene`, `cycle_scenes`, `dim`, `wait`, `log` |
| **Light timer** | `off_after_seconds` on a `light` action (with `on: true`) turns the same lights off that long after the last such action; new activity restarts it and any later command for those lights cancels it |
| **Per rule** | `between`, `cooldown_seconds`, `enabled`, `homekit_switch` |
| **Home.app button** | `buttons:` publishes a button to Home.app (needs `homekit:`) that runs a list of actions when pressed and springs back a second later, e.g. one tap to put every light at the default white: `buttons: [{ name: Default Lights, then: [{ action: scene, name: SanJose-Default, room: Bedroom, brightness: 100 }, { action: light, room: Stairs, on: true, brightness: 100 }] }]`. The `then:` list takes the same actions as a rule. Pressing it works like the window's *Run now*: it ignores presence holds and time windows, and Siri and Home automations can press it too |
| **Home.app switch** | `homekit_switch: Name` on a rule that has a `light` action with `off_after_seconds` publishes a switch to Home.app (needs `homekit:`). It turns on when the rule fires and off when the auto-off timer ends. Turning it on in Home.app runs the rule's actions (ignoring its time window and presence holds), so the same timeout applies; turning it off cancels the timer and switches the lights off. Several rules can share one name |
| **Kasa plug in Home.app** | `homekit: true` on a plug under `kasa: plugs:` (needs `homekit:`) publishes it to Home.app as an Outlet on the HouseBridge bridge, for plugs that have no HomeKit of their own. Home.app on/off goes to the plug over the LAN; changes from rules, the Kasa app or the plug's button show up in Home.app within a minute |
| **Default light temperature** | `light_defaults: { kelvin: 3000 }` keeps every Hue light that is on at that white temperature, checked every `check_seconds` (30) with a `tolerance_kelvin` (100). `overrides:` take `light:`, `zone:` or `room:` plus `kelvin:` or `ignore: true`, and optionally `reset_color: true` (a light that is showing a color is normally left alone; with this it is put back to the white too, which fights colors you choose on purpose); the most specific wins. Lights showing a color, or in a room/zone with a Hue scene recalled, are left alone. `housebridgectl list hue` shows the temperature each scene sets, so you can copy the one you like (for example Bright). If lights keep being changed back at certain times, `housebridgectl check-hue [name]` shows what the bridge itself has set up: each scene's temperature against your `kelvin` (ok / DIFFERENT), the smart scenes (Natural light and other time-based ones) with their time slots, and the routines made in the Hue app. Rooms with a recalled scene or an active smart scene are left alone |

### Time of day and sunrise/sunset

```yaml
location: { latitude: 37.7749, longitude: -122.4194 }   # west of Greenwich is negative; only needed for sun times

rules:
  - name: Porch on before sunset
    when: { at: sunset, offset_minutes: -30 }
    then: [{ action: light, room: Front Porch, on: true, brightness: 80 }]

  - name: Porch off late
    when: { at: "23:30", days: [fri, sat] }
    then: [{ action: light, room: Front Porch, on: false }]

  - name: Garage light off at dawn
    when: { at: sunrise }
    then: [{ action: lutron, switch: Garage Wall Lights, on: false }]
```

`at` is `"HH:MM"` on a 24-hour clock in the Mac's time zone, or `sunrise` / `sunset`; `offset_minutes` (negative = before) shifts the sun times, and `days` limits it (`mon`…`sun`, `weekdays`, `weekends`). Quote clock times. `between` and `cooldown_seconds` work as usual. Sun times are calculated locally from `location:` (accurate to about a minute). If the Mac is asleep through a scheduled time it is skipped when more than 5 minutes late, so waking at midnight does not run the sunset rule. `housebridgectl schedule` shows today's sunrise/sunset and each rule's next run.

### Pausing automation while someone is home

```yaml
presence:
  - name: Someone is home
    hold_hours: 24                 # or hold_minutes; default 24 hours
    when:                          # any of these starts (or renews) the hold
      - { unifi: Front Door Motion, event: motion, state: start }
      - { unifi: UP Sense GarageDoor, event: contact, state: open }
    pauses:                        # devices, named as in your rules
      - lutron: Garage Wall Lights
      - light: Hue outdoor wall 1  # also room: / zone:
```

While a hold is active, rules triggered by a sensor, the clock or a Lutron switch that act on a listed device are skipped (logged as "paused by …"), so people can use those lights by hand. Pico button presses are never paused, and a rule with `ignore_presence: true` keeps running during a hold. Every new trigger restarts the clock, so the hold ends only after a full `hold_hours` with no trigger; automation then resumes on its own. A pending `off_after_seconds` on a paused Lutron switch is cancelled when the hold starts. The end time is saved in `holds.json`, so reloads and restarts don't cut a hold short. `housebridgectl presence` shows what is paused and until when. **When a hold ends**, each paused device is put where the schedule would have it right now: for every listed device, the most recent time-of-day (`at:`) rule that targets it, respecting `days` and `between`, is run once. For example, if the hold ends at 9pm and the rules are sunset → on, 23:00 → off, sunrise → off, the light turns on; at 2am it turns off. Add `on_resume: true` to any other rule (say, one that turns a Lutron switch back on whenever it is switched off) to run it too at that moment. Sensor-triggered rules are not replayed; they act on the next event. If HouseBridge was not running when a hold ended, this happens at the next start.

### Looking lived in while nobody is home

```yaml
simulate:
  - name: Kids' rooms look lived in
    between: [sunset, "23:30"]      # the evening window; may wrap midnight, e.g. ["21:00", "01:00"]
    nights: { weekday: 30, weekend: 80 }   # % of nights that are active; weekend defaults to Fri, Sat, Sun evenings
    sessions: [1, 3]                # lights-on stretches on an active night (a number or [min, max])
    minutes: [20, 90]               # how long each stays on
    lights:                         # one is picked per session; light:/room:/zone: plus brightness, color…
      - { room: Bedroom 1, brightness: 45 }
      - { room: Bedroom 2, brightness: 45 }
```

Each evening, HouseBridge decides whether it is an active night (using the percentages), then picks that many random start times inside the window, a random room for each, and turns it on for a random length (the light's `off_after_seconds`). Plans are repeatable per night (seeded from the name and date), so restarting or reloading the config doesn't reroll tonight, and a session already under way is picked up for its remaining time. Add `also:` to a light entry (one entry or a list) for lights that come on and off with it, e.g. `- { room: Bedroom 1, brightness: 45, also: { room: Hallway 1, brightness: 25 } }`; a presence hold on the main light pauses the whole session. `weekend_days: [fri, sat, sun]` changes which evenings count as weekend; `enabled: false` turns it off. `nights` defaults to 40% / 70%, `sessions` to 1–3, `minutes` to 15–90.

It follows the presence rules: list the same rooms under a `presence:` hold's `pauses:` and sessions are skipped while the hold is active (and lights already on from a session go off when someone arrives, as for any `off_after_seconds`). With `hold_hours: 24` it starts again a day after the last sign of someone home. `housebridgectl schedule` prints the planned sessions for the next 7 days.

### Holiday colors

```yaml
holidays:
  - name: Independence Day
    from: "07-03"            # month-day; `to:` defaults to `from`, and a range may wrap the year (12-28 to 01-02)
    to: "07-04"
    colors: ["#FF0000", "#FFFFFF", "#0000FF"]
    # brightness: 80                      # default 80
    # between: [sunset-30, "23:00"]       # default; needs `location:`
    # normal_color_temp_kelvin: 2700      # white the lights are reset to at the end (default 2700)
```

On each evening of the range, at the start of `between`, every Hue light that supports color (the bridge reports this; white-only lights are left alone) is switched on in the next palette color, going through the lights in name order so a light keeps its color from night to night. At the end of the window the same lights are switched off and reset to `normal_color_temp_kelvin`, so they are not still green the next time someone turns them on. It is skipped while any `presence:` hold is active, and starts later in the evening if the hold ends before the window does. If someone is home at the end, the lights are only reset to white, not switched off. A missed end (Mac asleep or restarted) is carried out for up to an hour afterwards. `housebridgectl schedule` shows the next evening for each holiday.

### Alarm

```yaml
alarms:
  - name: Intruder alert
    when:                                   # a camera and a smart detection: person, vehicle, animal, ...
      - { unifi: Front Camera, event: person }
    keep_seconds: 30                        # ends this long after the last detection ends (default 30)
    # max_minutes: 10                       # ...or this long after the last notification if a detection never reports its end
    lights:
      except_rooms: [Guest Bedroom 2, Master Bedroom]
      lutron: [Garage Wall Lights]          # Lutron switches to turn on as well (optional)
      # brightness: 100
    accent:                                 # these lights change color for the duration (default red)
      lights: [Hue outdoor wall 1]
      color: "#FF0000"
    sound: { music: Dog Barking, speakers: [Kitchen, Living Room], volume: 80 }   # a song from your Music library, optional
```

"Person" is UniFi Protect's own on-camera smart detection (AI classification on the camera, so it needs a camera that supports smart detections); `housebridgectl events` shows what each camera reports. The first `person` start begins the alarm; every further start (any listed camera) or end restarts the countdown, and while a detection is still in view (started, not yet ended) the alarm stays on. It does not start while any `presence:` hold is active, but a hold that begins during an alarm does not cancel it. On start, every Hue light in a room that is **off** is switched on (rooms in `except_rooms` are never touched) and the accent lights take the color; the `lutron:` switches go on too (which also cancels any pending auto-off on them). At the end the lights the alarm switched on go off again, Hue lights that were already on are left alone, the `lutron:` switches are always switched off (their own motion rules would do the same a few minutes later), and the accent lights go back to white (and off if they were off). Stopping or reloading HouseBridge ends a running alarm. In `--dry-run` nothing runs a Shortcut.

**Sound on the HomePods, from your Music library.** `sound: { music: <song>, speakers: [<HomePod>, …], volume: <0-100> }` makes HouseBridge play that song itself, looping, on those speakers when the alarm starts, and stop it when the alarm ends. No Shortcut is involved. The song must be in your Music library (in Apple Music, click the **+** next to it once). `speakers: all` plays on every speaker Music can see (HomePods, Apple TVs, this Mac's own speakers), or give a list of names; `housebridgectl sound speakers` lists them (leave `speakers:` out to play wherever Music is currently playing), and `volume: 100` sets Music and each speaker to full volume, and `housebridgectl sound start` / `sound stop` try it without waiting for an alarm. The first time, macOS asks whether HouseBridge may control Music: allow it (System Settings > Privacy & Security > Automation). The Mac must be signed in and Music must be able to launch.

**Sound through Shortcuts instead.** HouseBridge can also run two Shortcuts with `shortcuts run` (`sound: { start: …, stop: … }`, use one style or the other). In the Shortcuts app create *Dog Barking*: **Set Playback Destination** → your HomePods, then **Repeat** (say 200 times) → **Play Sound** (a barking audio file, set to wait until finished). Create *Stop Dog Barking* with **Stop Playing** (and, if needed, the same Set Playback Destination first). Try them with `shortcuts run "Dog Barking"` in Terminal. Shortcuts run as the logged-in user, so the Mac must be signed in. Omit `sound:` for lights only.

Run `housebridgectl devices` for a catalog of what each device reports, what it can do, and example rules to paste in.

## HomeKit sensors (smoke, CO, temperature, humidity)

HouseBridge can react to HomeKit accessories that exist only in Home.app, such as an Owl smoke detector, and show their temperature and humidity in the window. HomeKit is only available to apps built from the iOS SDK, so a small hidden helper, **HouseBridgeHomeKit**, reads the accessories and passes each reading to HouseBridge over a local socket (`~/.config/housebridge/sensors.sock`, readable by you only). It never writes to an accessory. The helper lives inside `HouseBridge.app` (`Contents/Helpers/`): HouseBridge starts it when `home_sensors:` is configured, restarts it if it dies, and it quits by itself once HouseBridge has been gone for a minute and a half. There is nothing to launch or add to Login Items besides HouseBridge itself.

```yaml
home_sensors:
  devices: [Owl upstairs Master]     # HomeKit accessories, names as in Home.app; "*" for every sensor the helper finds
  unifi: [USL Environmental]         # UniFi Protect sensors, read straight from the console (no helper, no Homebridge)

rules:
  - name: Smoke, lights on
    when: { homekit: Owl upstairs Master, event: smoke, state: detected }   # event: smoke | co; state: detected | clear
    then:
      - { action: light, room: Hallway, on: true, brightness: 100 }
```

- **UniFi environmental sensors** (`unifi:`) need none of this: HouseBridge reads their temperature and humidity (and light, if the sensor has it) from the Protect console it is already connected to, on every live update and again every 5 minutes. With a `homekit:` section the same readings are also published to Home.app as Temperature and Humidity sensors on the sensor's accessory, so Homebridge's copy is no longer needed. Use `devices:` only for accessories that exist solely in Home.app (like the Owl); only they need the helper.
- **Build:** `./scripts/bundle.sh` builds the helper with `scripts/build-homekit-helper.sh` and embeds it (needs Xcode signed in to your developer team, the HomeKit capability on the App ID, and every Mac that will run it registered in the developer portal; without that the app is built without sensor support). The first time, macOS asks to let *HouseBridge* access Home data: allow it. If it does not connect, `~/.config/housebridge/logs/homekit-helper.log` has its own messages and `~/Library/Logs/DiagnosticReports` any crash report (a `TCC` crash means the Home permission or the usage description is missing). From a build folder instead of the app, set `HOUSEBRIDGE_HOMEKIT_HELPER` to the path of `HouseBridgeHomeKit.app`.
- **The window** shows the temperature and humidity of each sensor in large type under the HouseBridge icon (red above 80°F, blue below 68°F, green between; greyed when old or disconnected), and a *Sensors* row per accessory: temperature (°F), humidity, air quality if the accessory has it, and Smoke / CO state, greyed out when the reading is old or the helper is not connected (the *Home sensors* connection turns red: **no alarms are being watched while it is red**).
- **Smoke and CO rules are never paused** by a presence hold. An alarm that is already on when HouseBridge starts is reported at once; unreachable sensors keep their last alarm state.
- **Do not make HouseBridge your only smoke response.** The detector's own siren and Apple's critical alerts must work without it; this is for lights and similar extras. HouseBridge or the helper being down means no events.
- The development profile for the helper expires after a year; rebuild it then.

## HomeKit bridge

`homekit:` makes HouseBridge a HomeKit bridge for UniFi Protect, driven by the same connection the rules use:

| Protect | In Home.app |
|---|---|
| Camera motion | Motion sensor (plus one per smart detection with `smart_detections: true`) |
| Doorbell ring | Programmable switch (single press) |
| Door/window/garage sensor | Contact sensor, motion sensor |
| Leak sensor | Leak sensor |

By default there is no video or camera feed. **Experimental:** with `cameras: true` under `homekit:`, each Protect camera also appears as a HomeKit camera: a snapshot tile (fetched from Protect), and live view. Turning `cameras` on changes the accessory list, so Home.app reloads it; if a camera misbehaves, set it back to `false`.

Live view needs **RTSP turned on for at least one stream per camera** in UniFi Protect (camera settings, Advanced; HouseBridge does not change Protect settings). When someone opens the live view, HouseBridge reads the camera's RTSP stream (over TLS, pinned like the rest of the UniFi connection), re-packetizes the camera's own H.264 video for HomeKit (it is not re-encoded, so the camera must offer H.264) and sends it encrypted (SRTP) to the viewer; the camera's AAC audio is converted to Opus. It uses the smallest enabled stream that is at least 1280 pixels wide, otherwise the largest. Only one video size is offered to HomeKit, so remote viewing uses the same stream as at home. Not included: HomeKit Secure Video (recording), two-way audio, motion-triggered notification snapshots. `housebridgectl camera-test "<camera>"` checks the camera side (login, snapshot, RTSP, video and audio) without HomeKit. `debug: true` under `homekit:` logs every HomeKit request (which characteristics Home.app reads and writes, and our status), which shows whether Home.app asks for a stream at all; turn it off afterwards, since it is chatty. If a stream will not start, `housebridgectl logs` says why (no RTSP stream enabled, camera not H.264, connection refused). Pairing identity and controllers are stored in `~/.config/housebridge/homekit.json`; deleting it (or `housebridgectl homekit --reset`) means pairing again. Only one HouseBridge process can run the bridge at a time. To move from Homebridge: remove the Protect accessories from Home.app, stop Homebridge, pair HouseBridge, then rebuild any Home automations that used the old accessories.

### Importing from Homebridge

`housebridgectl import-homebridge` reads a running Homebridge's `config.json` and writes the `unifi:` and `homekit:` sections for you. With no options it looks for HomeKit bridges over Bonjour, finds the one whose web UI (Homebridge Config UI X) answers on port 8581, asks for the UI login, and downloads the config through the UI's API. If that doesn't work, point it at the UI with `--ui http://<vm>:8581`, or copy `config.json` off the machine and use `--from-file`.

```sh
housebridgectl import-homebridge --store-password
```

It carries over the UniFi controller address and username. The password goes to the Keychain only with `--store-password`, never into the YAML. It lists what it could not carry over: Home.app automations, rooms and renamed accessories, other plugins, and the Protect plugin's feature options. Homebridge's Bonjour advertisement only reveals that a bridge exists and where it is; what it exposes can't be read without being paired to it, which is why the config comes from the UI. It never overwrites your config: if one exists, it appends only the `unifi:`/`homekit:` sections that are missing (leaving any you already have untouched), checks that the merged file parses and validates before writing, and keeps a timestamped `.bak-` copy of the original. If there is no config yet it creates one. `--out <file>` targets another file and `--print` just prints the YAML.

## Troubleshooting

- `housebridgectl events` shows live input.
- `housebridgectl logs` shows the log tail (`~/.config/housebridge/logs/`).
- `housebridgectl diagnose` prints a sanitized report with live connection tests. The menu bar app has a **Copy Diagnostics** button.

## Status

The YAML parser, config validation, gesture timing, rule engine, and Protect packet decoding are unit-tested. The HomeKit pairing and session protocol is tested against an in-process controller written from the HAP spec (SRP checked against Python big-integer reference values), not against a real iPhone. The Lutron LEAP session, Hue calls, the Protect websocket, and the HomeKit bridge have not yet been exercised against real hardware.
