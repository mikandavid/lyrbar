# Lyrbar privacy notes

Lyrbar is designed to run locally on your Mac. It contains no analytics,
advertising, Lyrbar account, telemetry SDK, or Lyrbar-operated server.

It never checks for updates or contacts anyone by itself apart from the services
below. **Check for Updates** only opens the release page in your browser.

## Spotify authorization

You supply the Client ID of your own Spotify developer app. A Client ID is a
public application identifier, not a secret. Lyrbar does not request a Client
Secret or your Spotify password.

Authorization uses Spotify's Authorization Code flow with PKCE. Lyrbar starts a
temporary HTTP listener bound only to `127.0.0.1`, opens Spotify authorization
after that listener is ready, verifies the callback path and single-use OAuth
state, and closes the listener after success, cancellation, or a three-minute
timeout. The registered redirect URI is:

```text
http://127.0.0.1:8888/callback
```

The Spotify authorization screen is the source of truth for the permissions
you grant. You can also revoke the app from your Spotify account independently
of Lyrbar.

## Data sent to Spotify

During normal use, Lyrbar uses Spotify's Web API and URLs returned by it to:

- read the current track, playback state, and playback position;
- read the upcoming queue and available Spotify Connect devices;
- download artwork from the album-art URLs returned for the current track and
  the queue
  (normally a Spotify content-delivery host);
- perform only playback actions you initiate, such as play, pause, previous,
  next, seek, shuffle, repeat, volume, or device transfer;
- check whether the current song is in your Liked Songs, and add or remove it
  only when you use the heart button.

When you explicitly build the local lyrics library, Lyrbar also requests your
Spotify profile identifier, top tracks, Liked Songs, recently played tracks,
private/collaborative playlist metadata, tracks from playlists verified as
yours, and saved-album tracks. Those permissions are not used to infer an
advertising profile or uploaded to a Lyrbar service.

The library update is bounded to reduce API and provider traffic. One run
discovers at most 5,000 unique tracks; inspects at most 2,000 Liked Songs, 1,500
raw playlist items across at most 50 owned playlists, and 1,000 saved-album
track rows across at most 50 saved albums; and starts at most 300 uncached lyric
lookups with three concurrent track resolutions. Persistent cursors rotate later
runs through large sources.
A provider can make a small bounded set of HTTP requests within a single
resolution.
Spotify's current Development Mode quotas and endpoint rules may further limit
what a run can retrieve.

Spotify processes these requests under its own terms and privacy policy.

## Data sent to lyrics providers

To resolve a song, Lyrbar sends metadata—not audio or Spotify credentials—to
the selected lyrics service:

- **LRCLIB:** receives title, artist, album, and duration for an exact lookup,
  then title and artist if a search is needed. It is selected directly or is
  the first provider in Auto.
- **NetEase:** receives title and artist for search, then the provider's song ID
  for up to three plausible lyric requests. It is selected directly or is
  contacted by Auto only when LRCLIB fails or has no usable result. It is not
  contacted after every successful LRCLIB lookup merely to collect alternatives.

During normal playback, Lyrbar may prefetch lyrics for up to three upcoming
queue tracks so they are ready when playback advances. The optional library
builder may send metadata for many songs, within the per-run bounds above.
Compatible cached positive results and fresh, provider-scoped no-result entries
are skipped. Provider requests go directly from your Mac to the provider; each
provider's terms, logging, retention, and privacy practices govern its copy of
the request.

Lyrbar uses an ephemeral Foundation networking session with no disk URL cache,
cookie store, or URL credential store for Spotify, provider, OAuth, and artwork
requests. Response bodies and artwork are not deliberately persisted outside
the lyrics library described below.

## Sound, only with auto-sync

Auto-sync is experimental and off until you turn it on in **Settings → Lyrics**.
It needs macOS 26 and a separate macOS permission to record system audio.

While a song with synced lyrics plays on this Mac, a helper process of Lyrbar
then listens to Spotify, or to the browser if Spotify's app is not playing. In a
browser this covers all of its sound, not only Spotify's tab. It stops within
two seconds when that browser starts using the microphone, as in a call.

Apple's on-device speech recognition turns the sound into words. Neither the
sound nor the words leave this Mac or are written to disk. Lyrbar keeps the
recognized words of the last 45 seconds in memory to compare them with the
lyrics, and the timing corrections it found until it quits.

The permission belongs to the `lyrbar` program, not to the terminal it was
started from. You can withdraw it in System Settings → Privacy & Security →
Screen & System Audio Recording.

## Data stored on your Mac

### macOS Keychain

Spotify access and refresh tokens are stored as a generic-password item for
`com.lyrbar.app.spotify.oauth-tokens`, available only on the current device.

Older Lyrbar versions stored tokens in
`~/.config/lyrbar/tokens.json`. On first access, Lyrbar accepts only a small,
regular, non-symbolic-link file, writes its contents to Keychain, reads the
Keychain value back for verification, and only then removes the legacy file. If
verification fails, the source file is kept. If only cleanup fails, the
verified Keychain item remains usable and the legacy file may need to be
removed manually.

### Lyrics library

`~/.config/lyrbar/lyrics.sqlite3` stores:

- track title, artist, album, duration, and Spotify track ID;
- provider results and lyric text;
- selected and excluded match identities, including enough candidate data to
  restore an accidental exclusion;
- per-song timing offsets;
- lookup policy and timestamps, including provider-scoped no-result timestamps
  that suppress repeat requests for six hours, attempt times used to rotate
  bounded import work, and source cursors (scoped by Spotify profile ID) used to
  continue large Spotify collections on later runs.

If the database is damaged, Lyrbar renames it to `lyrics.sqlite3.damaged-…` and
starts a new one. SQLite may create `-wal` and `-shm` sidecar files beside the database. Positive
lyrics remain until a later lookup replaces them or you clear them; known misses
become eligible for another provider lookup after six hours, though their rows
may remain until replaced or cleared. Queue prefetches and completed
library-update batches use the same store.

### Preferences and launcher state

The `com.lyrbar.app` defaults domain stores the Spotify Client ID, provider,
global lyric offset, how early lines appear, the auto-sync setting, menu-bar
width and scrolling choice, text size, alignment, follow preference, callback port, polling interval, and a non-sensitive
authorization-version marker used to request reconnection when required Spotify
permissions change.

If you choose **Open Lyrbar at login**, macOS keeps that login item. When run from
source, the launcher uses `~/.config/lyrbar/lyrbar.pid` and
`~/.config/lyrbar/lyrbar.log`. The PID file identifies a launcher-managed
process; the log contains stdout/stderr from the most recent launcher start.
Structured diagnostics use macOS Unified Logging, and macOS may independently
write crash reports under `~/Library/Logs/DiagnosticReports`.

Lyrbar does not deliberately log lyric text or song titles. Error payloads and
other potentially sensitive diagnostic values sent to Unified Logging are
marked private where used.

## Your controls

- **Log Out** removes the Spotify OAuth tokens. It leaves the Client ID,
  preferences, and lyrics cache intact.
- **Restore Excluded Matches** restores one or all matches previously marked as
  wrong.
- **Clear Lyrics & Match History** clears cached lyrics, selected matches,
  timing corrections, lookup-attempt/no-result timestamps, and exclusion
  history. Spotify remains connected. The clear operation enables SQLite secure
  deletion, then verifies write-ahead-log truncation and vacuums released pages;
  if post-deletion compaction cannot finish, Lyrbar reports that partial cleanup.
- **Delete All Local Data** resets Spotify credentials, the lyrics-library
  records, Client ID, and app preferences.

The reset removes the launcher log and any legacy shared URL cache/cookies when
possible. Its PID file and the empty SQLite container may remain while the
source build is running. To remove all Lyrbar-managed local state, quit Lyrbar
and then remove `~/.config/lyrbar` plus the `com.lyrbar.app` preferences domain;
use Keychain Access to confirm the Lyrbar Spotify token item is absent. macOS
crash reports and repository build products are managed separately. Do this
only when you no longer need the cache or launcher history.

Moving Lyrbar to the Trash does not remove this data. Spotify can also retain authorization and API activity under its own
policies until you revoke access there.

## Network retry and caching behavior

Spotify and provider calls use short request timeouts, bounded retries for
transient failures, and rate-limit backoff. When a service supplies
`Retry-After`, Lyrbar delays more calls to that host. Temporary errors can leave
the last known playback information visible rather than deleting cached data.

Manual **Reload Lyrics** intentionally bypasses the local six-hour no-result
delay and may send the current track metadata to the selected provider again.

## Distribution and content rights

Lyrics and music metadata may be subject to provider terms and third-party
rights. Lyrbar's cache is for the local product experience; this document does
not grant rights to redistribute provider content.

Release builds are not notarized by Apple. They are built from this repository by
GitHub Actions, with a SHA-256 checksum beside each download.
