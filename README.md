<div align="center">

<img src="docs/images/banner.png" width="100%" alt="Little music notes playing on a bandstand at night, under a striped awning shaped like an equalizer curve">

<img src="docs/images/icon.png" width="112" alt="Bandstand app icon">

# Bandstand

**A free, open-source equalizer for everything your Mac plays.**

Shape the sound, give each app its own volume, and add bass, reverb, rooms, 3D or that slowed feeling.<br>
No audio driver, no account, no ads. Just a tiny concert in your menu bar. 🎪

[![Latest release](https://img.shields.io/github/v/release/MasterCryptoLord/Bandstand---OPEN-SOURCE-EQMAC-ALTERNATIVE?label=release&color=DB5440)](https://github.com/MasterCryptoLord/Bandstand---OPEN-SOURCE-EQMAC-ALTERNATIVE/releases/latest)
[![Tests](https://img.shields.io/github/actions/workflow/status/MasterCryptoLord/Bandstand---OPEN-SOURCE-EQMAC-ALTERNATIVE/tests.yml?branch=main&label=tests&color=1E5243)](https://github.com/MasterCryptoLord/Bandstand---OPEN-SOURCE-EQMAC-ALTERNATIVE/actions/workflows/tests.yml)
![macOS 14.4 or later](https://img.shields.io/badge/macOS-14.4%2B-12332B)
![Apple silicon and Intel](https://img.shields.io/badge/Apple%20silicon%20%26%20Intel-universal-12332B)
[![MIT license](https://img.shields.io/badge/license-MIT-E3B04B)](LICENSE)

[Install](#install) · [Features](#features) · [How it works](#how-it-works) · [Alternatives](#bandstand-and-the-alternatives) · [FAQ](#faq) · [Build](#build-from-source)

<br>

<img src="docs/images/parametric.png" width="900" alt="Bandstand's parametric equalizer in dark mode, with app volumes, effects and output controls below the curve">

</div>

## Install

You need macOS 14.4 Sonoma or later. Paste this into Terminal:

```bash
curl -fL https://github.com/MasterCryptoLord/Bandstand---OPEN-SOURCE-EQMAC-ALTERNATIVE/releases/latest/download/Bandstand.zip -o /tmp/Bandstand.zip && { pkill -x Bandstand; mkdir -p ~/Applications; rm -rf ~/Applications/Bandstand.app; ditto -x -k /tmp/Bandstand.zip ~/Applications && open ~/Applications/Bandstand.app; }
```

It goes in the Applications folder inside your home folder. Run the same line again to update.

When Bandstand opens, click **Allow audio access**. macOS calls this permission *System Audio Recording*, because an equalizer has to hear the sound before it can change it. Nothing is recorded.

<details>
<summary><b>Prefer to download it yourself?</b></summary>

<br>

1. Download `Bandstand.zip` from the [latest release](https://github.com/MasterCryptoLord/Bandstand---OPEN-SOURCE-EQMAC-ALTERNATIVE/releases/latest) and open it.
2. Move Bandstand to your Applications folder and open it.
3. Bandstand is not notarized by Apple, so macOS will stop it the first time. Go to **System Settings > Privacy & Security** and click **Open Anyway**.

You can also [build it from source](#build-from-source).

</details>

## Features

### 🎚️ An equalizer with three levels of fuss

| Mode | What you get |
|---|---|
| **Simple** | Bass, middle and treble. Done. |
| **Graphic** | 10 or 31 sliders, solved together so the curve you draw is the curve you hear. |
| **Parametric** | Up to 64 bands: bells, shelves, cuts and more, each with its own frequency, gain and Q. |

Drag the curve itself in any mode. Start from a built-in preset, save your own, or find a correction for your headphones in the [AutoEq](https://github.com/jaakkopasanen/AutoEq) collection. Equalizer APO and AutoEq text files can be imported, and your EQ can be exported the same way.

### 🎻 Five effects, five switches

Every effect is independent, so any mix of them works.

| Effect | What it does |
|---|---|
| **Bass** | Lifts the lowest notes, moves the EQ's bass with it, and adds overtones so small speakers can join in. |
| **Reverb** | A smooth echo tail. You choose how much and how long, up to 8 seconds. |
| **Room** | Puts the music in a studio, living room, large room, concert hall or cathedral. |
| **3D** | Moves the sound out of your head and around you. Best on headphones. |
| **Slowed** | Deepens the pitch of live sound. Open a song to truly slow it down, then save your version with the EQ and effects baked in. |

**Slowed + Reverb?** Turn on both. You know what to do. 🌙

### 🎛️ A mixer for your apps and outputs

- **Every app gets a volume slider**, a mute button and an EQ switch, so calls can stay plain while music gets the good stuff.
- **Every output keeps its own settings.** Headphones and speakers each remember their EQ and effects.
- **The extras:** up to 12 dB of boost, balance, stereo width and crossfeed.
- **Clip guard** holds back peaks before they distort, and **Auto headroom** makes space for big boosts.
- **Hear original** (`⌘B`) compares before and after without touching your settings.

<table>
  <tr>
    <td width="68%"><img src="docs/images/simple.png" alt="Simple mode in light mode with bass, middle and treble sliders"></td>
    <td width="32%" rowspan="2"><img src="docs/images/menu.png" alt="The menu bar panel with volume, effects and app sliders"></td>
  </tr>
  <tr>
    <td><img src="docs/images/graphic.png" alt="Graphic mode in dark mode with 31 sliders"></td>
  </tr>
</table>

## How it works

Many Mac equalizers install a virtual audio device and route your sound through it. Bandstand uses **Core Audio process taps**, which Apple added in macOS 14, so there is nothing to install in your system.

```mermaid
flowchart LR
    A["🎵 Your apps"] -->|Core Audio tap| B["App volumes"]
    B --> C["Slowed"]
    C --> D["Equalizer"]
    D --> E["Reverb, Room, 3D"]
    E --> F["Bass"]
    F --> G["Balance, width, boost"]
    G --> H["Clip guard"]
    H --> I["🎧 Your headphones"]
```

1. macOS hands Bandstand each app's sound and mutes the original, so you never hear it twice.
2. A real-time engine in C++ shapes it. It never waits on a lock or asks for memory while audio is playing, which is how clicks and dropouts are avoided.
3. The result goes straight to the output you were already using.

If Bandstand quits, macOS goes back to playing sound normally. There is no driver left behind.

## Privacy

Bandstand has no account, no analytics and no ads. Your audio is processed on your Mac and is never recorded or sent anywhere. Its only network requests go to GitHub, to fetch the headphone list and the correction you pick, and only when you open that window.

## Bandstand and the alternatives

Looking for a **free eqMac alternative**, or an **open-source alternative to SoundSource or Boom 3D**? Here is an honest look at the neighbourhood.

| | Price | Open source | Equalizer | Headphone correction | App volumes | Needs macOS |
|---|---|---|---|---|---|---|
| **Bandstand** | Free | Yes, MIT | Simple, 10 or 31 bands, parametric | Yes | Yes | 14.4+ |
| [**eqMac**](https://eqmac.app) | Free, or Pro from $3 a month or $40 once | Version 1.3.2 only | Simple and 10 bands free, parametric in Pro | Yes | Pro | 10.13+ |
| [**SoundSource**](https://rogueamoeba.com/soundsource/) | Paid, free trial | No | 10 bands, plus Audio Unit plugins | Yes | Yes | 15+ |
| [**Boom 3D**](https://globaldelight.com/boom/) | Paid, 15-day trial | No | 10 or 31 bands | Yes | Yes | 12+ |
| [**FineTune**](https://github.com/ronitsingh10/FineTune) | Free | Yes, GPL-3.0 | 10 bands | Yes | Yes | 15+ |
| [**Background Music**](https://github.com/kyleneideck/BackgroundMusic) | Free | Yes, GPL-2.0 | None listed | None listed | Yes | 10.13+ |

<sub>Taken from each project's own website or README on 1 January 2027. Spotted something out of date? Please [open an issue](https://github.com/MasterCryptoLord/Bandstand---OPEN-SOURCE-EQMAC-ALTERNATIVE/issues).</sub>

**When another app suits you better:**

- **You send different apps to different speakers:** SoundSource and FineTune can do that. Bandstand can't yet.
- **You use Audio Unit plugins:** try SoundSource or eqMac Pro.
- **Your Mac runs macOS 13 or earlier:** try eqMac, Boom 3D or Background Music.
- **You want your music to pause by itself:** that is Background Music's party trick.
- **You are on Windows or Linux:** look at [Equalizer APO](https://sourceforge.net/projects/equalizerapo/) or [Easy Effects](https://github.com/wwmm/easyeffects).

## FAQ

<details>
<summary><b>Is there a free, open-source alternative to eqMac?</b></summary>

<br>

Yes, you are looking at one. Bandstand is a separate app written from scratch. It includes a parametric equalizer, per-app volume and room effects, all free under the MIT license.

</details>

<details>
<summary><b>Does it work with Spotify, Apple Music, YouTube and games?</b></summary>

<br>

It works on the sound macOS plays, whichever app it comes from, browsers included. If an app behaves oddly, switch off its **EQ** button and please open an issue.

</details>

<details>
<summary><b>Does it work with AirPods, HDMI or USB audio?</b></summary>

<br>

It is designed to follow whichever output you choose in macOS. So far it has been tested mostly on wired headphones, so reports about Bluetooth, HDMI and USB are especially welcome.

</details>

<details>
<summary><b>Does it work on Intel Macs?</b></summary>

<br>

The download includes an Intel version, but it has not been tried on a real Intel Mac yet. If you have one, please [tell us how it goes](https://github.com/MasterCryptoLord/Bandstand---OPEN-SOURCE-EQMAC-ALTERNATIVE/issues).

</details>

<details>
<summary><b>Can I run it together with eqMac or another equalizer?</b></summary>

<br>

Use one at a time, or your sound gets equalized twice. Bandstand tells you if it sees eqMac running.

</details>

<details>
<summary><b>Why isn't it in the Mac App Store?</b></summary>

<br>

It uses two private macOS calls: one checks the audio permission, the other finds which app a browser helper belongs to. Both have fallbacks, but the App Store does not allow them.

</details>

<details>
<summary><b>How do I remove it?</b></summary>

<br>

Quit Bandstand and move it to the Trash. Your settings are in `~/Library/Application Support/Bandstand`, which you can delete too. There is nothing else to clean up.

</details>

## Build from source

You need macOS 14.4 or later and Xcode 16 or later.

```bash
git clone https://github.com/MasterCryptoLord/Bandstand---OPEN-SOURCE-EQMAC-ALTERNATIVE.git bandstand
```

```bash
cd bandstand && ./scripts/test.sh && ./scripts/build-app.sh && open dist/Bandstand.app
```

Bandstand is written in Swift, SwiftUI and C++ with no third-party code.

| Path | Contents |
|---|---|
| `Sources/BandstandDSP` | The real-time audio engine: filters, effects, rooms, clip guard |
| `Sources/BandstandCore` | Settings, presets, graphic EQ solver, import and export |
| `Sources/Bandstand` | The app, and the Core Audio tap in `TapEngine.swift` |
| `Tests` | Tests for the engine, settings and every effect |
| `scripts` | Build, test, icon and banner |

`Bandstand --snapshot <folder>` draws every screen with sample content. That is how the pictures above are made.

## Contributing

Bug reports, ideas and pull requests are all welcome on stage. Start with [CONTRIBUTING.md](CONTRIBUTING.md). If Bandstand makes your music happier, a ⭐ helps other people find it.

## Credits and license

Bandstand is available under the [MIT License](LICENSE). Headphone corrections come from [AutoEq](https://github.com/jaakkopasanen/AutoEq) by Jaakko Pasanen, also under MIT, and are downloaded only when you ask for one.

---

<sub>Bandstand is an independent project. It is not affiliated with or endorsed by the makers of eqMac, SoundSource, Boom 3D, FineTune, Background Music or any other app named here. Those names belong to their owners and are used only to compare. It contains none of their code or artwork.</sub>
