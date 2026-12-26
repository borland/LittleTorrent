// LittleTorrent — app layer: the default-handler registration behind the
// settings-dialog button (default-handler requirement, 2026-12-26).
//
// Boundary discipline (2a-Q1(a)): this lives in app/Sources/UI/ and must
// never name a bridge type — only EngineLibtorrent/ touches the bridge.
// It names only AppKit/UniformTypeIdentifiers platform APIs and the app's
// own bundle.
//
// WHAT macOS ACTUALLY OFFERS (researched against the macOS 27.2 SDK,
// 2026-12-26 — read this before "simplifying" the approach):
//  - Declaring CFBundleURLTypes / CFBundleDocumentTypes (project.yml)
//    makes the app a LAUNCHSERVICES CANDIDATE for magnet: and .torrent.
//    The system picks the default; there is no install-time "make me the
//    default" step — LSHandlerRank Owner (declared in project.yml) is the
//    Info.plist ranking hint on the DOCUMENT-TYPE entry; a URL-scheme
//    entry has no documented rank key, so the magnet: default follows the
//    user's choice (the sheet's guidance says exactly that).
//  - The old C APIs (LSSetDefaultHandlerForURLScheme,
//    LSSetDefaultRoleHandlerForContentType) are DEPRECATED in the SDK
//    ("API_TO_BE_DEPRECATED") and their deprecation notes point at the
//    macOS 12+ NSWorkspace replacements — those are the sanctioned,
//    public, non-private route, and they are what this file uses.
//  - The NSWorkspace setters are ASKS, NOT GUARANTEES: their SDK docs
//    say "Some UTTypes require user consent before you can change their
//    handlers. If a change requires user consent, the system will ask
//    the user asynchronously before invoking the completion handler."
//    So the honest contract is: ASK the system, then READ THE RESULT
//    BACK and report what is actually true — never claim success the
//    read-back does not confirm. That is exactly what `register()` does:
//    set (both types) → read back (both) → classify each against this
//    app's own bundle → the report the settings sheet renders.
//  - The read-back APIs are public: `urlForApplication(toOpen:)`
//    (URL-scheme overload for magnet:, UTType overload for the .torrent
//    content type).
//
// The .torrent side keys on the app's OWN exported UTI
// (com.littorrent.torrent, declared in project.yml's
// UTExportedTypeDeclarations): macOS has no system-declared UTI for
// .torrent on this host (verified: Spotlight resolves the extension to
// a per-file dynamic uti, and no candidate app exists), so an
// app-exported type is the only stable identifier to set and read back.
// The identifier is pinned against the built bundle's plist by
// testHostAppBundleDeclaresMagnetSchemeAndTorrentDocumentType — a
// project.yml rename without a code rename fails the test, not the
// user's default-handler state.

import AppKit
import Foundation
import UniformTypeIdentifiers

// MARK: - Outcome model

/// What the system says the default handler is, in report terms. Value
/// type — the settings sheet renders it; the unit tests classify it
/// without touching LaunchServices.
enum DefaultHandlerOutcome: Equatable {
    /// LittleTorrent IS the default handler for this item kind.
    case isDefault
    /// The system kept (or chose) another app. The payload is that
    /// app's display name (bundle filename without ".app").
    case handledBy(String)
    /// The system has no handler at all for this kind.
    case noHandler
    /// The set-default call itself failed (the SDK's NSError).
    case failed(String)
}

/// The register() report: one outcome per item kind, rendered by the
/// settings sheet. `Identifiable` so SwiftUI's `.sheet(item:)` can drive
/// it (a fresh report per invocation — the id is the report's identity).
struct DefaultHandlerReport: Identifiable {
    let id = UUID()
    /// The outcome for magnet: links.
    let magnet: DefaultHandlerOutcome
    /// The outcome for .torrent files.
    let torrentFile: DefaultHandlerOutcome

    /// Whether BOTH kinds ended up with LittleTorrent as the default —
    /// the sheet's headline. (An honest headline: it is derived from the
    /// READ-BACK, never from the set-call's silence.)
    var isFullyDefault: Bool {
        magnet == .isDefault && torrentFile == .isDefault
    }
}

// MARK: - Registrar

/// The settings button's action: ask LaunchServices to make LittleTorrent
/// the default handler for magnet: links and .torrent files, then report
/// the truth (see the file header for why "ask + read back" IS the
/// honest registration on modern macOS — there is no silent-registration
/// API, and the SDK's own setters are documented as potentially
/// user-consent-gated).
@MainActor
enum DefaultHandlerRegistration {

    /// The app's exported .torrent UTI — MUST match project.yml's
    /// UTExportedTypeDeclarations / CFBundleDocumentTypes entry (pinned
    /// by testHostAppBundleDeclaresMagnetSchemeAndTorrentDocumentType).
    /// `nonisolated`: a Sendable constant the synchronous unit tests read
    /// from nonisolated test bodies — no actor state involved.
    nonisolated static let torrentContentTypeIdentifier = "com.littorrent.torrent"

    /// A probe URL for the magnet: scheme read-back. Any well-formed
    /// magnet: URL resolves the scheme's handler; the (invalid,
    /// all-zeros) info-hash keeps the probe from ever being a real add.
    private static let magnetProbeURL = URL(
        string: "magnet:?xt=urn:btih:0000000000000000000000000000000000000000")!

    /// The current default handler for magnet: links, or nil (no handler).
    static func currentMagnetHandler() -> URL? {
        NSWorkspace.shared.urlForApplication(toOpen: magnetProbeURL)
    }

    /// The current default handler for the app's .torrent UTI, or nil
    /// (no handler — or the UTI is not resolvable on this system, which
    /// reads as "no handler" honestly).
    static func currentTorrentHandler() -> URL? {
        guard let type = UTType(torrentContentTypeIdentifier) else { return nil }
        return NSWorkspace.shared.urlForApplication(toOpen: type)
    }

    /// Asks the system to make `applicationURL` the default for magnet:
    /// links AND .torrent files, then reads both defaults back and
    /// classifies them against this app. The set-calls run concurrently;
    /// each completion is bridged to async (the SDK may defer the
    /// completion until AFTER an asynchronous user-consent prompt — the
    /// bridge must not block the main thread while waiting).
    ///
    /// Never throws and never claims more than the read-back confirms:
    /// a set-call error surfaces as `.failed(<SDK message>)`; a clean
    /// completion whose read-back still shows another app surfaces as
    /// `.handledBy(<that app>)` — the honest "the system kept its
    /// choice" report the sheet explains to the user.
    static func register() async -> DefaultHandlerReport {
        let appURL = Bundle.main.bundleURL
        async let magnetSet = setMagnetDefault(appURL)
        async let torrentSet = setTorrentDefault(appURL)
        // The read-back happens AFTER both set-calls complete — the
        // report describes the state the system settled on, not a
        // mid-flight one.
        _ = await (magnetSet, torrentSet)
        return DefaultHandlerReport(
            magnet: classify(handler: currentMagnetHandler(),
                             setError: await magnetSet, appURL: appURL),
            torrentFile: classify(handler: currentTorrentHandler(),
                                  setError: await torrentSet, appURL: appURL))
    }

    // MARK: Pure classification (the unit-tested half)

    /// Classifies a read-back handler URL against this app: the SAME
    /// bundle (path-compared — two URL objects for one bundle need not
    /// be `==`) is `.isDefault`; a different bundle is `.handledBy` its
    /// display name; nil is `.noHandler`. A set-call error takes
    /// precedence — the read-back is only meaningful if the ask landed.
    ///
    /// `nonisolated`: pure classification, no actor state — the unit
    /// tests call it from synchronous test bodies.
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

    /// The app's display name for a bundle URL: the filename without the
    /// ".app" suffix (what Finder shows). `nonisolated` (pure).
    nonisolated static func displayName(of bundleURL: URL) -> String {
        let name = bundleURL.deletingPathExtension().lastPathComponent
        return name.isEmpty ? bundleURL.lastPathComponent : name
    }

    // MARK: The set-calls (the only world-touching half)

    /// The magnet: scheme ask — SDK-completion bridged to async.
    private static func setMagnetDefault(_ appURL: URL) async -> Error? {
        await withCheckedContinuation { continuation in
            NSWorkspace.shared.setDefaultApplication(
                at: appURL, toOpenURLsWithScheme: TorrentOpenRouter.magnetScheme
            ) { error in
                continuation.resume(returning: error)
            }
        }
    }

    /// The .torrent content-type ask — same bridging. The UTType is
    /// constructed from the app's own exported identifier: `UTType(_:identifier:)`
    /// fails ONLY on a syntactically INVALID identifier (the constant-rename
    /// scenario the unit tests pin) — never on an unregistered one — and
    /// that guard reports the failure honestly rather than guessing at
    /// another type. A valid-but-unregistered identifier reaches the setter
    /// and the read-back reports the truth (the SDK's error, or `.noHandler`).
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
            // Swift import name note: the SDK's
            // `setDefaultApplicationAtURL:toOpenContentType:completionHandler:`
            // imports as `setDefaultApplication(at:toOpen:completionHandler:)`
            // (verified against the macOS 27.2 SDK by compiling the call —
            // the label is `toOpen:`, NOT `toOpenContentType:`).
            NSWorkspace.shared.setDefaultApplication(
                at: appURL, toOpen: type
            ) { error in
                continuation.resume(returning: error)
            }
        }
    }
}