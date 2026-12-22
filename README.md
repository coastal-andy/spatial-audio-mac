<img align="right" width="200" src="icon.png"/>

# Spatial Audio for Mac
Plays the sound of any Mac app as spatial audio: Spotify, YouTube in the browser, videos, games. It aims to sound like the spatial audio of macOS, for all the apps that macOS leaves out.

There is no login, no browser extension and no virtual audio driver.

<img width="320" src="docs/panel.png" alt="The menu bar panel with a map of the virtual speakers, two sliders and the night mode switch"/>

## Atrium
The app has one sound, called Atrium. It follows the steps macOS takes when it spatializes stereo:

* Voices come from a real centre speaker instead of from between two speakers
* Instruments stay where the mix put them, on speakers 49° to the left and right
* Part of the ambience comes from behind your sides
* All of it plays in the room that Apple uses, rendered with your personalized spatial audio profile if you have one

It adds about 45 ms of delay. That is small for video, but can be felt in fast games. Switch those off on the Apps page.

### Is this Dolby Atmos?
No. Apps like Spotify send stereo, and a real Atmos mix contains separate objects that a stereo stream does not have. Real Dolby Atmos works on the Mac in Apple Music and Apple TV, and this app leaves both alone. In Music, turn it on under Settings, Playback, Dolby Atmos.

## Install
Open Terminal, paste this line and press Return:

```bash
curl -fsSL https://raw.githubusercontent.com/coastal-andy/spatial-audio-mac/main/install.sh | bash
```

It downloads the latest release, checks it, puts it in Applications and opens it. Run it again to update. You can [read the script](install.sh) first.

**By hand:** download `SpatialAudio.zip` from the [latest release](https://github.com/coastal-andy/spatial-audio-mac/releases/latest), unzip it and move the app to Applications. The app is not notarized by Apple, so macOS blocks the first start. Go to System Settings, Privacy & Security, scroll down and click *Open Anyway*.

**From source:** `./scripts/build.sh install` needs the Xcode Command Line Tools (`xcode-select --install`).

### Requirements
* macOS 14.4 or later. Apple silicon or Intel, the latter tested in emulation only
* Made for headphones. It also plays on speakers, without Apple's room
* Head tracking needs AirPods Pro, AirPods Max, AirPods (3rd generation or later) or Beats with motion sensors

### Permissions
macOS asks for two permissions:

| Permission | Used for |
| --- | --- |
| System Audio Recording | Receiving the sound of other apps. Nothing is recorded or sent anywhere |
| Motion & Fitness | Head tracking. Optional |

Until the first permission is granted, everything simply plays as usual. Updates keep it. Only the step from 4.0 to a later version asks once more.

## Use
Everything is in the menu bar panel.

* **Hold to hear the original** compares with plain stereo at a similar loudness
* **Immersion** sets how much ambience comes from behind you. 100 % is what macOS uses
* **Warmth** adds up to 6 dB of low end
* **Night mode** makes music at low volume sound as full as at normal volume. See below. Off by default
* **Apps** lists the apps that played something, with a switch for each
* **Automatic, Headphones, Speakers** choose how to render. Change it if a Bluetooth speaker is treated as headphones
* **Head tracking** keeps the sound in place when you turn your head. **Recenter** makes the direction you are facing the front. This also happens by itself after you face another way for a few seconds

### Night mode
The ear loses the lows, and a little of the highs, when music gets quieter. Night mode follows the volume of the Mac and puts them back, using the equal-loudness curves of the ISO 226 standard. It also lifts quiet passages by up to 6 dB, so they do not disappear.

| Volume of the Mac | Lows (50 Hz) | Highs (10 kHz) |
| --- | --- | --- |
| 75 % and more | unchanged | unchanged |
| 62 % | +3 dB | +0.5 dB |
| 50 % | +6 dB | +1 dB |
| 37 % and less | +9 dB | +1.5 dB |

The values compare with the voices. macOS does not tell how loud music really is at your ear, so the app assumes that 75 % is a normal volume. Outputs that hide their volume, such as many displays, get a medium correction.

**Loud songs get quieter with it**, by about 4 dB at half volume. They already use the full range, so the added bass needs room. Turn the volume up a step or two instead of having the bass squashed.

### Apps that are left alone
| What | Why |
| --- | --- |
| Apple Music, Apple TV | They play real Dolby Atmos, which capturing would reduce to stereo |
| FaceTime, Zoom, Teams, Discord, Slack, WhatsApp, Webex, Skype | Voices stay clear |
| Any app while it uses the microphone | Covers calls in a browser tab |
| Logic Pro, GarageBand, Final Cut Pro, Ableton Live | Mixing needs the real signal without delay |
| Apps that play on another output than the Mac's | Their sound stays where you sent it |
| System sounds and Siri | They are not part of an app |

All but the last two can be changed on the Apps page.

If macOS's own *Spatialize Stereo* is on for an app, turn it off or switch the app off here. Otherwise the effect may be applied twice.

## How it works
1. A Core Audio process tap receives the output of the captured apps and silences the original while this app is reading it. If this app quits, the others are audible again.
2. `Upmixer.c` compares left and right in each frequency band and spreads the sound over 5.1 channels. macOS does the same before it renders stereo. The code here is new; its proportions were measured by playing test signals through the upmix of macOS 27, and tests pin them.
3. `Engine.c` renders those channels with Apple's public `AUSpatialMixer`, set up with `aumx-3dem-appl-headphone-general-stereo.aupreset`. This file is part of macOS and is read at run time. It holds the speaker angles, the room and the tone. Its place is not documented, so without it the mixer runs with its plain settings.
4. The loudness is matched to the original, and very loud songs are turned down slightly, so peaks are not squashed.
5. `Night.c` is night mode. It works on the finished sound, so directions and room stay the same, and it sees the music 40 ms ahead, so it is ready before a loud part arrives. While it is off, or the volume is normal, every sample is identical to the sound without it. A test compares this with the version from before night mode.

## Problems
* **"Permission needed" although it is allowed:** remove the app from the list under Privacy & Security, Screen & System Audio Recording, then open it again.
* **One app is silent:** switch it off on the Apps page. Some protected streams may not allow capturing.
* **Anything else:** `log stream --level info --predicate 'subsystem == "io.github.spotifyspatialaudio"'` shows what the app is doing.

## Development
`./scripts/test.sh` runs the tests. One of them needs the git history, so use a full clone. `./scripts/make-certificate.sh` creates a signing certificate, so your own builds keep the audio permission too. `./scripts/release.sh` tests, builds for both processors and publishes the version in `Resources/Info.plist`.

| Folder | Contents |
| --- | --- |
| `Sources/SpatialCore` | Upmixer, render engine and night mode in C. Its own code takes no locks and allocates no memory on the audio thread |
| `Sources/SpotifySpatialAudio` | Capture, app rules, volume, head tracking and the menu bar panel in Swift |
| `Tests` | Audio, app rule and panel tests |

[CHANGELOG.md](CHANGELOG.md) explains what changed and why.

## Credits
Based on [Spotify Spatial Audio](https://github.com/DervexDev/SpotifySpatialAudio) by Dervex, which had the original idea and the icon. Licensed under the [Apache License 2.0](LICENSE.md). Not affiliated with Apple, Dolby or Spotify.
