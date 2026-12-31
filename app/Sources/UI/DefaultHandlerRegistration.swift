// LittleTorrent — app layer: default-handler registration (settings button).
// UI code here must never name a bridge type (only EngineLibtorrent/ does).
//
// macOS has no silent "make me default" API; the LSSetDefault* C APIs are
// deprecated in favor of the NSWorkspace setters (macOS 12+). Those setters
// are asks, not guarantees: some UTTypes require user consent, and the
// system may ask the user asynchronously before invoking the completion.
// So the contract is: ask, then READ THE RESULT BACK
// (urlForApplication(toOpen:)) and report what is actually true — never
// claim success the read-back does not confirm.
//
// The .torrent side keys on the app's own exported UTI
// (com.littorrent.torrent, declared in project.yml): macOS has no
// system-declared UTI for .torrent, so the app-exported type is the only
// stable identifier to set and read back.

import AppKit
import Foundation
import UniformTypeIdentifiers

// MARK: - Outcome model

/// What the system says the default handler is, in report terms. The unit
/// tests classify it without touching LaunchServices.
enum DefaultHandlerOutcome: Equatable {
    case isDefault
    /// The system kept (or chose) another app; payload is its display name.
    case handledBy(String)
    case noHandler
    /// The set-default call itself failed (the SDK's NSError).
    case failed(String)
}

/// The register() report, rendered by the settings sheet. `Identifiable`
/// so SwiftUI's `.sheet(item:)` can drive it.
struct DefaultHandlerReport: Identifiable {
    let id = UUID()
    let magnet: DefaultHandlerOutcome
    let torrentFile: DefaultHandlerOutcome

    /// Derived from the read-back, never from the set-call's silence.
    var isFullyDefault: Bool {
        magnet == .isDefault && torrentFile == .isDefault
    }
}

// MARK: - Registrar

@MainActor
enum DefaultHandlerRegistration {

    /// MUST match project.yml's UTExportedTypeDeclarations /
    /// CFBundleDocumentTypes entry.
    nonisolated static let torrentContentTypeIdentifier = "com.littorrent.torrent"

    /// Probe URL for the magnet: read-back. Any well-formed magnet: URL
    /// resolves the scheme's handler; the all-zeros info-hash keeps the
    /// probe from ever being a real add.
    private static let magnetProbeURL = URL(
        string: "magnet:?xt=urn:btih:0000000000000000000000000000000000000000")!

    static func currentMagnetHandler() -> URL? {
        NSWorkspace.shared.urlForApplication(toOpen: magnetProbeURL)
    }

    /// Nil also covers a UTI unresolvable on this system, which honestly
    /// reads as "no handler".
    static func currentTorrentHandler() -> URL? {
        guard let type = UTType(torrentContentTypeIdentifier) else { return nil }
        return NSWorkspace.shared.urlForApplication(toOpen: type)
    }

    /// Asks the system to make this app the default for magnet: links and
    /// .torrent files, then reads both defaults back and classifies them.
    /// The set-calls run concurrently; each completion is bridged to async
    /// because the SDK may defer it until AFTER a user-consent prompt.
    /// Never throws: a set-call error surfaces as `.failed`, and a clean
    /// completion whose read-back still shows another app surfaces as
    /// `.handledBy`.
    static func register() async -> DefaultHandlerReport {
        let appURL = Bundle.main.bundleURL
        async let magnetSet = setMagnetDefault(appURL)
        async let torrentSet = setTorrentDefault(appURL)
        // Read back only after both set-calls complete — the report
        // describes the settled state, not a mid-flight one.
        _ = await (magnetSet, torrentSet)
        return DefaultHandlerReport(
            magnet: classify(handler: currentMagnetHandler(),
                             setError: await magnetSet, appURL: appURL),
            torrentFile: classify(handler: currentTorrentHandler(),
                                  setError: await torrentSet, appURL: appURL))
    }

    // MARK: Pure classification

    /// Path-compares the read-back against this app's bundle (two URL
    /// objects for one bundle need not be `==`). A set-call error takes
    /// precedence — the read-back is only meaningful if the ask landed.
    nonisolated static func classify(
        handler: URL?,
        setError: Error?,
        appURL: URL
    ) -> DefaultHandlerOutcome {
        if let setError {
            return .failed(setError.localizedDescription)
        }
        guard let handler else { return .noHandler }
        if handler.standardizedFileURL.path
            == appURL.standardizedFileURL.path {
            return .isDefault
        }
        return .handledBy(displayName(of: handler))
    }

    /// The bundle's filename without the ".app" suffix (what Finder shows).
    nonisolated static func displayName(of bundleURL: URL) -> String {
        let name = bundleURL.deletingPathExtension().lastPathComponent
        return name.isEmpty ? bundleURL.lastPathComponent : name
    }

    // MARK: The set-calls (the only world-touching half)

    private static func setMagnetDefault(_ appURL: URL) async -> Error? {
        await withCheckedContinuation { continuation in
            NSWorkspace.shared.setDefaultApplication(
                at: appURL, toOpenURLsWithScheme: TorrentOpenRouter.magnetScheme
            ) { error in
                continuation.resume(returning: error)
            }
        }
    }

    /// `UTType(_:identifier:)` fails only on a syntactically INVALID
    /// identifier — never an unregistered one — so the guard reports a
    /// hard failure rather than guessing at another type; a valid but
    /// unregistered identifier reaches the setter and the read-back
    /// reports the truth.
    private static func setTorrentDefault(_ appURL: URL) async -> Error? {
        guard let type = UTType(torrentContentTypeIdentifier) else {
            return NSError(
                domain: NSCocoaErrorDomain, code: 0,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "the .torrent content type (\(torrentContentTypeIdentifier)) "
                        + "is not resolvable on this system"
                ])
        }
        return await withCheckedContinuation { continuation in
            // SDK import-name quirk: toOpenContentType: imports as
            // `toOpen:`.
            NSWorkspace.shared.setDefaultApplication(
                at: appURL, toOpen: type
            ) { error in
                continuation.resume(returning: error)
            }
        }
    }
}