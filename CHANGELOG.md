# Changelog

Versions follow [Semantic Versioning](https://semver.org).

## 1.1.0 - 2026-12-25

### New

- **Meet the lyrebird.** It sings during instrumental breaks, naps when nothing
  plays, helps with the setup, and sits in the menu bar when it is quiet. Click it.
- **A new typeface** for lyrics, titles, and headlines: Funnel Display.
- **A new icon:** a lyrebird made of three bars.

### Better

- Friendlier, clearer words when there are no lyrics or nothing is playing.

### Fixed

- The controls could stop working, and "Check Again" did not help, until you pressed
  play in Spotify. Lyrbar now reconnects to the device you were listening on.
- Lyrics that wrap onto a second row could fill in from the bottom row first.

## 1.0.0 - 2026-12-24

The first release as a downloadable app.

### New

- **A real Mac app**, with its own icon, opening at login, and a Homebrew formula.
- **Guided setup** when you first open Lyrbar.
- **Redesigned player** of fixed size, with large lyrics that fill in as they are sung
  and colors from the album cover.
- **More controls:** shuffle, repeat, volume, Liked Songs, the queue, and switching
  devices.
- **Lines appear a moment early**, so you can sing along to songs you don't know.
- **Auto-sync (experimental):** listens along on your Mac and corrects lyrics that are
  clearly off. Needs macOS 26.
- **Fix Lyrics** compares other matches, and excluding a wrong one can be undone.

### Better

- The menu bar item keeps the width you choose and makes room next to the notch
  without flickering.
- Lyrics start at the top of a song and no longer jump back a line.
- Short outages of Spotify or the lyrics service no longer log you out or leave a song
  without lyrics.
