# Contributing

Thanks for helping. For a bug or a small fix, go ahead and open an issue or a pull
request. For a larger feature, please open an issue first, so we can agree on the
direction before you put work into it.

## Build and run

You need Swift 6 (Xcode 16 or its Command Line Tools). There are no dependencies.
Auto-sync is only included when you build with Xcode 26.

```sh
git clone https://github.com/mikandavid/lyrbar.git
cd lyrbar
./bin/lyrbar on
```

`bin/lyrbar` builds from source and runs Lyrbar without packaging it. It uses the same
login and settings as the app, so quit the app first.

| Command | |
|---|---|
| `bin/lyrbar on`, `off`, `restart` | Start (building if needed), stop, or restart |
| `bin/lyrbar status`, `logs` | Show the state, or follow the log |
| `bin/lyrbar setup <client id>`, `login`, `logout` | Manage the Spotify connection |
| `bin/lyrbar warmup` | Update the lyrics library in the terminal |
| `scripts/package.sh` | Build `dist/Lyrbar.app` |

## Before you open a pull request

```sh
swift build -c release -Xswiftc -warnings-as-errors
swift test
```

- Add a test for logic you change. Timing, matching, and menu bar width are pure
  functions, so this is usually easy.
- Check visual changes in light and dark mode, and with Reduce Motion. The rules for
  color, type, and shapes are in [docs/brand.md](docs/brand.md).
- Lyrbar sends song data only to Spotify and the chosen lyrics provider. If a change
  affects what is sent or stored, update [PRIVACY.md](PRIVACY.md) too.
- Please don't put real lyrics in tests or issues. They are copyrighted. In a
  screenshot, a few lines are plenty.

## What Lyrbar wants to be

1. **Glance first.** The line should be readable without opening anything.
2. **Calm.** Nothing jumps, flickers, or asks for attention.
3. **Fun.** It is for singing along. The bird may be silly; the controls may not.
4. **Native.** AppKit, no web views, no dependencies, small.
5. **Private.** No analytics, no accounts, no server.

## Releasing

1. Set the version in `VERSION` and describe it in `CHANGELOG.md`.
2. Commit, tag it `v<version>`, and push both.

GitHub Actions then tests and builds the app, publishes the release, and updates the
Homebrew formula.
