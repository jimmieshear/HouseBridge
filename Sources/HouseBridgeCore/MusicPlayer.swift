import Foundation

/// Plays a song from the Music library on HomePods / AirPlay speakers by driving the Music app with AppleScript, run
/// through `/usr/bin/osascript` with the values passed as arguments (never spliced into the script, and no shell), so a
/// song or speaker name cannot inject anything. macOS asks once whether HouseBridge may control Music.
public final class MusicPlayer: @unchecked Sendable {
    public struct Failure: Error, CustomStringConvertible {
        public let description: String
    }

    private let log: @Sendable (LogEntry) -> Void
    public init(log: @escaping @Sendable (LogEntry) -> Void) { self.log = log }

    /// Starts `music` and returns once Music is playing; the song loops until `stop`.
    public func play(_ music: AlarmMusic) async throws {
        let result = try await MusicPlayer.osascript(MusicPlayer.playScript,
                                                     arguments: [music.track, music.speakers.joined(separator: "\n"), music.volume.map(String.init) ?? "",
                                                                 music.allSpeakers ? "all" : ""])
        log(LogEntry(category: "music", message: result.isEmpty ? "started ‘\(music.track)’" : result))
    }

    public func stop() async throws {
        _ = try await MusicPlayer.osascript(MusicPlayer.stopScript, arguments: [])
        log(LogEntry(category: "music", message: "stopped"))
    }

    /// The speakers Music can play to (HomePods show up by room name), for `housebridgectl sound speakers`.
    public static func speakers() async throws -> [String] {
        try await osascript(speakersScript, arguments: []).split(separator: "\n").map(String.init)
    }

    // MARK: Scripts (arguments arrive in `argv`; the speaker list is newline-separated)

    static let playScript = """
    on run argv
        set trackName to item 1 of argv
        set speakerText to item 2 of argv
        set volumeText to item 3 of argv
        set allText to item 4 of argv
        tell application "Music"
            set matches to (every track of library playlist 1 whose name is trackName)
            if (count of matches) is 0 then error "No song named \\"" & trackName & "\\" in your Music library. Add it to the library first (the + next to the song in Apple Music)."
            set theTrack to item 1 of matches
            if allText is "all" then
                set current AirPlay devices to (every AirPlay device)
            else if speakerText is not "" then
                set AppleScript's text item delimiters to linefeed
                set wanted to {}
                repeat with piece in (text items of speakerText)
                    set speakerName to contents of piece
                    set found to (every AirPlay device whose name is speakerName)
                    if (count of found) is 0 then
                        set AppleScript's text item delimiters to ""
                        error "No speaker named \\"" & speakerName & "\\". Run: housebridgectl sound speakers"
                    end if
                    set wanted to wanted & found
                end repeat
                set AppleScript's text item delimiters to ""
                set current AirPlay devices to wanted
            end if
            if volumeText is not "" then
                set v to volumeText as integer
                set sound volume to v
                repeat with d in (current AirPlay devices)
                    set sound volume of d to v
                end repeat
            end if
            set song repeat to one
            set shuffle enabled to false
            play theTrack
            return "playing \\"" & (name of theTrack) & "\\" on " & (count of (current AirPlay devices)) & " speaker(s)"
        end tell
    end run
    """

    static let stopScript = "tell application \"Music\" to stop"

    static let speakersScript = """
    tell application "Music"
        set out to ""
        repeat with d in (every AirPlay device)
            set out to out & (name of d) & linefeed
        end repeat
        return out
    end tell
    """

    // MARK: Running

    /// Runs `script` with `arguments`, waiting at most 40 s (a first run can sit behind a permission prompt).
    static func osascript(_ script: String, arguments: [String]) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-"] + arguments
            let input = Pipe(), output = Pipe(), errors = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = errors
            process.terminationHandler = { p in
                let out = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let err = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if p.terminationStatus == 0 { continuation.resume(returning: out) }
                else {
                    var message = err.isEmpty ? "osascript exited \(p.terminationStatus)" : err
                    if err.contains("-1743") { message += " (macOS has not let HouseBridge control Music: System Settings > Privacy & Security > Automation)" }
                    continuation.resume(throwing: Failure(description: message))
                }
            }
            do {
                try process.run()
                input.fileHandleForWriting.write(Data(script.utf8))
                try? input.fileHandleForWriting.close()
                DispatchQueue.global().asyncAfter(deadline: .now() + 40) { if process.isRunning { process.terminate() } }
            } catch { continuation.resume(throwing: Failure(description: "\(error)")) }
        }
    }
}
