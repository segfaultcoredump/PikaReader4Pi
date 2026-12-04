# Install / Configure PikaReader

[PikaReader](https://github.com/PikaTimer/PikaReader) is the Java application that talks to the RFID readers, stores the chip reads and serves them to the timing software. PikaReader4Pi is only the front panel. It starts PikaReader and talks to it over HTTP and a websocket on `localhost`.

PikaReader4Pi needs **PikaReader 1.0 or newer**, because it uses PikaReader's reader profiles, status and trigger API.

The automated installer (see [Prepping the Raspberry Pi](Prepping-the-Raspberry-PI)) does all of this page for you:
* It downloads the PikaReader release jar into `/opt/pikareader/lib`.
* It writes the launcher `/opt/pikareader/bin/PikaReader.sh` (Serial GC, a heap sized for the Pi's RAM, `-XX:+ExitOnOutOfMemoryError`, logs in `/opt/pikareader/logs`).
* It writes PikaReader's config `/opt/pikareader/config/PikaReader.toml`, with the unit ID, the readers and the battery status file. The tag reads go in `/opt/pikareader/db`.

## 1. Download and install PikaReader

> **TODO:** where to download PikaReader 1.0+ (release jar / package), and the steps to install it into `/opt/pikareader`.
>
> **TODO:** the Java version it needs (installed in [Prepping the Raspberry Pi](Prepping-the-Raspberry-PI)).

PikaReader4Pi assumes PikaReader is installed in `/opt/pikareader` and starts it with the launcher script `/opt/pikareader/bin/PikaReader.sh`. If you install it elsewhere, change `start_cmd` in `~/.PikaReader4Pi.cfg` (see [Install / Configure PikaReader4Pi](Install-Configure-PikaReader4Pi)).

PikaReader runs as the same user as PikaReader4Pi, so that user must be able to read the install directory and write PikaReader's data and config files.

## 2. The launcher script
PikaReader4Pi watches the PikaReader process. If it exits, or stops answering HTTP for `health_timeout` seconds (60 by default), PikaReader4Pi restarts it. For that to work, the launcher must:
* run java **in the foreground with `exec`**, not in the background with `&`, so PikaReader4Pi sees the JVM exit;
* pass `-XX:+ExitOnOutOfMemoryError`, so that an OutOfMemoryError ends the JVM (exit code 3), instead of leaving it running half-broken;
* set the heap size with `-Xmx`.

For example, `/opt/pikareader/bin/PikaReader.sh`:
```sh
#!/bin/sh
cd /opt/pikareader
exec java -Xmx512m -XX:+ExitOnOutOfMemoryError -XX:ErrorFile=/tmp/PikaReader_hs_err_%p.log -jar lib/PikaReader.jar "$@"
```
Make it executable: `chmod 755 /opt/pikareader/bin/PikaReader.sh`.

If the launcher returns straight away (java was put in the background), PikaReader4Pi logs a warning. From then on it can only notice a hang or crash when HTTP stops answering.

**Don't set up PikaReader as its own systemd service.** PikaReader4Pi starts it once the clock is synced, and stops it on shutdown (with `stop_cmd`, `pkill java` by default).

## 3. Configure PikaReader

> **TODO:** PikaReader's own configuration (config file location and format), including:
> * the reader IP addresses (192.0.2.10, .11, ... from [Prepping the Raspberry Pi](Prepping-the-Raspberry-PI)) and antenna settings;
> * the unit ID;
> * the reader profiles;
> * reading the battery status file.

What PikaReader4Pi uses from PikaReader's settings:
* **HTTP port**: PikaReader4Pi expects port 8080. If PikaReader uses another port, set `port` in the `[PikaReader]` table of `~/.PikaReader4Pi.cfg` to match.
* **Unit ID**: shown at the top left of the LCD. Keep it short (e.g. `PR4-04`), because the IP address shares the line. The installer defaults it to the hostname in upper case.
* **Reader profiles**: holding the start button while stopped steps through PikaReader's profiles in PikaReader's order. The LCD shows a short code made of the first letter of each word of the profile's name ("Split Side Panels" shows as `P:SSP`). Pick names that give distinct codes. You need at least two profiles for the profile button to be useful.
* **Battery status**: every 2 seconds PikaReader4Pi writes `{"BATTERY": <percent>, "RUNTIME_REMAINING": "H:MM"}` to `/tmp/pikareader.status` (the `status_file` setting in `[Battery]`), so PikaReader can report the unit's battery level. If PikaReader reads it from a different path, change `status_file` to match.

## 4. Test it
Before setting up PikaReader4Pi, run the launcher by hand and check that PikaReader starts, that it connects to the readers, and that its web UI answers at `http://<pi address>:8080/`. Stop it again (Ctrl-C, or `pkill java` from another shell) before you continue.

# Next Step
Continue with [Install / Configure PikaReader4Pi](Install-Configure-PikaReader4Pi).
