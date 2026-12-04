# Introduction

This is a high level overview of how to prepare a Raspberry Pi to run the PikaReader4Pi system. It assumes basic knowledge of a Linux based environment. Thankfully there are a lot of tutorials available on the internet if you need help.

All commands below are run as the normal user you created in the imager (the examples use `pi`), with `sudo` where needed.

## Automated install (recommended)
On a freshly imaged Raspberry Pi OS Trixie Lite (64-bit) Pi with internet access, run:
```
curl -fsSL https://raw.githubusercontent.com/PikaTimer/PikaReader4Pi/main/setup.sh | sudo bash
```
The installer asks about the unit and its hardware (hostname / unit ID, GPS, RTC, fan, battery, buttons, readers, networks and an optional [PikaRelay](https://github.com/PikaTimer/PikaRelay/) server), shows a summary of what it will do, and changes nothing until you type `yes`. It then:
* turns on full data journaling for the root filesystem
* sets up I2C, the GPS and PPS, the RTC and chrony
* sets up the reader network, the optional DHCP-with-static-fallback, and wifi
* installs Java, PikaReader and PikaReader4Pi under `/opt/pikareader`
* writes both config files
* enables the `pikareader4pi` service

If it needs a reboot part way through, it tells you to run `sudo bash /root/pikareader-setup.sh` afterwards to finish. Run `sudo bash /opt/pikareader/bin/setup.sh` later to update the software or change the setup.

The rest of this page, and the next two, describe the same steps done by hand.

# Physical Hardware
We recommend a Raspberry Pi 4b with 1G of ram, or a newer Raspberry Pi 5 based system. PikaReader does not need much ram, so a 1G or 2G system is more than enough. It does not need much CPU either: at full load, with around 1000 raw reads/s, the system uses one of the four cores on a Raspberry Pi 4b.

# Operating System
For this project we assume the operating system is installed on a standard SD flash card. This gives a system that takes about 30 seconds to boot, but it is a lot simpler to set up than a "faster" Pi 5 with an NVMe SSD on a hat.

Start by downloading the official [Raspberry Pi Imager](https://www.raspberrypi.com/software/) to your system.

Insert a 32G or larger SD card into your system. We highly recommend a "high endurance" card from a reputable source, to avoid counterfeits (e.g. NOT any vendor that co-mingles inventory; B&H is usually a good source). A 32G card will hold over a million chip reads.

Choose the Trixie Lite OS under the "Raspberry Pi OS (other)" section. It is usually listed as "Raspberry Pi OS (64-bit) Lite (Debian 13 Trixie)" or something similar. PikaReader4Pi needs Python 3.12 or newer, and Trixie ships 3.13.

Before you click Write, the imager will prompt you to apply OS customization settings. This is where you set the hostname, username / password and timezone, enable SSH, and optionally configure the wireless lan if you are not using ethernet. **Set the timezone correctly**: the LCD shows local time.

Full walkthroughs are available on the internet. See https://raspberrytips.com/install-raspbian-raspberry-pi/ for an example.

Once the Pi has booted, bring it up to date:
```
sudo apt update && sudo apt full-upgrade
```

# Filesystem Journaling
This unit is battery operated and has no "nice" off button. The usual way to power off the system is the computer equivalent of a rug pull. Raspberry Pi OS uses the EXT4 filesystem, and enabling full data journaling effectively removes the risk of critical data loss when the power is cut. Once the system is up and running, enable it as follows:
* In `/etc/fstab`, add `,data=journal,commit=1` to the options of the root (`/`) partition (keep `noatime`). The line ends up looking like:
  ```
  PARTUUID=xxxxxxxx-02  /  ext4  defaults,noatime,data=journal,commit=1  0  1
  ```
* Add ` rootflags=data=journal` to the end of the single line in `/boot/firmware/cmdline.txt`. It must stay on one line.

The `rootflags` setting is required: ext4 can't change its journaling mode on a remount, so the kernel has to mount the root filesystem in that mode from the start. Reboot and check with `mount | grep ' / '` (you should see `data=journal`).

There are several UPS Hats available for the Raspberry Pi, and you are welcome to install one if you wish. Just be careful about how you power the unit, and make sure the UPS will auto-restart the system once power is restored.

# Install the required system packages
```
sudo apt install git i2c-tools chrony gpsd gpsd-clients pps-tools
sudo apt install python3-websockets python3-requests python3-tomlkit python3-smbus2 python3-lgpio
sudo apt install openjdk-25-jdk
```
* `gpsd-clients` provides `gpscsv` and `cgps`. PikaReader4Pi uses `gpscsv` to show the GPS fix while it waits for a time sync.
* PikaReader4Pi uses `lgpio` directly. You do **not** need `python3-rpi-lgpio` or `RPi.GPIO`.
* Check which Java version your PikaReader release needs on the [Install / Configure PikaReader](Install-Configure-PikaReader) page. The headless JRE (`openjdk-25-jre-headless`) is enough to run it.

# Enabling I2C
The LCD, the INA237 voltage meter and the RTC all use the I2C bus. Enable it with:
```
sudo raspi-config nonint do_i2c 0
```

Once everything is wired up (see [GPIO Wiring](GPIO-Wiring)), check that all the devices answer:
```
i2cdetect -y 1
```
You should see:
* `27`: the LCD
* `40`: the INA237
* `68`: the DS3231 RTC (it shows as `UU` once the RTC driver below has claimed it)

PikaReader4Pi expects the LCD at 0x27 and the INA237 at 0x40.

Your user must be in the `gpio` and `i2c` groups. The user created by the imager already is; check with `groups`.

# GPS Setup
Setup of the Adafruit Ultimate GPS hat is best covered in this article: https://austinsnerdythings.com/2025/02/14/revisiting-microsecond-accurate-ntp-for-raspberry-pi-with-gps-pps-in-2025/

The main points for this build:
* The GPS talks over the UART on GPIO 14/15 (pins 8 and 10). Turn off the serial console but keep the serial port hardware enabled:
  ```
  sudo raspi-config nonint do_serial_cons 1
  sudo raspi-config nonint do_serial_hw 0
  ```
  On a Pi 4, also add `dtoverlay=disable-bt` to `/boot/firmware/config.txt`. That gives the GPS the full UART instead of the mini-UART.
* The GPS hat sends the PPS (pulse per second) signal on GPIO 4 (pin 7). Add this to `/boot/firmware/config.txt`:
  ```
  dtoverlay=pps-gpio,gpiopin=4
  ```
* Point gpsd at the serial port and the PPS device in `/etc/default/gpsd`:
  ```
  DEVICES="/dev/serial0 /dev/pps0"
  GPSD_OPTIONS="-n"
  ```
* Reboot, then check:
  * `sudo ppstest /dev/pps0` shows one pulse per second (once the GPS has a fix).
  * `cgps` shows the fix.

# Time Sync (chrony)
PikaReader4Pi reads the NTP stratum from `chronyc tracking`. It uses it to show the clock source on the LCD and to decide when the clock is good enough to start PikaReader:

| Stratum | LCD | Meaning |
|---|---|---|
| 1 | `G` | Synced to the GPS PPS |
| 2-15 (except 8) | `N` | Synced to a network NTP server |
| 8 | `L` | No GPS or network: running on the local clock / RTC |
| 0 | `X` | Not synced |

Add the GPS reference clocks and a local fallback to `/etc/chrony/chrony.conf` (see the article above for tuning the NMEA `offset`):
```
# GPS: NMEA time from gpsd for the seconds, PPS for the precise edge
refclock SHM 0 refid NMEA offset 0.200 precision 1e-3 poll 3 noselect
refclock PPS /dev/pps0 refid PPS lock NMEA poll 3

# With no GPS and no network, serve the local (RTC-backed) clock at stratum 8
local stratum 8
```

**Don't skip the `local stratum 8` line.** At boot, PikaReader4Pi waits until chrony reports a stratum above 0 before it starts PikaReader. Without that line, a unit indoors (no GPS) with no internet stays at stratum 0, and it waits on the time-sync screen until someone presses the trigger button to skip the wait.

Restart chrony (`sudo systemctl restart chrony`) and check:
```
chronyc sources
chronyc tracking
```

# Setup the RTC (Highly Recommended)
An accurate time source is critical to the system. GPS sync gives a very accurate time, and NTP is also a very good reference. But sometimes GPS will not work (indoors) and there is no internet connection for NTP. In those cases, a local RTC that is accurate to within a second or two per month will save the day.

The recommended PiRTC uses the DS3231 chip, which has a temperature compensated crystal oscillator (a TCXO). An ordinary RTC can drift by about 5 minutes per month. This one keeps the clock within about a second, even if the unit is powered off for a week or two. Follow the setup guide at https://learn.adafruit.com/adding-a-real-time-clock-to-raspberry-pi. In short: add `dtoverlay=i2c-rtc,ds3231` to `/boot/firmware/config.txt`, remove `fake-hwclock`, and reboot. We highly recommend the version designed to sit on top of the GPIO header (https://www.adafruit.com/product/4282) to save yourself some headaches. Don't forget the CR1220 coin cell battery.

Note to Raspberry Pi 5 users: the Pi 5 has a built-in RTC, but the battery is not included. If you want to use the more accurate DS3231 RTC, disable the built-in RTC first.

# Cooling / Fan
The fan is powered from the 5 V converter (see [Power Wiring](Power-Wiring)). PikaReader4Pi does not control it.

* **Always-on fan**: nothing to configure.
* **PWM fan** (4-wire fan with its PWM control wire on pin 12 / GPIO 18): add this line to `/boot/firmware/config.txt` and reboot:
  ```
  dtoverlay=pwm-gpio-fan,fan_gpio=18
  ```
  The kernel then sets the fan speed from the CPU temperature. By default the fan starts at 45% at 55 °C, and steps up to 60% at 60 °C, 80% at 67.5 °C and 100% at 75 °C. To change the steps, add `fan_temp0` to `fan_temp3` (in millidegrees, e.g. `fan_temp0=50000`) and `fan_temp0_speed` to `fan_temp3_speed` (0-255) to the same line. To see every parameter:
  ```
  grep -A 40 'pwm-gpio-fan' /boot/firmware/overlays/README
  ```
* On a **Raspberry Pi 5** you can instead use the Pi's own 4-pin fan connector, which the firmware controls automatically.

# Networking

## Reader Network Setup
We highly recommend a dedicated USB network adapter for the readers, with all the readers on that connection. That way every unit's readers can use the exact same IP addresses without interfering with other PikaReader units on your network.

**WARNING: A USB-3 connected network adapter will jam the GPS signal!** Do not plug a USB network adapter into either of the two USB-3 ports (the blue ones) on your Raspberry Pi. USB-3 has a nasty habit of spewing RF interference at the frequencies GPS uses, and it will quickly drown out any real GPS signal. Buy an adapter that works on the lower power of a USB-2 port, and plug it into a USB-2 port.

Plug in the adapter and find its interface name (usually `eth1`):
```
nmcli device
```

Create a connection for it with a static address, no DHCP and no IPv6 (replace `eth1` with your interface name):
```
sudo nmcli con add type ethernet ifname eth1 con-name readers \
    ipv4.method manual ipv4.addresses 192.0.2.1/24 \
    ipv6.method disabled connection.autoconnect yes
```
If NetworkManager has already created a "Wired connection 2" profile for the adapter, delete it (`sudo nmcli con delete "Wired connection 2"`), so it can't take over the adapter.

Don't set a gateway on this connection. The readers are not a route to the internet, and PikaReader4Pi shows the address of the interface that holds the default route on the LCD.

This puts the readers on 192.0.2.0/24, the "TEST-NET-1" address range. Network admins almost always pick one of the common RFC1918 ranges (10.0.0.0/8, 172.16.0.0/12 or 192.168.0.0/16) for internal networks, and almost nobody uses TEST-NET-1, so this avoids routing clashes.

Configure your first reader with the IP address 192.0.2.10, subnet mask 255.255.255.0 (a "/24") and default router 192.0.2.1. Increment the address for each extra reader (.11, .12, and so on).

If you have multiple readers, put a small switch between the dedicated NIC and the readers. Or connect the NIC to a managed switch and set up a dedicated, isolated VLAN for the readers. That is beyond the scope of this guide, but Google or ChatGPT / Claude should be your friends.

## Network Tweaks
If you want the system to boot when it is not connected to a network, turn off the startup service that waits for the network:
```
sudo systemctl disable NetworkManager-wait-online.service
sudo systemctl mask NetworkManager-wait-online.service
```

## Wireless Network Setup
A wired network connection is easy, but a wireless network makes race-day setup a bit faster and easier. If you want the unit to join a wireless network when no network cable is plugged in, follow these steps.

### Step 1: Set the wifi region (if you didn't do it already)
```
sudo raspi-config nonint do_wifi_country US
```

### Step 2: Setup the wireless network
```
sudo nmcli connection add \
    type wifi \
    ifname wlan0 \
    con-name "<Network Name>" \
    ssid "<Network Name>" \
    wifi-sec.key-mgmt wpa-psk \
    wifi-sec.psk "<Password>"

sudo nmcli connection modify "<Network Name>" connection.autoconnect yes
```

### Step 3: Turn wifi off while an ethernet cable is connected
As root, create the file `/etc/NetworkManager/dispatcher.d/99-wifi-exclusive.sh` with this script:
```
#!/bin/sh
# The system device name for your primary (wired, non-reader) interface
PRIMARY_INTERFACE="eth0"

INTERFACE="$1"
ACTION="$2"

if [ "$INTERFACE" = "$PRIMARY_INTERFACE" ]; then
    case "$ACTION" in
        up)
            # Primary wired connection is active -> Kill all Wi-Fi radio
            nmcli radio wifi off
            ;;
        down)
            # Primary wired connection went down -> Turn Wi-Fi radio back on
            nmcli radio wifi on
            ;;
    esac
fi
```

NetworkManager only runs dispatcher scripts that are owned by root, executable and not writable by anyone else:
```
sudo chown root:root /etc/NetworkManager/dispatcher.d/99-wifi-exclusive.sh
sudo chmod 755 /etc/NetworkManager/dispatcher.d/99-wifi-exclusive.sh
```

# Next Step
Continue with [Install / Configure PikaReader](Install-Configure-PikaReader).
