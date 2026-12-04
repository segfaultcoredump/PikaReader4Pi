# Install / Configure PikaReader4Pi

This page assumes you have finished [Prepping the Raspberry Pi](Prepping-the-Raspberry-PI) (system packages, I2C, GPS, chrony, RTC) and [Install / Configure PikaReader](Install-Configure-PikaReader).

The automated installer (see [Prepping the Raspberry Pi](Prepping-the-Raspberry-PI)) does all of this page for you:
* It clones PikaReader4Pi into `/opt/pikareader/app/PikaReader4Pi`.
* It writes the config to `/opt/pikareader/config/PikaReader4Pi.cfg`, using the `PIKAREADER4PI_CONFIG` environment variable.
* It installs the `pikareader4pi` service, which runs as the `pikareader` user.

The settings in section 3 apply the same way; only the config file's location differs. To update later, run `sudo bash /opt/pikareader/bin/setup.sh` and pick "update".

## 1. Get the code
Clone the repository into your home directory:
```
cd ~
git clone https://github.com/PikaTimer/PikaReader4Pi.git
```

The application is made up of several files, and they must stay together in one directory:
* `PikaReader4Pi.py`: the application
* `Display.py`: the LCD
* `Gpio.py`: the buttons, LED and buzzer
* `BatteryGauge.py`: battery % and runtime estimate
* `LCD2004.py`: the LCD driver
* `tools/battery_curve_from_log.py`: battery calibration (see [Battery Setup and Calibration](Battery-Setup-and-Calibration))

PikaReader4Pi needs Python 3.12 or newer (Raspberry Pi OS Trixie has 3.13) and these packages, all installed on the prep page: `python3-websockets`, `python3-requests`, `python3-tomlkit`, `python3-smbus2` and `python3-lgpio`. It also runs `chronyc` and `gpscsv`.

## 2. First run
Run it once by hand, as the user that will run it at boot (not as root):
```
cd ~/PikaReader4Pi
python3 PikaReader4Pi.py
```
The first run writes a config file with the defaults to `~/.PikaReader4Pi.cfg`. The LCD then shows the time-sync screen, and once the clock is synced, PikaReader starts. Check that the LCD, the buttons, the LED and the buzzer all work, then press Ctrl-C to quit. PikaReader4Pi stops PikaReader on its way out.

## 3. Configure
Edit `~/.PikaReader4Pi.cfg` (TOML). Comments you add are kept. When a new version adds settings, they are added to your existing file automatically, with their defaults, the next time it starts.

### `[GPIO]`
| Setting | Default | Meaning |
|---|---|---|
| `pin_numbering` | `"board"` | `"board"` = physical header pin numbers, `"bcm"` = BCM GPIO numbers |
| `start_button` | `40` | Start / stop / profile button |
| `trigger_button` | `38` | Trigger button |
| `reading_led` | `36` | LED that is lit while reading |
| `buzzer_pwm` | `35` | Active piezo buzzer |

See [GPIO Wiring](GPIO-Wiring).

### `[PikaReader]`
| Setting | Default | Meaning |
|---|---|---|
| `start_cmd` | `"/opt/pikareader/bin/PikaReader.sh"` | Command that starts PikaReader. It must `exec java` in the foreground (see [Install / Configure PikaReader](Install-Configure-PikaReader)). |
| `port` | `8080` | PikaReader's HTTP port |
| `stop_cmd` | `"pkill java"` | Command run on exit to stop PikaReader |
| `console_log` | `"/tmp/PikaReader.console.log"` | Where PikaReader's console output goes. After a restart, the new output is appended below a banner, so you can still see what happened. |
| `auto_restart` | `true` | Restart PikaReader if it exits or stops responding |
| `health_timeout` | `60` | Seconds without an HTTP answer before a hung PikaReader is restarted (0 = never) |

### `[Battery]`
| Setting | Default | Meaning |
|---|---|---|
| `capacity` | `160` | Pack capacity in Wh (Ah x nominal pack voltage) |
| `chemistry` | `"LiPo"` | `"LiPo"`, `"Li-ion"` (NMC 18650/21700 packs), `"LiFePO4"` or `"custom"` |
| `cells` | `7` | Cells in series, e.g. 7 for a 24V LiPo, 4 for a 12V LiFePO4. 0 = work it out from `nominal_voltage` |
| `nominal_voltage` | `0` | The pack voltage on its label (12, 12.8, 18, 24...). Only used when `cells = 0` |
| `internal_resistance` | `0` | Pack resistance in milliohms, for voltage sag correction. 0 = measure it |
| `custom_curve` | `[]` | Per-cell `[volts, percent]` points from 0 to 100%, for `chemistry = "custom"` |
| `log_file` | `""` | CSV of readings once a minute, for calibration (`""` = off). Must be on the SD card, not in /tmp |
| `status_file` | `"/tmp/pikareader.status"` | Battery status file for PikaReader |

See [Battery Setup and Calibration](Battery-Setup-and-Calibration).

### `[System]`
| Setting | Default | Meaning |
|---|---|---|
| `ntp_stratum` | `"chronyc  tracking \| grep Stratum \| awk '{print $3}'"` | Shell command that prints the NTP stratum |
| `gps_status` | `"gpscsv -f mode -n 1 --header 0"` | Shell command that prints the GPS fix mode (0/1 = no fix, 2 = 2D, 3 = 3D). Set it to `"echo 0"` if you have no GPS |

### `[Buzzer]`
| Setting | Default | Meaning |
|---|---|---|
| `button_vol` | `100` | Volume of button beeps, 0-100 (0 = silent) |
| `read_vol` | `100` | Volume of the beep for each chip read, 0-100 (0 = silent) |

At 100 the buzzer is driven directly, which is the loudest it can go. Below 100 it is driven with PWM, which makes an active buzzer quieter.

If the config file can't be read, the LCD shows "Config Error". A bad battery setting shows "Battery Config" and the reason, and a bad pin shows "GPIO Error". In each case PikaReader4Pi exits, and the full error is in the log (see [Troubleshooting](Troubleshooting)).

## 4. Start at boot (systemd)
Create `/etc/systemd/system/pikareader4pi.service`. Replace `pi` with your username in all three places:
```
[Unit]
Description=PikaReader4Pi front panel and PikaReader launcher
After=chrony.service gpsd.service

[Service]
Type=simple
User=pi
WorkingDirectory=/home/pi/PikaReader4Pi
ExecStart=/usr/bin/python3 -u /home/pi/PikaReader4Pi/PikaReader4Pi.py
Restart=on-failure
RestartSec=5
TimeoutStopSec=30

[Install]
WantedBy=multi-user.target
```

The service user must be able to write to `WorkingDirectory`, because lgpio creates its notification pipes (`.lgd-nfy*`) there. Otherwise it fails at startup with `xCreatePipe: Can't set permissions`. If the code lives somewhere read-only, add `RuntimeDirectory=pikareader4pi`, `Environment=LG_WD=/run/pikareader4pi` and `WorkingDirectory=/run/pikareader4pi`.

Then enable and start it:
```
sudo systemctl daemon-reload
sudo systemctl enable --now pikareader4pi
```

Useful commands:
* `journalctl -u pikareader4pi -f`: follow PikaReader4Pi's log
* `sudo systemctl restart pikareader4pi`: restart it (and PikaReader)
* `sudo systemctl stop pikareader4pi`: stop it. The LCD shows "Goodbye!", and PikaReader is stopped too.

On a stop, systemd sends PikaReader4Pi a SIGTERM. PikaReader4Pi then stops PikaReader, saves the battery estimate, turns off the LED and buzzer, and exits.

## 5. Updating
```
cd ~/PikaReader4Pi
git pull
sudo systemctl restart pikareader4pi
```
The battery estimate survives a restart, as long as the restart takes less than 15 minutes.

# Next Step
Continue with [Battery Setup and Calibration](Battery-Setup-and-Calibration).
