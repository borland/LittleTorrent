#import <Foundation/Foundation.h>

// LittleTorrent Obj-C++ bridge — session lifecycle + capabilities.
//
// Thin by design: LTSession maps ~1:1 onto lt::session and carries no
// business logic. Threading lives on the Swift side — LibTorrentEngine owns
// one serial queue for every bridge call; this class assumes no caller thread.
//
// Nullability is annotated throughout: unannotated Obj-C imports into Swift
// as optionals.
//
// This header must stay pure Obj-C: the bridging header feeds Swift, so no
// C++/libtorrent types may appear here. The lt::session object lives in the
// .mm implementation block.

NS_ASSUME_NONNULL_BEGIN

/// Feature flags for the compiled libtorrent engine — facts about this build
/// (see +[LTSession capabilities]); never the crypto backend behind them.
@interface LTCapabilities : NSObject

/// Distributed hash table available (libtorrent built with -Ddht=ON).
@property (nonatomic, readonly) BOOL dht;
/// Peer-protocol encryption MSE/PE available (in-tree RC4 + DH key exchange).
@property (nonatomic, readonly) BOOL peerEncryptionMSEPE;
/// https:// tracker announces available. NO on the built-in-crypto path.
@property (nonatomic, readonly) BOOL httpsTrackers;

@end

/// Raw per-torrent status facts: numeric codes, no libtorrent enums, no
/// interpretation — the Swift engine layer maps them.
@interface LTStatus : NSObject

/// Torrent name from metadata. Empty while metadata is not yet available
/// (magnets still fetching metadata).
@property (nonatomic, readonly, copy) NSString *name;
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
@property (nonatomic, readonly) NSInteger peerCount;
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

/// Raw facts for one file within a torrent.
///
/// Deliberately raw, like LTStatus: the 0.0...1.0 progress fraction the engine
/// protocol asks for is computed on the Swift side, never here.
@interface LTFile : NSObject

/// File index within the torrent (0-based, stable for the torrent's lifetime).
@property (nonatomic, readonly) NSInteger index;
/// The file's ORIGINAL path *inside the torrent* (components joined with
/// '/'), NOT an on-disk path — from file_storage::layout(), which returns the
/// .torrent-declared paths, not libtorrent's de-duplicated ones. libtorrent's
/// own version-dependent shape, reported verbatim: a v2 torrent's tree is
/// rooted at the torrent's name ("someTorrent/a"), v1 paths are not
/// ("foo/bar.txt"). While the torrent is incomplete the file lives on disk
/// under `currentName` (the engine's ".part" suffix); the two are equal
/// unless a rename is recorded.
@property (nonatomic, readonly, copy) NSString *name;
/// The file's CURRENT path *inside the torrent* — `name` with any rename from
/// `torrent_handle::rename_file()` applied; equal to `name` when none is
/// recorded. Torrent-relative, like `name` — NOT an on-disk path.
@property (nonatomic, readonly, copy) NSString *currentName;
/// File size in bytes.
@property (nonatomic, readonly) long long size;
/// Number of bytes of this file known to be present locally, 0 ... size.
@property (nonatomic, readonly) long long downloaded;

@end

/// Raw piece-level facts for a torrent. One object so piece count, piece
/// length and the presence bitmap come from one snapshot and cannot disagree.
@interface LTPieceInfo : NSObject

@property (nonatomic, readonly) NSInteger pieceCount;
/// Size of each piece in bytes (the last piece may be smaller).
@property (nonatomic, readonly) NSInteger pieceLength;
/// Per-piece presence, **one byte per piece** indexed by piece index: 0 =
/// absent, 1 = fully present locally (downloaded and hash-checked). Length
/// equals pieceCount, so an empty torrent yields an empty (zero-length) blob.
@property (nonatomic, readonly, copy) NSData *presenceBits;

@end

/// Raw facts for one peer of a torrent, like LTStatus: flag bits copied out
/// as separate properties; composing them is the Swift engine layer's job.
@interface LTPeer : NSObject

/// The peer's IP endpoint as "host:port". The EMPTY string when the peer has
/// no IP endpoint — libtorrent returns a default-constructed (invalid)
/// endpoint for an I2P peer, whose address is a destination rather than an
/// IP. Do not read an empty address as a query failure.
@property (nonatomic, readonly, copy) NSString *address;
/// Client string from the peer's handshake. Empty while the handshake is in
/// progress, or when the peer sends nothing recognisable.
@property (nonatomic, readonly, copy) NSString *client;
/// The peer has every piece (peer_info::seed).
@property (nonatomic, readonly) BOOL seed;
/// We opened this connection (peer_info::outgoing_connection); NO means the
/// peer connected to us.
@property (nonatomic, readonly) BOOL outgoingConnection;
/// The connection is half-open — being connected.
@property (nonatomic, readonly) BOOL connecting;
/// The connection is open but the handshake has not completed, so the peer
/// cannot be identified yet.
@property (nonatomic, readonly) BOOL awaitingHandshake;
@property (nonatomic, readonly) BOOL utpSocket;
@property (nonatomic, readonly) BOOL sslSocket;
@property (nonatomic, readonly) BOOL rc4Encrypted;
/// The handshake was obfuscated with a Diffie-Hellman exchange.
@property (nonatomic, readonly) BOOL plaintextEncrypted;
/// Fraction of the torrent's pieces this peer has, 0.0...1.0. libtorrent
/// reports 0.0 when it has no piece list yet.
@property (nonatomic, readonly) double progress;
/// Payload bytes/second we are downloading FROM this peer — payload rates,
/// not peer_info's up/down_speed, which include protocol chatter.
@property (nonatomic, readonly) NSInteger downloadRate;
/// Payload bytes/second we are uploading TO this peer.
@property (nonatomic, readonly) NSInteger uploadRate;

@end

/// Raw facts for one tracker announce entry of a torrent; the state string is
/// composed on the Swift side from these fields.
///
/// ABI note: `announce_entry`'s own message/last_error/fails are ABI-1-only
/// and TORRENT_DEPRECATED, so they are NOT read here. At ABI 2 that state
/// lives per listen socket in `announce_entry::endpoints`.
@interface LTTracker : NSObject

/// The tracker URL exactly as it appeared in the `.torrent` file, the magnet
/// link's `tr=` parameter, or resume data.
@property (nonatomic, readonly, copy) NSString *announceURL;
/// The tier this tracker belongs to — lower tiers are announced first.
@property (nonatomic, readonly) NSInteger tier;
/// Number of local listen sockets this entry would announce through. ZERO
/// until an announce has been attempted: libtorrent creates the endpoints
/// inside `torrent::announce()`, so a paused or freshly added torrent has none.
@property (nonatomic, readonly) NSInteger endpointCount;
/// Error or warning message the tracker's last reply carried. Empty when none.
@property (nonatomic, readonly, copy) NSString *message;
/// libtorrent's own description of the last failure contacting this tracker.
/// Empty when no failure is recorded.
@property (nonatomic, readonly, copy) NSString *lastError;
/// A request is outstanding for this tracker.
@property (nonatomic, readonly) BOOL updating;
/// The tracker has returned at least one valid response.
@property (nonatomic, readonly) BOOL verified;

@end

/// Which direction to move a torrent within libtorrent's download queue.
/// The bridge exposes libtorrent's own four moves without interpreting them.
typedef NS_ENUM(NSInteger, LTQueueDirection) {
    /// Closer to the front of the queue.
    LTQueueDirectionUp = 0,
    /// Closer to the back of the queue.
    LTQueueDirectionDown,
    /// Front of the queue.
    LTQueueDirectionTop,
    /// Back of the queue.
    LTQueueDirectionBottom,
};

/// Which libtorrent alert an LTAlert was built from. The bridge reports which
/// alert it was and copies out raw facts; the Swift engine layer owns the
/// mapping onto EngineEvent.
typedef NS_ENUM(NSInteger, LTAlertKind) {
    /// add_torrent_alert — posted always on an add attempt; `message` carries
    /// libtorrent's add error when the add failed (empty on success).
    LTAlertKindAddTorrent = 0,
    /// metadata_received_alert — metadata arrived for a metadata-less add.
    LTAlertKindMetadataReceived,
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
    /// file_rename_failed_alert — a `torrent_handle::rename_file()` request
    /// failed on disk; `message` carries libtorrent's error reason and
    /// `fileIndex` the file that could not be renamed.
    LTAlertKindFileRenameFailed,
    /// log_alert — `message` carries the log line.
    LTAlertKindLog,
    /// session_error_alert — `message` carries the diagnostic.
    LTAlertKindSessionError,
};

/// One drained libtorrent alert, reduced to raw facts — a kind identifier
/// plus payload fields, no interpretation; the Swift engine layer maps these.
@interface LTAlert : NSObject

/// Which libtorrent alert this was built from.
@property (nonatomic, readonly) LTAlertKind kind;
/// The torrent's info-hash as a lowercase-hex string, or empty for alerts
/// that are not torrent-specific or whose handle was already invalid —
/// libtorrent warns a torrent alert's handle "may be invalid" by receipt.
@property (nonatomic, readonly, copy) NSString *torrentID;
/// Human-readable payload: the add error, failure reason, log line or
/// diagnostic. Empty when the kind carries no message.
@property (nonatomic, readonly, copy) NSString *message;
/// torrent_status::state_t numeric value for -StateChanged; -1 otherwise.
@property (nonatomic, readonly) NSInteger stateRaw;
/// The file index for -FileRenameFailed; -1 for every other kind.
@property (nonatomic, readonly) NSInteger fileIndex;
/// The serialized fast-resume blob for -SaveResumeData alerts: the bytes
/// libtorrent's write_resume_data_buf() produces for the alert's params. NIL
/// for every other kind. The engine layer persists it and delivers it as the
/// completion of the pending Torrent.saveResumeData() request.
///
/// ABI note: the ABI-1 `resume_data` member is TORRENT_DEPRECATED and is NOT
/// read; at ABI 2 the blob is the alert's add_torrent_params, serialized here.
@property (nonatomic, readonly, copy, nullable) NSData *resumeData;

@end

/// One libtorrent session. Maps ~1:1 onto lt::session.
///
/// Every MUTATOR below is asynchronous inside libtorrent (`async_call` onto
/// its network thread) while the matching getters are synchronous, so callers
/// must POLL after writing — a set-then-read returns the previous value.
///
/// Callers must serialize -start/-stop and other per-session bridge calls;
/// the Swift engine layer owns that serialization (one serial queue).
@interface LTSession : NSObject

/// libtorrent's version string (e.g. "2.1.3.0"); never nil.
+ (NSString * _Nonnull)engineVersion;

/// Capabilities of the compiled libtorrent (see LTCapabilities); class-level,
/// no session needed.
+ (LTCapabilities * _Nonnull)capabilities;

/// Default directory for torrent files. Stored as a property only: libtorrent
/// 2.x has no session-level save-path setting, so the engine layer applies it
/// when adding torrents.
@property (nonatomic, readonly, copy) NSString * _Nonnull savePath;

/// Whether the DHT is enabled for this session; mapped to
/// settings_pack::enable_dht at -start.
@property (nonatomic, readonly) BOOL dhtEnabled;

/// Queuing limits applied at -start, passed THROUGH to the settings pack
/// as-is: `active_downloads`, `active_seeds`, `active_limit`. libtorrent does
/// no validation, so **-1 (any negative) means UNLIMITED**
/// (settings_pack.hpp:1403). `active_limit` is a hard cap over downloading
/// and seeding together; libtorrent's default 500 would otherwise bound
/// "unlimited" seeding, so pass -1. A literal 0 means "pause everything"
/// (session_impl.cpp:4260-4262) — the engine layer never sends 0.
/// Read-back: -activeDownloadsLimit / -activeSeedsLimit return the APPLIED
/// values.
///
/// `listenPort` maps to `settings_pack::listen_interfaces` as
/// "0.0.0.0:<port>". Pass **-1 for no port** and libtorrent's ephemeral-port
/// default stays in place. NOTE the asymmetry with the queue limits: -1 here
/// means "unspecified", not "unlimited".
- (instancetype)initWithSavePath:(NSString * _Nonnull)savePath
                      dhtEnabled:(BOOL)dhtEnabled
                activeDownloads:(NSInteger)activeDownloads
                    activeSeeds:(NSInteger)activeSeeds
                   activeLimit:(NSInteger)activeLimit
                     listenPort:(NSInteger)listenPort;

/// Creates the underlying lt::session, with the fixed internal alert mask
/// covering the engine event set (see LTSession.mm).
///
/// When `sessionState` is non-nil it is previously persisted session state
/// (the bytes -sessionState produces), restored through libtorrent's ABI-2
/// route (`read_session_params()` at construction). Torrents are NOT part of
/// that state (session_params.hpp) — a restore brings back settings and DHT
/// state only. The engine's own settings are always applied ON TOP of the
/// restored state, so it can never override them. Unreadable state is logged
/// to stderr and ignored — a corrupt state file starts a fresh session.
///
/// Returns NO if a session is already running or construction failed; the
/// reason is printed to stderr.
- (BOOL)startWithSessionState:(nullable NSData *)sessionState;

/// Synchronous teardown: destroys the lt::session and waits for its internal
/// threads to finish. No-op when not started.
- (void)stop;

// MARK: Session state + fastresume

/// A snapshot of the current session state as bencoded bytes — settings pack,
/// DHT routing-table state, plugin state — via the ABI-2 route
/// `session_state(save_state_flags_t::all())` + `write_session_params_buf()`.
/// `session_state()` is a synchronous call onto libtorrent's network thread,
/// so this is safe from the engine's serial queue. TORRENTS ARE NOT INCLUDED
/// and must be restored separately; the bytes are the exact input
/// -startWithSessionState: expects.
///
/// Returns nil if the session is not running.
- (nullable NSData *)sessionState;

/// Requests fast-resume data for a torrent, via `torrent_handle::save_resume_data()`.
///
/// TIMING — ASYNCHRONOUS: the blob does NOT come back as a return value; it
/// arrives later as a `save_resume_data_alert` (-popAlerts reports it as
/// LTAlertKindSaveResumeData with `resumeData` filled in) or a failure as
/// LTAlertKindSaveResumeDataFailed. The Swift engine layer correlates the
/// alert back to the pending request.
///
/// Returns NO if the session is not running or the info-hash is unknown.
- (BOOL)saveResumeData:(NSString *)infoHash;

// MARK: Adding & removing torrents

/// Adds a torrent from a magnet link.
///
/// When `resumeData` is non-nil it is the source of the torrent's identity
/// and progress (parsed via read_resume_data); `uri` is then only a fallback
/// for what the blob does not carry. Otherwise the magnet link is parsed
/// (parse_magnet_uri). `savePath` always overrides any path carried by the
/// resume data. `downloadLimit`/`uploadLimit` are bytes/second at add time;
/// -1 means unlimited (libtorrent's sentinel).
///
/// Returns the info-hash as a lowercase-hex string (v1), or nil if the
/// session is not running, the link/blob is invalid, or the add failed;
/// the reason is printed to stderr.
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
/// read_resume_data pattern), so re-adding restores progress without
/// re-checking. Otherwise identical to -addMagnet:...:resumeData:.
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
/// no torrent with that info-hash exists; removal is immediate for session
/// bookkeeping.
- (BOOL)removeTorrent:(NSString *)infoHash deleteFiles:(BOOL)deleteFiles;

// MARK: Test seams

- (NSInteger)torrentCount;

/// Whether a torrent with the given lowercase-hex info-hash (v1) is in the
/// session.
- (BOOL)hasTorrent:(NSString *)infoHash;

// MARK: Status

/// Raw status facts for a torrent (see LTStatus), or nil if the session is
/// not running or no torrent with that info-hash exists.
- (nullable LTStatus *)statusForTorrent:(NSString *)infoHash;

// MARK: Files, priorities & pieces

/// Raw facts for every file in a torrent (see LTFile), ordered by file index.
///
/// Returns nil if the session is not running, the info-hash is unknown, or the
/// torrent has no metadata yet. An EMPTY array means the torrent answered and
/// genuinely has no files — do not read it as "query failed".
- (nullable NSArray<LTFile *> *)filesForTorrent:(NSString *)infoHash;

/// Raw download priority of every file, indexed by file index (parallel to
/// -filesForTorrent:). One NSNumber per file carrying the RAW 8-bit priority
/// (dont_download = 0, low = 1, default = 4, top = 7); mapping onto the
/// engine's two-case FilePriority is the Swift layer's job.
///
/// Returns nil if the session is not running, the info-hash is unknown, or the
/// torrent has no metadata. Pad files always report 0.
- (nullable NSArray<NSNumber *> *)filePrioritiesForTorrent:(NSString *)infoHash;

/// Renames one file of a torrent, via `torrent_handle::rename_file()` — the
/// primitive behind the engine's ".part" partial-file naming. `newName` is a
/// torrent-RELATIVE path; libtorrent creates missing directories, refuses to
/// overwrite an existing target, and accepts the rename even when the file
/// does not exist yet (the recorded name applies to the file created later).
///
/// TIMING — ASYNCHRONOUS: the rename runs on libtorrent's disk thread and is
/// visible through -filesForTorrent:'s `currentName` only when it completes;
/// a set-then-read may still report the previous name. Failure arrives as
/// file_rename_failed_alert, reported as LTAlertKindFileRenameFailed with
/// `message` and `fileIndex`. Poll -filesForTorrent: to observe the write.
///
/// Returns NO if the session is not running, the info-hash is unknown, the
/// torrent has no metadata, `index` is out range, or `newName` is empty
/// (rename_file's documented contract).
- (BOOL)renameFile:(NSInteger)index toName:(NSString *)newName forTorrent:(NSString *)infoHash;

/// Sets the download priority of every file at once, via
/// torrent_handle::prioritize_files(). `priorities` must carry exactly one entry
/// per file (see -filePrioritiesForTorrent: for the raw encoding); libtorrent
/// clamps values above its top priority and forces pad files to 0 itself.
///
/// Returns NO if the session is not running, the info-hash is unknown, the
/// torrent has no metadata, an entry is out of the 0...255 range, or the array
/// length does not match the torrent's file count.
///
/// TIMING — callers MUST poll: prioritize_files() is asynchronous and the
/// torrent records the new priorities only when the disk job completes;
/// reading them back immediately may return the previous values. No
/// file-priority alert is exposed to wait on, so a bounded poll is the only
/// way to observe the write.
///
/// The selector shape is deliberate: with the value parameter first, Swift's
/// importer names it unambiguously `setFilePriorities(_:forTorrent:)`.
- (BOOL)setFilePriorities:(NSArray<NSNumber *> *)priorities
               forTorrent:(NSString *)infoHash;

/// Piece count, piece length and per-piece presence for a torrent (see
/// LTPieceInfo), or nil under the same conditions as -filesForTorrent:.
- (nullable LTPieceInfo *)pieceInfoForTorrent:(NSString *)infoHash;

/// Per-piece availability counts for a torrent: ONE 32-BIT INTEGER PER PIECE,
/// indexed by piece index, in host byte order (the blob never leaves this
/// process). Each value is the number of peers the session knows to have that
/// piece — a count, never a fraction.
///
/// An EMPTY blob means availability is not tracked: libtorrent has no piece
/// picker then — the torrent is complete/seeding or in seed mode. A merely
/// paused/queued torrent DOES have a picker and answers with zeros, not
/// empty. `nil` means the query could not be answered at all: session not
/// running, unknown info-hash, or no metadata — same conditions as
/// -pieceInfoForTorrent:.
- (nullable NSData *)pieceAvailabilityForTorrent:(NSString *)infoHash;

// MARK: Peers & trackers

/// Raw facts for every peer of a torrent (see LTPeer).
///
/// An EMPTY array means the torrent answered and currently has no peers —
/// normal for a torrent that cannot announce. `nil` means the query could not
/// be answered at all: session not running or unknown info-hash. This does
/// NOT require metadata; libtorrent omits peers whose handshake has not
/// completed.
- (nullable NSArray<LTPeer *> *)peersForTorrent:(NSString *)infoHash;

/// Raw facts for every tracker announce entry of a torrent (see LTTracker), in
/// the order libtorrent keeps them (lowest tier first).
///
/// An EMPTY array means the torrent genuinely has no trackers; `nil` means the
/// query could not be answered at all. NO metadata is required: libtorrent
/// turns a magnet's `tr=` parameters into announce entries in the torrent's
/// constructor, so a metadata-less magnet answers with its parsed list.
- (nullable NSArray<LTTracker *> *)trackersForTorrent:(NSString *)infoHash;

// MARK: Global speed limits

/// Sets the session-wide download rate limit in bytes/second.
///
/// **0 means unlimited** — libtorrent's documented value for this setting
/// (settings_pack.hpp:1685) and its own default. It is NOT -1.
///
/// TIMING — callers MUST poll before reading back: `apply_settings()` is an
/// `async_call` onto libtorrent's network thread while `get_settings()` is a
/// `sync_call`, so a set-then-read returns the PREVIOUS limit. No alert is
/// posted for a settings change.
///
/// Returns NO if the session is not running.
- (BOOL)setGlobalDownloadLimit:(NSInteger)bytesPerSecond;

/// The current session-wide download rate limit; 0 = unlimited.
/// Returns -1 if the session is not running (no legitimate limit value is
/// negative, so -1 cannot be confused with a real answer).
- (NSInteger)globalDownloadLimit;

/// Sets the session-wide upload rate limit. See -setGlobalDownloadLimit: for
/// the unlimited value, the async timing, and the polling requirement.
- (BOOL)setGlobalUploadLimit:(NSInteger)bytesPerSecond;

/// The current session-wide upload rate limit; 0 = unlimited. See
/// -globalDownloadLimit for the not-running sentinel.
- (NSInteger)globalUploadLimit;

// MARK: Queue limits

/// Applies the queue-management limits to a RUNNING session (the
/// construction-time values stay in effect until this is called). Goes
/// through `session_handle::apply_settings` — the same route as the global
/// rate limits — and libtorrent's apply handler (`trigger_auto_manage`,
/// settings_pack.cpp:270-271) re-runs the queue manager, so the new limits
/// take effect immediately: over-limit auto-managed torrents are gracefully
/// paused, freed slots promote queued ones. No restart needed.
///
/// Values carry libtorrent semantics DIRECTLY: **-1 (any negative) =
/// unlimited** (settings_pack.hpp:1403); 0 ("pause everything") is never
/// sent by the app layer.
///
/// TIMING — callers MUST poll: `apply_settings` is an `async_call` while the
/// getters below are `sync_call`s, so a set-then-read returns the PREVIOUS
/// values. libtorrent also defers the re-queue itself by up to ~1 s
/// (session_impl.cpp:6815-6830) — the queue EFFECT can lag the read-back.
///
/// Returns NO if the session is not running.
- (BOOL)setQueueLimitsActiveDownloads:(NSInteger)activeDownloads
                          activeSeeds:(NSInteger)activeSeeds;

/// The APPLIED `active_downloads` limit, RAW: any negative means unlimited
/// (see -setQueueLimitsActiveDownloads:). Returns nil if the session is not
/// running — a raw negative is a legal "unlimited" answer here, so the
/// not-running case cannot use one (hence nullable NSNumber).
- (nullable NSNumber *)activeDownloadsLimit;

/// The APPLIED `active_seeds` limit, RAW. See -activeDownloadsLimit.
- (nullable NSNumber *)activeSeedsLimit;

// MARK: Per-torrent speed limits

/// Sets this torrent's download rate limit in bytes/second.
///
/// Pass a value <= 0 for unlimited: libtorrent normalises any non-positive
/// limit to "unthrottled" (`torrent::set_limit_impl`), and -1 is the sentinel
/// the add-time limits use.
///
/// TIMING — callers MUST poll: `set_download_limit()` is an `async_call`
/// while `download_limit()` is a `sync_call`, so a set-then-read returns the
/// PREVIOUS limit. No alert marks the write as complete.
///
/// Returns NO if the session is not running or the info-hash is unknown.
- (BOOL)setDownloadLimit:(NSInteger)bytesPerSecond forTorrent:(NSString *)infoHash;

/// This torrent's current download rate limit, or nil if the query could not
/// be answered (session not running, unknown info-hash).
///
/// The value is RAW: **-1 means "no rate-limit class exists"** and 0 means
/// "unthrottled" — libtorrent encodes unlimited two ways depending on
/// whether a peer class was ever created for this torrent (`limit_impl`).
/// Deciding that both mean "unlimited" is the Swift engine layer's job.
- (nullable NSNumber *)downloadLimitForTorrent:(NSString *)infoHash;

/// Sets this torrent's upload rate limit. See -setDownloadLimit:forTorrent:
/// for the unlimited value and the async/polling requirement.
- (BOOL)setUploadLimit:(NSInteger)bytesPerSecond forTorrent:(NSString *)infoHash;

/// This torrent's current upload rate limit, or nil if the query could not be
/// answered. See -downloadLimitForTorrent: for the raw encoding.
- (nullable NSNumber *)uploadLimitForTorrent:(NSString *)infoHash;

// MARK: Queueing

/// Pauses a torrent (no network activity), via `torrent_handle::pause()`.
///
/// NOTE: pause() sets `torrent_flags::paused` and does **NOT** clear
/// `torrent_flags::auto_managed`, so a freshly added torrent reads
/// paused + auto-managed after a pause — libtorrent's accounting calls that
/// "queued", not "user paused". Use -setAutoManage:forTorrent: to make a
/// pause user-owned.
///
/// TIMING — `pause()` is an `async_call`; poll `-statusForTorrent:`'s `paused`
/// field before asserting the result.
///
/// Returns NO if the session is not running or the info-hash is unknown.
- (BOOL)pauseTorrent:(NSString *)infoHash;

/// Resumes a paused torrent, via `torrent_handle::resume()`. Like
/// -pauseTorrent: it leaves `auto_managed` exactly as it was, and it is an
/// `async_call` — poll before asserting.
///
/// Returns NO if the session is not running or the info-hash is unknown.
- (BOOL)resumeTorrent:(NSString *)infoHash;

/// Moves a torrent within the download queue by one step, to the front, or to
/// the back (see LTQueueDirection).
///
/// The moves are relative and clamped by libtorrent: moving up at the front,
/// or "to the back" when already last, is a no-op. A torrent not in the queue
/// (finished/seeded sits at -1) cannot be moved.
///
/// TIMING — the `queue_position_*()` calls are `async_call`s while
/// `queue_position()` is a `sync_call`, so poll `-statusForTorrent:`'s
/// `queuePosition` before asserting.
///
/// Returns NO if the session is not running, the info-hash is unknown, or the
/// direction is unrecognised.
- (BOOL)moveQueuePosition:(LTQueueDirection)direction forTorrent:(NSString *)infoHash;

/// Sets a torrent's absolute queue position (0 = the front). Positions beyond
/// the end of the queue are clamped to the last slot by libtorrent.
///
/// TIMING — as for -moveQueuePosition:forTorrent:: poll before asserting.
///
/// Returns NO if the session is not running, the info-hash is unknown, or
/// `position` is negative.
- (BOOL)setQueuePosition:(NSInteger)position forTorrent:(NSString *)infoHash;

/// Turns libtorrent's queue management for this torrent on or off.
///
/// At ABI 2 there is no `torrent_handle::auto_managed(bool)` — it is inside
/// `#if TORRENT_ABI_VERSION == 1` — so this goes through `set_flags()` /
/// `unset_flags()` on `torrent_flags::auto_managed`. Both are `async_call`s;
/// poll `-statusForTorrent:`'s `autoManaged` field before asserting.
///
/// Turning it OFF also makes the torrent invisible to libtorrent's queue
/// manager, which is what makes an explicit pause/resume on that torrent
/// deterministic (see -pauseTorrent:).
///
/// Returns NO if the session is not running or the info-hash is unknown.
- (BOOL)setAutoManage:(BOOL)enabled forTorrent:(NSString *)infoHash;

// MARK: Alerts

/// Drains the session's pending libtorrent alerts into LTAlert objects.
///
/// Returns an empty array when the session is not running. Alert types outside
/// the engine's event set are skipped rather than reported; the alert mask
/// configured at -start already restricts which categories are ever posted.
///
/// OWNERSHIP CONTRACT: libtorrent's session keeps owning the alert objects
/// and they stay valid only until the NEXT -popAlerts call
/// (session_handle.hpp), so every fact is copied out here and nothing is
/// deleted. Callers must not retain the underlying libtorrent alerts.
- (NSArray<LTAlert *> *)popAlerts;

@end

NS_ASSUME_NONNULL_END