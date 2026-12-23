#import "LTSession.h"

#include <libtorrent/alert.hpp>
#include <libtorrent/session.hpp>
#include <libtorrent/session_params.hpp>
#include <libtorrent/settings_pack.hpp>
#include <libtorrent/version.hpp>

#include <cstdio>
#include <memory>
#include <stdexcept>

namespace {

// Fixed alert mask covering the piece-2b EngineEvent set. Every category and
// alert name below was verified against the vendored headers @ f842b09
// (alert.hpp, alert_types.hpp) — do not guess names here:
//
//   status      -> add_torrent_alert          (EngineEvent.torrentAdded)
//                  metadata_received_alert    (EngineEvent.metadataReceived)
//                  torrent_checked_alert      (EngineEvent.hashChecked)
//                  state_changed_alert        (EngineEvent.stateChanged)
//                  torrent_finished_alert     (EngineEvent.torrentFinished)
//                  torrent_paused_alert / torrent_resumed_alert (state moves)
//   storage     -> save_resume_data_alert        (EngineEvent.resumeDataSaved)
//                  save_resume_data_failed_alert (EngineEvent.resumeDataFailed)
//   error       -> resume-data failures, session_error_alert (diagnostics)
//   session_log -> log_alert                  (EngineEvent.sessionLog)
//
// Alerts outside these categories are never posted, so the event set cannot
// be silently starved. Piece 2f drains alerts through this mask.
constexpr lt::alert_category_t kAlertMask =
    lt::alert_category::status
    | lt::alert_category::storage
    | lt::alert_category::error
    | lt::alert_category::session_log;

}  // namespace

// Internal readwrite view so +[LTSession capabilities] can populate the
// readonly public properties.
@interface LTCapabilities ()
@property (nonatomic, readwrite) BOOL dht;
@property (nonatomic, readwrite) BOOL peerEncryptionMSEPE;
@property (nonatomic, readwrite) BOOL httpsTrackers;
@end

@implementation LTCapabilities
@end

@implementation LTSession
{
    // Lives in the implementation block so LTSession.h stays pure Obj-C —
    // the bridging header must never expose C++ types to Swift.
    std::unique_ptr<lt::session> _session;
}

+ (NSString *)engineVersion
{
    return [NSString stringWithUTF8String:libtorrent::version()];
}

+ (LTCapabilities *)capabilities
{
    LTCapabilities* caps = [[LTCapabilities alloc] init];
    // Honest facts about THIS build (see decisions.md):
    // - dht = YES: libtorrent is configured with -Ddht=ON
    //   (scripts/build-engine.sh).
    // - peerEncryptionMSEPE = YES: MSE/PE is fully in-tree — RC4 in
    //   src/pe_crypto.cpp with a Boost.Multiprecision DH fallback — and
    //   encryption is ON by default in both libtorrent build systems.
    // - httpsTrackers = NO: this build uses the built-in crypto path
    //   (CommonCrypto SHA-1; enforced by
    //   -DCMAKE_DISABLE_FIND_PACKAGE_OpenSSL=ON so no Homebrew OpenSSL is
    //   ever linked). https:// tracker announces require an OpenSSL/BoringSSL
    //   TLS backend, which is deliberately not linked (no third-party dylibs).
    // The engine protocol only ever sees these flags, never the crypto
    // backend that provides them.
    caps.dht = YES;
    caps.peerEncryptionMSEPE = YES;
    caps.httpsTrackers = NO;
    return caps;
}

- (instancetype)initWithSavePath:(NSString *)savePath dhtEnabled:(BOOL)dhtEnabled
{
    self = [super init];
    if (self) {
        _savePath = [savePath copy];
        _dhtEnabled = dhtEnabled;
    }
    return self;
}

- (BOOL)start
{
    if (_session) {
        // Already running — refuse rather than silently replacing the session.
        return NO;
    }
    lt::settings_pack pack;
    // enable_dht is a bool_types setting (settings_pack.hpp @ f842b09).
    pack.set_bool(lt::settings_pack::enable_dht, _dhtEnabled);
    // alert_mask is an int_types setting taking an alert_category_t bitmask;
    // settings_pack's public template overload accepts the flag type directly.
    pack.set_int(lt::settings_pack::alert_mask, kAlertMask);
    try {
        // session_params is the non-deprecated route at TORRENT_ABI_VERSION=2:
        // the settings_pack-based session constructors are TORRENT_DEPRECATED
        // there (session.hpp @ f842b09), and the app's translation units see
        // the same ABI version (export.hpp default matches the library build).
        lt::session_params params(std::move(pack));
        _session = std::make_unique<lt::session>(std::move(params));
    } catch (const std::exception& e) {
        fprintf(stderr, "LTSession: failed to start session: %s\n", e.what());
        return NO;
    }
    return YES;
}

- (void)stop
{
    // Synchronous teardown: ~lt::session() blocks until the session's internal
    // threads have finished. No torrents are involved at this point, so this
    // is prompt; full quit-hardening is step 4.
    _session.reset();
}

@end