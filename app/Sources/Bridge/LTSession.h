#import <Foundation/Foundation.h>

// LittleTorrent Obj-C++ bridge — session lifecycle + capabilities (piece 2d).
//
// Thin and mechanical by design: LTSession maps ~1:1 onto lt::session and
// carries no business logic, no threading policy, and no UI concerns. All
// threading discipline lives on the Swift side — LibTorrentEngine owns one
// serial queue for every bridge call (decision 2a-Q3(b)); this class neither
// enforces nor assumes a particular caller thread.
//
// Nullability is annotated throughout (decisions.md): unannotated Obj-C
// imports into Swift as genuine optionals and would leak String? into the
// engine surface. The piece-2c bridge header established this pattern.
//
// This header must stay pure Obj-C: the bridging header feeds Swift, so no
// C++/libtorrent types may appear here. The lt::session object lives in the
// .mm implementation block.

NS_ASSUME_NONNULL_BEGIN

/// Honest feature flags for the compiled libtorrent engine.
///
/// These are facts about *this build* — see `+[LTSession capabilities]` for
/// the why. The engine protocol only ever sees flags such as HTTPS-tracker
/// support, never the crypto backend that provides them (decisions.md).
@interface LTCapabilities : NSObject

/// Distributed hash table available (libtorrent built with -Ddht=ON).
@property (nonatomic, readonly) BOOL dht;
/// Peer-protocol encryption MSE/PE available (in-tree RC4 + DH key exchange).
@property (nonatomic, readonly) BOOL peerEncryptionMSEPE;
/// https:// tracker announces available. NO on the built-in-crypto path.
@property (nonatomic, readonly) BOOL httpsTrackers;

@end

/// Raw per-torrent facts for the engine's status snapshot (piece 2e).
///
/// Deliberately raw: numeric state codes, no libtorrent enums, no policy.
/// The Swift engine layer maps these onto the frozen TorrentStatus value
/// type; the bridge never interprets them (thin-and-mechanical rule).
@interface LTStatus : NSObject

/// Torrent name from metadata. Empty while metadata is not yet available
/// (magnets still fetching metadata).
@property (nonatomic, readonly, copy) NSString *name;
/// Directory the torrent's files live in.
@property (nonatomic, readonly, copy) NSString *savePath;
/// Total size of all files in bytes.
@property (nonatomic, readonly) long long totalSize;
/// Total size of the files the user actually wants, in bytes.
@property (nonatomic, readonly) long long wantedSize;
/// Size of the wanted data already present, in bytes.
@property (nonatomic, readonly) long long wantedDone;
/// Current download speed in payload bytes/second.
@property (nonatomic, readonly) NSInteger downloadRate;
/// Current upload speed in payload bytes/second.
@property (nonatomic, readonly) NSInteger uploadRate;
/// Number of peers currently connected.
@property (nonatomic, readonly) NSInteger peerCount;
/// Number of connected peers that are seeds.
@property (nonatomic, readonly) NSInteger seedCount;
/// Position in the engine's download queue; -1 when not queued.
@property (nonatomic, readonly) NSInteger queuePosition;
/// libtorrent torrent_status::state_t numeric value (1 = checking files,
/// 2 = downloading metadata, 3 = downloading, 4 = finished, 5 = seeding,
/// 7 = checking resume data — the complete ABI-2 set). The engine maps it.
@property (nonatomic, readonly) NSInteger stateRaw;
/// Torrent is paused (torrent_flags::paused).
@property (nonatomic, readonly) BOOL paused;
/// Torrent is auto-managed (torrent_flags::auto_managed) — the engine
/// combines this with paused to detect the "queued for an active slot"
/// state (see torrent.cpp current_stats_state()).
@property (nonatomic, readonly) BOOL autoManaged;
/// Full metadata (name, file list, pieces) is available.
@property (nonatomic, readonly) BOOL hasMetadata;

@end

/// Raw facts for one file within a torrent (piece 2g).
///
/// Deliberately raw, like LTStatus: the bridge copies out the file's index, its
/// path inside the torrent, its size, and how many bytes of it are present. The
/// 0.0...1.0 fraction the engine protocol asks for is computed on the Swift
/// side, never here (thin-and-mechanical rule).
@interface LTFile : NSObject

/// File index within the torrent (0-based, stable for the torrent's lifetime).
@property (nonatomic, readonly) NSInteger index;
/// The file's path *inside the torrent* — path components joined with '/' —
/// NOT an on-disk path. Taken from libtorrent's `file_storage::layout()`, which
/// returns the ORIGINAL paths as the .torrent file declares them rather than
/// libtorrent's de-duplicated or corrected ones.
///
/// Note the version-dependent shape, which is libtorrent's and is reported
/// verbatim rather than normalised: a **v2** torrent's file tree is rooted at
/// the torrent's own name (torrent_info.cpp passes the torrent name as
/// extract_files2's root_dir), so its paths carry the torrent-name prefix —
/// "someTorrent/a" — whereas a v1 torrent's paths do not ("foo/bar.txt"). Both
/// are the torrent-relative path libtorrent itself uses on disk.
@property (nonatomic, readonly, copy) NSString *name;
/// File size in bytes.
@property (nonatomic, readonly) long long size;
/// Number of bytes of this file known to be present locally, 0 ... size.
@property (nonatomic, readonly) long long downloaded;

@end

/// Raw piece-level facts for a torrent (piece 2g).
///
/// One object rather than three separate queries: piece count, piece length and
/// the presence bitmap are all read from the same torrent_info/handle snapshot,
/// so they cannot disagree with each other.
@interface LTPieceInfo : NSObject

/// Total number of pieces.
@property (nonatomic, readonly) NSInteger pieceCount;
/// Size of each piece in bytes (the last piece may be smaller).
@property (nonatomic, readonly) NSInteger pieceLength;
/// Per-piece presence, **one byte per piece** indexed by piece index: 0 =
/// absent, 1 = fully present locally (downloaded and hash-checked). Length
/// equals pieceCount, so an empty torrent yields an empty (zero-length) blob.
@property (nonatomic, readonly, copy) NSData *presenceBits;

@end

/// Which libtorrent alert an LTAlert was built from (piece 2f).
///
/// One case per member of the piece-2b event set that an alert can carry,
/// plus the two pause/resume alerts and the session-level diagnostics. The
/// bridge never decides what an alert *means* — it reports which alert it was
/// and copies out the raw facts; the Swift engine layer owns the mapping onto
/// EngineEvent (thin-and-mechanical rule).
typedef NS_ENUM(NSInteger, LTAlertKind) {
    /// add_torrent_alert — posted always on an add attempt; `message` carries
    /// libtorrent's add error when the add failed (empty on success).
    LTAlertKindAddTorrent = 0,
    /// metadata_received_alert — metadata arrived for a metadata-less add.
    LTAlertKindMetadataReceived,
    /// torrent_checked_alert — hash checking completed.
    LTAlertKindTorrentChecked,
    /// state_changed_alert — `stateRaw` carries the new torrent_status::state_t.
    LTAlertKindStateChanged,
    /// torrent_finished_alert — all wanted data present, torrent seeding.
    LTAlertKindTorrentFinished,
    /// torrent_paused_alert — a pause request took effect.
    LTAlertKindTorrentPaused,
    /// torrent_resumed_alert — a resume request took effect. Carries no
    /// resulting state (see LTSession.mm).
    LTAlertKindTorrentResumed,
    /// save_resume_data_alert — resume data was generated.
    LTAlertKindSaveResumeData,
    /// save_resume_data_failed_alert — `message` carries the failure reason.
    LTAlertKindSaveResumeDataFailed,
    /// log_alert — `message` carries the log line.
    LTAlertKindLog,
    /// session_error_alert — `message` carries the diagnostic.
    LTAlertKindSessionError,
};

/// One drained libtorrent alert, reduced to raw facts (piece 2f).
///
/// Deliberately raw, like LTStatus: a kind identifier plus the payload fields
/// the piece-2b event set needs. No libtorrent enums, no interpretation, no
/// policy — the Swift engine layer maps these onto EngineEvent.
@interface LTAlert : NSObject

/// Which libtorrent alert this was built from.
@property (nonatomic, readonly) LTAlertKind kind;
/// The torrent's info-hash as a lowercase-hex string, or the empty string for
/// alerts that are not torrent-specific (log, session error) or whose handle
/// was already invalid. libtorrent warns that a torrent alert's handle "may be
/// invalid" by the time it is received, so an empty id is possible.
@property (nonatomic, readonly, copy) NSString *torrentID;
/// Human-readable payload: libtorrent's add error (-addTorrent), the failure
/// reason (-SaveResumeDataFailed), the log line (-Log) or the diagnostic
/// (-SessionError). Empty when the kind carries no message.
@property (nonatomic, readonly, copy) NSString *message;
/// torrent_status::state_t numeric value for -StateChanged; -1 for every other
/// kind. The engine maps it (the same mapping LTStatus.stateRaw uses).
@property (nonatomic, readonly) NSInteger stateRaw;

@end

/// One libtorrent session. Maps ~1:1 onto lt::session:
///   -initWithSavePath:dhtEnabled:  stores the session properties
///   -start                         creates the lt::session
///   -stop                          synchronous teardown
///   -addMagnet / -addTorrentFile   add a torrent, returning its info-hash
///   -removeTorrent                 remove a torrent (optionally its files)
///   -torrentCount / -hasTorrent    test seams
///   -statusForTorrent              raw status facts (LTStatus)
///   -filesForTorrent               raw file list (LTFile)
///   -filePrioritiesForTorrent      raw download priorities
///   -setFilePrioritiesForTorrent   set every file's priority
///   -pieceInfoForTorrent           raw piece facts (LTPieceInfo)
///   -popAlerts                     drain pending alerts (LTAlert)
///
/// Callers must serialize -start/-stop with each other and with any other
/// per-session bridge calls; the Swift engine layer owns that serialization
/// (one serial queue — decision 2a-Q3(b)).
@interface LTSession : NSObject

/// libtorrent's version string (e.g. "2.1.3.0"); never nil.
/// Class-level fact about the linked library — no session needed.
+ (NSString * _Nonnull)engineVersion;

/// Honest capabilities of the compiled libtorrent (see LTCapabilities).
/// Class-level facts — no session needed.
+ (LTCapabilities * _Nonnull)capabilities;

/// Default directory for torrent files. Stored as a property only: libtorrent
/// 2.x has no session-level save-path setting (verified against
/// settings_pack.hpp @ f842b09), so the engine layer uses this as the default
/// when adding torrents (piece 2e).
@property (nonatomic, readonly, copy) NSString * _Nonnull savePath;

/// Whether the DHT is enabled for this session; mapped to
/// settings_pack::enable_dht at -start.
@property (nonatomic, readonly) BOOL dhtEnabled;

- (instancetype)initWithSavePath:(NSString * _Nonnull)savePath
                      dhtEnabled:(BOOL)dhtEnabled;

/// Creates the underlying lt::session, with the fixed internal alert mask
/// covering the engine event set (see LTSession.mm).
///
/// Returns NO if a session is already running or construction failed; the
/// failure reason is printed to stderr. Idempotence note: calling -start
/// twice without -stop returns NO rather than replacing the session.
- (BOOL)start;

/// Synchronous teardown: destroys the lt::session and waits for its internal
/// threads to finish. No-op when not started. Full quit-hardening is step 4;
/// with no torrents this is correct and prompt.
- (void)stop;

// MARK: Adding & removing torrents (piece 2e)

/// Adds a torrent from a magnet link.
///
/// When `resumeData` is non-nil it is the source of the torrent's identity
/// and progress state (parsed via read_resume_data); `uri` is then only
/// used as a fallback when the blob carries neither metadata nor an
/// info-hash. Otherwise the magnet link is parsed (parse_magnet_uri).
///
/// `savePath` always overrides any path carried by the resume data.
/// `downloadLimit`/`uploadLimit` are bytes/second applied at add time;
/// pass -1 for unlimited (libtorrent's sentinel). `paused` starts the
/// torrent paused.
///
/// Returns the info-hash as a lowercase-hex string (v1), or nil if the
/// session is not running, the link/blob is invalid, or the add failed;
/// the failure reason is printed to stderr.
- (nullable NSString *)addMagnet:(NSString *)uri
                        savePath:(NSString *)savePath
                          paused:(BOOL)paused
                 downloadLimit:(NSInteger)downloadLimit
                   uploadLimit:(NSInteger)uploadLimit
                      resumeData:(nullable NSData *)resumeData;

/// Adds a torrent from the contents of a `.torrent` file.
///
/// `torrentData` is always the metadata source. When `resumeData` is
/// non-nil its progress/state fields are layered underneath (the documented
/// read_resume_data pattern: parse resume fields, then attach the
/// torrent_info on top), so re-adding restores progress without re-checking.
///
/// Otherwise identical to -addMagnet:savePath:paused:downloadLimit:uploadLimit:resumeData:.
- (nullable NSString *)addTorrentFile:(NSData *)torrentData
                             savePath:(NSString *)savePath
                               paused:(BOOL)paused
                      downloadLimit:(NSInteger)downloadLimit
                        uploadLimit:(NSInteger)uploadLimit
                           resumeData:(nullable NSData *)resumeData;

/// Removes a torrent by its lowercase-hex info-hash. When `deleteFiles` is
/// YES the torrent's files are deleted from disk as well.
///
/// Returns NO if the session is not running, the hash is not valid hex, or
/// no torrent with that info-hash exists (the engine maps that to a
/// throw); removal itself is immediate for session bookkeeping.
- (BOOL)removeTorrent:(NSString *)infoHash deleteFiles:(BOOL)deleteFiles;

// MARK: Test seams

/// Number of torrents currently in the session.
- (NSInteger)torrentCount;

/// Whether a torrent with the given lowercase-hex info-hash (v1) is in the
/// session.
- (BOOL)hasTorrent:(NSString *)infoHash;

// MARK: Status

/// Raw status facts for a torrent (see LTStatus), or nil if the session is
/// not running or no torrent with that info-hash exists.
- (nullable LTStatus *)statusForTorrent:(NSString *)infoHash;

// MARK: Files, priorities & pieces (piece 2g)

/// Raw facts for every file in a torrent (see LTFile), ordered by file index.
///
/// Returns nil if the session is not running, the info-hash is unknown, or the
/// torrent has no metadata yet. An EMPTY array is different from nil: it means
/// the torrent answered and genuinely has no files. Callers must not read an
/// empty result as "query failed".
- (nullable NSArray<LTFile *> *)filesForTorrent:(NSString *)infoHash;

/// Raw download priority of every file, indexed by file index (parallel to
/// -filesForTorrent:). One NSNumber per file carrying the RAW priority value —
/// libtorrent's scale is 8-bit, not boolean (download_priority.hpp @ f842b09:
/// dont_download = 0, low_priority = 1, default_priority = 4, top_priority =
/// 7). The bridge does NOT interpret these: mapping them onto the protocol's
/// two-case FilePriority is the Swift engine layer's job.
///
/// Returns nil if the session is not running, the info-hash is unknown, or the
/// torrent has no metadata. Note that pad files always report 0.
- (nullable NSArray<NSNumber *> *)filePrioritiesForTorrent:(NSString *)infoHash;

/// Sets the download priority of every file at once, via
/// torrent_handle::prioritize_files(). `priorities` must carry exactly one entry
/// per file (see -filePrioritiesForTorrent: for the raw encoding); libtorrent
/// clamps values above its top priority and forces pad files to 0 itself.
///
/// Returns NO if the session is not running, the info-hash is unknown, the
/// torrent has no metadata, an entry is out of the 0...255 range, or the array
/// length does not match the torrent's file count.
///
/// TIMING — callers MUST poll: torrent_handle::prioritize_files() is an
/// *asynchronous* call, and the torrent only records the new priorities when the
/// underlying disk job completes (torrent_handle.hpp @ f842b09 documents this
/// and points at file_prio_alert as the synchronisation point). Reading the
/// priorities back immediately may still return the previous values. The frozen
/// engine surface exposes no file-priority alert to wait on, so a bounded poll
/// is the only correct way to observe the write.
///
/// The selector is written `-setFilePriorities:forTorrent:` rather than
/// `-setFilePrioritiesForTorrent:priorities:` because Swift's Obj-C importer
/// renames the latter into a shape that is not guessable from the selector;
/// with the value parameter first the Swift name is unambiguously
/// `setFilePriorities(_:forTorrent:)`.
- (BOOL)setFilePriorities:(NSArray<NSNumber *> *)priorities
               forTorrent:(NSString *)infoHash;

/// Piece count, piece length and per-piece presence for a torrent (see
/// LTPieceInfo), or nil under the same conditions as -filesForTorrent:.
- (nullable LTPieceInfo *)pieceInfoForTorrent:(NSString *)infoHash;

// MARK: Alerts (piece 2f)

/// Drains the session's pending libtorrent alerts into LTAlert objects.
///
/// Returns an empty array when the session is not running. Alert types outside
/// the piece-2b event set are skipped rather than reported (piece 2f's spec
/// allows unhandled alerts to be dropped); the alert mask configured at -start
/// already restricts which categories are ever posted.
///
/// Ownership: libtorrent's session keeps owning the alert objects and they stay
/// valid only until the NEXT -popAlerts call (session_handle.hpp @ f842b09),
/// so every fact is copied out into an LTAlert here and nothing is deleted.
/// Callers must not retain the underlying libtorrent alerts.
- (NSArray<LTAlert *> *)popAlerts;

@end

NS_ASSUME_NONNULL_END