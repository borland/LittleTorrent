#import "LTSession.h"

#include <libtorrent/add_torrent_params.hpp>
#include <libtorrent/alert.hpp>
#include <libtorrent/alert_types.hpp>
#include <libtorrent/announce_entry.hpp>
#include <libtorrent/download_priority.hpp>
#include <libtorrent/file_storage.hpp>
#include <libtorrent/hex.hpp>
#include <libtorrent/load_torrent.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/peer_info.hpp>
#include <libtorrent/read_resume_data.hpp>
#include <libtorrent/session.hpp>
#include <libtorrent/session_params.hpp>
#include <libtorrent/settings_pack.hpp>
#include <libtorrent/sha1_hash.hpp>
#include <libtorrent/torrent_flags.hpp>
#include <libtorrent/torrent_handle.hpp>
#include <libtorrent/torrent_info.hpp>
#include <libtorrent/torrent_status.hpp>
#include <libtorrent/version.hpp>
#include <libtorrent/write_resume_data.hpp>

#include <cstdio>
#include <memory>
#include <stdexcept>
#include <string>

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
//                  file_renamed_alert / file_rename_failed_alert (".part"
//                  naming, 2026-12-27: success dropped, failure reported as
//                  LTAlertKindFileRenameFailed — both are storage-category,
//                  alert_types.hpp:353-405)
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

// Parses a 40-char lowercase/uppercase-hex v1 info-hash string into a
// sha1_hash. Returns false for anything else (wrong length, non-hex, or
// not UTF-8 encodable). Verified against hex.hpp @ f842b09:
// lt::aux::from_hex(span<char const>, char* out) -> bool, writing
// (len + 1) / 2 bytes; sha1_hash = digest32<160> (20 bytes), whose
// explicit char-const-pointer constructor memcpy's size() bytes.
bool parseInfoHash(NSString* hex, lt::sha1_hash& out)
{
    if (hex.length != 40) {
        return false;
    }
    const char* utf8 = hex.UTF8String;
    if (utf8 == nullptr) {
        return false;
    }
    char buf[20];
    if (!lt::aux::from_hex(lt::span<char const>(utf8, 40), buf)) {
        return false;
    }
    out = lt::sha1_hash(buf);
    return true;
}

// Forward declaration — hexInfoHash and errorMessage are defined above the
// full makeString definitions further down and route through the std::string
// overload, so no bare stringWithUTF8String: can return nil into a nonnull id.
NSString* makeString(std::string const& value);

// Copies a torrent_handle's v1 info-hash out as the lowercase-hex string the
// engine layer uses for TorrentID (same encoding as -addWithParams: above).
//
// Returns the EMPTY string for an invalid handle. libtorrent warns that a
// torrent_alert's ``handle`` member "may be invalid" by the time the client
// receives it (alert_types.hpp @ f842b09), so an alert can legitimately carry
// no id; the engine layer treats an empty id as "no torrent to attribute this
// to" rather than guessing.
NSString* hexInfoHash(lt::torrent_handle const& h)
{
    if (!h.is_valid()) {
        return @"";
    }
    lt::sha1_hash ih = h.info_hash();
    std::string hex = lt::aux::to_hex(lt::span<char const>(ih.data(),
                                                           static_cast<std::ptrdiff_t>(ih.size())));
    return makeString(hex);
}

// error_code -> NSString, or the empty string when no error is set.
NSString* errorMessage(lt::error_code const& ec)
{
    if (!ec) {
        return @"";
    }
    std::string message = ec.message();
    return makeString(message);
}

// std::string -> nonnull NSString, degrading invalid UTF-8 to the empty string.
//
// stringWithUTF8String: returns nil for bytes that are not valid UTF-8, which
// would violate this header's nonnull contract. Torrent-derived strings (a
// .torrent file's paths and names, libtorrent's own error and log text) are the
// only place that can happen here. As of the piece-2j UTF-8 follow-up, EVERY
// std::string / char* -> NSString conversion in this file routes through these
// two helpers, so no bare stringWithUTF8String: can return nil into a nonnull
// property any more. A truly lossy conversion (replacing invalid bytes rather
// than dropping the whole string) would be strictly better and remains a
// possible future refinement; degrading to the empty string is the single
// consistent policy now applied everywhere.
NSString* makeString(std::string const& value)
{
    NSString* out = [NSString stringWithUTF8String:value.c_str()];
    return out ?: @"";
}

// char const* convenience overload — a null pointer degrades to the empty
// string exactly like invalid UTF-8 does, then routes through the std::string
// version above. Used for libtorrent accessors that return char const*
// (version(), log_alert::log_message()); it never feeds a null into std::string.
NSString* makeString(char const* value)
{
    return value ? makeString(std::string(value)) : @"";
}

// Tests one bit of a peer's flag bitfield (piece 2h).
//
// peer_info::flags is a flags::bitfield_flag whose conversions to bool and to
// the underlying integer are both `explicit` (flags.hpp @ f842b09), so a bit
// test needs a cast. The flag type is templated rather than named because at
// ABI 2 `peer_flags_t` is not a member of `peer_info` (the ABI-1 member
// typedef is inside `#if TORRENT_ABI_VERSION == 1`), so
// `lt::peer_info::peer_flags_t` does not compile.
//
// Every flag the piece-2h queries read is ABI-2 non-deprecated:
// `local_connection` is a deprecated synonym of `outgoing_connection` at ABI
// < 4 and `queued` is ABI-1 only, so neither is touched — this build does not
// define TORRENT_NO_DEPRECATE and a deprecated member would emit a diagnostic.
template <typename Flag>
bool hasPeerFlag(lt::peer_info const& info, Flag flag)
{
    return static_cast<bool>(info.flags & flag);
}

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

// Internal readwrite view so -statusForTorrent: can populate the readonly
// public properties (same pattern as LTCapabilities above).
@interface LTStatus ()
@property (nonatomic, readwrite, copy) NSString *name;
@property (nonatomic, readwrite, copy) NSString *savePath;
@property (nonatomic, readwrite) long long totalSize;
@property (nonatomic, readwrite) long long wantedSize;
@property (nonatomic, readwrite) long long wantedDone;
@property (nonatomic, readwrite) NSInteger downloadRate;
@property (nonatomic, readwrite) NSInteger uploadRate;
@property (nonatomic, readwrite) NSInteger peerCount;
@property (nonatomic, readwrite) NSInteger seedCount;
@property (nonatomic, readwrite) NSInteger queuePosition;
@property (nonatomic, readwrite) NSInteger stateRaw;
@property (nonatomic, readwrite) BOOL paused;
@property (nonatomic, readwrite) BOOL autoManaged;
@property (nonatomic, readwrite) BOOL hasMetadata;
@end

@implementation LTStatus
@end

// Internal readwrite views so the piece-2g queries can populate the readonly
// public properties (same pattern as LTCapabilities / LTStatus above).
@interface LTFile ()
@property (nonatomic, readwrite) NSInteger index;
@property (nonatomic, readwrite, copy) NSString *name;
@property (nonatomic, readwrite, copy) NSString *currentName;
@property (nonatomic, readwrite) long long size;
@property (nonatomic, readwrite) long long downloaded;
@end

@implementation LTFile
@end

@interface LTPieceInfo ()
@property (nonatomic, readwrite) NSInteger pieceCount;
@property (nonatomic, readwrite) NSInteger pieceLength;
@property (nonatomic, readwrite, copy) NSData *presenceBits;
@end

@implementation LTPieceInfo
@end

// Internal readwrite views so the piece-2h queries can populate the readonly
// public properties (same pattern as LTCapabilities / LTStatus above).
@interface LTPeer ()
@property (nonatomic, readwrite, copy) NSString *address;
@property (nonatomic, readwrite, copy) NSString *client;
@property (nonatomic, readwrite) BOOL seed;
@property (nonatomic, readwrite) BOOL outgoingConnection;
@property (nonatomic, readwrite) BOOL connecting;
@property (nonatomic, readwrite) BOOL awaitingHandshake;
@property (nonatomic, readwrite) BOOL utpSocket;
@property (nonatomic, readwrite) BOOL sslSocket;
@property (nonatomic, readwrite) BOOL rc4Encrypted;
@property (nonatomic, readwrite) BOOL plaintextEncrypted;
@property (nonatomic, readwrite) double progress;
@property (nonatomic, readwrite) NSInteger downloadRate;
@property (nonatomic, readwrite) NSInteger uploadRate;
@end

@implementation LTPeer
@end

@interface LTTracker ()
@property (nonatomic, readwrite, copy) NSString *announceURL;
@property (nonatomic, readwrite) NSInteger tier;
@property (nonatomic, readwrite) NSInteger endpointCount;
@property (nonatomic, readwrite, copy) NSString *message;
@property (nonatomic, readwrite, copy) NSString *lastError;
@property (nonatomic, readwrite) BOOL updating;
@property (nonatomic, readwrite) BOOL verified;
@end

@implementation LTTracker
@end

// Internal readwrite view so -popAlerts can populate the readonly public
// properties (same pattern as LTCapabilities / LTStatus above).
@interface LTAlert ()
@property (nonatomic, readwrite) LTAlertKind kind;
@property (nonatomic, readwrite, copy) NSString *torrentID;
@property (nonatomic, readwrite, copy) NSString *message;
@property (nonatomic, readwrite) NSInteger stateRaw;
@property (nonatomic, readwrite) NSInteger fileIndex;
@property (nonatomic, readwrite, copy, nullable) NSData *resumeData;
@end

@implementation LTAlert
@end

// Builds an LTAlert with its fields defaulted, so each branch of
// -alertFromLibTorrentAlert: only has to fill in what its alert type actually
// carries. Declared AFTER the LTAlert () extension above: the public header's
// properties are readonly, so the readwrite view must be visible here or the
// assignments fail to compile.
static LTAlert* makeAlert(LTAlertKind kind, NSString* torrentID)
{
    LTAlert* out = [[LTAlert alloc] init];
    out.kind = kind;
    out.torrentID = torrentID;
    out.message = @"";
    out.stateRaw = -1;
    // Only -FileRenameFailed alerts ever carry a file index (".part" naming
    // Enhancement, 2026-12-27); every other kind leaves it -1.
    out.fileIndex = -1;
    // Only -SaveResumeData alerts ever carry a blob (piece 2j); every other
    // kind leaves it nil.
    out.resumeData = nil;
    return out;
}

// Private helpers with C++ types — declared here (in the .mm) so the public
// header stays pure Obj-C.
@interface LTSession ()
- (nullable NSString *)addWithParams:(lt::add_torrent_params)params
                           savePath:(NSString *)savePath
                             paused:(BOOL)paused
                    downloadLimit:(NSInteger)downloadLimit
                      uploadLimit:(NSInteger)uploadLimit;
// Maps one drained libtorrent alert onto an LTAlert, or nil when the alert
// type is outside the piece-2b event set (see -popAlerts).
- (nullable LTAlert *)alertFromLibTorrentAlert:(lt::alert *)alert;
// Resolves a lowercase-hex info-hash to a torrent_handle. Returns a DEFAULT
// (invalid) handle when the session is not running, the hash is not valid hex,
// or no torrent has that info-hash — so every caller must check is_valid()
// before using it. Declared here (with the C++ type) so the public header stays
// pure Obj-C.
- (lt::torrent_handle)handleForInfoHash:(NSString *)infoHash;
@end

@implementation LTSession
{
    // Lives in the implementation block so LTSession.h stays pure Obj-C —
    // the bridging header must never expose C++ types to Swift.
    std::unique_ptr<lt::session> _session;
    // Queuing limits supplied at init (piece 2i; semantics redefined by the
    // 2026-12-27 queue-management enhancement): passed through to the
    // settings pack AS-IS — a negative value (the engine layer sends -1)
    // is libtorrent's documented UNLIMITED sentinel (settings_pack.hpp @
    // 87b77c0:1403; session_impl.cpp @ 87b77c0:4225-4230 maps any negative
    // to INT_MAX). The earlier "-1 = unspecified, leave libtorrent's
    // default" reading is gone: libtorrent does NOT reject negatives (there
    // is no validation of these settings in validate_settings /
    // sanitize_settings, session_impl.cpp @ 87b77c0:1524-1566), and the app
    // layer now always sends explicit values.
    NSInteger _activeDownloads;
    NSInteger _activeSeeds;
    NSInteger _activeLimit;
    // Listen port supplied at init (piece 2j); -1 means "unspecified" —
    // libtorrent's default (an ephemeral port) stays in place. Explicit
    // ivar because Obj-C auto-synthesis would need a matching property.
    NSInteger _listenPort;
}

+ (NSString *)engineVersion
{
    return makeString(libtorrent::version());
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

- (instancetype)initWithSavePath:(NSString *)savePath
                       dhtEnabled:(BOOL)dhtEnabled
                 activeDownloads:(NSInteger)activeDownloads
                     activeSeeds:(NSInteger)activeSeeds
                    activeLimit:(NSInteger)activeLimit
                      listenPort:(NSInteger)listenPort
{
    self = [super init];
    if (self) {
        _savePath = [savePath copy];
        _dhtEnabled = dhtEnabled;
        _activeDownloads = activeDownloads;
        _activeSeeds = activeSeeds;
        _activeLimit = activeLimit;
        _listenPort = listenPort;
    }
    return self;
}

- (BOOL)startWithSessionState:(nullable NSData *)sessionState
{
    if (_session) {
        // Already running — refuse rather than silently replacing the session.
        return NO;
    }
    // Piece 2j: the default session_params() constructor carries the same
    // default plugins (ut_pex, ut_metadata, smart_ban) and DHT storage
    // constructor as the settings_pack-based constructor used before — and
    // it is the container read_session_params() restores into, so the
    // restore path and the fresh path cannot diverge.
    lt::session_params params;
    if (sessionState.length > 0) {
        // ABI-2 restore route: read_session_params() applied at construction
        // (session_handle's save_state/load_state pair is TORRENT_DEPRECATED
        // at ABI <= 2 and is deliberately not used). Torrents are NOT part
        // of the state — libtorrent documents that they must be restored
        // separately (session_params.hpp @ f842b09) — so this brings back
        // settings and DHT state only.
        try {
            params = lt::read_session_params(
                lt::span<char const>(static_cast<char const*>(sessionState.bytes),
                                     static_cast<std::ptrdiff_t>(sessionState.length)),
                lt::save_state_flags_t::all());
        } catch (const std::exception& e) {
            // A corrupt or foreign state file must not brick startup: log
            // and fall through to a fresh session.
            fprintf(stderr, "LTSession: session state unreadable, starting fresh: %s\n",
                    e.what());
            params = lt::session_params();
        }
    }
    // enable_dht is a bool_types setting (settings_pack.hpp @ f842b09).
    // The engine's own settings are applied ON TOP of anything the restored
    // state carried, so a stale settings pack can never override them.
    params.settings.set_bool(lt::settings_pack::enable_dht, _dhtEnabled);
    // alert_mask is an int_types setting taking an alert_category_t bitmask;
    // settings_pack's public template overload accepts the flag type directly.
    params.settings.set_int(lt::settings_pack::alert_mask, kAlertMask);
    // Queueing limits (piece 2i; pass-through semantics since the
    // 2026-12-27 queue-management enhancement). Each is an int_types
    // setting (settings_pack.hpp @ f842b09) and each value goes in AS-IS:
    // a negative value (-1 from the engine layer's nil = unlimited) is
    // libtorrent's documented UNLIMITED sentinel — settings_pack.hpp @
    // 87b77c0:1403, "Setting the value to -1 means unlimited" — and the
    // queue manager's reader treats any negative as unlimited
    // (session_impl.cpp @ 87b77c0:4225-4230). The earlier "negative =
    // unspecified, skip the key" guard is REMOVED: the claim that
    // libtorrent rejects negatives was never true (no validation exists for
    // these settings — validate_settings / sanitize_settings,
    // session_impl.cpp @ 87b77c0:1524-1566), and skipping the keys silently
    // inherited libtorrent's defaults (3 / 5 / 500) instead of applying the
    // caller's explicit values.
    params.settings.set_int(lt::settings_pack::active_downloads,
                            static_cast<int>(_activeDownloads));
    params.settings.set_int(lt::settings_pack::active_seeds,
                            static_cast<int>(_activeSeeds));
    params.settings.set_int(lt::settings_pack::active_limit,
                            static_cast<int>(_activeLimit));
    // Listen port (piece 2j): listen_interfaces is a string_types setting;
    // the IPv4 wildcard binds every interface on the given port. -1 means
    // "unspecified" and leaves libtorrent's ephemeral-port default alone.
    if (_listenPort >= 0) {
        std::string const interface = "0.0.0.0:" + std::to_string(_listenPort);
        params.settings.set_str(lt::settings_pack::listen_interfaces, interface);
    }
    try {
        // session_params is the non-deprecated route at TORRENT_ABI_VERSION=2:
        // the settings_pack-based session constructors are TORRENT_DEPRECATED
        // there (session.hpp @ f842b09), and the app's translation units see
        // the same ABI version (export.hpp default matches the library build).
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

// MARK: Session state + fastresume (piece 2j)

- (NSData *)sessionState
{
    if (!_session) {
        fprintf(stderr, "LTSession: sessionState called without a running session\n");
        return nil;
    }
    // ABI-2 route: session_state() is a sync_call onto the network thread
    // (session_handle.cpp @ f842b09), so it is safe from the engine's serial
    // queue. The ABI-1 save_state()/load_state() pair is TORRENT_DEPRECATED
    // at ABI <= 2 and is deliberately not used. Torrents are NOT part of the
    // state — libtorrent documents that they must be restored separately
    // (session_params.hpp @ f842b09) — so this is settings + DHT state only.
    lt::session_params sp = _session->session_state(lt::save_state_flags_t::all());
    std::vector<char> buf = lt::write_session_params_buf(sp);
    return [NSData dataWithBytes:buf.data() length:buf.size()];
}

- (BOOL)saveResumeData:(NSString *)infoHash
{
    lt::torrent_handle h = [self handleForInfoHash:infoHash];
    if (!h.is_valid()) {
        return NO;
    }
    // torrent_handle::save_resume_data() is an async_call (torrent_handle.cpp
    // @ f842b09): the blob arrives later as a save_resume_data_alert through
    // -popAlerts, never as a return value. The flag set passed is
    // unconditional (no only_if_modified condition), so a request always
    // produces exactly one alert — success or failure.
    //
    // save_info_dict embeds the info dict whenever the torrent HAS metadata
    // (torrent.cpp write_resume_data: `valid_metadata() && (flags &
    // torrent_handle::save_info_dict)` -> ret.ti = m_torrent_file; the flag is
    // inert otherwise). It is load-bearing for the quit/restart path: a
    // magnet-added torrent is re-added from its blob alone (-addMagnet ignores
    // the URI when resumeData is present), and without an embedded info dict
    // the re-add has an info-hash but NO metadata — the saved have_pieces has
    // no piece count to anchor to, so progress restores as 0% and each
    // subsequent save writes an even emptier blob. With the info dict embedded
    // the blob is self-contained: read_resume_data rebuilds the torrent_info
    // and the piece map applies offline.
    h.save_resume_data(lt::torrent_handle::save_info_dict);
    return YES;
}

// MARK: Adding & removing torrents (piece 2e)

- (NSString *)addMagnet:(NSString *)uri
               savePath:(NSString *)savePath
                 paused:(BOOL)paused
        downloadLimit:(NSInteger)downloadLimit
          uploadLimit:(NSInteger)uploadLimit
             resumeData:(nullable NSData *)resumeData
{
    if (!_session) {
        fprintf(stderr, "LTSession: addMagnet called without a running session\n");
        return nil;
    }
    lt::error_code ec;
    lt::add_torrent_params p;
    if (resumeData.length > 0) {
        // Resume blob is the identity/progress source. read_resume_data()
        // populates the resume fields (and may carry an embedded info dict);
        // per its documented pattern the caller may then attach the actual
        // torrent_info on top. A blob with neither metadata nor an info-hash
        // makes add_torrent() throw below, which surfaces as nil here.
        p = lt::read_resume_data(
            lt::span<char const>(static_cast<char const*>(resumeData.bytes), resumeData.length),
            ec, lt::load_torrent_limits{});
        if (ec) {
            fprintf(stderr, "LTSession: addMagnet resume data invalid: %s\n",
                    ec.message().c_str());
            return nil;
        }
        // Layer the magnet link UNDER the blob — the same documented pattern
        // -addTorrentFile uses to layer the .torrent metadata (p.ti =
        // fileParams.ti). The blob is authoritative for identity and progress;
        // the link only fills what the blob did NOT carry:
        //   - info-hashes/name: a blob saved before metadata arrived has no
        //     info dict; the link's xt/dn keep the torrent joinable and
        //     named (read_resume_data always emits "info-hash", so the
        //     has_v1/has_v2 guards are defensive, not the live path);
        //   - trackers + tiers / web seeds: the blob carries the trackers the
        //     session learned (m_trackers), but a link's tr=/ws= entries are
        //     the user's original announce list — merged in, deduped, with
        //     tracker_tiers kept index-paired to trackers (parse_magnet_uri
        //     resizes tiers to match trackers; appended pairs stay paired).
        // Without this the URI would be silently dropped, and a metadata-less
        // blob restore would have no trackers and no name to fetch metadata
        // under. An unparseable link is logged and ignored — the blob alone
        // is still a valid add.
        if (uri.UTF8String != nullptr) {
            lt::error_code mec;
            lt::add_torrent_params link =
                lt::parse_magnet_uri(std::string(uri.UTF8String), mec);
            if (mec) {
                fprintf(stderr,
                        "LTSession: addMagnet: link unparseable alongside blob "
                        "(%s); restoring from blob alone\n",
                        mec.message().c_str());
            } else {
                if (!p.info_hashes.has_v1() && link.info_hashes.has_v1()) {
                    p.info_hashes.v1 = link.info_hashes.v1;
                }
                if (!p.info_hashes.has_v2() && link.info_hashes.has_v2()) {
                    p.info_hashes.v2 = link.info_hashes.v2;
                }
                if (p.name.empty()) {
                    p.name = link.name;
                }
                for (std::size_t i = 0; i < link.trackers.size(); ++i) {
                    bool duplicate = false;
                    for (auto const& existing : p.trackers) {
                        if (existing == link.trackers[i]) {
                            duplicate = true;
                            break;
                        }
                    }
                    if (!duplicate) {
                        p.trackers.push_back(link.trackers[i]);
                        p.tracker_tiers.push_back(
                            i < link.tracker_tiers.size() ? link.tracker_tiers[i] : 0);
                    }
                }
                for (auto const& seed : link.url_seeds) {
                    bool duplicate = false;
                    for (auto const& existing : p.url_seeds) {
                        if (existing == seed) {
                            duplicate = true;
                            break;
                        }
                    }
                    if (!duplicate) {
                        p.url_seeds.push_back(seed);
                    }
                }
            }
        }
    } else {
        const char* uriUtf8 = uri.UTF8String;
        if (uriUtf8 == nullptr) {
            fprintf(stderr, "LTSession: addMagnet: uri is not UTF-8 encodable\n");
            return nil;
        }
        // parse_magnet_uri(string_view, error_code&) -> add_torrent_params
        // (magnet_uri.hpp @ f842b09); sets info_hashes (+ trackers/name).
        p = lt::parse_magnet_uri(std::string(uriUtf8), ec);
        if (ec) {
            fprintf(stderr, "LTSession: addMagnet: invalid magnet link: %s\n",
                    ec.message().c_str());
            return nil;
        }
    }
    return [self addWithParams:std::move(p) savePath:savePath paused:paused
                downloadLimit:downloadLimit uploadLimit:uploadLimit];
}

- (NSString *)addTorrentFile:(NSData *)torrentData
                    savePath:(NSString *)savePath
                      paused:(BOOL)paused
             downloadLimit:(NSInteger)downloadLimit
               uploadLimit:(NSInteger)uploadLimit
                  resumeData:(nullable NSData *)resumeData
{
    if (!_session) {
        fprintf(stderr, "LTSession: addTorrentFile called without a running session\n");
        return nil;
    }
    if (torrentData.length == 0) {
        fprintf(stderr, "LTSession: addTorrentFile: empty torrent data\n");
        return nil;
    }
    lt::error_code ec;
    lt::add_torrent_params p;
    if (resumeData.length > 0) {
        // Layer the resume fields underneath the metadata (the documented
        // read_resume_data pattern), so re-adding restores progress without
        // re-checking from scratch.
        p = lt::read_resume_data(
            lt::span<char const>(static_cast<char const*>(resumeData.bytes), resumeData.length),
            ec, lt::load_torrent_limits{});
        if (ec) {
            fprintf(stderr, "LTSession: addTorrentFile resume data invalid: %s\n",
                    ec.message().c_str());
            return nil;
        }
    }
    // The .torrent data is always the metadata source (load_torrent.hpp @
    // f842b09: load_torrent_buffer(span, error_code&, load_torrent_limits)
    // -> add_torrent_params with ti set).
    lt::add_torrent_params fileParams = lt::load_torrent_buffer(
        lt::span<char const>(static_cast<char const*>(torrentData.bytes), torrentData.length),
        ec, lt::load_torrent_limits{});
    if (ec) {
        fprintf(stderr, "LTSession: addTorrentFile: invalid torrent data: %s\n",
                ec.message().c_str());
        return nil;
    }
    p.ti = fileParams.ti;
    return [self addWithParams:std::move(p) savePath:savePath paused:paused
                downloadLimit:downloadLimit uploadLimit:uploadLimit];
}

- (NSString *)addWithParams:(lt::add_torrent_params)params
                   savePath:(NSString *)savePath
                     paused:(BOOL)paused
            downloadLimit:(NSInteger)downloadLimit
              uploadLimit:(NSInteger)uploadLimit
{
    // The engine layer's save path always overrides anything carried by
    // resume data (add_torrent_params.save_path, add_torrent_params.hpp).
    params.save_path = savePath.UTF8String;
    if (paused) {
        // torrent_flags::paused = 4_bit (torrent_flags.hpp @ f842b09). |=
        // preserves the default flags the params constructor set.
        params.flags |= lt::torrent_flags::paused;
    }
    // upload_limit/download_limit are bytes/second at add time; -1 means
    // unlimited (the same sentinel the handle setters use).
    params.upload_limit = static_cast<int>(uploadLimit);
    params.download_limit = static_cast<int>(downloadLimit);
    try {
        // add_torrent(add_torrent_params const&) throws system_error on
        // failure; a duplicate add returns the existing torrent's handle
        // (session_handle.hpp @ f842b09).
        lt::torrent_handle h = _session->add_torrent(std::move(params));
        // info_hash() is the v1 SHA-1 hash; TorrentID is defined as the
        // lowercase-hex v1 info-hash string (EngineSession.swift).
        lt::sha1_hash ih = h.info_hash();
        std::string hex = lt::aux::to_hex(lt::span<char const>(ih.data(),
                                                               static_cast<std::ptrdiff_t>(ih.size())));
        return makeString(hex);
    } catch (const std::exception& e) {
        fprintf(stderr, "LTSession: add_torrent failed: %s\n", e.what());
        return nil;
    }
}

- (BOOL)removeTorrent:(NSString *)infoHash deleteFiles:(BOOL)deleteFiles
{
    if (!_session) {
        fprintf(stderr, "LTSession: removeTorrent called without a running session\n");
        return NO;
    }
    lt::sha1_hash ih;
    if (!parseInfoHash(infoHash, ih)) {
        fprintf(stderr, "LTSession: removeTorrent: invalid info-hash '%s'\n",
                infoHash.UTF8String);
        return NO;
    }
    // find_torrent(sha1_hash) returns an invalid handle when unknown
    // (session_handle.hpp @ f842b09); is_valid() never throws.
    lt::torrent_handle h = _session->find_torrent(ih);
    if (!h.is_valid()) {
        return NO;
    }
    // session_handle::delete_files = 0_bit (session_handle.hpp @ f842b09).
    // Removal is immediate for session bookkeeping (remove_torrent_impl
    // erases from the torrent list synchronously); file deletion happens
    // asynchronously on the disk threads.
    _session->remove_torrent(h, deleteFiles ? lt::session_handle::delete_files
                                             : lt::remove_flags_t{});
    return YES;
}

// MARK: Test seams

- (NSInteger)torrentCount
{
    if (!_session) {
        fprintf(stderr, "LTSession: torrentCount called without a running session\n");
        return 0;
    }
    // get_torrents() -> std::vector<torrent_handle> of all torrents
    // (session_handle.hpp @ f842b09). libtorrent 2.x has no torrent_count().
    return static_cast<NSInteger>(_session->get_torrents().size());
}

- (BOOL)hasTorrent:(NSString *)infoHash
{
    if (!_session) {
        fprintf(stderr, "LTSession: hasTorrent called without a running session\n");
        return NO;
    }
    lt::sha1_hash ih;
    if (!parseInfoHash(infoHash, ih)) {
        return NO;
    }
    return _session->find_torrent(ih).is_valid();
}

// MARK: Status

- (LTStatus *)statusForTorrent:(NSString *)infoHash
{
    if (!_session) {
        fprintf(stderr, "LTSession: statusForTorrent called without a running session\n");
        return nil;
    }
    lt::sha1_hash ih;
    if (!parseInfoHash(infoHash, ih)) {
        return nil;
    }
    lt::torrent_handle h = _session->find_torrent(ih);
    if (!h.is_valid()) {
        return nil;
    }
    // torrent_handle::status() -> torrent_status (torrent_handle.hpp @
    // f842b09). Raw facts only — the Swift engine layer owns the mapping
    // onto the frozen TorrentStatus value type.
    lt::torrent_status st = h.status();
    LTStatus* s = [[LTStatus alloc] init];
    // torrent_handle::name() does not exist at ABI 2 (deprecated in 1.0,
    // "use status() instead"); torrent_status::name carries it — empty for
    // magnets that have not fetched metadata yet (torrent_status.hpp @
    // f842b09:157).
    s.name = makeString(st.name);
    s.savePath = makeString(st.save_path);
    s.totalSize = static_cast<long long>(st.total);
    s.wantedSize = static_cast<long long>(st.total_wanted);
    s.wantedDone = static_cast<long long>(st.total_wanted_done);
    s.downloadRate = st.download_payload_rate;
    s.uploadRate = st.upload_payload_rate;
    s.peerCount = st.num_peers;
    s.seedCount = st.num_seeds;
    // queue_position_t is a strong_typedef<int> whose conversion operator is
    // explicit at ABI 2 (units.hpp), so the int step is required; -1 means
    // "not queued" (torrent_status.hpp @ f842b09).
    s.queuePosition = static_cast<NSInteger>(static_cast<int>(st.queue_position));
    s.stateRaw = static_cast<NSInteger>(st.state);
    // paused/auto_managed are not torrent_status fields at ABI 2 (they are
    // ABI-1-only there); the flags come from torrent_handle::flags().
    s.paused = (h.flags() & lt::torrent_flags::paused) ? YES : NO;
    s.autoManaged = (h.flags() & lt::torrent_flags::auto_managed) ? YES : NO;
    s.hasMetadata = st.has_metadata;
    return s;
}

// MARK: Files, priorities & pieces (piece 2g)

- (lt::torrent_handle)handleForInfoHash:(NSString *)infoHash
{
    if (!_session) {
        fprintf(stderr, "LTSession: torrent query called without a running session\n");
        return lt::torrent_handle();
    }
    lt::sha1_hash ih;
    if (!parseInfoHash(infoHash, ih)) {
        fprintf(stderr, "LTSession: torrent query: invalid info-hash '%s'\n",
                infoHash.UTF8String);
        return lt::torrent_handle();
    }
    // find_torrent returns an invalid handle when unknown; is_valid() never
    // throws (session_handle.hpp @ f842b09).
    return _session->find_torrent(ih);
}

// Every piece-2g query below shares this shape: resolve the handle, then
// require metadata. torrent_handle::torrent_file() returns
// std::shared_ptr<const torrent_info> and is null until metadata exists, so a
// metadata-less torrent (a magnet still fetching) is answered with nil rather
// than a misleading empty list. Callers that need to tell the two apart use
// -statusForTorrent:'s hasMetadata, which is what the engine's status()
// already surfaces.
//
// Non-deprecated accessors only: torrent_info::files() is TORRENT_DEPRECATED at
// ABI < 4 and this build does not define TORRENT_NO_DEPRECATE, so it would emit
// a diagnostic; layout() is the supported route to the same file_storage and
// additionally returns the ORIGINAL names as found in the .torrent file rather
// than libtorrent's de-duplicated/corrected ones.
- (nullable NSArray<LTFile *> *)filesForTorrent:(NSString *)infoHash
{
    lt::torrent_handle h = [self handleForInfoHash:infoHash];
    if (!h.is_valid()) {
        return nil;
    }
    std::shared_ptr<const lt::torrent_info> ti = h.torrent_file();
    if (!ti) {
        return nil;
    }
    lt::file_storage const& fs = ti->layout();
    int const numFiles = fs.num_files();
    // torrent_handle::file_progress() fills one entry per file with the number
    // of bytes of that file present (torrent.cpp: zeroes when no piece is
    // present yet, full sizes when the torrent is a seed). It is a synchronous
    // call onto the torrent's thread, so it is safe from the engine's serial
    // queue.
    std::vector<std::int64_t> downloaded = h.file_progress();
    // ".part" naming (Enhancement, 2026-12-27): the renames recorded through
    // torrent_handle::rename_file(), so each file can also report its CURRENT
    // torrent-relative path (get_renamed_files + renamed_files::file_path,
    // file_storage.hpp:791 — the documented way to view the current layout).
    // With no renames recorded (the common case) file_path() falls back to
    // file_storage::file_path(), i.e. currentName == name.
    lt::renamed_files const renames = h.get_renamed_files();
    NSMutableArray<LTFile*>* out = [NSMutableArray arrayWithCapacity:(NSUInteger)numFiles];
    for (int i = 0; i < numFiles; ++i) {
        lt::file_index_t const index(i);
        LTFile* file = [[LTFile alloc] init];
        file.index = i;
        // file_path() with no save_path is the path inside the torrent.
        file.name = makeString(fs.file_path(index));
        file.currentName = makeString(renames.file_path(fs, index));
        file.size = static_cast<long long>(fs.file_size(index));
        // The vector is documented as one-per-file; the bounds check keeps a
        // libtorrent version drift from reading past the end.
        file.downloaded = (static_cast<size_t>(i) < downloaded.size())
            ? static_cast<long long>(downloaded[static_cast<size_t>(i)])
            : 0;
        [out addObject:file];
    }
    return out;
}

- (nullable NSArray<NSNumber *> *)filePrioritiesForTorrent:(NSString *)infoHash
{
    lt::torrent_handle h = [self handleForInfoHash:infoHash];
    if (!h.is_valid()) {
        return nil;
    }
    std::shared_ptr<const lt::torrent_info> ti = h.torrent_file();
    if (!ti) {
        return nil;
    }
    // get_file_priorities() is a synchronous call; torrent::file_priorities()
    // resizes the result to the torrent's file count, filling unallocated slots
    // with default_priority, so a freshly added torrent reports one entry per
    // file rather than an empty vector.
    std::vector<lt::download_priority_t> priorities = h.get_file_priorities();
    NSMutableArray<NSNumber*>* out =
        [NSMutableArray arrayWithCapacity:priorities.size()];
    for (lt::download_priority_t priority : priorities) {
        // download_priority_t is a strong_typedef<uint8_t> whose conversion
        // operator is explicit at ABI 2 (units.hpp), so the int step is required.
        [out addObject:@(static_cast<NSInteger>(static_cast<std::uint8_t>(priority)))];
    }
    return out;
}

- (BOOL)setFilePriorities:(NSArray<NSNumber *> *)priorities
               forTorrent:(NSString *)infoHash
{
    lt::torrent_handle h = [self handleForInfoHash:infoHash];
    if (!h.is_valid()) {
        return NO;
    }
    std::shared_ptr<const lt::torrent_info> ti = h.torrent_file();
    if (!ti) {
        fprintf(stderr, "LTSession: setFilePriorities: torrent has no metadata\n");
        return NO;
    }
    int const numFiles = ti->layout().num_files();
    if (priorities.count != static_cast<NSUInteger>(numFiles)) {
        fprintf(stderr, "LTSession: setFilePriorities: %lu priorities for %d files\n",
                (unsigned long)priorities.count, numFiles);
        return NO;
    }
    std::vector<lt::download_priority_t> values;
    values.reserve(priorities.count);
    for (NSNumber* number in priorities) {
        NSInteger const value = number.integerValue;
        if (value < 0 || value > 255) {
            fprintf(stderr, "LTSession: setFilePriorities: priority %ld out of range\n",
                    (long)value);
            return NO;
        }
        values.push_back(lt::download_priority_t(static_cast<std::uint8_t>(value)));
    }
    // ASYNCHRONOUS: the torrent records the new priorities only when the disk
    // job completes (see the header's TIMING note). libtorrent's own
    // fix_priorities() clamps out-of-range values and forces pad files to 0.
    h.prioritize_files(values);
    return YES;
}

- (BOOL)renameFile:(NSInteger)index toName:(NSString *)newName forTorrent:(NSString *)infoHash
{
    lt::torrent_handle h = [self handleForInfoHash:infoHash];
    if (!h.is_valid()) {
        return NO;
    }
    std::shared_ptr<const lt::torrent_info> ti = h.torrent_file();
    if (!ti) {
        fprintf(stderr, "LTSession: renameFile: torrent has no metadata\n");
        return NO;
    }
    // Range-check here rather than letting libtorrent's assert catch it:
    // torrent::rename_file returns silently on an out-of-range index
    // (torrent.cpp:9429-9431 "avoid indexing fs out of bounds in release
    // builds"), which would look like a refused write with no reason.
    if (index < 0 || index >= ti->layout().num_files()) {
        fprintf(stderr, "LTSession: renameFile: index %ld out of range (0..%d)\n",
                (long)index, ti->layout().num_files() - 1);
        return NO;
    }
    // rename_file's documented contract: new_name must not be empty
    // (torrent_handle.hpp:1421).
    if (newName.length == 0) {
        fprintf(stderr, "LTSession: renameFile: empty new name refused\n");
        return NO;
    }
    const char* utf8 = newName.UTF8String;
    if (utf8 == nullptr) {
        fprintf(stderr, "LTSession: renameFile: name not UTF-8 encodable\n");
        return NO;
    }
    // ASYNCHRONOUS: the rename runs on libtorrent's disk thread; completion
    // is reported by file_renamed_alert (dropped) or file_rename_failed_alert
    // (LTAlertKindFileRenameFailed), and the new name becomes visible through
    // -filesForTorrent:'s currentName only when the job completes (the header's
    // TIMING note).
    h.rename_file(lt::file_index_t(static_cast<int>(index)), std::string(utf8));
    return YES;
}

- (nullable LTPieceInfo *)pieceInfoForTorrent:(NSString *)infoHash
{
    lt::torrent_handle h = [self handleForInfoHash:infoHash];
    if (!h.is_valid()) {
        return nil;
    }
    std::shared_ptr<const lt::torrent_info> ti = h.torrent_file();
    if (!ti) {
        return nil;
    }
    int const numPieces = ti->num_pieces();
    LTPieceInfo* out = [[LTPieceInfo alloc] init];
    out.pieceCount = numPieces;
    out.pieceLength = static_cast<NSInteger>(ti->piece_length());
    // One byte per piece. have_piece() is a synchronous query onto the
    // torrent's thread (torrent_handle.hpp @ f842b09), so the whole bitmap is
    // read from one place rather than assembled from several sources.
    NSMutableData* bits = [NSMutableData dataWithLength:(NSUInteger)numPieces];
    if (numPieces > 0) {
        UInt8* const bytes = static_cast<UInt8*>(bits.mutableBytes);
        for (int i = 0; i < numPieces; ++i) {
            bytes[i] = h.have_piece(lt::piece_index_t(i)) ? 1 : 0;
        }
    }
    out.presenceBits = [bits copy];
    return out;
}

- (nullable NSData *)pieceAvailabilityForTorrent:(NSString *)infoHash
{
    lt::torrent_handle h = [self handleForInfoHash:infoHash];
    if (!h.is_valid()) {
        return nil;
    }
    std::shared_ptr<const lt::torrent_info> ti = h.torrent_file();
    if (!ti) {
        return nil;
    }
    // torrent_handle::piece_availability(std::vector<int>&) fills one count
    // per piece (torrent_handle.hpp @ f842b09:1114-1119): the number of
    // peers advertising the piece plus the connected-seed count
    // (piece_picker.cpp get_availability @ f842b09:3349-3358 —
    // `*j = i->peer_count + m_seeds`). It is a SYNCHRONOUS call onto the
    // torrent's thread (torrent_handle.cpp:307 sync_call), so it is safe
    // from the engine's serial queue.
    //
    // Empty-result semantics (verified against the vendored source, not
    // guessed): torrent::piece_availability (torrent.cpp:6138-6150) CLEARS
    // the vector when the torrent has no piece picker — reachable when the
    // torrent is complete/seeding (maybe_done_flushing drops the picker,
    // torrent.cpp:9486-9500) or in seed mode (init() skips picker creation,
    // torrent.cpp:2125-2134); a merely paused/queued torrent still HAS a
    // picker and answers with zeros. It ASSERTS valid metadata, which the
    // torrent_file() guard above guarantees.
    std::vector<int> avail;
    h.piece_availability(avail);
    if (avail.empty()) {
        // The honest "not tracked" answer — a real result, not a failure.
        return [NSData data];
    }
    // One int32 per piece, host byte order (the blob never leaves the
    // process — see the header's doc). A single memcpy of the vector's
    // contiguous storage: no per-element boxing, so a 100k-piece torrent
    // marshals as 400 KB in one copy.
    return [NSData dataWithBytes:&avail[0] length:avail.size() * sizeof(int)];
}

// MARK: Peers & trackers (piece 2h)

// Unlike the piece-2g queries, neither of these requires metadata: peers and
// tracker announce entries both exist for a metadata-less magnet, so gating on
// torrent_file() would answer nil for exactly the case a magnet client needs
// to report.

- (nullable NSArray<LTPeer *> *)peersForTorrent:(NSString *)infoHash
{
    lt::torrent_handle h = [self handleForInfoHash:infoHash];
    if (!h.is_valid()) {
        return nil;
    }
    // get_peer_info(std::vector<peer_info>&) is a synchronous call onto the
    // torrent's thread (torrent_handle.hpp @ f842b09), so it is safe from the
    // engine's serial queue. torrent::get_peer_info() CLEARS the vector before
    // filling it (torrent.cpp:8170) and skips peers whose torrent association
    // has expired or whose handshake has not completed, so a fresh vector is
    // the correct argument and the result needs no filtering here.
    std::vector<lt::peer_info> peers;
    h.get_peer_info(peers);
    NSMutableArray<LTPeer*>* out = [NSMutableArray arrayWithCapacity:peers.size()];
    for (lt::peer_info const& info : peers) {
        LTPeer* peer = [[LTPeer alloc] init];
        // peer_info::ip is TORRENT_DEPRECATED at ABI < 4 (peer_info.hpp:372-374)
        // and this build does not define TORRENT_NO_DEPRECATE, so reading it
        // would emit a diagnostic; remote_endpoint() is the supported accessor
        // for the same fact. It returns a default-constructed (invalid) endpoint
        // for an I2P peer, whose address is a destination rather than an IP —
        // reported as the empty string rather than as "0.0.0.0:0".
        auto const remote = info.remote_endpoint();
        // boost::asio::ip::basic_endpoint has no valid() — the test libtorrent
        // itself uses for "is this endpoint set" is the address not being
        // unspecified (session_impl.cpp:470, ip_helpers.cpp:51), combined with
        // a non-zero port so a default-constructed endpoint cannot slip through.
        if (!remote.address().is_unspecified() && remote.port() != 0) {
            peer.address = makeString(
                remote.address().to_string() + ":" + std::to_string(remote.port()));
        } else {
            peer.address = @"";
        }
        peer.client = makeString(info.client);
        peer.seed = hasPeerFlag(info, lt::peer_info::seed);
        peer.outgoingConnection = hasPeerFlag(info, lt::peer_info::outgoing_connection);
        peer.connecting = hasPeerFlag(info, lt::peer_info::connecting);
        peer.awaitingHandshake = hasPeerFlag(info, lt::peer_info::handshake);
        peer.utpSocket = hasPeerFlag(info, lt::peer_info::utp_socket);
        peer.sslSocket = hasPeerFlag(info, lt::peer_info::ssl_socket);
        peer.rc4Encrypted = hasPeerFlag(info, lt::peer_info::rc4_encrypted);
        peer.plaintextEncrypted = hasPeerFlag(info, lt::peer_info::plaintext_encrypted);
        // progress is 0.0 while libtorrent has no piece list for this peer, and
        // pieces.count()/pieces.size() otherwise — never a division by zero
        // (peer_connection.cpp:4839-4851).
        peer.progress = static_cast<double>(info.progress);
        // Payload rates, not up_speed/down_speed: those include protocol
        // chatter, and the protocol asks for the rate "downloading from /
        // uploading to this peer".
        peer.downloadRate = static_cast<NSInteger>(info.payload_down_speed);
        peer.uploadRate = static_cast<NSInteger>(info.payload_up_speed);
        [out addObject:peer];
    }
    return out;
}

- (nullable NSArray<LTTracker *> *)trackersForTorrent:(NSString *)infoHash
{
    lt::torrent_handle h = [self handleForInfoHash:infoHash];
    if (!h.is_valid()) {
        return nil;
    }
    // trackers() is a synchronous call (torrent_handle.cpp:1051). The entries
    // come from the torrent's constructor: a .torrent file's announce/
    // announce-list, a magnet's tr= parameters, or resume data — a metadata-less
    // magnet already has its list (torrent.cpp:397-412, source_magnet_link).
    std::vector<lt::announce_entry> trackers = h.trackers();
    NSMutableArray<LTTracker*>* out = [NSMutableArray arrayWithCapacity:trackers.size()];
    for (lt::announce_entry const& entry : trackers) {
        LTTracker* tracker = [[LTTracker alloc] init];
        tracker.announceURL = makeString(entry.url);
        // announce_entry::tier is a plain std::uint8_t at ABI 2, not a
        // strong_typedef, so no static_cast through int is needed.
        tracker.tier = static_cast<NSInteger>(entry.tier);
        tracker.verified = entry.verified;
        tracker.endpointCount = static_cast<NSInteger>(entry.endpoints.size());
        // Per-socket state. announce_entry's own message/last_error/fails are
        // ABI-1-only and TORRENT_DEPRECATED, so they are not read; at ABI 2 the
        // same facts live in announce_infohash, one per protocol version.
        // V1 is reported because every torrent in the repo's test set is v1
        // (both fixtures lack the 3:edg v2 marker; the selftest magnets are
        // btih-only); for a hybrid torrent the v2 state would need
        // endpoints[].info_hashes[V2]. No retained selftest exercises
        // trackers() — the `peers` scenario was retired by the 2026-12-26
        // trim as a dead surface (see SelfTest.swift's header).
        if (!entry.endpoints.empty()) {
            lt::announce_infohash const& state =
                entry.endpoints.front().info_hashes[lt::protocol_version::V1];
            tracker.message = makeString(state.message);
            tracker.lastError = errorMessage(state.last_error);
            tracker.updating = state.updating;
        } else {
            tracker.message = @"";
            tracker.lastError = @"";
            tracker.updating = NO;
        }
        [out addObject:tracker];
    }
    return out;
}

// MARK: Global speed limits (piece 2i)

// Applies one session-wide rate-limit setting and reports whether the session
// exists. The two directions differ only in the settings_pack key, so the
// shared shape lives here and the public methods below stay one-liners.
//
// Asynchronous on the libtorrent side: session_handle::apply_settings() is an
// async_call onto the network thread (session_handle.cpp @ f842b09), and
// get_settings() reads m_settings, which only that posted job updates. Callers
// MUST poll — there is no alert for a settings change to wait on.
- (BOOL)applyGlobalRateLimit:(lt::settings_pack::int_types)setting
                 bytesPerSecond:(NSInteger)bytesPerSecond
{
    if (!_session) {
        fprintf(stderr, "LTSession: global rate limit called without a running session\n");
        return NO;
    }
    lt::settings_pack pack;
    // Only this one key is present, so apply_settings_pack_impl leaves every
    // other setting alone (it gates each update on has_val).
    pack.set_int(setting, static_cast<int>(bytesPerSecond));
    _session->apply_settings(std::move(pack));
    return YES;
}

- (NSInteger)globalRateLimit:(lt::settings_pack::int_types)setting
{
    if (!_session) {
        fprintf(stderr, "LTSession: global rate limit queried without a running session\n");
        // -1 is not a legal value for these settings (0 is the documented
        // "unlimited"), so it cannot be mistaken for a real answer.
        return -1;
    }
    // settings_pack::get_int(int) (settings_pack.hpp @ f842b09); the member
    // accessors exist too but the explicit getter keeps the key visible.
    return static_cast<NSInteger>(_session->get_settings().get_int(setting));
}

- (BOOL)setGlobalDownloadLimit:(NSInteger)bytesPerSecond
{
    return [self applyGlobalRateLimit:lt::settings_pack::download_rate_limit
                       bytesPerSecond:bytesPerSecond];
}

- (NSInteger)globalDownloadLimit
{
    return [self globalRateLimit:lt::settings_pack::download_rate_limit];
}

- (BOOL)setGlobalUploadLimit:(NSInteger)bytesPerSecond
{
    return [self applyGlobalRateLimit:lt::settings_pack::upload_rate_limit
                       bytesPerSecond:bytesPerSecond];
}

- (NSInteger)globalUploadLimit
{
    return [self globalRateLimit:lt::settings_pack::upload_rate_limit];
}

// MARK: Queue limits (2026-12-27 queue-management enhancement)

- (BOOL)setQueueLimitsActiveDownloads:(NSInteger)activeDownloads
                          activeSeeds:(NSInteger)activeSeeds
{
    if (!_session) {
        fprintf(stderr, "LTSession: queue limits applied without a running session\n");
        return NO;
    }
    // One pack with both keys — the same route as the global rate limits
    // (-applyGlobalRateLimit:bytesPerSecond:): apply_settings posts the pack
    // to libtorrent's network thread, and apply_pack invokes each changed
    // setting's registered handler. For active_downloads / active_seeds that
    // handler is session_impl::trigger_auto_manage (settings_pack.cpp @
    // 87b77c0:270-271), so the queue manager re-evaluates against the new
    // limits immediately — this is a LIVE change, no restart. Values carry
    // libtorrent semantics directly: negative = unlimited (see the header).
    lt::settings_pack pack;
    pack.set_int(lt::settings_pack::active_downloads,
                 static_cast<int>(activeDownloads));
    pack.set_int(lt::settings_pack::active_seeds,
                 static_cast<int>(activeSeeds));
    _session->apply_settings(std::move(pack));
    return YES;
}

- (NSNumber *)activeDownloadsLimit
{
    if (!_session) {
        fprintf(stderr, "LTSession: active_downloads queried without a running session\n");
        // nil, not -1: a raw negative IS a legal "unlimited" answer for this
        // setting (settings_pack.hpp @ 87b77c0:1403), so the not-running
        // case cannot borrow one the way the rate-limit getters do.
        return nil;
    }
    // Synchronous read of the APPLIED pack (session_impl::get_settings,
    // session_impl.cpp @ 87b77c0:1463-1484) — same getter route as
    // -globalRateLimit:. RAW value: negative = unlimited; the Swift engine
    // layer collapses negatives onto its nil = unlimited convention.
    return @(static_cast<NSInteger>(
        _session->get_settings().get_int(lt::settings_pack::active_downloads)));
}

- (NSNumber *)activeSeedsLimit
{
    if (!_session) {
        fprintf(stderr, "LTSession: active_seeds queried without a running session\n");
        return nil;
    }
    return @(static_cast<NSInteger>(
        _session->get_settings().get_int(lt::settings_pack::active_seeds)));
}

// MARK: Per-torrent speed limits (piece 2i)

- (BOOL)setDownloadLimit:(NSInteger)bytesPerSecond forTorrent:(NSString *)infoHash
{
    lt::torrent_handle h = [self handleForInfoHash:infoHash];
    if (!h.is_valid()) {
        return NO;
    }
    // torrent_handle::set_download_limit(int) (torrent_handle.hpp @ f842b09).
    // torrent::set_limit_impl normalises any non-positive value to
    // "unthrottled", so -1 and 0 both mean unlimited (see the header).
    h.set_download_limit(static_cast<int>(bytesPerSecond));
    return YES;
}

- (NSNumber *)downloadLimitForTorrent:(NSString *)infoHash
{
    lt::torrent_handle h = [self handleForInfoHash:infoHash];
    if (!h.is_valid()) {
        return nil;
    }
    // torrent_handle::download_limit() -> int, RAW. -1 = no peer class, 0 =
    // unthrottled; collapsing those onto "unlimited" is the Swift layer's job.
    return @(static_cast<NSInteger>(h.download_limit()));
}

- (BOOL)setUploadLimit:(NSInteger)bytesPerSecond forTorrent:(NSString *)infoHash
{
    lt::torrent_handle h = [self handleForInfoHash:infoHash];
    if (!h.is_valid()) {
        return NO;
    }
    h.set_upload_limit(static_cast<int>(bytesPerSecond));
    return YES;
}

- (NSNumber *)uploadLimitForTorrent:(NSString *)infoHash
{
    lt::torrent_handle h = [self handleForInfoHash:infoHash];
    if (!h.is_valid()) {
        return nil;
    }
    return @(static_cast<NSInteger>(h.upload_limit()));
}

// MARK: Queueing (piece 2i)

- (BOOL)pauseTorrent:(NSString *)infoHash
{
    lt::torrent_handle h = [self handleForInfoHash:infoHash];
    if (!h.is_valid()) {
        return NO;
    }
    // torrent_handle::pause(pause_flags_t = {}) — the default flag set carries
    // no graceful_pause bit, so with no peers this pauses immediately
    // (torrent::set_paused drops graceful_pause when num_peers() == 0). It
    // does NOT clear torrent_flags::auto_managed.
    h.pause();
    return YES;
}

- (BOOL)resumeTorrent:(NSString *)infoHash
{
    lt::torrent_handle h = [self handleForInfoHash:infoHash];
    if (!h.is_valid()) {
        return NO;
    }
    h.resume();
    return YES;
}

- (BOOL)moveQueuePosition:(LTQueueDirection)direction forTorrent:(NSString *)infoHash
{
    lt::torrent_handle h = [self handleForInfoHash:infoHash];
    if (!h.is_valid()) {
        return NO;
    }
    switch (direction) {
    case LTQueueDirectionUp:
        h.queue_position_up();
        return YES;
    case LTQueueDirectionDown:
        h.queue_position_down();
        return YES;
    case LTQueueDirectionTop:
        h.queue_position_top();
        return YES;
    case LTQueueDirectionBottom:
        h.queue_position_bottom();
        return YES;
    }
    fprintf(stderr, "LTSession: moveQueuePosition: unknown direction %ld\n",
            static_cast<long>(direction));
    return NO;
}

- (BOOL)setQueuePosition:(NSInteger)position forTorrent:(NSString *)infoHash
{
    if (position < 0) {
        fprintf(stderr, "LTSession: setQueuePosition: negative position %ld\n",
                static_cast<long>(position));
        return NO;
    }
    lt::torrent_handle h = [self handleForInfoHash:infoHash];
    if (!h.is_valid()) {
        return NO;
    }
    // queue_position_t is a strong_typedef<int> at lt:: scope
    // (torrent_handle.hpp:73 @ f842b09), not a member of torrent_handle, and
    // its constructor from the underlying type is implicit — so only the way
    // OUT needs the static_cast chain (that is what -statusForTorrent: does).
    h.queue_position_set(lt::queue_position_t(static_cast<int>(position)));
    return YES;
}

- (BOOL)setAutoManage:(BOOL)enabled forTorrent:(NSString *)infoHash
{
    lt::torrent_handle h = [self handleForInfoHash:infoHash];
    if (!h.is_valid()) {
        return NO;
    }
    // torrent_handle::auto_managed(bool) does not exist at ABI 2 — it sits
    // inside `#if TORRENT_ABI_VERSION == 1` in torrent_handle.cpp — so the
    // flag route is the only one available here. set_flags/unset_flags are
    // both async_call.
    if (enabled) {
        h.set_flags(lt::torrent_flags::auto_managed);
    } else {
        h.unset_flags(lt::torrent_flags::auto_managed);
    }
    return YES;
}

// MARK: Alerts (piece 2f)

- (NSArray<LTAlert *> *)popAlerts
{
    if (!_session) {
        fprintf(stderr, "LTSession: popAlerts called without a running session\n");
        return @[];
    }
    // session_handle::pop_alerts(std::vector<alert*>*) @ f842b09. The session
    // keeps owning the alert objects and they stay valid only until the NEXT
    // pop_alerts call ("The session still owns these alerts ... You may not
    // delete the alert objects"), so every fact is copied out into an LTAlert
    // inside this call and nothing is freed here. Retaining a libtorrent alert
    // past this point would be a use-after-free.
    std::vector<lt::alert*> alerts;
    _session->pop_alerts(&alerts);
    NSMutableArray<LTAlert*>* drained = [NSMutableArray arrayWithCapacity:alerts.size()];
    for (lt::alert* alert : alerts) {
        if (LTAlert* mapped = [self alertFromLibTorrentAlert:alert]) {
            [drained addObject:mapped];
        }
    }
    return drained;
}

// lt::alert_cast<T>() performs the exact-type test (a->type() == T::alert_type)
// and the static_cast for us (alert.hpp @ f842b09), so no dynamic_cast and no
// guessing at type identities. Alert types outside the piece-2b event set fall
// through to nil and -popAlerts drops them, which piece 2f's spec allows.
- (LTAlert *)alertFromLibTorrentAlert:(lt::alert *)alert
{
    if (lt::add_torrent_alert* a = lt::alert_cast<lt::add_torrent_alert>(alert)) {
        LTAlert* out = makeAlert(LTAlertKindAddTorrent, hexInfoHash(a->handle));
        // "This alert is always posted when a torrent was attempted to be added
        // and contains the return status of the add operation" (alert_types.hpp
        // @ f842b09). A non-empty error therefore means the add FAILED, and the
        // engine layer must not report that as EngineEvent.torrentAdded.
        out.message = errorMessage(a->error);
        return out;
    }
    if (lt::metadata_received_alert* a = lt::alert_cast<lt::metadata_received_alert>(alert)) {
        return makeAlert(LTAlertKindMetadataReceived, hexInfoHash(a->handle));
    }
    if (lt::torrent_checked_alert* a = lt::alert_cast<lt::torrent_checked_alert>(alert)) {
        return makeAlert(LTAlertKindTorrentChecked, hexInfoHash(a->handle));
    }
    if (lt::state_changed_alert* a = lt::alert_cast<lt::state_changed_alert>(alert)) {
        LTAlert* out = makeAlert(LTAlertKindStateChanged, hexInfoHash(a->handle));
        // torrent_status::state_t — the same numeric set LTStatus.stateRaw
        // exposes; the engine layer owns the mapping onto TorrentState.
        out.stateRaw = static_cast<NSInteger>(a->state);
        return out;
    }
    if (lt::torrent_finished_alert* a = lt::alert_cast<lt::torrent_finished_alert>(alert)) {
        return makeAlert(LTAlertKindTorrentFinished, hexInfoHash(a->handle));
    }
    if (lt::torrent_paused_alert* a = lt::alert_cast<lt::torrent_paused_alert>(alert)) {
        return makeAlert(LTAlertKindTorrentPaused, hexInfoHash(a->handle));
    }
    if (lt::torrent_resumed_alert* a = lt::alert_cast<lt::torrent_resumed_alert>(alert)) {
        // Carries no resulting state — the engine layer deliberately emits no
        // event for it rather than guessing one (see LibTorrentEngine.mapAlert).
        return makeAlert(LTAlertKindTorrentResumed, hexInfoHash(a->handle));
    }
    if (lt::save_resume_data_alert* a = lt::alert_cast<lt::save_resume_data_alert>(alert)) {
        LTAlert* out = makeAlert(LTAlertKindSaveResumeData, hexInfoHash(a->handle));
        // ABI 2: the blob is the alert's add_torrent_params, serialized with
        // write_resume_data_buf() — the exact bytes libtorrent's own shutdown
        // example writes to disk (torrent_handle.hpp @ f842b09). The ABI-1
        // resume_data member is TORRENT_DEPRECATED and is not read. These
        // are the raw bytes; persisting them and correlating them to the
        // pending request is the Swift engine layer's job (piece 2j).
        std::vector<char> buf = lt::write_resume_data_buf(a->params);
        out.resumeData = [NSData dataWithBytes:buf.data() length:buf.size()];
        return out;
    }
    if (lt::save_resume_data_failed_alert* a =
            lt::alert_cast<lt::save_resume_data_failed_alert>(alert)) {
        LTAlert* out = makeAlert(LTAlertKindSaveResumeDataFailed, hexInfoHash(a->handle));
        out.message = errorMessage(a->error);
        return out;
    }
    if (lt::file_rename_failed_alert* a =
            lt::alert_cast<lt::file_rename_failed_alert>(alert)) {
        // ".part" naming (Enhancement, 2026-12-27): the failure-honesty
        // channel for torrent_handle::rename_file. message() is the alert's
        // documented accessor and carries the filesystem error reason; the
        // file index rides fileIndex so the engine can name the file.
        LTAlert* out = makeAlert(LTAlertKindFileRenameFailed, hexInfoHash(a->handle));
        std::string message = a->message();
        out.message = makeString(message);
        out.fileIndex = static_cast<NSInteger>(static_cast<int>(a->index));
        return out;
    }
    if (lt::log_alert* a = lt::alert_cast<lt::log_alert>(alert)) {
        LTAlert* out = makeAlert(LTAlertKindLog, @"");
        // log_alert::log_message() -> char const* (the ABI-1 msg() is gone).
        out.message = makeString(a->log_message());
        return out;
    }
    if (lt::session_error_alert* a = lt::alert_cast<lt::session_error_alert>(alert)) {
        LTAlert* out = makeAlert(LTAlertKindSessionError, @"");
        // The diagnostic string is private to the alert; message() is its
        // documented accessor and carries more than `error` alone.
        std::string message = a->message();
        out.message = makeString(message);
        return out;
    }
    // Outside the piece-2b event set — dropped by -popAlerts.
    return nil;
}

@end