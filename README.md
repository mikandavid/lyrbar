<div align="center">

<img src="docs/images/icon.png" width="128" alt="">

# Lyrbar

**Sing along while you work.**<br>
Synced Spotify lyrics in your Mac's menu bar.

[![CI](https://github.com/mikandavid/lyrbar/actions/workflows/ci.yml/badge.svg)](https://github.com/mikandavid/lyrbar/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/mikandavid/lyrbar?color=5b5563)](https://github.com/mikandavid/lyrbar/releases/latest)
![macOS 13+](https://img.shields.io/badge/macOS-13%2B-5b5563)
[![License: MIT](https://img.shields.io/badge/license-MIT-5b5563)](LICENSE)

[Install](#install) · [Set up](#set-up) · [Tips](#tips) · [FAQ](#faq) · [Privacy](PRIVACY.md)

<img src="docs/images/hero.jpg" alt="A code editor with Lyrbar open above it. The line being sung is also in the menu bar">

</div>

The line being sung sits in your menu bar. One click opens the full lyrics and the
controls you need. Lyrbar is a small native app, follows whatever you play on any
of your Spotify devices, and has no account, no ads, and no tracking.

<div align="center">
<img src="docs/images/demo.gif" width="400" alt="Lyrics that fill in as they are sung. During a break, a small bird sings instead">
</div>

## Features

- **Lyrics where you can see them.** Short lines are centered, long ones glide
  along while they are sung. Drag the edge to set the width.
- **Made for singing along.** Each line appears a moment before it starts, then
  fills in as it goes.
- **A real player.** Play, skip, seek, shuffle, repeat, volume, Liked Songs, the
  queue, and switching devices. Click any line to jump there.
- **Colors from the album cover**, in light and dark.
- **A lyrebird.** Lyrebirds can copy any song they hear. This one takes over during
  instrumental breaks, naps when nothing plays, and likes to be clicked.
- **Wrong lyrics? Fix them.** Compare other matches, exclude a bad one, or nudge
  the timing. Lyrbar remembers it for that song.
- **Auto-sync (experimental).** Listens along on your Mac and corrects lyrics that
  are clearly off. Off by default; needs macOS 26.
- **Gets along with your menu bar.** It never grows into the notch, and makes room
  when other items need it.
- **Accessible.** Works with VoiceOver, keyboard navigation, and Reduce Motion.

<div align="center">
<img src="docs/images/tour.png" alt="Lyrics in light mode, the queue, and lyrics in dark mode">
</div>

## Install

You need macOS 13 or newer and **Spotify Premium**, which Spotify requires for apps
that use its API.

### Homebrew

Builds Lyrbar on your Mac, so macOS opens it without a warning.

```sh
brew tap mikandavid/lyrbar https://github.com/mikandavid/lyrbar
brew install lyrbar
cp -R "$(brew --prefix)/opt/lyrbar/Lyrbar.app" /Applications/
open /Applications/Lyrbar.app
```

### Download

1. Get the disk image from the [latest release](https://github.com/mikandavid/lyrbar/releases/latest)
   and drag Lyrbar to Applications.
2. Open it. macOS will refuse the first time, because Lyrbar is
   [not notarized by Apple](#why-does-macos-warn-me-about-the-download).
3. Go to **System Settings → Privacy & Security**, scroll down, and click
   **Open Anyway**. On macOS 13 and 14 you can also Control-click the app and
   choose **Open**.

## Set up

Spotify asks everyone to use their own free developer app. You do this once, in about
two minutes. Lyrbar shows these steps when you first open it:

1. In the [Spotify Developer Dashboard](https://developer.spotify.com/dashboard),
   click **Create app**. Name and description can be anything. Tick **Web API**.
2. Add this Redirect URI and save:

   ```text
   http://127.0.0.1:8888/callback
   ```

3. Copy the app's **Client ID**, paste it into Lyrbar, and click **Connect Spotify**.

Play a song, and its lyrics appear.

## Tips

| | |
|---|---|
| **Click** the menu bar item | Open or close the player |
| **Right-click** it | Quick menu |
| **Drag its left edge** | Change its width |
| Click a **line** | Jump to it |
| **Scroll** the lyrics | Read ahead; it returns by itself |
| Point at the lyrics | Nudge the timing in steps of 0.1 s |
| <kbd>Space</kbd> · <kbd>⌘</kbd><kbd>←</kbd> · <kbd>⌘</kbd><kbd>→</kbd> | Play or pause · previous · next, with the player open |

More is in **Settings**: text size, how early lines appear, lyrics source, opening at
login, and saving lyrics for your library in advance.

## FAQ

### Why does macOS warn me about the download?

Apple only notarizes apps from paid developer accounts, which this project does not
have. The code is all here, and releases are
[built by GitHub from it](.github/workflows/release.yml). If you would rather not
trust a download, use Homebrew or [build it yourself](CONTRIBUTING.md#build-and-run).

### Why do I need my own Spotify developer app?

Spotify limits how many people can use an app that it has not approved for wide use.
With your own, you do not share that limit with anyone. The Client ID is not a
secret, and Lyrbar never asks for the Client secret or your password.

### macOS asks for my password after an update. Why?

Your Spotify login is in the Keychain. Without a paid certificate, macOS sees each new
version as a different app and asks whether it may read it. Choose **Always Allow**.

### The lyrics are off

Point at the lyrics and use **−** and **+**. If they are the wrong lyrics, open
**… → Fix Lyrics**. If they are often off, try auto-sync in **Settings → Lyrics**.

### "Another app is using port 8888"

Lyrbar needs that port for a moment while you log in. Jupyter often uses it too. Quit
the other app, or choose another port and add the matching Redirect URI in your
Spotify app:

```sh
defaults write com.lyrbar.app port -int 8899
```

### Does it work with Spotify Free or Apple Music?

No. Spotify's API requires Premium, and other services are not supported.

### Where do the lyrics come from?

From [LRCLIB](https://lrclib.net), a free and open lyrics database, with NetEase as a
fallback. You can add missing lyrics to LRCLIB yourself.

### How do I remove it?

Choose **Settings → Library & Privacy → Delete All Local Data**, quit Lyrbar, and move
it to the Trash. With Homebrew, also run `brew uninstall lyrbar`.

## Contributing

Bug reports, ideas, and pull requests are welcome. [CONTRIBUTING.md](CONTRIBUTING.md)
gets you from a clone to a running build in one command, and
[How Lyrbar works](docs/how-it-works.md) explains the parts.

## License

[MIT](LICENSE). Lyrbar is an independent project and is not affiliated with or
endorsed by Spotify or the artists shown. Lyrics and album covers belong to their
respective owners.

The typeface is [Funnel Display](https://github.com/Dicotype/Funnel), under the
[SIL Open Font License](Support/Fonts/OFL.txt).

<sub>Playing in the pictures: Tame Impala, Billie Eilish, and The Weeknd. Next up: ABBA,
Tears For Fears, Sade, Kate Bush, and Gorillaz.</sub>
