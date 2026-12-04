# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project overview

PikaReader4Pi is a single-process Python app that gives a Raspberry Pi a physical UI (buttons, a 20x4 I2C LCD, an LED, a piezo buzzer, and an INA237 battery monitor) for a local [PikaReader](https://github.com/PikaTimer/PikaReader) RFID race-timing instance. It talks to PikaReader only over HTTP and a websocket on localhost. Licensed GPLv3.

## Running / checking

There is no build system, test suite, linter config, or requirements file.

- Run (only works on the Pi with the hardware attached): `python3 PikaReader4Pi.py`
- The first run writes the config file (TOML) with defaults: `~/.PikaReader4Pi.cfg`, or the path in the `PIKAREADER4PI_CONFIG` environment variable (`setup.sh` installs use `/opt/pikareader/config/PikaReader4Pi.cfg`). On the Pi the script is started by systemd at boot, which stops it with SIGTERM; the handler turns that into `sys.exit` so the `finally` cleanup runs.
- The dev machine (macOS, `.venv` on Python 3.13) cannot import `lgpio` or `smbus2`, and the venv lacks `tomlkit`. Without fakes, the only local check is a syntax check: `.venv/bin/python -m py_compile PikaReader4Pi.py Config.py BatteryGauge.py Gpio.py Display.py LCD2004.py tools/battery_curve_from_log.py`
- `BatteryGauge.py` and `tools/battery_curve_from_log.py` are stdlib-only, so they can be imported and exercised directly on the dev machine (e.g. feed a simulated discharge into `BatteryGauge.update()`).
- To run it off-device, put fake `smbus2` and `lgpio` modules on `PYTHONPATH`.
  - The useful kind of fake `smbus2` decodes the PCF8574/HD44780 byte stream into a screen and records a timestamp per character.
  - The useful kind of fake `lgpio` delivers injected edges (with bounce) from one dispatch thread with CLOCK_MONOTONIC ns timestamps, like the real one.
  - Also point the config's commands at stubs, e.g. `ntp_stratum = "echo 1"` and `start_cmd` = a fake PikaReader that serves HTTP plus `/events` on one port.
  - Set `HOME` (or `PIKAREADER4PI_CONFIG`) to a scratch location so the real config file is never touched.
- The target is Raspberry Pi OS Trixie. The code needs Python 3.12+: it uses f-strings with nested same-type quotes such as `f"ws://localhost:{CONFIG["PikaReader"]["port"]}/events"` (PEP 701), plus `match` statements.
- Runtime dependencies: `websockets`, `requests`, `tomlkit`, `smbus2`, `lgpio` (`python3-lgpio`). RPi.GPIO is not used; on Trixie it only exists as the rpi-lgpio shim. The commands in the config also expect `chronyc` and `gpscsv` (gpsd) on the system.

## Files

- `PikaReader4Pi.py`: the application.
- `Config.py`: the config file's location (`CONFIG_FILE`), its defaults (`create_default_config()`) and `load_config()`. It imports only `os`, `pathlib` and `tomlkit`, so `setup.sh` can build a config from the defaults without opening the LCD (which `PikaReader4Pi.py` does at import time). It must also be deployed alongside the main script.
- `Display.py`: the only code that talks to the LCD (see below). It must be deployed alongside the main script.
- `Gpio.py`: the buttons, LED and buzzer on native lgpio (see "GPIO" below). It must also be deployed alongside the main script.
- `BatteryGauge.py`: battery chemistry curves and the % / runtime estimator (see "Battery estimation" below). It must also be deployed alongside the main script.
- `tools/battery_curve_from_log.py`: turns a `Battery.log_file` run-down log into a `custom_curve` and a measured `capacity`. It is run by hand, not by the app.
- `setup.sh`: the guided installer for a stock Raspberry Pi OS Trixie Pi (see "Installer" below).
- `wiki/`: the source of the GitHub wiki. `.github/workflows/publish-wiki.yml` mirrors it to the wiki on every push to `main` (or by hand, with a dry-run option), so a page missing from `wiki/` is deleted from the wiki and web-editor edits are overwritten. The action is pinned by SHA to github-wiki-action v5.0.6; never use v5.0.5 (it could wipe the wiki).
- `LCD2004.py`: vendor (SunFounder) HD44780-over-I2C driver, reworked to batch each write into one I2C transaction with no per-nibble sleeps. It also adds `create_char()`, `set_cursor()`, `write_chars()`, `write_runs()` and `resync()`. It is **not thread-safe**; only the Display writer thread may call it.
- `Battery.py`, `INA237.py`, `Mercury.py` are untracked scratch/prototype scripts that the app does not import:
  - `Battery.py` and `INA237.py` are standalone INA237 diagnostics. The production INA237 logic is in `PikaReader4Pi.py`.
  - `Mercury.py` is an early draft that drives a ThingMagic reader directly through the `mercury` library. It does not currently parse because it has a bare `TODO:` block at the top.

## Display architecture (`Display.py`)

- **One writer thread** owns the LCD.
  - Everything else calls `lcd_write(x, y, text)` (which is `display.put`), `show_message(line2, line3)` (which is `display.transient`), or `display.clear()`.
  - These only update an in-memory desired screen and return immediately. Never call `LCD2004` from other threads.
- **Only changed characters are sent.** The writer diffs the desired screen against `actual`, its model of what the LCD shows.
  - Every 10 s it repaints everything; on every 6th repaint it also re-syncs the controller's 4-bit mode.
  - On an I2C `OSError` it backs off and re-initialises the LCD, including reloading the glyphs.
- **Transient messages are an overlay** on rows 2–3. `put()` keeps updating the rows underneath, and the latest content reappears when the message expires.
- **The writer owns the clock field** (`display.set_clock(...)`) and changes it exactly on the wall-clock second, so GPS/PPS-synced units change digits together on video. Each second:
  1. No other write starts unless it will finish 30 ms (`GUARD`) before the boundary.
  2. The cursor is parked on the right-most digit that will change.
  3. The writer sleeps in shrinking steps, then spins for the last 2 ms.
  4. It sends that one character, then any other changed digits.

  The time from each boundary to the end of that write is logged every 10 minutes (p50 / p99 / max).
- **Keep work off the second boundary.**
  - Periodic jobs run at mid-second via `sleep_until(0.5, period)`: the battery poll, the 10 s IP/NTP refresh, and the time-sync checks. Spawning subprocesses or using the shared I2C bus right on the second delays the clock write.
  - `sys.setswitchinterval(0.001)` limits how long the writer waits for the GIL.
  - Busy loops elsewhere must sleep.

## GPIO (`Gpio.py`)

- **Native lgpio, not RPi.GPIO.** Trixie's RPi.GPIO is the rpi-lgpio shim, which has two problems:
  - It turns `bouncetime` into lgpio's debounce, which reports an edge only after no further edge for `bouncetime`. With the old `RISING` / 500 ms settings the trigger arrived about 0.5 s late, start needed a hold of more than 0.5 s, and stop needed about 2.5 s.
  - It drops each edge's level and kernel timestamp.
- **Buttons** claim `BOTH_EDGES` with `SET_PULL_UP` and **no lgpio debounce**. Debouncing works on the kernel timestamps (CLOCK_MONOTONIC ns, converted by `_to_mono`):
  - A press counts from its *first* edge, once the line is still low 10 ms later (re-checked while it's still bouncing).
  - A release counts once the line has been high for 30 ms.
  - `Press.time` is the real press time, and `Press.held_for(secs)` is exact. It also works for a press that is handled late.
- **Handlers run on a worker thread per button.** `Button._edge` runs on lgpio's single callback thread, which serves every pin. It only records state, and it must never raise: an exception there stops lgpio delivering edges.
- **Pin numbering:** `BOARD_TO_BCM` maps physical pins to BCM. `find_gpiochip()` picks the header's chip (RP1 on a Pi 5, BCM2711/2835 on older models) from sysfs.
- **Outputs:** the LED and buzzer use `Output.write()`. The buzzer at volume < 100 uses lgpio software PWM (`tx_pwm`).
- **Shutdown:** `gpio.close()` sets the outputs low and frees every line.

## Architecture of `PikaReader4Pi.py`

### Startup sequence (`__main__`)

1. **Display, then config**:
   - The display starts first, so a config error can be shown on it as "Config Error", followed by exit 1.
   - `load_config(CONFIG)` (in `Config.py`) builds the defaults from `create_default_config()` and merges any missing tables/keys into the user's existing config file, keeping their comments (tomlkit). **To add a config option, add it to `create_default_config()` in `Config.py`.** Existing installs pick it up automatically on the next run.
2. **GPIO** (`init_gpio()`): config pins are physical header pins, or BCM numbers if `GPIO.pin_numbering = "bcm"`. A bad pin is shown as "GPIO Error" on the LCD, followed by exit 1.
3. **Time-sync wait**: `timesync_check()` runs at mid-second until the NTP stratum has been > 0 five times. Meanwhile the Display clock shows the date and time on row 2. `trigger_button.on_press = timecheck_abort` lets the trigger skip the wait.
4. **Launch PikaReader**: `start_pikareader()` runs `subprocess.Popen(start_cmd)` in its own session (so `killpg` reaches the JVM), with output going to `PikaReader.console_log`. Then the `pikareader_supervisor` thread starts (see Threads). On exit, `shutting_down` is set under `pikareader_lock` (so no restart can race it), then `PikaReader.stop_cmd` runs (default `pkill java`).
5. **Buttons** (`Button.on_press` handlers, which receive a `Press`):
   - `reading_button_pressed` decides what a press does from the reading state when the press begins.
     - While reading: `press.held_for(STOP_HOLD_SECS)` (2 s) stops the readers as soon as the hold is reached.
     - While stopped: a press shorter than `START_MIN_SECS` (50 ms) is ignored. Released before `PROFILE_HOLD_SECS` (0.75 s), it starts the readers on release. Held to 0.75 s, it beeps and calls `next_reader_profile()`, one step per press.
   - `next_reader_profile()` reads `GET /profiles`, picks the profile after `current` (wrapping round), shows "Profile:" plus its name, and sends `PUT /profile/<id>`. That PUT can block for up to 30 s while the readers reconfigure (`PROFILE_TIMEOUT`); presses made meanwhile queue on the button's worker thread.
   - `trigger_button_pressed` sends `/trigger` before anything else, because PikaReader timestamps the trigger on receipt. The beep runs on its own thread. It logs how many ms after the press the request was sent.
6. **Threads** (daemon):
   - `websocket_monitor`: an asyncio loop on `ws://localhost:{port}/events`. Errors in a single message are logged and skipped; only connection errors cause a reconnect (after 5 s). Read beeps are rate-limited (`BEEP_MIN_INTERVAL`).
   - `battery_monitor_thread`: polls the INA237 every 2 s and survives I2C errors (shows `BAT:ERR` and re-initialises the INA237).
   - `pikareader_supervisor`: every 2 s at mid-second, checks whether start_cmd has exited, and after a 90 s grace period probes `GET /status` every 10 s (`pika_request(..., quiet=True)`).
     - On an exit (`exit_reason()` decodes it: 3 = OutOfMemoryError via `-XX:+ExitOnOutOfMemoryError`, SIGKILL = probably the kernel OOM killer), or no HTTP answer for `PikaReader.health_timeout` s (default 60), it kills the process group (`kill_pikareader()`: SIGTERM, then SIGKILL), waits 5/10/20/40/60 s (reset by a 5-minute run), and calls `start_pikareader(restart_note)`, which appends to the console log after a banner.
     - This relies on the launcher running `exec java ...` in the foreground. If start_cmd exits 0 within 5 s (java put in the background with `&`), it logs a warning and only the HTTP probe can catch a crash.
     - `PikaReader.auto_restart = false` makes it report the crash and stop.
     - PikaReader itself goes back into read mode after a restart if it was reading, so the supervisor sends no `/start`.
7. **Main loop**: refreshes the IP address and the NTP indicator every 10 s. It does not draw the clock.

Shell commands go through `run_int()`. It applies a timeout, kills the whole process group on timeout, and returns `None` on any failure. `pika_request(path, method, timeout, quiet)` wraps the HTTP calls (3 s timeout by default) and returns `None` on any failure, including an error status.

### PikaReader interface

- HTTP `GET /start`, `/stop`, `/trigger`. `/trigger` returns JSON with a `timestamp` field.
- Reader profiles:
  - `GET /profiles` returns `{"current": id, "profiles": [{id, name, ...}]}`, sorted in PikaReader's profile order.
  - `PUT /profile/<id>` switches profiles. It returns 409 while reading and 404 for an unknown id. It answers only once every reader has re-applied its settings, but the new profile shows up in STATUS straight away.
- Websocket `/events` sends JSON messages:
  - `type: "READ"`: beeps at `Buzzer.read_vol`.
  - `type: "STATUS"` (`handle_status()`): has a `reading` bool, `unitID`, `profile` (`id`, `name`; kept in `reader_profile`, cleared on disconnect), `readers[]` (`connected`, `portStatus`, `name`), `readerPortStats[name]` (`status[]`, `readStrength[]`; may be missing for a reader that just connected), `totalReads`, and `lastChipRead`.
- Battery status goes the other way, from this app to PikaReader: `{"BATTERY": pct, "RUNTIME_REMAINING": "H:MM"}` is written atomically every 2 s to `Battery.status_file` (default `/tmp/pikareader.status`).

### LCD layout (20 cols x 4 rows)

Several threads write to fixed regions. Keep new output inside its region and pad it to the region's width so it overwrites stale characters. `put()` drops text past column 19.

- Row 0: `update_header()` puts the unit ID on the left and the IP address right-aligned. The IP gets the room it needs, up to 15 characters.
- Row 1:
  - Cols 0–7 (`battery_field()`) cycle every 10 s: `BAT:nnn%` (or `BAT:ERR`) for 6 s, `ETA:H:MM` for 2 s, then `P:<code>` for 2 s. The code is the first letter of each word of the profile name (`profile_code()`: "Split Side Panels" → `SSP`). A slot with nothing to show shows the battery text.
  - Sync indicator at col 11: `G` stratum 1/GPS, `N` network NTP, `L` local clock (stratum 8), `X` no sync, `?` unknown.
  - Clock `HH:MM:SS` in cols 12–19, owned by the Display writer.
- Rows 2–3 while idle: per-reader status lines, `R1 READY ANT: CCX-` (C=connected, X=disconnected, -=disabled). With exactly one reader, row 3 shows the reader profile's name instead.
- Rows 2–3 while reading: two-row RSSI bar meters in cols 0–10 (`pwr_map()` maps RSSI −80..−30 onto glyphs 0–7, `METER_GLYPHS`). Read count and last chip in cols 12–19.
- `set_reading_status()` blanks rows 2–3 when the mode changes.

### Battery estimation

- INA237 at I2C `0x40` on bus 1, which is shared with the LCD; 15 mΩ shunt. The INA237 is big-endian and SMBus word ops are little-endian, so **both reads and writes must byte-swap** (`read_word_ina237`, `init_ina237`).
- INA237 ADC_CONFIG `0xBFED`: continuous bus and shunt, 4.12 ms conversions, 256 averages. That is 2.11 s per result, just over the 2 s poll, so each poll covers the whole interval (the energy count relies on it). The INA237 has no energy/charge accumulators; energy is integrated in software.
- `[Battery]` config: `chemistry` (`LiPo`, `Li-ion` = NMC 18650/21700, `LiFePO4`, or `custom` + `custom_curve`), `cells` in series, or `cells = 0` with `nominal_voltage` (label voltage → cells via a per-chemistry table of common packs, then the nearest multiple of the cell's nominal voltage), `capacity` (Wh), `internal_resistance` (mΩ, 0 = measure), `log_file`. The old `type` key is ignored. A bad setting shows "Battery Config" plus the reason on the LCD, then exit 1.
- `BatteryCurve`: per-cell **resting** voltage → % tables, scaled by `cells`. `BatteryGauge.update(t, v, i)` (called by `battery_monitor_thread`) combines:
  - **Energy counting**: V×I integrated (trapezoid) against `capacity`. This carries the estimate.
  - **Voltage correction**: the curve at the 30 s-averaged voltage plus I×R sag. It pulls the estimate with τ = 10 min, weighted down where the curve is flat (`SLOPE_REF`), so on the LiFePO4 plateau it barely acts and at the knees it acts fully. If voltage and estimate disagree by more than 50 mV/cell it catches up 10× faster (wrong start, pack swapped, charging).
  - **R** is measured from load steps (−ΔV/ΔI between consecutive polls, median of 15) unless `internal_resistance` is set; until then it is a per-chemistry default.
  - The starting % comes from the median voltage of the first 5 polls.
  - The displayed % (`percent`) has 0.6% hysteresis. The ETA uses a 5-min power average, so it doesn't jump when reading starts or stops; below 0.05 W it shows `-:--`.
- The gauge state is saved to `.PikaReader4Pi.battery.json` next to the config file (`BATTERY_STATE_FILE`) every 5 min and on exit. It is restored only if it is < 15 min old and the sag-corrected voltage is within 20 mV/cell, so a service restart keeps the estimate and a pack swap does not.
- Calibration: with `Battery.log_file` set (on the SD card, not /tmp: a run-down ends in a power cut; rows are fsync'd), one full-charge-to-shutoff run, then `tools/battery_curve_from_log.py` prints `capacity`, `chemistry = "custom"`, `cells` and `custom_curve`.

## Installer (`setup.sh`)

- Run as root on the Pi: `curl -fsSL https://raw.githubusercontent.com/PikaTimer/PikaReader4Pi/main/setup.sh | sudo bash`, or `sudo bash setup.sh [--dry-run]`. Bash 4.4+ (Trixie has 5.2); the dev Mac's bash 3.2 can only syntax-check it: `bash -n setup.sh`, plus `shellcheck setup.sh`.
- It is all functions, with `main "$@"; exit $?` as the last line, so a partial download never runs. Prompts read from `/dev/tty`, because stdin is the script when piped. Output is also logged to `/root/pikareader-setup.log`.
- Flow:
  1. Interview, with defaults from detection and from the previous answers.
  2. Synopsis, then the user types `yes`.
  3. Stage A: packages, the `pikareader` user, hostname/timezone, boot config, journaling, gpsd, RTC, NetworkManager.
  4. If a reboot is needed: the answers go to `/root/.pikareader-setup.state` (0600; it holds the wifi password) and the script to `/root/pikareader-setup.sh`, with a motd notice. The user runs `sudo bash /root/pikareader-setup.sh` after the reboot.
  5. Stage B: hardware checks, the chrony drop-in, then install (git clone, jar from the GitHub release, launcher, both configs, the systemd unit), then start and smoke-test.
- PikaRelay (`iv_relay`): optional. It writes `[Remote]` in `PikaReader.toml`.
  - `relay_probe` checks the URL and the credentials with `GET /commands/{UnitID}` (read-only; 401 = secure mode or a bad key, 403 = not a `reader` key).
  - On a re-run the defaults come from the current `PikaReader.toml`, because PikaReader's Settings page can change them.
  - `A_RELAY_SECRET` is kept out of the answers file (like `A_WIFI_PSK`). `config/` is 750 because PikaReader rewrites its config as 644.
- Re-running on an installed unit offers "update" (code and jar only) or "reconfigure". The secret-free answers are kept in `/etc/pikareader/setup-answers.conf`; it is root-owned because root sources it.
- Layout:
  - `/opt/pikareader/{app/PikaReader4Pi,lib,bin}` belong to root.
  - `config`, `db` and `logs` belong to the `pikareader` service user.
  - The battery status file is `/run/pikareader/status` (systemd `RuntimeDirectory`).
  - The unit's `WorkingDirectory` and `LG_WD` are also `/run/pikareader`. lgpio creates its notification FIFOs (`.lgd-nfy*`) in `LG_WD` and opens them relative to the cwd, so both must point at a directory the service user can write. The root-owned app dir gives `xCreatePipe: Can't set permissions` and a crash on `import lgpio`.
- Files it manages outside `/opt/pikareader`:
  - a marked block at the end of `config.txt`
  - `/etc/chrony/conf.d/pikareader.conf`
  - `/etc/udev/rules.d/85-pikareader-rtc.rules` (hwclock `--hctosys` when the RTC module loads)
  - the NM connections `readers`, `primary-dhcp`, `primary-static` and `pikareader-wifi`, with per-reader `/32` host routes at metric 50
  - the wifi dispatcher script
  - `/etc/cloud/cloud.cfg.d/99-pikareader.cfg`
- Other NM connections on a managed port are set to `autoconnect no` (and backed up), never deleted. Files are backed up to `/opt/pikareader/backup/<timestamp>/` before they are edited.
- Env overrides: `PR4PI_REPO`, `PR4PI_REF`, `PR4PI_SRC` (install from a local directory), `PIKAREADER_REPO`, `PIKAREADER_RELEASE`, `PIKAREADER_JAR`, `PIKA_SETUP_SKIP_PI_CHECK`.

## Known open work

See `TODO` and the `# Todo:` header in `PikaReader4Pi.py`. Items include:
- PikaReader timestamps `/trigger` on receipt. If it ever accepts a press time, send `Press.time` converted to wall-clock time.
- Switching to Python `logging`.
- Confirming on hardware that driving the active buzzer HIGH at volume 100 (instead of PWM) is loud enough.
