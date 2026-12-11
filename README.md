# micpin

Keep your chosen microphone as the macOS default input, at a fixed volume.

When Bluetooth headphones (AirPods, Sony WF/WH, ...) connect, macOS makes their microphone the default input. Any app that then records switches the headphones into the low-quality hands-free mode (16 kHz, muffled sound). Apps with automatic gain control (Discord, Zoom, browser calls) also lower the system input volume and never put it back.

micpin is a tiny background agent that:

- switches the default input back to your preferred microphone (by default the Mac's built-in one) whenever something else takes over;
- puts that microphone's volume back to a fixed level when an app lowers it;
- logs every change, including which apps were recording at that moment, so you can find the culprit.

It is one Swift file with no dependencies, listens to CoreAudio events instead of polling, and uses no CPU while idle.

## Requirements

- macOS 14 (Sonoma) or newer
- Xcode Command Line Tools (`xcode-select --install`) for `swiftc` and `make`

## Install

```sh
git clone https://github.com/GyroZepelix/micpin.git
cd micpin
make install
```

This builds `micpin`, copies it to `~/.local/bin` (change with `make install PREFIX=/opt/homebrew`), creates the config if missing, and registers a login agent so it starts automatically.

If `~/.local/bin` is not on your `PATH`, add it, or install to a directory that is.

## Use

```sh
micpin status     # devices, volumes, config, and whether micpin is running
micpin log        # what micpin did and which apps were recording (-f to follow)
micpin stop       # pause, for example to use the headphone mic for a call
micpin start      # resume
micpin restart    # apply config changes
```

Example `micpin status`:

```text
micpin 0.1.0: running (pid = 4242)
Config: ~/.config/micpin/config.toml
  input = ["builtin"], lock_volume = true, volume = 100, log = true

Input devices (* = current default input):
    WF-1000XM6              38%
  * MacBook Pro Microphone  100%   builtin, pinned

Recording from a mic now: nothing
```

Example log:

```text
2026-12-11 19:15:09 input: WF-1000XM6 -> MacBook Pro Microphone
2026-12-11 19:15:12 volume: MacBook Pro Microphone 40% -> 100% (recording: Discord)
```

## Configure

`~/.config/micpin/config.toml`:

```toml
# Input devices in priority order. The first one that is connected becomes
# the default input. "builtin" means the Mac's own microphone.
# Run `micpin status` to see the exact names of your devices.
input = ["builtin"]

# Put the pinned input back to this volume (0-100) when something changes it.
# With lock_volume = false, changes are only logged.
lock_volume = true
volume = 100

# Write events to ~/Library/Logs/micpin.log (see: micpin log).
log = true
```

Entries in `input` match a device name or UID (case-insensitive), or `builtin`. Example: prefer a USB microphone when it is plugged in, otherwise the built-in one:

```toml
input = ["Blue Yeti", "builtin"]
```

Run `micpin restart` after editing.

## Good to know

- micpin only changes the system default input. Apps where you pick a microphone yourself (Zoom, Teams, Meet, Discord) can still use the headphone mic for a call.
- Picking the headphone mic as the system input in System Settings gets undone right away. Run `micpin stop` first.
- With `lock_volume = true`, moving the input volume slider of the pinned mic also snaps back. Change `volume` in the config instead.
- `micpin stop` lasts until `micpin start` or your next login.

## Uninstall

```sh
make uninstall
```

This removes the login agent and the binary. The config (`~/.config/micpin/`) and log (`~/Library/Logs/micpin.log`) stay; delete them if you like.

## License

MIT
