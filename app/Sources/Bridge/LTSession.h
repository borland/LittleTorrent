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

/// One libtorrent session. Maps ~1:1 onto lt::session:
///   -initWithSavePath:dhtEnabled:  stores the session properties
///   -start                         creates the lt::session
///   -stop                          synchronous teardown
///
/// Callers must serialize -start/-stop with each other and with any future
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

@end

NS_ASSUME_NONNULL_END