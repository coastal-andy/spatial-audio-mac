<img align="right" width="200" src="icon.png"/>

# Spatial Audio for Mac
Plays the sound of any Mac app as spatial audio: Spotify, YouTube in the browser, videos, games. With head tracking on AirPods and Beats, and your personalized spatial audio profile if you have one.

There is no login, no browser extension and no virtual audio driver.

<img width="320" src="docs/panel.png" alt="The menu bar panel with a map of the virtual speakers, presets and sliders"/>

## Is this Dolby Atmos?
Not by itself. Apps like Spotify send stereo, and a real Atmos mix contains separate objects that a stereo stream does not have. For those apps this one offers two ways to make the sound spatial. **Direct** and **Wide** play the stereo mix through Apple's spatial mixer with the tuning that macOS uses for its own spatial audio. The other presets split the mix into voice, instruments and ambience and place them on the 7.1.4 speaker layout Atmos uses.

**Real Dolby Atmos** works on the Mac in Apple Music and Apple TV. macOS renders it for AirPods with head tracking, so this app leaves both alone. In Music, turn it on under Settings, Playback, Dolby Atmos.

## Requirements
* macOS 14.4 or later
* Any headphones or speakers. Head tracking needs AirPods Pro, AirPods Max, AirPods (3rd generation or later) or Beats with motion sensors

## Install
Needs the Xcode Command Line Tools (`xcode-select --install`).

```bash
./scripts/build.sh install
```

This builds the app, puts it in Applications and opens it. Run it again to update. macOS asks for two permissions:

| Permission | Used for |
| --- | --- |
| System Audio Recording | Receiving the sound of other apps. Nothing is recorded or sent anywhere |
| Motion & Fitness | Head tracking. Optional |

Until the first permission is granted, everything simply plays as usual.

## Use
Everything is in the menu bar panel.

* **Hold to hear the original** compares with plain stereo at the same loudness
* **Direct** is the standard: two virtual speakers in Apple's own room, with almost no delay
* **Wide** is made after the way macOS spatializes stereo: voices come from a centre speaker, and part of the ambience from behind your sides. Best for music
* **Immersive, Cinema, Live** spread the music over twelve virtual speakers around and above you
* **Immersion** scales the surround speakers, **Height** the ceiling speakers. They are greyed out where a preset has none
* **Warmth** adds up to 6 dB of low end. At 0 % the tone is left as it is
* **Apps** lists the apps that played something, with a switch for each
* **Automatic, Headphones, Speakers** choose how to render. Change it if a Bluetooth speaker is treated as headphones
* **Recenter** makes the direction you are facing the front. This also happens by itself after you face another way for a few seconds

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

If macOS's own *Spatialize Stereo* is on in Control Center, turn it off. Otherwise the effect may be applied twice.

## How it works
1. A Core Audio process tap receives the output of the captured apps and silences the original while this app is reading it. If this app quits, the others are audible again.
2. **Direct:** the stereo signal goes straight to `AUSpatialMixer`, set up with `aumx-3dem-appl-headphone-general-stereo.aupreset`. This file is part of macOS and is read at run time. It holds the speaker angles, the room and the tone of Apple's spatial audio. Its place is not documented, so without it the mixer runs with its plain settings.
3. **Wide:** macOS upmixes stereo to 5.1 before it uses the same tuning file. `Upmixer.c` does this with its own code. Its proportions were measured on macOS 27 and are pinned by tests.
4. **Other presets:** `Upmixer.c` compares left and right in each frequency band. Shared sound goes to the centre, hard-panned sound to the sides, and unrelated sound (reverb, pads, room) to the side, rear and ceiling speakers. Bass stays in front. `AUSpatialMixer` renders the 12 channels, and the tonal balance is matched to the original.
5. `Engine.c` matches the loudness to the original in every preset, and turns very loud songs down slightly, so peaks are not squashed.

Direct adds about 3 ms of delay. The other presets add about 45 ms, which can be felt in fast games.

## Problems
* **"Permission needed" although it is allowed:** remove the app from the list under Privacy & Security, Screen & System Audio Recording, then open it again.
* **One app is silent:** switch it off on the Apps page. Some protected streams may not allow capturing.
* **Anything else:** `log stream --level info --predicate 'subsystem == "io.github.spotifyspatialaudio"'` shows what the app is doing.

## Development
`./scripts/test.sh` runs the audio, app rule and panel tests.

| Folder | Contents |
| --- | --- |
| `Sources/SpatialCore` | Upmixer and render engine in C. Its own code takes no locks and allocates no memory on the audio thread |
| `Sources/SpotifySpatialAudio` | Capture, app rules, head tracking and the menu bar panel in Swift |
| `Tests` | Audio, app rule and panel tests |

[CHANGELOG.md](CHANGELOG.md) explains what changed since version 1 and why.

## Credits
Based on [Spotify Spatial Audio](https://github.com/DervexDev/SpotifySpatialAudio) by Dervex, which had the original idea and the icon. Licensed under the [Apache License 2.0](LICENSE.md). Not affiliated with Apple, Dolby or Spotify.
