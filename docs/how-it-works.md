# How Lyrbar works

Background for the curious and for contributors. You do not need any of this to
use Lyrbar.

## Synchronization

- **Playback:** by default Lyrbar polls Spotify about every five seconds and
  extrapolates the captured position locally at five updates per second. Only
  one playback poll is in flight at a time.
- **Lyrics:** a current-track lookup can publish provider progress before the
  final result. An exact LRCLIB hit is displayed before fuzzy-search enrichment
  completes. Auto uses LRCLIB first and falls back to NetEase only when needed.
  Transient failures and HTTP 429 responses use bounded retry/backoff, including
  `Retry-After` when supplied.
- **Queue:** upcoming songs appear in the queue sheet and lyrics for up to the next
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
- **Reading ahead:** a line appears about half a second before it is sung, earlier
  after an intro or a break, and less early when lines follow each other quickly.
  The fill starts with the singing.

## Width in the menu bar

macOS does not let one status item claim all unused menu-bar space. Lyrbar
therefore uses the width you choose, and less when that would not fit beside
the notch, because macOS otherwise hides neighboring items or Lyrbar itself.

On a Mac with a notch, Lyrbar watches where the neighboring items are. When one
appears, such as the microphone indicator, it gives up width once and takes it
back when the space has been free for a moment.

## Finding lyrics

[LRCLIB](https://lrclib.net) and NetEase can be selected directly. **Auto** starts
with LRCLIB and contacts NetEase only when that lookup fails or has no usable
result. Candidates are ranked by title, artist, album, duration, exact match, and
whether they are synced. A result found while LRCLIB was unreachable is shown but
not saved.

Matches, your selection, exclusions, and timing corrections are kept in SQLite.
Lookups without a result are remembered per provider for six hours, so the same
song is not sent again and again. **Reload Lyrics** bypasses that.

## Auto-sync

Experimental, off by default, and only on macOS 26, on Macs that support its
speech recognition. A helper
process reads the sound of Spotify or the browser through a Core Audio process
tap and passes it to Apple's on-device speech recognition. Lyrbar compares when
words were heard with when their lines should start. Only when at least four
lines agree does it shift the lyrics: from 0.4 seconds if they are late, and from
0.8 seconds if they are early.

The helper is a separate process so that the permission to record system audio
belongs to Lyrbar and not to the terminal that started it. See
[PRIVACY.md](../PRIVACY.md) for what happens with the sound.

## The lyrics library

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

## Where data lives

- OAuth access and refresh tokens are in macOS Keychain. A legacy
  `~/.config/lyrbar/tokens.json` file is migrated only after the Keychain copy
  is verified, then removed.
- Lyrics, candidates, exclusions, selected matches, provider-scoped negative
  lookup timestamps, fair-import attempt timestamps, and per-song offsets are
  in `~/.config/lyrbar/lyrics.sqlite3`.
- Client ID, global/UI preferences, and appearance choices use the
  `com.lyrbar.app` defaults domain.
- When run from source, the launcher keeps its PID and current-launch stdout/stderr file under
  `~/.config/lyrbar`; `lyrbar logs` streams structured diagnostics from macOS
  Unified Logging.
- Lyrbar has no analytics, advertising, Lyrbar account, or Lyrbar-operated
  server.
