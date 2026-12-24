import AppKit

// Entry point. The binary doubles as a tiny CLI for a few headless commands
// (used by the `lyrbar` shell script) and, when run with no command, launches
// the menu bar app.
let argv = Array(CommandLine.arguments.dropFirst())

func runCLI(_ args: [String]) -> Bool {
    guard let cmd = args.first else { return false }
    switch cmd {
    case "setup":
        guard args.count >= 2 else {
            FileHandle.standardError.write(Data("usage: lyrbar setup <spotify_client_id>\n".utf8))
            exit(2)
        }
        let newClientID = args[1].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newClientID.isEmpty else {
            FileHandle.standardError.write(Data("usage: lyrbar setup <spotify_client_id>\n".utf8))
            exit(2)
        }
        let oldClientID = (Settings.shared.clientId ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if newClientID != oldClientID {
            do {
                if try TokenStore.shared.loadThrowing() != nil {
                    try TokenStore.shared.clearThrowing()
                    print("Disconnected the Spotify account tied to the previous Client ID.")
                }
            } catch {
                FileHandle.standardError.write(
                    Data(("Could not change Client ID safely: " + error.localizedDescription + "\n").utf8)
                )
                exit(1)
            }
        }
        Settings.shared.clientId = newClientID
        print("Saved Spotify Client ID. Run `lyrbar on`, then open Lyrbar to connect Spotify.")
        exit(0)
    case "logout":
        do {
            try TokenStore.shared.clearThrowing()
            print("Logged out (cleared Spotify credentials from Keychain).")
            exit(0)
        } catch {
            FileHandle.standardError.write(
                Data(("Could not log out: " + error.localizedDescription + "\n").utf8)
            )
            exit(1)
        }
    case "version", "--version":
        print(MainActor.assumeIsolated { AppInfo.version })
        exit(0)
    case "listen":
        SongListener.run(language: args.count > 1 ? args[1] : "en")   // exits inside
    case "warmup":
        runWarmup()   // exits inside
    case "status-config":
        let hasClient = (Settings.shared.clientId?.isEmpty == false)
        do {
            let hasToken = try TokenStore.shared.loadThrowing() != nil
            if let warning = TokenStore.shared.lastError {
                FileHandle.standardError.write(
                    Data(("warning: " + warning.localizedDescription + "\n").utf8)
                )
            }
            print("clientId: \(hasClient ? "set" : "MISSING")")
            print("credentials: \(hasToken ? "stored" : "missing")")
            let authorization = !hasToken ? "not applicable"
                : (Settings.shared.authorizationIsCurrent ? "current" : "reconnect required")
            print("authorization: \(authorization)")
            print("redirectURI: \(Settings.shared.redirectURI)")
            exit(0)
        } catch {
            FileHandle.standardError.write(
                Data(("credentials: error (" + error.localizedDescription + ")\n").utf8)
            )
            exit(1)
        }
    default:
        return false
    }
}

/// Headless library build, runnable from the terminal (`lyrbar warmup`).
func runWarmup() -> Never {
    guard Settings.shared.clientId?.isEmpty == false else {
        FileHandle.standardError.write(Data("No client id. Run `lyrbar setup <id>` first.\n".utf8)); exit(1)
    }
    do {
        guard try TokenStore.shared.loadThrowing() != nil else {
            FileHandle.standardError.write(Data("Not connected. Run `lyrbar login` first.\n".utf8))
            exit(1)
        }
        if let warning = TokenStore.shared.lastError {
            FileHandle.standardError.write(
                Data(("Could not safely prepare Spotify credentials: "
                      + warning.localizedDescription + "\n").utf8)
            )
            exit(1)
        }
    } catch {
        FileHandle.standardError.write(
            Data(("Could not read Spotify credentials: " + error.localizedDescription + "\n").utf8)
        )
        exit(1)
    }
    guard Settings.shared.authorizationIsCurrent else {
        FileHandle.standardError.write(
            Data("Spotify permissions changed. Run `lyrbar login` to reconnect first.\n".utf8)
        )
        exit(1)
    }
    let client = SpotifyClient(auth: SpotifyAuth())
    print("Building lyrics library… (up to 300 uncached tracks per run)")
    Task {
        let r = await LibraryBuilder.shared.run(
            client: client, store: .shared, kind: Settings.shared.provider
        ) { p in
            if p.total > 0, p.done % 20 == 0 || p.done == p.total {
                print("  \(p.done)/\(p.total) songs checked")
            } else if p.total == 0 {
                print(p.phase)
            }
        }
        print("Done. Cached lyrics for \(r.added) songs (checked \(r.scanned)). Library now holds \(r.totalTracks) songs.")
        if r.deferred > 0 { print("Deferred \(r.deferred) tracks to a later run.") }
        if !r.sources.isEmpty { print("Sources: \(r.sources)") }
        if let note = r.note { print("Note: \(note)") }
        exit(r.unsuccessful ? 1 : 0)
    }
    dispatchMain()
}

if runCLI(argv) { /* exits inside */ }

// `lyrbar login` (or default) launches the GUI; `login` forces the auth flow.
let autoLogin = (argv.first == "login")

ProcessInfo.processInfo.disableAutomaticTermination("lyrbar menu bar app")
ProcessInfo.processInfo.disableSuddenTermination()

let app = NSApplication.shared
let delegate = AppDelegate(autoLogin: autoLogin)
app.delegate = delegate
app.setActivationPolicy(.accessory) // menu bar only, no Dock icon
app.run()
