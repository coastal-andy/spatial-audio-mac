# Changelog

## 3.1

* **Direct**, the new standard preset. It plays the stereo mix through Apple's spatial mixer with the tuning file macOS uses for its own spatial audio. Before, the app ran the mixer without that tuning, so Apple's room and speaker angles were missing. The delay drops from about 45 ms to 3 ms.
* **Wide**, for music. macOS does not play stereo on two virtual speakers only: it first upmixes it to 5.1. Wide does the same, with proportions measured on macOS 27, so the sound is less frontal than in Direct. It replaces Studio.
* Switching presets fades for a moment instead of restarting the audio.
* Settings from 3.0 are kept, except that the preset changes to Direct once.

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
