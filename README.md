<p align="center">
  <img src="Resources/AppIcons/icon-dualcast-1024.png" alt="DualCast icon" width="128" height="128">
</p>

# DualCast

**Two displays in any streaming app. No NDI support needed.**

[**Download DualCast 0.4.0**](https://github.com/WOODSEE-DIGI/DualCast/releases/download/v0.4.0/DualCast-0.4.0.dmg) · [Website](https://fusv.dev/dualcast/) · [License](LICENSE) · [Source on GitHub](https://github.com/WOODSEE-DIGI/DualCast)

**Two apps, sender and receiver.** DualCast sends both of your Mac's displays
(and cameras) over the network; DualCast Switcher receives them and creates
**virtual webcams and a virtual microphone** that ordinary streaming software
sees as normal devices — no NDI plugin, no NDI-compatible app required.
**libndi is bundled**, so there's no runtime to install.

macOS 14+ · Apple Silicon or Intel · Swift · PolyForm Noncommercial 1.0.0

## What it is

DualCast is a matched sender/receiver pair for using a second Mac's displays in
your stream. The **DualCast sender** runs on the Mac whose displays you want to
send and puts each display (plus any connected cameras) on the network over NDI
— no extra software to buy. The **DualCast Switcher receiver** runs on the Mac
doing the streaming and turns those feeds into OS-level virtual devices: two
webcams and one microphone input.

That's the point: your streaming app never needs to understand NDI. Meld Studio,
OBS, Zoom, or anything else that can pick a camera and a mic gets both displays
and the audio as ordinary inputs.[¹](#audio-footnote) Switcher selects which
display's audio feeds the virtual mic, without ever playing to your speakers or
touching your system volume.

1. Two video feeds run concurrently, but only **one display's audio** passes
   through to the streaming software at a time. Switcher's active slot
   (PROGRAM, ⌃⌥⌘1 / ⌃⌥⌘2 / ⌃⌥⌘3) determines which of the two feeds' audio rides
   the single virtual microphone input.

## Highlights

- **Two apps, one workflow** — sender on the Mac with the displays, Switcher
  receiver on the streaming Mac; virtual cameras and audio appear natively in
  your streaming software.
- **Works with non-NDI apps** — video shows up as two standard webcams and audio
  as a standard microphone input. No NDI plugin in Meld, OBS, or Zoom.
- **Displays and cameras** — send both displays and connected cameras as
  separate sources, managed in collapsible Displays and Cameras sections.
- **Content-adaptive delivery** — static screens use near-zero bandwidth over
  the network.
- **Live preview & stats** — per-source fps/receiver stats and LIVE/PREVIEW
  tally badges.
- **Auto-start on login** — automatic retry and reconnect.
- **No runtime install** — NDI transport (libndi) is bundled. No separate NDI
  runtime download.

## DualCast Switcher: the receiver

Switcher receives the sender's feeds and exposes them to any streaming software as:

- **Two separate video sources** (`DualCast Display 1` / `DualCast Display 2`) —
  a CoreMediaIO camera system extension giving both NDI feeds as independent
  webcams at the same time. Video switching happens *in Meld* (choosing which
  camera/layer is live); Switcher does not switch Meld's video.
- **One virtual audio input device** (`DualCast Audio (Virtual)`) — an
  input-only CoreAudio HAL driver carrying the active slot's NDI audio as
  ordinary 48 kHz stereo PCM. Selecting a slot chooses which display's audio
  feeds that device.
- **Optional NDI & Syphon outputs** (`DualCast Active Display`) — re-broadcast
  the active slot upstream for NDI or Syphon receivers such as OBS, if you
  prefer to switch video there instead.

Switcher **never plays audio to the speakers** and never changes your system
volume or mute. All level, mute, and monitoring control lives in the receiving
app.

**Global hotkeys:** ⌃⌥⌘1 (Slot A), ⌃⌥⌘2 (Slot B), ⌃⌥⌘3 (toggle) — usable
directly from Stream Deck "Hotkey" actions with no plugin needed.

**Persistent state:** source assignments and active audio slot survive
restarts, with automatic reconnect.

**Live camera status:** reads actual OS devices to show "Cameras Active" /
"Activate Cameras" in the UI.

## Requirements

- macOS 14.0 or later, Apple Silicon or Intel
- Both Macs on the same (preferably gigabit, wired) network
- Screen Recording permission on the Mac running DualCast
- For the virtual audio input device on the receiving Mac: **Microphone**
  permission granted to Meld/OBS, and AMFI/SIP enabled so macOS can show the
  permission prompt (booting with `amfi_get_out_of_my_way=1` suppresses new TCC
  prompts and denies microphone access to every app)
- Any streaming software that can select a camera and a microphone — NDI
  support not required (Meld Studio, OBS, Zoom, etc.)

## Setup

### Sender Mac

1. Launch DualCast and grant Screen Recording permission when prompted.
2. Press **Start All**. Each display appears on the network as its own source;
   add connected cameras from the Cameras section if desired.

### Streaming Mac (DualCast Switcher)

1. Launch DualCast Switcher, assign Slot A/B to the two sources, press **Start**
   (auto-starts on later launches).
2. **Video in your streaming app:** click **Activate Cameras** once if shown,
   then pick `DualCast Display 1` and `DualCast Display 2` as ordinary camera
   sources in Meld/OBS/whatever you use, and switch between them there as layers
   or scenes. No NDI support in the app needed.
3. **Virtual audio input (one-time install):** run
   `sudo ./Scripts/install-audio-driver.sh` from the repo to build and install
   the input-only `DualCastAudioDriver.driver` and restart `coreaudiod`. Allow
   **Microphone** access when Meld/OBS asks, then choose
   **DualCast Audio (Virtual)** in Meld → Audio Mixer → + → Input Devices. Use
   Switcher's **Select** / **Toggle** buttons or ⌃⌥⌘1 / ⌃⌥⌘2 / ⌃⌥⌘3 to choose
   which display's audio feeds that track.
4. **Optional NDI output:** add `STREAMINGMAC (DualCast Active Display)` as an
   NDI source in OBS or another receiver if you want the active slot
   re-broadcast as a single NDI stream.
5. **Stream Deck:** add the built-in **System → Hotkey** action with ⌃⌥⌘1 and
   ⌃⌥⌘2 on two keys to pick the audio slot. No plugin needed.

## Screenshots

<p align="center">
  <img src="images/dualcast-displays.png" alt="DualCast sending two displays as NDI sources with live stats" width="720">
</p>
<p align="center">
  <img src="images/dualcast-cameras.png" alt="DualCast Displays and Cameras lists with NDI names" width="480">
</p>
<p align="center">
  <img src="images/dualcast-switcher.png" alt="DualCast Switcher with two slots, cameras active, and virtual audio" width="720">
</p>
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

[PolyForm Noncommercial 1.0.0](LICENSE) — free for personal/noncommercial use.
Commercial use requires a separate license.

NDI® is a registered trademark of the Vizrt Group. This product bundles the NDI
runtime (see `Vendor/NDI/libndi_licenses.txt`) and is not affiliated with or
endorsed by Vizrt.
