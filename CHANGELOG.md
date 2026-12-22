# Changelog

## Unreleased

* **Night mode**, a switch in the panel that is off by default. Music at low volume sounds as full as at normal volume: more lows and slightly more highs, following the equal-loudness curves of ISO 226 and the volume of the Mac, and quiet passages come up by as much as 6 dB.
* Loud songs get quieter while it works, because the added bass needs room below full scale. The alternative would be a limiter that squashes it.
* Atrium itself is unchanged. With night mode off, the sound is identical to 4.0.1.
* The same music now always gives exactly the same result. Before, the last bit could change with the place in memory, far below anything audible, and one test failed at random because of it.

## 4.0.1

* Updates keep the audio permission. Every version is now signed with the same certificate, so macOS recognises an update as the same app. Coming from 4.0 or earlier, it asks one last time.

## 4.0

One sound instead of five presets: **Atrium**.

* Version 3 ran Apple's spatial mixer with plain settings. macOS runs the same mixer with a tuning file that adds the room, the speaker angles and the tone. The app now loads that file.
* macOS also does not play stereo on two virtual speakers only. It first spreads it over 5.1 channels. The app does the same with its own code, with proportions measured on macOS 27. This is what makes the sound open and not just frontal.
* The presets Studio, Immersive, Cinema and Live, the 7.1.4 upmix, the synthetic reverb and the Height control are gone. By ear, none of them came close to the new sound. Commit `e325b23` still has them, together with a mode that has almost no delay.
* The sound no longer starts too loud and settles later.
* About 600 lines of code fewer.
* Ready-made downloads for Apple silicon and Intel Macs, and a one-line installer.

## 3.0

A rewrite. The app no longer depends on Safari, the Spotify API or a Spotify login, and works with every app on the Mac.

### Why a rewrite
Version 1 waited for a "now playing" signal from Apple's private MediaRemote framework, then used the Spotify API to move playback to the Spotify web player in Safari, which macOS can play as spatial audio. Three parts of that chain are broken:

* Since macOS 15.4, MediaRemote no longer answers apps that are not from Apple, so the app never noticed that music was playing (issue 1).
* Spotify rejects the login address the app used, `http://localhost`, as insecure (issue 2).
* The Xcode project and the Spotify client ID were not part of the repository, so it could not be built (issue 3).

### New
* Captures the sound of other apps with a Core Audio process tap. Nothing is recorded or sent anywhere.
* Splits stereo into voice, instruments and ambience, and places them on a virtual 7.1.4 speaker setup.
* Renders with Apple's spatial mixer, with your personalized spatial audio profile if you have one, and with head tracking on AirPods and Beats.
* Keeps the loudness and the tonal balance of the original.
* A menu bar panel with four presets, sliders for immersion, height and warmth, a comparison with the original, and a switch for each app.
* Leaves apps alone that play real Dolby Atmos (Apple Music, Apple TV), calls, any app that uses the microphone, and music and video editors.
* Builds with one command and only the Command Line Tools. Automated tests cover the audio engine, the app rules and the panel.

### Removed
* The Safari and Spotify API code (`CLI/`, `App/`), including the prebuilt `ssa-core` binary. It remains in the git history.

### Problems found and fixed on the way
* **Thin bass.** The low-frequency channel lagged behind the other speakers and cancelled part of the bass: 3 dB at 63 Hz, 11 dB in the Cinema preset. It is now in step, and an equaliser keeps the long-term spectrum of the original.
* **Squashed loud songs.** Twelve speakers add up to higher peaks than the original had, so the limiter worked all the time. Loud songs are now turned down slightly instead.
* **Silence without permission.** macOS delivers silence instead of an error when capturing is not allowed. The app therefore never replaces an app's own sound before it has really heard it.
* **Moving panel.** The system's segmented control grew with each update and pushed the panel sideways while a slider was dragged. It has been replaced.
