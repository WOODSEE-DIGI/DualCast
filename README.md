<p align="center">
  <img src="Resources/AppIcons/icon-dualcast-1024.png" alt="DualCast icon" width="128" height="128">
</p>

# DualCast

Dual-display NDI screen capture for macOS — send two displays as separate NDI
sources over your network. Works with any NDI-capable receiver (OBS, Meld,
NDI Studio Monitor, etc.) with no extra software required.

[**Download DualCast 0.4.0**](https://github.com/WOODSEE-DIGI/DualCast/releases/download/v0.4.0/DualCast-0.4.0.dmg) · [License](LICENSE) · [Source on GitHub](https://github.com/WOODSEE-DIGI/DualCast)

<p align="center">
  <img src="images/dualcast-displays.png" alt="DualCast sending two displays as NDI sources with live stats" width="720">
</p>

```
┌──────────────┐   2× NDI 1440p30   ┌───────────────────┐
│   DualCast   │ ─────────────────► │  OBS / Meld / NDI │
│ (coding Mac) │  Studio Display +  │  Studio Monitor   │
│              │       BenQ         │                   │
└──────────────┘                    └───────────────────┘
```

## Features

- Each display is a separate NDI source — zero-config discovery via mDNS
- System audio (48 kHz stereo FLTP) bundled with one stream
- Content-adaptive frame delivery: static screens use near-zero bandwidth
- Live previews, per-source fps/receiver stats, and LIVE/PREVIEW tally badges
- Auto-start on login with automatic retry and reconnect
- Cameras can also be sent as NDI sources alongside displays
- libndi is bundled — no NDI runtime install required

<p align="center">
  <img src="images/dualcast-cameras.png" alt="DualCast Displays and Cameras lists with NDI names" width="480">
</p>

## DualCast Switcher

The repo also includes **DualCast Switcher**, a companion app for a streaming
Mac. It receives both NDI sources and exposes them to Meld / OBS as:

- **Two separate video sources** (`DualCast Display 1` / `DualCast Display 2`) —
  a CoreMediaIO camera system extension giving Meld and OBS both NDI feeds as
  independent webcams at the same time. Video switching happens **in Meld**
  (choosing which camera/layer is live); Switcher does not switch Meld's video.
- **One virtual audio input device** (`DualCast Audio (Virtual)`) — an
  input-only CoreAudio HAL driver carrying the active slot's NDI audio as
  ordinary 48 kHz stereo PCM. Selecting a slot (PROGRAM, ⌃⌥⌘1 / ⌃⌥⌘2 /
  ⌃⌥⌘3) chooses **which display's audio** is sent through this device.
- **One NDI output** (`DualCast Active Display`, optional) and **Syphon
  output** — re-broadcast the active slot for NDI or Syphon receivers such as
  OBS, if you prefer to switch video upstream instead of in Meld.

Switcher **never plays audio to the speakers** and never changes your system
volume or mute. Its only audio output is the virtual input device, so all level,
mute, and monitoring control lives in the receiving app (Meld's Audio Mixer,
OBS, etc.).

<p align="center">
  <img src="images/dualcast-switcher.png" alt="DualCast Switcher with two slots, cameras active, and virtual audio" width="720">
</p>

```
┌──────────────┐  2× NDI   ┌───────────────────┐   DualCast Display 1/2  ┌─────────────┐
│   DualCast   │ ────────► │ DualCast Switcher │ ───── (both feeds)      ►│             │
│ (coding Mac) │           │  (streaming Mac)  │   DualCast Audio        │ Meld / OBS  │
│              │           │   ⌃⌥⌘1 / ⌃⌥⌘2     │ ───── (active slot)     ►│             │
└──────────────┘           └───────────────────┘   DualCast Active Display│             │
                                                   (optional NDI output) └─────────────┘
```

### Switcher features

- Global hotkeys: ⌃⌥⌘1 (Slot A), ⌃⌥⌘2 (Slot B), ⌃⌥⌘3 (toggle) — select which
  display's audio rides `DualCast Audio (Virtual)`, usable directly from Stream
  Deck "Hotkey" actions with no plugin needed
- Source assignments and the active audio slot persist across restarts, with
  automatic reconnect when an NDI source disappears and returns
- Virtual camera activation state is read from the actual OS devices and shown
  live in the UI ("Cameras Active" / "Activate Cameras")
- Optional NDI output (`DualCast Active Display`) and Syphon output of the
  active slot for Syphon-compatible apps

## Requirements

- macOS 14.0 or later, Apple Silicon or Intel
- Both Macs on the same (preferably gigabit, wired) network
- Screen Recording permission on the Mac running DualCast
- For the virtual audio input device on the receiving Mac: **Microphone**
  permission granted to Meld/OBS, and AMFI/SIP enabled so macOS can show the
  permission prompt (booting with `amfi_get_out_of_my_way=1` suppresses all
  new TCC prompts and denies microphone access to every app)
- Any NDI-capable receiver: Meld Studio, OBS + obs-ndi/DistroAV,
  NDI Studio Monitor, …

## Setup

1. **Coding Mac:** launch DualCast, grant screen recording when prompted,
   press **Start All**. Each display appears on the network as
   `YOURMAC (DualCast <Display Name>)`.
2. **Streaming software:** add each DualCast source directly as an NDI input,
   or use DualCast Switcher below.

### With DualCast Switcher

1. **Streaming Mac:** launch DualCast Switcher, assign Slot A/B to the two
   sources, press **Start** (auto-starts on later launches).
2. **Video in Meld:** click **Activate Cameras** once if the UI shows it —
   the button reads **Cameras Active** whenever `DualCast Display 1` and
   `DualCast Display 2` are already enabled by the OS. Add both as camera
   sources in Meld/OBS; switch between them there as separate layers/scenes.
3. **Virtual audio input (one-time install):**
   ```sh
   sudo ./Scripts/install-audio-driver.sh
   ```
   This builds and installs the input-only `DualCastAudioDriver.driver` and
   restarts `coreaudiod`. Allow **Microphone** access when Meld/OBS asks.
   In **Meld → Audio Mixer → + → Input Devices**, choose
   **DualCast Audio (Virtual)**; use Meld's fader, MUTE, and CUE to control it.
   Use Switcher's **Select** / **Toggle** buttons (or ⌃⌥⌘1 / ⌃⌥⌘2 / ⌃⌥⌘3) to
   choose which display's audio feeds that track.
4. **NDI output (optional):** add `STREAMINGMAC (DualCast Active Display)` as
   an NDI source in OBS or another NDI receiver if you want the active slot
   re-broadcast as a single NDI stream.
5. **Stream Deck:** add the built-in **System → Hotkey** action
   with ⌃⌥⌘1 and ⌃⌥⌘2 on two keys to pick the audio slot. No plugin needed.

<p align="center">
  <img src="images/dualcast-in-meld.png" alt="DualCast virtual cameras and audio as sources in Meld Studio" width="960">
</p>

## Building from source

```sh
brew install xcodegen
xcodegen generate
xcodebuild -scheme DualCast -configuration Release build
```

To also build the Switcher and the virtual audio driver:

```sh
xcodebuild -scheme DualCastSwitcher -configuration Release build
xcodebuild -scheme DualCastAudioDriver -configuration Release build
```

## License

PolyForm Noncommercial 1.0.0 — free for personal/noncommercial use.
See [LICENSE](LICENSE).

NDI® is a registered trademark of the Vizrt Group. This product bundles the
NDI runtime (see `Vendor/NDI/libndi_licenses.txt`) and is not affiliated with
or endorsed by Vizrt.
