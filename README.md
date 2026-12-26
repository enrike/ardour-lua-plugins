# Ardour Lua plugins

Three audio effects for [Ardour](https://ardour.org), written as Lua DSP scripts. No compiling needed.

| Plugin | File | What it does |
|---|---|---|
| **De-esser (Lua)** | `de-esser.lua` | Attenuates sibilance in the high frequencies. *Listen to Removed* plays only what is being taken out. |
| **Click Grains (Lua)** | `click-grains.lua` | Turns speech into tiny high-frequency clicks separated by silence. |
| **Inverse Gate (Lua)** | `inverse-gate.lua` | Mutes the words and keeps what is between them: breaths, room tone, background noise. |

All of them work on mono, stereo and multichannel tracks. They were tested with Ardour 8.4 and 9.11 on Linux, using synthetic signals and synthetic speech.

## Install

1. Copy the `.lua` files to Ardour's scripts folder. Replace `9` with your major version.
   - Linux: `~/.config/ardour9/scripts/`
   - macOS: `~/Library/Preferences/Ardour9/scripts/`
   - Windows: `%localappdata%\ardour9\scripts\`
2. Restart Ardour. Scripts are only read at startup.
3. Double-click an empty spot in a track's processor box (where the *Fader* is) to open the **Plugin Selector**, and search for `de-ess`, `click` or `inverse`.

Lua plugins never appear in *Window > Plugin Manager*, and re-scanning there does not load them.

**Updating:** Ardour keeps a copy of the script inside each session. After replacing a file, remove the plugin from the track and insert it again to get the new version.

## De-esser

| Control | Purpose | Default |
|---|---|---|
| Frequency | Sibilance is detected and attenuated above this | 5500 Hz |
| Threshold | Lower removes more | -30 dB |
| Ratio | How strongly it attenuates | 4 |
| Max Reduction | Limit, to avoid a lisp | 10 dB |
| Attack / Release | Reaction speed | 1 / 50 ms |
| Listen to Removed | Hear only the removed part | off |
| Listen Gain | Boosts the removed part while listening; does not affect the normal output | 0 dB |

## Click Grains

| Control | Purpose | Default |
|---|---|---|
| Frequency | Everything below is removed | 6000 Hz |
| Threshold | Raise it if background noise makes clicks | -50 dB |
| Sensitivity | Higher makes more clicks | 50 % |
| Length | Duration of each click | 8 ms |
| Min Gap | Shortest silence between clicks | 60 ms |
| Output Gain | Final level | 12 dB |

This is a sound effect, not a privacy tool. Listen to the result before relying on it to hide what someone says.

## Inverse Gate

| Control | Purpose | Default |
|---|---|---|
| Threshold | Anything louder is muted. Set it above the noise and below the voice | -40 dB |
| Lookahead | How long before a word the gate closes | 20 ms |
| Hold | Wait after a word before opening. Lower it to catch shorter gaps | 100 ms |
| Fade | Fade time when opening and closing | 10 ms |
| Output Gain | Boosts what is left. Capped so that Threshold + Output Gain never exceeds 0 dB | 20 dB |

It adds 50 ms of latency, which Ardour compensates for.

## License

Copyright (C) 2026 [ixi-audio.net](https://www.ixi-audio.net)

Free software under the GNU General Public License, version 2 or (at your option) any later version. See [LICENSE](LICENSE).
