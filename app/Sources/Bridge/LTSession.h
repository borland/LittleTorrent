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
/// The file's ORIGINAL path *inside the torrent* — path components joined with
/// '/' — NOT an on-disk path. Taken from libtorrent's `file_storage::layout()`,
/// which returns the ORIGINAL paths as the .torrent file declares them rather
/// than libtorrent's de-duplicated or corrected ones.
///
/// Note the version-dependent shape, which is libtorrent's and is reported
/// verbatim rather than normalised: a **v2** torrent's file tree is rooted at
/// the torrent's own name (torrent_info.cpp passes the torrent name as
/// extract_files2's root_dir), so its paths carry the torrent-name prefix —
/// "someTorrent/a" — whereas a v1 torrent's paths do not ("foo/bar.txt"). Both
/// are the torrent-relative path libtorrent itself uses on disk.
///
/// ".part" naming note (Enhancement, 2026-12-27): this is the CANONICAL name
/// the .torrent declares. While the torrent is incomplete the file lives on
/// disk under `currentName` (the same path with the engine's ".part" suffix
/// appended); the two are equal unless a rename is recorded.
@property (nonatomic, readonly, copy) NSString *name;
/// The file's CURRENT path *inside the torrent* — `name` with any rename
/// recorded through `torrent_handle::rename_file()` applied (via
/// `torrent_handle::get_renamed_files()` + `renamed_files::file_path()`,
/// file_storage.hpp:791). Equal to `name` when no rename is recorded — the
/// overwhelmingly common case; it differs while the engine's ".part"
/// partial-file naming (Enhancement, 2026-12-27) holds the file. Torrent-
/// relative, like `name` — NOT an on-disk path.
@property (nonatomic, readonly, copy) NSString *currentName;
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

/// Raw facts for one peer of a torrent (piece 2h).
///
/// Deliberately raw, like LTStatus / LTFile: the bridge copies out the
/// connection's address, the client string libtorrent decoded from the
/// handshake, the individual connection-flag bits the protocol's
/// `TorrentPeer.flags` string is built from, and the peer's progress and
/// payload rates. Composing those into the protocol's single `flags` string is
/// the Swift engine layer's job (thin-and-mechanical rule).
@interface LTPeer : NSObject

/// The peer's IP endpoint as "host:port". The EMPTY string when the peer has
/// no IP endpoint at all — libtorrent returns a default-constructed (invalid)
/// endpoint for an I2P peer, whose address is a destination rather than an
/// IP. Callers must not read an empty address as a query failure.
@property (nonatomic, readonly, copy) NSString *address;
/// Client identification string libtorrent decoded from the peer's handshake.
/// Empty while the handshake is still in progress, or when the peer sends
/// nothing recognisable.
@property (nonatomic, readonly, copy) NSString *client;
/// The peer has every piece (peer_info::seed).
@property (nonatomic, readonly) BOOL seed;
/// We opened this connection (peer_info::outgoing_connection, the ABI-2 name
/// for the flag 2.x deprecated the synonym `local_connection` for); NO means
/// the peer connected to us.
@property (nonatomic, readonly) BOOL outgoingConnection;
/// The connection is half-open — being connected.
@property (nonatomic, readonly) BOOL connecting;
/// The connection is open but the handshake has not completed, so the peer
/// cannot be identified yet.
@property (nonatomic, readonly) BOOL awaitingHandshake;
/// The socket is a uTP socket.
@property (nonatomic, readonly) BOOL utpSocket;
/// The socket runs on top of an SSL/TLS channel.
@property (nonatomic, readonly) BOOL sslSocket;
/// The connection is obfuscated with RC4.
@property (nonatomic, readonly) BOOL rc4Encrypted;
/// The handshake was obfuscated with a Diffie-Hellman exchange.
@property (nonatomic, readonly) BOOL plaintextEncrypted;
/// Fraction of the torrent's pieces this peer has, 0.0...1.0. libtorrent
/// reports 0.0 when it has no piece list yet (no metadata for that peer).
@property (nonatomic, readonly) double progress;
/// Payload bytes/second we are downloading FROM this peer. The payload rates
/// are used rather than peer_info's up_speed/down_speed, which include
/// protocol chatter; the protocol's wording is "downloading from this peer".
@property (nonatomic, readonly) NSInteger downloadRate;
/// Payload bytes/second we are uploading TO this peer.
@property (nonatomic, readonly) NSInteger uploadRate;

@end

/// Raw facts for one tracker announce entry of a torrent (piece 2h).
///
/// Deliberately raw, like the classes above. The protocol's single
/// `TorrentTracker.state` string is composed on the Swift side from
/// `message`/`lastError`/`updating`/`verified`.
///
/// ABI note: `announce_entry`'s own `message` / `last_error` / `fails` members
/// are ABI-1 only and TORRENT_DEPRECATED, so they are NOT read here. At ABI 2
/// that state lives per listen socket in `announce_entry::endpoints`, one
/// `announce_infohash` per protocol version, and those fields are plain.
@interface LTTracker : NSObject

/// The tracker URL exactly as it appeared in the `.torrent` file, the magnet
/// link's `tr=` parameter, or resume data.
@property (nonatomic, readonly, copy) NSString *announceURL;
/// The tier this tracker belongs to — lower tiers are announced first.
@property (nonatomic, readonly) NSInteger tier;
/// Number of local listen sockets this entry would announce through. ZERO
/// until an announce has actually been attempted: libtorrent creates the
/// endpoints inside `torrent::announce()`, so an entry for a torrent that has
/// not announced yet (paused, or freshly added) has none.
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

/// Which direction to move a torrent within libtorrent's download queue
/// (piece 2i).
///
/// The bridge exposes libtorrent's own four relative queue moves and does not
/// interpret them; composing "up means closer to the front of the queue" into
/// the protocol's `QueueDirection` is the Swift engine layer's job.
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
    /// file_rename_failed_alert — a `torrent_handle::rename_file()` request
    /// failed on disk; `message` carries libtorrent's error reason and
    /// `fileIndex` the file that could not be renamed (".part" naming
    /// Enhancement, 2026-12-27 — the failure-honesty channel: the engine
    /// reports this instead of letting a failed rename pass silently).
    LTAlertKindFileRenameFailed,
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
/// The file index for -FileRenameFailed (the file that could not be renamed);
/// -1 for every other kind. File indices are 0-based and stable for the
/// torrent's lifetime (the same numbering LTFile.index uses).
@property (nonatomic, readonly) NSInteger fileIndex;
/// The serialized fast-resume blob for -SaveResumeData alerts: the bencoded
/// resume data for the torrent — exactly the bytes libtorrent's own
/// write_resume_data_buf() produces for the alert's params. NIL for every
/// other kind. The engine layer persists this under the resume directory and
/// delivers it as the completion of the pending Torrent.saveResumeData()
/// request (piece 2j).
///
/// ABI note: the ABI-1 `resume_data` member of save_resume_data_alert is
/// TORRENT_DEPRECATED and is NOT read; at ABI 2 the blob is the alert's
/// add_torrent_params, serialized here (thin-and-mechanical: the bridge
/// copies the bytes out, the Swift layer decides what to do with them).
@property (nonatomic, readonly, copy, nullable) NSData *resumeData;

@end

/// One libtorrent session. Maps ~1:1 onto lt::session:
///   -initWithSavePath:dhtEnabled:  stores the session properties
///   -startWithSessionState:        creates the lt::session, optionally
///                                  restoring persisted session state
///   -stop                          synchronous teardown
///   -sessionState                  bencoded session-state snapshot (2j)
///   -addMagnet / -addTorrentFile   add a torrent, returning its info-hash
///   -removeTorrent                 remove a torrent (optionally its files)
///   -saveResumeData:               async fast-resume request (piece 2j)
///   -torrentCount / -hasTorrent    test seams
///   -statusForTorrent              raw status facts (LTStatus)
///   -filesForTorrent               raw file list (LTFile)
///   -filePrioritiesForTorrent      raw download priorities
///   -setFilePrioritiesForTorrent   set every file's priority
///   -renameFile:toName:forTorrent: rename one file (".part" naming, 2026-12-27)
///   -pieceInfoForTorrent           raw piece facts (LTPieceInfo)
///   -pieceAvailabilityForTorrent   raw per-piece availability counts
///   -peersForTorrent               raw peer list (LTPeer)
///   -trackersForTorrent            raw announce entries (LTTracker)
///   -setGlobalDownloadLimit etc.   session-wide rate limits (piece 2i)
///   -setQueueLimitsActiveDownloads: / -activeDownloadsLimit /
///   -activeSeedsLimit   session queue limits, live apply + read-back
///                      (2026-12-27 queue-management enhancement)
///   -setDownloadLimit:forTorrent:   per-torrent rate limits (piece 2i)
///   -pauseTorrent: / -resumeTorrent queueing (piece 2i)
///   -moveQueuePosition:forTorrent:
///   -setQueuePosition:forTorrent:
///   -setAutoManage:forTorrent:
///   -popAlerts                     drain pending alerts (LTAlert)
///
/// Every MUTATOR below is asynchronous inside libtorrent (they are
/// `async_call`s onto libtorrent's network thread) while the matching getters
/// are synchronous. Callers must therefore POLL after writing — see each
/// method's TIMING note. This is not a stylistic preference: a set-then-read
/// returns the previous value.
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

/// Queuing limits applied at -start (piece 2i; semantics REDEFINED by the
/// 2026-12-27 queue-management enhancement). Each maps to a libtorrent
/// setting — `active_downloads`, `active_seeds` and `active_limit`
/// (settings_pack.hpp @ f842b09) — and each value is passed THROUGH to the
/// settings pack as-is. libtorrent's semantics: upper bounds on how many
/// torrents of each kind the queue manager may keep active; **-1 (or any
/// negative value) means UNLIMITED** — settings_pack.hpp @ 87b77c0:1403,
/// "Setting the value to -1 means unlimited", and the queue manager's own
/// reader treats any negative as unlimited (session_impl.cpp @ 87b77c0:
/// 4225-4230, `get_int_setting` maps v < 0 to INT_MAX).
///
/// ⚠️ SUPERSEDED CLAIM (comment-contract fix, 2026-12-27): an earlier
/// revision of this doc stated libtorrent "would reject a negative limit
/// anyway" and used negatives as a "caller specified nothing" sentinel that
/// left libtorrent's default in place. The vendored source CONTRADICTS
/// that: negatives are the documented unlimited sentinel, never rejected
/// (there is no validation/clamping of these settings in
/// `sanitize_settings`/`validate_settings`, session_impl.cpp @ 87b77c0:
/// 1524-1566). The engine layer now always passes explicit values —
/// negative = unlimited — and libtorrent's own defaults (3 / 5 / 500) are
/// no longer silently inherited.
///
/// `active_limit` is a hard cap over the downloading and seeding limits
/// together; passing -1 (unlimited) is what makes an unlimited
/// `active_seeds` honest — libtorrent's default 500 would otherwise bound
/// "unlimited" seeding. A literal 0 would mean "pause everything"
/// (session_impl.cpp @ 87b77c0:4260-4262 — "if hard_limit is <= 0, all
/// torrents in these lists should be paused") — the engine layer never
/// sends 0.
///
/// Read-back: -activeDownloadsLimit / -activeSeedsLimit return the APPLIED
/// values (the engine protocol's `queueLimits()` rides on them).
///
/// `listenPort` (piece 2j) maps to `settings_pack::listen_interfaces` as
/// "0.0.0.0:<port>" — the wildcard binds every interface on that port. Pass
/// **-1 when the caller specified no port**, in which case libtorrent's own
/// default (an ephemeral port) stays in place; the frozen protocol's
/// SessionSettings.listenPort documents exactly this ("nil lets the engine
/// choose an ephemeral port"). NOTE the asymmetry with the queue limits
/// above: listen_interfaces has NO unlimited sentinel concept — -1 there
/// still means "unspecified".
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
/// (the bytes -sessionState produces) and is restored through libtorrent's
/// ABI-2 route — `read_session_params()` applied at construction. NOTE:
/// torrents are NOT part of that state ("The torrents in a session are not
/// part of the session_params state, they have to be restored separately",
/// session_params.hpp @ f842b09) — a restore brings back settings and DHT
/// state only, never live torrents. The engine's own settings (alert mask,
/// DHT on/off, queue limits, listen port) are always applied ON TOP of
/// anything the restored state carried, so a stale settings pack can never
/// override them. Unreadable state is logged to stderr and ignored — a
/// corrupt state file starts a fresh session rather than bricking startup.
///
/// Returns NO if a session is already running or construction failed; the
/// failure reason is printed to stderr. Idempotence note: calling this twice
/// without -stop returns NO rather than replacing the session.
- (BOOL)startWithSessionState:(nullable NSData *)sessionState;

/// Synchronous teardown: destroys the lt::session and waits for its internal
/// threads to finish. No-op when not started. Full quit-hardening is step 4;
/// with no torrents this is correct and prompt.
- (void)stop;

// MARK: Session state + fastresume (piece 2j)

/// A snapshot of the current session state as bencoded bytes — the settings
/// pack, the DHT routing-table state, and plugin state — via the ABI-2 route
/// `session_state(save_state_flags_t::all())` + `write_session_params_buf()`.
///
/// `session_state()` is a synchronous call onto libtorrent's network thread
/// (session_handle.cpp @ f842b09), so this is safe from the engine's serial
/// queue. TORRENTS ARE NOT INCLUDED: libtorrent documents that torrents are
/// not part of the session_params state and must be restored separately.
/// The bytes are the exact input -startWithSessionState: expects.
///
/// Returns nil if the session is not running.
- (nullable NSData *)sessionState;

/// Requests fast-resume data for a torrent, via
/// `torrent_handle::save_resume_data()`.
///
/// TIMING — ASYNCHRONOUS: this posts the request onto libtorrent's network
/// thread (torrent_handle.cpp @ f842b09); the blob does NOT come back as a
/// return value. It arrives later as a `save_resume_data_alert`, which
/// -popAlerts reports as an LTAlertKindSaveResumeData with its `resumeData`
/// filled in; a failure arrives as LTAlertKindSaveResumeDataFailed instead
/// (with `message` carrying libtorrent's reason). The Swift engine layer
/// correlates the alert back to the pending request and delivers the blob as
/// the completion of `Torrent.saveResumeData()`.
///
/// Returns NO if the session is not running or the info-hash is unknown.
- (BOOL)saveResumeData:(NSString *)infoHash;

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

/// Renames one file of a torrent, via `torrent_handle::rename_file()`
/// (torrent_handle.hpp @ f842b09:1422) — the primitive behind the engine's
/// ".part" partial-file naming (Enhancement, 2026-12-27). `newName` is a
/// torrent-RELATIVE path (directory components allowed; libtorrent creates
/// missing directories and refuses to overwrite an existing target —
/// storage_utils.cpp @ f842b09). The rename is legal at ANY torrent state
/// (torrent.cpp:9423 gates only on session shutdown) and SUCCEEDS even when
/// the file does not exist yet, in which case the recorded name applies to
/// the file libtorrent will create later (storage_utils.cpp:367-378).
///
/// TIMING — ASYNCHRONOUS: the rename runs on libtorrent's disk thread and is
/// recorded (and made visible through -filesForTorrent:'s `currentName`) only
/// when it completes; a set-then-read may still report the previous name.
/// Completion arrives as file_renamed_alert (success — dropped by
/// -popAlerts, outside the event set) or file_rename_failed_alert (failure —
/// reported as LTAlertKindFileRenameFailed with `message` and `fileIndex`).
/// Callers must poll -filesForTorrent: to observe the write, exactly as for
/// -setFilePriorities:forTorrent:.
///
/// Returns NO if the session is not running, the info-hash is unknown, the
/// torrent has no metadata, `index` is out range, or `newName` is empty
/// (rename_file's documented contract: new_name must not be empty).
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

/// Per-piece availability counts for a torrent (availability-grid redux,
/// 2026-12-26 — the user-authorized Engine-surface addition): ONE
/// 32-BIT INTEGER PER PIECE, indexed by piece index, in host byte order
/// (the blob is produced and consumed inside this process, so no
/// byte-order conversion happens or is needed). Each value is the number
/// of peers the session knows to have that piece — a count, never a
/// fraction.
///
/// An EMPTY blob means the engine is not tracking availability: libtorrent
/// has no piece picker then — the torrent is complete/seeding (the picker is
/// dropped once every piece is present, torrent.cpp maybe_done_flushing
/// @9486-9500) or seed mode is on (init() never builds a picker, torrent.cpp
/// @2125-2134). A merely paused/queued torrent DOES have a picker and
/// answers with zeros, not empty. `nil` means the query could not be
/// answered at all: the session is not running, the
/// info-hash is unknown, or the torrent has no metadata yet — the same
/// conditions as -pieceInfoForTorrent:.
- (nullable NSData *)pieceAvailabilityForTorrent:(NSString *)infoHash;

// MARK: Peers & trackers (piece 2h)

/// Raw facts for every peer of a torrent (see LTPeer).
///
/// An EMPTY array means the torrent answered and currently has no peers, which
/// is the normal state for a torrent that cannot announce (no tracker, or a
/// tracker that does not answer). `nil` means the query could not be answered
/// at all: the session is not running or the info-hash is unknown. Unlike the
/// piece-2g queries this does NOT require metadata — peers of a metadata-less
/// magnet are reportable, and libtorrent itself omits peers whose handshake
/// has not completed.
- (nullable NSArray<LTPeer *> *)peersForTorrent:(NSString *)infoHash;

/// Raw facts for every tracker announce entry of a torrent (see LTTracker), in
/// the order libtorrent keeps them (lowest tier first).
///
/// An EMPTY array means the torrent genuinely has no trackers — a `.torrent`
/// file with no `announce`/`announce-list` key, or a magnet with no `tr=`
/// parameters. `nil` means the query could not be answered at all.
///
/// NO metadata is required: libtorrent turns a magnet's `tr=` parameters into
/// announce entries in the torrent's constructor, so a metadata-less magnet
/// answers with its parsed tracker list rather than nil.
- (nullable NSArray<LTTracker *> *)trackersForTorrent:(NSString *)infoHash;

// MARK: Global speed limits (piece 2i)

/// Sets the session-wide download rate limit in bytes/second.
///
/// **0 means unlimited** — that is libtorrent's documented value for this
/// setting (settings_pack.hpp @ f842b09:1685, "A value of 0 means unlimited"),
/// and it is also libtorrent's own default (settings_pack.cpp @ f842b09). It
/// is NOT -1.
///
/// TIMING — callers MUST poll before reading the result back:
/// `session_handle::apply_settings()` is an `async_call` onto libtorrent's
/// network thread (session_handle.cpp @ f842b09), while `get_settings()` is a
/// `sync_call`. A set-then-read therefore legitimately returns the PREVIOUS
/// limit. This is the same class of trap as piece 2g's `prioritize_files()`,
/// but the staleness lives in the applied settings rather than in a torrent's
/// own state, and libtorrent posts no alert for a settings change.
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

// MARK: Queue limits (2026-12-27 queue-management enhancement)

/// Applies the queue-management limits to a RUNNING session (the
/// construction-time values from -initWithSavePath:... stay in effect until
/// this is called). One settings pack carrying both keys goes through
/// `session_handle::apply_settings` (session_handle.cpp @ f842b09) — the
/// SAME route the global rate limits take — and libtorrent's registered
/// apply handler for both settings (`trigger_auto_manage`,
/// settings_pack.cpp @ 87b77c0:270-271) re-runs the queue manager, so the
/// new limits take effect immediately: over-limit auto-managed torrents are
/// gracefully paused, freed slots promote queued ones. No restart needed.
///
/// Values carry libtorrent semantics DIRECTLY: **-1 (or any negative) =
/// unlimited** (settings_pack.hpp @ 87b77c0:1403). The engine layer maps
/// its `nil` = unlimited convention onto -1; 0 ("pause everything") is
/// never sent by the app layer.
///
/// TIMING — callers MUST poll: `apply_settings` is an `async_call` onto
/// libtorrent's network thread while the getters below are `sync_call`s
/// (the same class of trap as -setGlobalDownloadLimit:), so a set-then-read
/// returns the PREVIOUS values. libtorrent also defers the re-queue itself
/// by up to ~1 s if a recalculation just ran (session_impl.cpp @
/// 87b77c0:6815-6830) — the queue EFFECT can lag the settings read-back.
///
/// Returns NO if the session is not running.
- (BOOL)setQueueLimitsActiveDownloads:(NSInteger)activeDownloads
                          activeSeeds:(NSInteger)activeSeeds;

/// The APPLIED `active_downloads` limit, RAW: any negative value means
/// unlimited (libtorrent's sentinel — see -setQueueLimitsActiveDownloads:).
/// Returns nil if the session is not running (a raw negative is a legal
/// "unlimited" answer here, so the not-running case cannot use one — hence
/// the nullable NSNumber rather than an NSInteger sentinel).
- (nullable NSNumber *)activeDownloadsLimit;

/// The APPLIED `active_seeds` limit, RAW. See -activeDownloadsLimit for
/// the raw-negative encoding and the nil not-running case.
- (nullable NSNumber *)activeSeedsLimit;

// MARK: Per-torrent speed limits (piece 2i)

/// Sets this torrent's download rate limit in bytes/second.
///
/// Pass a value <= 0 for unlimited: libtorrent normalises any non-positive
/// limit to "unthrottled" in `torrent::set_limit_impl` (torrent.cpp @
/// f842b09), and -1 is the sentinel the add-time limits already use.
///
/// TIMING — callers MUST poll: `torrent_handle::set_download_limit()` is an
/// `async_call` (torrent_handle.cpp @ f842b09) while `download_limit()` is a
/// `sync_call`, so a set-then-read returns the PREVIOUS limit. No alert marks
/// the write as complete.
///
/// Returns NO if the session is not running or the info-hash is unknown.
- (BOOL)setDownloadLimit:(NSInteger)bytesPerSecond forTorrent:(NSString *)infoHash;

/// This torrent's current download rate limit, or nil if the query could not
/// be answered (session not running, unknown info-hash).
///
/// The value is RAW: **-1 means "no rate-limit class exists"** and 0 means
/// "throttled to nothing, i.e. unthrottled" — libtorrent encodes unlimited
/// two ways depending on whether a peer class has ever been created for this
/// torrent (torrent.cpp `limit_impl` @ f842b09). Deciding that both mean
/// "unlimited" is the Swift engine layer's job.
- (nullable NSNumber *)downloadLimitForTorrent:(NSString *)infoHash;

/// Sets this torrent's upload rate limit. See -setDownloadLimit:forTorrent:
/// for the unlimited value and the async/polling requirement.
- (BOOL)setUploadLimit:(NSInteger)bytesPerSecond forTorrent:(NSString *)infoHash;

/// This torrent's current upload rate limit, or nil if the query could not be
/// answered. See -downloadLimitForTorrent: for the raw encoding.
- (nullable NSNumber *)uploadLimitForTorrent:(NSString *)infoHash;

// MARK: Queueing (piece 2i)

/// Pauses a torrent (no network activity), via `torrent_handle::pause()`.
///
/// NOTE the flag semantics: `torrent::pause()` sets `torrent_flags::paused`
/// and does **NOT** clear `torrent_flags::auto_managed` (torrent.cpp @
/// f842b09 — `pause()` -> `set_paused(true, …)` touches only `m_paused`). A
/// freshly added torrent is auto-managed, so after a pause it reads
/// paused + auto-managed, which libtorrent's own accounting calls "queued"
/// rather than "user paused". Use -setAutoManage:forTorrent: to make a pause
/// user-owned.
///
/// TIMING — `torrent_handle::pause()` is an `async_call`; poll
/// `-statusForTorrent:`'s `paused` field before asserting the result.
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
/// The moves are relative and clamped by libtorrent: moving up a torrent that
/// is already at the front, or "to the back" of a queue whose last slot this
/// torrent already occupies, is a no-op. A torrent that is not in the queue
/// (a finished/seeded torrent sits at -1) cannot be moved.
///
/// TIMING — all five `queue_position_*()` calls are `async_call`s
/// (torrent_handle.cpp @ f842b09) while `queue_position()` is a `sync_call`,
/// so poll `-statusForTorrent:`'s `queuePosition` before asserting.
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
/// At ABI 2 there is no `torrent_handle::auto_managed(bool)` — that member is
/// inside `#if TORRENT_ABI_VERSION == 1` (torrent_handle.cpp @ f842b09) — so
/// this goes through `set_flags()` / `unset_flags()` on
/// `torrent_flags::auto_managed` instead. Both are `async_call`s; poll
/// `-statusForTorrent:`'s `autoManaged` field before asserting.
///
/// Turning it OFF also makes the torrent invisible to libtorrent's queue
/// manager, which is what makes an explicit pause/resume on that torrent
/// deterministic (see -pauseTorrent:).
///
/// Returns NO if the session is not running or the info-hash is unknown.
- (BOOL)setAutoManage:(BOOL)enabled forTorrent:(NSString *)infoHash;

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