# NAS Workstation Overview

I wanted a single workstation that could:

- daily driver
  - software development including unreal 5
- gaming machine
- NAS
- run hosted services (expose via vps)

## Table of contents

- [Evoluent Vertical Mouse 4](#evoluent-vertical-mouse-4)

## Bluetooth Keyboard

If logitech keyboard is lagging and repeating keys:

Increase the IdleTimeout in `/etc/bluetooth/input.conf` or set it to 0 to disable it.

You can also try setting FastConnectable to true in /etc/bluetooth/main.conf to allow the devices to reconnect faster at the trade off of increased power consumption.

Restart blue tooth after any changes:

```bash
sudo service bluetooth restart
```

## Evoluent Vertical Mouse 4

![Evoluent VerticalMouse 4 button labels](img/evoluent_mouse_buttons_labeled.png)

The buttons are remapped once, at the evdev level, by the udev hwdb rule below. That rule
applies to both X11 and Wayland sessions.

### X11

Do not add an X11 remap on top of the hwdb rule. An `xinput set-button-map` call, an
`Option "ButtonMapping"` in `/etc/X11/xorg.conf.d/` or `/usr/share/X11/xorg.conf.d/`, or the
`nas-dev/scripts/evoluent_d_watchdog.sh` autostart entry remaps the already-remapped buttons,
so the mouse is wrong under X11 and correct under Wayland.

Check that nothing is remapping in an X11 session (the map should be the identity
`1 2 3 4 5 ...`):

```bash
xinput get-button-map "SONiX Evoluent VerticalMouse 4"
```

### Wayland

`xinput set-button-map` is an X11 command and does not remap the physical device under Wayland.  
Use a udev hwdb rule to remap the mouse at the evdev level. The same rule covers X11.

- Device: SONiX Evoluent VerticalMouse 4
- Bus: `0003` (Not the physical USB number from `lsusb`)
- Vendor: `1a7c`
- Product: `0191`

```bash
mbeisser@nas-dev:~$ sudo evtest
No device specified, trying to scan all of /dev/input/event*
Available devices:
<snip>
/dev/input/event6:      SONiX Evoluent VerticalMouse D
<snip>
Select the device event number [0-21]: 6
Input driver version is 1.0.1
Input device ID: bus 0x3 vendor 0x1a7c product 0x197 version 0x100
Input device name: "SONiX Evoluent VerticalMouse D"
Supported events:
```

#### Final Button Mapping

| Physical button | Scan code | Result |
|---|---:|---|
| Left click | `90001` | Left click — unchanged |
| Right click | `90002` | Right click — unchanged |
| Middle thumb | `90003` | Right click (`btn_right`) |
| Top thumb | `90004` | Forward (`btn_forward`) |
| Upper thumb | `90005` | Middle click (`btn_middle`) |
| Bottom thumb | `90006` | Back (`btn_side`) |

#### Installation

Create or edit the hwdb rule:

```bash
sudo vim /etc/udev/hwdb.d/99-evoluent.hwdb
```

Paste this exact content:

```text
# this one works. Make sure X11 isn't overwriting
evdev:input:b0003v1A7Cp0197*
 ID_INPUT_KEY=1
 KEYBOARD_KEY_272=btn_left
 KEYBOARD_KEY_273=reserved
 KEYBOARD_KEY_274=btn_right
 KEYBOARD_KEY_277=btn_forward
 KEYBOARD_KEY_278=btn_back

evdev:input:b0003v1A7Cp0191*
 ID_INPUT_KEY=1
 ID_INPUT_KEYBOARD=1
 KEYBOARD_KEY_90003=btn_right
 KEYBOARD_KEY_90004=btn_forward
 KEYBOARD_KEY_90005=btn_middle
 KEYBOARD_KEY_90006=btn_side

# Corded Evoluent Mouse (the wireless one is e0100 and uses the block above)
evdev:input:b0003v1A7Cp0191e0111*
 ID_INPUT_KEY=1
 ID_INPUT_KEYBOARD=1
 KEYBOARD_KEY_90003=btn_right
 KEYBOARD_KEY_90004=btn_forward
 KEYBOARD_KEY_90005=btn_middle
 KEYBOARD_KEY_90006=btn_side

```

Build the hardware database and reload the rule:

```bash
sudo systemd-hwdb update
sudo udevadm trigger
```

Unplug and replug the mouse. Reboot if the mapping still does not apply.
