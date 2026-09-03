# Lyrbar

> Synchronized Spotify lyrics, live in the macOS menu bar.

Lyrbar is a small, native AppKit utility for people who want lyrics close at
hand without turning their menu bar into a second music player. It follows the
track playing on any of your Spotify devices, shows the current line in the
menu bar, and opens a focused lyrics and playback view on demand.

```text
♪ I said ooh, I'm blinded by the lights
```

This repository currently runs Lyrbar from source as a SwiftPM executable.
Creating a signed `.app`, notarization, distribution, and Launch at Login are a
separate packaging milestone; they are intentionally not part of this branch.

## Product direction

Lyrbar is being built as a calm **lyrics layer for macOS**, not a Spotify
replacement. The product priorities are:

1. **Glance first** — the active line should be readable without opening a
   window, with a compact status glyph whenever there is nothing useful to
   show.
2. **Focused on demand** — one click opens lyrics, essential playback controls,
   queue context, and correction tools; infrequent configuration lives in a
   real Settings window.
3. **Trustworthy** — connection, authorization, provider, and storage problems
   are visible and recoverable. Wrong matches are reversible.
4. **Native and accessible** — AppKit controls, keyboard navigation, VoiceOver
   descriptions, the system accent color, and Reduce Motion behavior are
   first-class requirements.
5. **Local and transparent** — credentials live in Keychain, lyrics are cached
   locally, provider disclosure is explicit, and users can inspect or clear the
   stored state.

The next milestone is application packaging. Translation, additional playback
services, and broader distribution are possible later directions, not features
in the current checkout.

## What is implemented

- **Live menu-bar lyrics.** Spotify playback is sampled periodically and the
  position is extrapolated locally for a responsive highlight between API
  calls. Long lines can pan within the chosen width; Reduce Motion disables the
  animation.
- **Adaptive full-lyrics popover.** Setup, connecting, idle, loading, error, and
  lyrics states use appropriately compact layouts rather than an always-tall
  empty panel.
- **Playback controls.** Previous, play/pause, next, a native scrubbable
  progress slider, click-a-line-to-seek, Spotify Connect device handoff, an
  Up Next preview, and Copy Spotify Song Link are available from the popover.
  A pointer drag previews locally and commits one seek when released.
- **Comfortable reading.** The current lyric is highlighted and followed
  automatically. Manual scrolling pauses follow mode and exposes **Return to
  Current Lyric**. Text size, left/center alignment, and follow behavior are
  configurable.
- **Correctable matching.** **Fix Lyrics** shows each candidate's provider,
  match label, synced/text-only status, and a short preview. A selected wrong
  match can be excluded and immediately undone; excluded matches can also be
  restored later from Settings.
- **Two lyrics providers.** [LRCLIB](https://lrclib.net) and NetEase can be
  selected directly. Auto starts with LRCLIB and contacts NetEase only when the
  primary lookup fails or has no usable result. Candidates are ranked
  deterministically using title, artist, album, duration, exact-match, and
  synced-lyrics signals.
- **Persistent local library.** Successful matches, the selected candidate,
  exclusions, and timing corrections are kept in SQLite. Known no-result
  lookups are cached per provider policy for six hours to avoid repeatedly
  sending the same song metadata; **Reload Lyrics** bypasses that delay.
  Switching providers never serves an incompatible positive or negative cache.
- **Global and per-song timing.** Each offset ranges from −5 to +5 seconds and
  the two values are added together. Positive values show lyrics earlier;
  negative values show them later. Per-song corrections remain attached to the
  Spotify track.
- **Secure Spotify authorization.** Lyrbar uses Authorization Code with PKCE,
  validates the local callback and OAuth state, and never needs a Client
  Secret or Spotify password. OAuth tokens are stored in macOS Keychain.
- **Accessible native controls.** Lyric lines and playback position expose
  useful VoiceOver values, interactive elements support Full Keyboard Access,
  and colors and motion follow macOS settings.

## Requirements

- macOS 13 or newer.
- Xcode or Xcode Command Line Tools with Swift 6.0 or newer.
- A Spotify developer account, your own Spotify app Client ID, and an active
  **Spotify Premium** subscription. Spotify currently requires Premium for Web
  API use, including Development Mode apps. See Spotify's
  [Web API documentation](https://developer.spotify.com/documentation/web-api)
  and [quota-mode limits](https://developer.spotify.com/documentation/web-api/concepts/quota-modes).

Lyrbar does not ship a shared Spotify Client ID. This bring-your-own-client
setup is appropriate for the current source-first, personal-project phase and
keeps the authorization relationship between you and your Spotify developer
app. Development Mode quotas, endpoint availability, and user allowlisting are
controlled by Spotify and can change independently of Lyrbar.

## One-time setup

1. Open the [Spotify Developer Dashboard](https://developer.spotify.com/dashboard)
   and create an app with **Web API** enabled.
2. Add this redirect URI exactly:

   ```text
   http://127.0.0.1:8888/callback
   ```

   Spotify requires a literal loopback address rather than `localhost`; its
   [redirect URI guide](https://developer.spotify.com/documentation/web-api/concepts/redirect_uri)
   explains the rule.
3. Copy the app's **Client ID**. No Client Secret is used.
4. From the repository, configure and start Lyrbar:

   ```sh
   ./bin/lyrbar setup <your_client_id>
   ./bin/lyrbar on
   ```

5. Left-click the menu-bar item and choose **Log In to Spotify…**. The browser
   opens only after the callback listener is ready. Complete authorization
   within three minutes.

If you used an older Lyrbar checkout, this branch asks you to reconnect once so
Spotify can grant `user-read-private`, which is needed to verify playlist
ownership. Existing credentials remain in Keychain until that replacement
login succeeds.

Setup can also be completed in **Settings → Account**, including copying the
exact redirect URI. If the launcher is installed on your `PATH`, omit `./bin/`
from the commands above.

## Using Lyrbar

- **Left-click** the menu-bar item to always open or close the lyrics popover.
- **Right-click** or **Control-click** it for a compact menu with playback,
  song-link, lyric-correction, setup, Settings, and quit actions.
- Click any synced lyric line to seek to its correctly offset playback time.
- Drag the progress slider to preview a time and seek once when released.
- Scroll the lyrics manually to pause auto-follow, then choose **Return to
  Current Lyric** when ready.
- Choose **Fix Lyrics…** to compare matches, select another result, exclude the
  current result, undo an exclusion, or reload from the providers.
- Use **Device** to transfer playback to an available Spotify Connect device.
- Use the link button to copy `https://open.spotify.com/track/…` for the current
  song; the button briefly confirms the copy.

When no track is active, Lyrbar collapses to a status glyph. Distinct glyphs
represent setup, connecting, suspended, and problem states, and their full
meaning is exposed as an accessibility value and tooltip.

## Settings

The Settings window keeps occasional controls out of the main lyric surface:

- **General** — interaction guidance, accessibility notes, and the intentionally
  disabled Launch at Login option for the future packaged app.
- **Appearance** — Compact (180 pt), Standard (260 pt), and Wide (380 pt)
  menu-bar presets; an exact 120–700 pt width; long-line scrolling; lyric text
  size; alignment; and automatic follow.
- **Lyrics** — Auto/LRCLIB/NetEase provider selection, global timing, current-
  song timing, 100 ms global nudges, and matching guidance.
- **Library & Privacy** — cached-song and storage information, a bounded library
  update, restoration of excluded matches, library clearing, provider
  disclosure, and an app-data reset.
- **Account** — connection status, Client ID, copyable redirect URI, login,
  logout, requested-permission explanation, and a link to Spotify's dashboard.

macOS does not let one status item claim all unused menu-bar space. Lyrbar
therefore uses the selected finite width while music is active and safely clips
or pans overflow without drawing over neighboring items.

## Building the local lyrics library

Choose **Build Lyrics Library…** in Settings or run `lyrbar warmup`. A run gathers
Spotify's available library proxies:

- top tracks from short-, medium-, and long-term affinity windows;
- a rotating window of up to 2,000 Liked Songs per run, across the first 5,000;
- up to 50 recently played tracks;
- bounded slices from up to 50 playlists verified as owned by the current user,
  rotating across playlists and through long playlists on later runs;
- a rotating, bounded slice of tracks from up to 50 saved albums per run.

The update is deliberately bounded: at most 5,000 unique tracks are discovered,
Liked Songs inspect at most 2,000 raw entries, playlist scans inspect at most
1,500 raw entries (200 per playlist), and saved albums contribute at most 1,000
raw track entries per run. At most 300 uncached lyric lookups are started, with
no more than three track resolutions concurrently. A provider may make a small
bounded set of requests within one resolution. Cached songs and fresh six-hour
no-result entries are skipped. Remaining discovered lyric work is reported as
deferred; source continuation notes identify large Spotify collections that
need another run. Persistent source cursors advance those collections instead
of restarting at the same first page. Partial source or provider failures are
summarized without discarding successful work. Failed lookups rotate behind
tracks that have never been attempted, and existing wrong-match exclusions are
honored during import.

The builder supports cooperative pause and cancellation so completed cache
writes remain valid and work does not continue launching new batches after a
stop request. Controls are shown only while an in-app update is running; the
terminal `warmup` command is a foreground operation and can be interrupted from
the shell. The launcher checks for a running debug or release SwiftPM executable
and asks you to stop it first so two processes cannot race to rewrite or clear
the same local library.

Spotify does not expose a complete year of listening history through the Web
API. The long-term top-tracks window is only an approximation; a true history
archive requires Spotify's account-data export.

## Commands

```text
lyrbar on             build if needed and launch the menu-bar process
lyrbar off            stop the launcher-managed process
lyrbar restart        stop and start it again
lyrbar status         show process and stored-connection state
lyrbar logs           stream privacy-redacted Unified Logs and show the latest crash path
lyrbar build          build the release executable
lyrbar setup <id>     save your Spotify Client ID
lyrbar login          relaunch the UI and start browser authorization
lyrbar logout         stop the UI and remove stored Spotify tokens
lyrbar warmup         run a bounded lyrics-library update in the foreground
lyrbar install [dir]  symlink the launcher (default: ~/.local/bin)
```

`start`/`stop` are accepted aliases for `on`/`off`. The launcher owns its PID
file, so using it consistently is recommended during source-based development.
Changing the Client ID safely disconnects credentials issued to the previous
developer app before saving the new value.

## How synchronization works

- **Playback:** by default Lyrbar polls Spotify about every five seconds and
  extrapolates the captured position locally at five updates per second. Only
  one playback poll is in flight at a time.
- **Lyrics:** a current-track lookup can publish provider progress before the
  final result. An exact LRCLIB hit is displayed before fuzzy-search enrichment
  completes. Auto uses LRCLIB first and falls back to NetEase only when needed.
  Transient failures and HTTP 429 responses use bounded retry/backoff, including
  `Retry-After` when supplied.
- **Queue:** the next item appears in the popover and lyrics for up to the next
  three queue tracks are prefetched when useful.
- **Timing:** the global and current-song offsets affect lyric display and line
  seeking, never the progress slider's true playback position.
- **Idle behavior:** after ten minutes without active playback, high-frequency
  work stops and Lyrbar checks Spotify approximately every two minutes. New
  playback wakes normal syncing automatically; clicking Resume Syncing wakes it
  immediately.
- **Resilience:** the last known track can remain visible during a temporary
  connection problem, with a stale/error banner and recovery action rather
  than silently turning the UI into an empty state.

## Local data and privacy

See [PRIVACY.md](PRIVACY.md) for the complete data-flow and deletion notes.

In brief:

- OAuth access and refresh tokens are in macOS Keychain. A legacy
  `~/.config/lyrbar/tokens.json` file is migrated only after the Keychain copy
  is verified, then removed.
- Lyrics, candidates, exclusions, selected matches, provider-scoped negative
  lookup timestamps, fair-import attempt timestamps, and per-song offsets are
  in `~/.config/lyrbar/lyrics.sqlite3`.
- Client ID, global/UI preferences, and appearance choices use the
  `com.lyrbar.app` defaults domain.
- The source launcher keeps its PID and current-launch stdout/stderr file under
  `~/.config/lyrbar`; `lyrbar logs` streams structured diagnostics from macOS
  Unified Logging.
- Lyrbar has no analytics, advertising, Lyrbar account, or Lyrbar-operated
  server.

## Current limits and deferred work

- Spotify Premium and a user-created Spotify developer app are currently
  required. Development Mode has Spotify-controlled quotas and user limits.
- Provider coverage and timing quality vary by track. LRCLIB and NetEase terms,
  availability, and territorial behavior are outside Lyrbar's control.
- Positive cache entries remain until replaced by a later lookup or cleared,
  and are ignored when incompatible with the selected provider. Provider-scoped
  no-result entries expire after six hours. Clearing the library removes
  selected matches, timing corrections, lookup history, and exclusion history
  as well as the lyric text.
- Lyrbar is still a SwiftPM menu-bar executable, not an application bundle.
  Signing, hardened runtime configuration, notarization, a packaged icon,
  distribution/update strategy, and functional Launch at Login are deferred to
  the next packaging step.

## Development checks

```sh
swift test
swift build -c release
bash -n bin/lyrbar
```

The test suite covers LRC parsing, match scoring and filtering, stable and
legacy-compatible candidate identity, provider-aware cache and rejection
persistence, import retry ordering, timing math, and user-facing error-state
mapping.
