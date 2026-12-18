//
//  OPCUAClient.cpp
//  OPC_player
//
//  OPC UA Client implementation using open62541
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

#include "OPCUAClient.hpp"
#include <iostream>
#include <sstream>
#include <iomanip>
#include <cstring>
#include <cstdarg>
#include <cstdio>
#include <cerrno>
#include <algorithm>
#include <array>
#include <cmath>
#include <deque>
#include <fstream>
#include <unordered_map>
#include <pthread.h>
#include <fcntl.h>      // open(O_EXCL) for the private-key file
#include <unistd.h>
#include <sys/stat.h>   // chmod for tightening the private-key file mode
#if defined(__APPLE__)
#include <os/log.h>
#endif

// Define USE_OPEN62541 to use the actual open62541 library
// When not defined, we use a simulation mode for development/testing

#ifdef USE_OPEN62541
// Use the amalgamated open62541 header (single header containing everything)
#include "open62541.h"
#endif

namespace opcua {

namespace {

// Event-loop slice of the worker. A service call waits at most one slice for
// the lock (the worker also yields while calls are queued).
constexpr uint32_t kIterateTimeoutMs = 20;
// Slice of a reconnect attempt: the lock is released between slices so a
// disconnect (or a service call failing fast) is never stuck behind it.
constexpr uint32_t kConnectSliceMs = 50;
// Keepalive read of ServerStatus.State on an idle session.
constexpr uint32_t kConnectivityCheckMs = 10000;
// Consecutive missed keepalives before the session is treated as dead.
constexpr uint32_t kInactivityStrikes = 2;
// Bound for one disconnect's CloseSession on a hanging server.
constexpr uint32_t kCloseSessionTimeoutMs = 2000;
// Upper bound for BrowseNext pages followed by one draining browse.
constexpr int kMaxBrowsePages = 1000;
// Default chunk size for bulk monitored item services (message size limits).
constexpr size_t kDefaultMonitoredItemsPerCall = 500;
// HistoryRead page size; the total limit is separate.
constexpr uint32_t kHistoryPageSize = 1000;
// Communication log lines kept per connection.
constexpr size_t kCommunicationLogCapacity = 5000;

/// Bounded, thread-safe ring of log lines. It has its own mutex: open62541
/// logs from inside the event loop (under ClientImpl::mutex_), so this path
/// must never take that lock or call back into the client.
class LogBuffer {
public:
    explicit LogBuffer(size_t capacity) : capacity_(capacity) {}

    void setMinLevel(LogLevel level) noexcept {
        minLevel_.store(static_cast<uint32_t>(level), std::memory_order_relaxed);
    }
    [[nodiscard]] bool accepts(uint32_t level) const noexcept {
        return level >= minLevel_.load(std::memory_order_relaxed);
    }

    void append(LogLevel level, LogCategory category, std::string message) {
        std::lock_guard lock(mutex_);
        appendLocked(level, category, std::move(message));
    }

    /// Flood guard for lines of one format at Info and above: a server that
    /// answers every request with the same fault would otherwise write
    /// thousands of identical lines per second and push every useful line
    /// out of the buffer (and the unified log). At most kFloodLimit lines per
    /// format and second pass; the count of dropped ones follows with the
    /// next line once the second is over, also when the storm has ended.
    /// False: drop this line.
    [[nodiscard]] bool admit(const char* format, LogLevel level, LogCategory category, int64_t nowMs) {
        std::lock_guard lock(mutex_);
        for (auto& stale : flood_) {
            if (stale.dropped > 0 && nowMs - stale.windowStartMs >= 1000) flushSuppressedLocked(stale);
        }
        FloodSlot* slot = nullptr;
        for (auto& candidate : flood_) {
            if (candidate.format == format) { slot = &candidate; break; }
        }
        if (!slot) {
            // Reuse the slot that was quiet the longest.
            slot = &*std::min_element(flood_.begin(), flood_.end(), [](const FloodSlot& a, const FloodSlot& b) {
                return a.windowStartMs < b.windowStartMs;
            });
            flushSuppressedLocked(*slot);
            *slot = FloodSlot{format, nowMs, 0, 0, level, category, {}};
        }
        if (nowMs - slot->windowStartMs >= 1000) {
            flushSuppressedLocked(*slot);
            slot->windowStartMs = nowMs;
            slot->count = 0;
            // The count names a line of its own second: an older sample of
            // the format may show another endpoint or node.
            slot->sample.clear();
        }
        if (++slot->count <= kFloodLimit) return true;
        ++slot->dropped;
        slot->level = level;
        slot->category = category;
        return false;
    }

    /// The first admitted line of a format in its second names the dropped
    /// ones in the count that follows them.
    void rememberSample(const char* format, const char* line) {
        std::lock_guard lock(mutex_);
        for (auto& slot : flood_) {
            if (slot.format != format) continue;
            if (slot.sample.empty()) {
                size_t cut = std::strlen(line);
                const bool truncated = cut > kSampleLength;
                if (truncated) {
                    cut = kSampleLength;
                    // Never split a UTF-8 sequence.
                    while (cut > 0 && (static_cast<unsigned char>(line[cut]) & 0xC0) == 0x80) --cut;
                }
                slot.sample.assign(line, cut);
                if (truncated) slot.sample += "\u2026";
            }
            return;
        }
    }

    /// Faults "BadNoSubscription" open62541 reported (see logToBuffer).
    void noteNoSubscriptionFault() noexcept { noSubscriptionFaults_.fetch_add(1, std::memory_order_relaxed); }
    [[nodiscard]] uint64_t noSubscriptionFaults() const noexcept {
        return noSubscriptionFaults_.load(std::memory_order_relaxed);
    }

    [[nodiscard]] uint64_t sequence() const {
        std::lock_guard lock(mutex_);
        return sequence_;
    }

    [[nodiscard]] std::vector<LogEntry> since(uint64_t after, size_t maxEntries,
                                              LogLevel minLevel = LogLevel::Trace) const {
        std::lock_guard lock(mutex_);
        std::vector<LogEntry> out;
        for (const auto& entry : entries_) {
            if (entry.sequence > after && entry.level >= minLevel) out.push_back(entry);
        }
        if (maxEntries > 0 && out.size() > maxEntries) {
            out.erase(out.begin(), out.end() - static_cast<std::ptrdiff_t>(maxEntries));
        }
        return out;
    }

private:
    static constexpr uint32_t kFloodLimit = 20;
    static constexpr size_t kSampleLength = 80;
    struct FloodSlot {
        const char* format = nullptr;
        int64_t windowStartMs = 0;
        uint32_t count = 0;
        uint32_t dropped = 0;
        LogLevel level = LogLevel::Info;
        LogCategory category = LogCategory{};
        std::string sample;
    };

    void appendLocked(LogLevel level, LogCategory category, std::string message) {
        entries_.push_back(LogEntry{++sequence_, std::chrono::system_clock::now(),
                                    level, category, std::move(message)});
        while (entries_.size() > capacity_) entries_.pop_front();
    }

    void flushSuppressedLocked(FloodSlot& slot) {
        if (slot.dropped == 0) return;
        appendLocked(slot.level, slot.category,
                     slot.sample.empty()
                         ? std::to_string(slot.dropped) + " more lines of one kind were not logged"
                         : std::to_string(slot.dropped) + " more lines like \"" + slot.sample + "\" were not logged");
        slot.dropped = 0;
    }

    const size_t capacity_;
    std::atomic<uint32_t> minLevel_{static_cast<uint32_t>(LogLevel::Info)};
    std::atomic<uint64_t> noSubscriptionFaults_{0};
    mutable std::mutex mutex_;
    std::deque<LogEntry> entries_;
    uint64_t sequence_ = 0;
    // One attempt of a failing connect or discovery alone logs about a dozen
    // formats in turn; with fewer slots they would evict each other and no
    // format would ever reach the limit.
    std::array<FloodSlot, 32> flood_{};
};

/// Shared by the temporary clients of findServers/getEndpoints, so discovery
/// failures are visible as well.
LogBuffer& discoveryLogBuffer() {
    static LogBuffer buffer(500);
    return buffer;
}

#ifdef USE_OPEN62541
#if defined(__APPLE__)
os_log_t communicationOsLog() {
    static os_log_t log = os_log_create("com.opcplayer.opcua", "communication");
    return log;
}
#endif

/// UA_Logger.log target: filter first (open62541 is built with TRACE calls),
/// format once, keep the line and mirror it to os_log. Hosts, URIs and
/// certificate subjects are private in the unified log.
void logToBuffer(void* context, UA_LogLevel level, UA_LogCategory category,
                 const char* msg, va_list args) noexcept {
    auto* buffer = static_cast<LogBuffer*>(context);
    if (!buffer || !msg) return;
    // open62541 1.4 keeps a subscription the server dropped when the fault
    // carries no subscription id and publishes again at once; the client
    // counts these faults to end that loop (checkPublishFaultsLocked).
    if (level == UA_LOGLEVEL_WARNING && std::strncmp(msg, "Received BadNoSubscription", 26) == 0) {
        buffer->noteNoSubscriptionFault();
    }
    if (!buffer->accepts(static_cast<uint32_t>(level))) return;
    try {
        if (level >= UA_LOGLEVEL_INFO) {
            const int64_t nowMs = std::chrono::duration_cast<std::chrono::milliseconds>(
                std::chrono::steady_clock::now().time_since_epoch()).count();
            if (!buffer->admit(msg, static_cast<LogLevel>(level), static_cast<LogCategory>(category), nowMs)) return;
        }
        char line[1024];
        va_list copy;
        va_copy(copy, args);
        const int n = std::vsnprintf(line, sizeof(line), msg, copy);
        va_end(copy);
        if (n < 0) return;
        if (level >= UA_LOGLEVEL_INFO) buffer->rememberSample(msg, line);
        buffer->append(static_cast<LogLevel>(level), static_cast<LogCategory>(category), line);
#if defined(__APPLE__)
        os_log_type_t type = OS_LOG_TYPE_DEBUG;
        if (level >= UA_LOGLEVEL_ERROR) type = OS_LOG_TYPE_ERROR;
        else if (level >= UA_LOGLEVEL_WARNING) type = OS_LOG_TYPE_DEFAULT;
        else if (level >= UA_LOGLEVEL_INFO) type = OS_LOG_TYPE_INFO;
        os_log_with_type(communicationOsLog(), type, "%{private}s", line);
#endif
    } catch (...) {
        // Logging must never unwind through open62541's C frames.
    }
}

/// Route a freshly configured client's logger into `buffer`. The UA_Logger is
/// patched in place: the EventLoop and the certificate verification keep the
/// pointer, so swapping it would leave them with a dangling logger.
void routeLogging(UA_ClientConfig* cc, LogBuffer* buffer) {
    if (cc && cc->logging) {
        cc->logging->log = &logToBuffer;
        cc->logging->context = buffer;
    }
}

/// Owns one open62541 value and clears it on scope exit, so early returns and
/// exceptions between allocation and *_clear do not leak. Exactly one owner
/// per value: never wrap memory that a request or another struct also frees.
template <class T, size_t TypeIndex>
class UaOwned {
public:
    UaOwned() { UA_init(&value_, &UA_TYPES[TypeIndex]); }
    explicit UaOwned(T value) : value_(value) {}
    ~UaOwned() { UA_clear(&value_, &UA_TYPES[TypeIndex]); }
    UaOwned(const UaOwned&) = delete;
    UaOwned& operator=(const UaOwned&) = delete;
    T& operator*() noexcept { return value_; }
    T* operator->() noexcept { return &value_; }
    T* get() noexcept { return &value_; }
private:
    T value_;
};
using OwnedNodeId = UaOwned<UA_NodeId, UA_TYPES_NODEID>;
using OwnedVariant = UaOwned<UA_Variant, UA_TYPES_VARIANT>;

std::string uaString(const UA_String& s) {
    return (s.data && s.length > 0)
        ? std::string(reinterpret_cast<const char*>(s.data), s.length)
        : std::string();
}

/// EndpointDescription conversion shared by getEndpoints and getServerInfo.
EndpointDescription endpointFromUA(const UA_EndpointDescription& src) {
    EndpointDescription ed;
    ed.endpointUrl = uaString(src.endpointUrl);
    ed.serverDescription = uaString(src.server.applicationName.text);
    ed.serverApplicationUri = uaString(src.server.applicationUri);
    ed.securityMode = static_cast<MessageSecurityMode>(src.securityMode);
    ed.securityPolicyUri = uaString(src.securityPolicyUri);
    ed.transportProfileUri = uaString(src.transportProfileUri);
    ed.securityLevel = src.securityLevel;
    if (src.serverCertificate.data && src.serverCertificate.length > 0) {
        ed.serverCertificate.assign(src.serverCertificate.data,
                                    src.serverCertificate.data + src.serverCertificate.length);
    }
    for (size_t t = 0; t < src.userIdentityTokensSize; ++t) {
        const UA_UserTokenPolicy& tp = src.userIdentityTokens[t];
        UserTokenPolicy p;
        p.policyId = uaString(tp.policyId);
        p.tokenType = static_cast<UserTokenType>(tp.tokenType);
        p.issuedTokenType = uaString(tp.issuedTokenType);
        p.issuerEndpointUrl = uaString(tp.issuerEndpointUrl);
        p.securityPolicyUri = uaString(tp.securityPolicyUri);
        ed.userIdentityTokens.push_back(std::move(p));
    }
    return ed;
}

ApplicationDescription applicationFromUA(const UA_ApplicationDescription& src) {
    ApplicationDescription ad;
    ad.applicationUri = uaString(src.applicationUri);
    ad.productUri = uaString(src.productUri);
    ad.applicationName = LocalizedText{uaString(src.applicationName.locale),
                                       uaString(src.applicationName.text)};
    ad.applicationType = static_cast<uint32_t>(src.applicationType);
    ad.gatewayServerUri = uaString(src.gatewayServerUri);
    ad.discoveryProfileUri = uaString(src.discoveryProfileUri);
    for (size_t d = 0; d < src.discoveryUrlsSize; ++d) {
        ad.discoveryUrls.push_back(uaString(src.discoveryUrls[d]));
    }
    return ad;
}

/// DataValue timestamps: 0 (MinDateTime) means "not set" on the wire.
bool hasTimestamp(UA_Boolean flag, UA_DateTime value) noexcept {
    return flag && value > 0;
}
#endif

} // namespace

// ClientImpl (Internal Implementation)
//
// Threading model
// ---------------
// open62541 clients are not thread-safe for our purposes, so every call into
// open62541 runs under `mutex_`: synchronous services from the bridge threads,
// the worker's event-loop slices, connect, reconnect and disconnect.
//
// INVARIANT: code executed *inside* open62541 (state, inactivity, subscription,
// data-change, event, delete and log callbacks) must never lock `mutex_` and
// never issue a service call. Those callbacks only update atomics and members
// that are protected by the already-held `mutex_` (queues, maps). Everything
// that needs a service call (stale subscription cleanup, probes) is queued and
// done by the lock holder after the open62541 call returned. Application
// callbacks are delivered from the queues after `mutex_` was released.

class ClientImpl {
    /// Context of one monitored item (data change or event), owned by
    /// itemContexts_ and released only by itemDeleteTrampoline / disconnect.
    struct ItemContext {
        ClientImpl* client = nullptr;
        uint32_t clientHandle = 0;
        NodeId nodeId;                        // data changes
        std::vector<std::string> fieldNames;  // events
    };

public:
    ClientImpl() : ClientImpl(ClientConfig{}) {}

    explicit ClientImpl(const ClientConfig& config) : config_(config) {
        initClient();
    }

    ~ClientImpl() {
        stopAsync();
        (void)disconnect();
        cleanupClient();
        // itemContexts_ outlives UA_Client_delete (members are destroyed after
        // this body), so delete callbacks fired during teardown stay valid.
    }

    ClientImpl(const ClientImpl&) = delete;
    ClientImpl& operator=(const ClientImpl&) = delete;

    void initClient() {
#ifdef USE_OPEN62541
        client_ = UA_Client_new();
        if (!client_) return;
        UA_ClientConfig* cc = UA_Client_getConfig(client_);
        UA_ClientConfig_setDefault(cc);
        routeLogging(cc, &log_);
        // Apply user-configured timeouts / session + secure-channel lifetimes.
        // cc->timeout is the service timeout; connect() swaps in connectTimeout
        // for the handshake (see ServiceTimeoutScope).
        if (config_.requestTimeout > 0)        cc->timeout = config_.requestTimeout;
        if (config_.secureChannelLifetime > 0) cc->secureChannelLifeTime = config_.secureChannelLifetime;
        if (config_.sessionTimeout > 0)        cc->requestedSessionTimeout = config_.sessionTimeout;
        requestTimeoutMs_ = cc->timeout;
        // Keepalive: a background read of ServerStatus.State every 10 s keeps an
        // idle session alive (no publish traffic without subscriptions) and
        // detects a dead link within one request timeout instead of at the
        // next user action. A timed-out check raises inactivityCallback.
        cc->connectivityCheckInterval = kConnectivityCheckMs;
        // Announce the ApplicationUri the instance certificate carries; with
        // Sign/SignAndEncrypt servers reject a mismatch (BadCertificateUriInvalid).
        UA_String_clear(&cc->clientDescription.applicationUri);
        cc->clientDescription.applicationUri = UA_STRING_ALLOC(kClientApplicationUri);
        UA_LocalizedText_clear(&cc->clientDescription.applicationName);
        cc->clientDescription.applicationName = UA_LOCALIZEDTEXT_ALLOC("en-US", kClientApplicationName);
        cc->clientDescription.applicationType = UA_APPLICATIONTYPE_CLIENT;
        cc->clientContext = this;
        cc->stateCallback = &ClientImpl::stateCallbackTrampoline;
        cc->inactivityCallback = &ClientImpl::inactivityCallbackTrampoline;
        cc->subscriptionInactivityCallback = &ClientImpl::subscriptionInactivityTrampoline;
#ifdef UA_ENABLE_ENCRYPTION
        // A password-protected key would otherwise make open62541 read the
        // password from stdin. Fail cleanly instead.
        cc->privateKeyPasswordCallback = [](UA_ClientConfig*, UA_ByteString*) -> UA_StatusCode {
            return UA_STATUSCODE_BADSECURITYCHECKSFAILED;
        };
#endif
        // Encryption is applied lazily in connect(), so initClient() does not
        // require a loaded certificate.
#endif
    }

    void cleanupClient() {
#ifdef USE_OPEN62541
        if (client_) {
            // No state callbacks into a half-destroyed object.
            UA_Client_getConfig(client_)->clientContext = nullptr;
            UA_Client_delete(client_);
            client_ = nullptr;
        }
#endif
    }

    // Service lock
    //
    // Fails fast without touching mutex_ when the session is down (a running
    // reconnect attempt must not block bridge threads), announces itself so the
    // worker yields the event loop (std::mutex is not fair on Darwin and the
    // worker re-locks immediately), and re-checks the session after locking.
    class ServiceLock {
    public:
        enum Mode { RequireSession, Unconditional };

        explicit ServiceLock(const ClientImpl& impl, Mode mode = RequireSession) : impl_(impl) {
            if (mode == RequireSession && !impl_.connected_.load(std::memory_order_acquire)) return;
            impl_.pendingCalls_.fetch_add(1, std::memory_order_acq_rel);
            impl_.mutex_.lock();
            locked_ = true;
            if (impl_.pendingCalls_.fetch_sub(1, std::memory_order_acq_rel) == 1) {
                { std::lock_guard sync(impl_.loopMutex_); }
                impl_.loopCv_.notify_all();
            }
            ready_ = mode == Unconditional || impl_.connected_.load(std::memory_order_acquire);
            if (ready_ && mode == RequireSession) impl_.stats_.messagesSent++;
        }
        ~ServiceLock() {
            if (locked_) impl_.mutex_.unlock();
        }
        ServiceLock(const ServiceLock&) = delete;
        ServiceLock& operator=(const ServiceLock&) = delete;

        [[nodiscard]] bool ready() const noexcept { return ready_; }

    private:
        const ClientImpl& impl_;
        bool locked_ = false;
        bool ready_ = false;
    };

    template <class T>
    static Result<T> notConnected() {
        return Result<T>(StatusCode{StatusCode::BadServerNotConnected});
    }

#ifdef USE_OPEN62541
    void track(UA_StatusCode rc) const noexcept {
        if (rc == UA_STATUSCODE_BADTIMEOUT) stats_.requestsTimedOut++;
    }

    // open62541 1.4 has no separate connect timeout and a disconnect's
    // CloseSession uses the service timeout. Swap in a different timeout for
    // one operation and restore the service timeout afterwards. Requires mutex_.
    class ServiceTimeoutScope {
    public:
        ServiceTimeoutScope(UA_Client* client, uint32_t timeoutMs, UA_UInt32 restoreMs)
            : cc_(UA_Client_getConfig(client)), restore_(restoreMs) {
            if (timeoutMs > 0) cc_->timeout = timeoutMs;
        }
        ~ServiceTimeoutScope() { cc_->timeout = restore_; }
        ServiceTimeoutScope(const ServiceTimeoutScope&) = delete;
        ServiceTimeoutScope& operator=(const ServiceTimeoutScope&) = delete;
    private:
        UA_ClientConfig* cc_;
        UA_UInt32 restore_;
    };

    // open62541 callbacks (see the INVARIANT above)

    static ClientImpl* fromClient(UA_Client* client) noexcept {
        UA_ClientConfig* cc = client ? UA_Client_getConfig(client) : nullptr;
        return cc ? static_cast<ClientImpl*>(cc->clientContext) : nullptr;
    }

    static void stateCallbackTrampoline(UA_Client* client,
                                        UA_SecureChannelState channelState,
                                        UA_SessionState sessionState,
                                        UA_StatusCode connectStatus) noexcept {
        try {
            if (auto* self = fromClient(client)) self->onStateChange(channelState, sessionState, connectStatus);
        } catch (...) {}
    }

    static void inactivityCallbackTrampoline(UA_Client* client) noexcept {
        try {
            if (auto* self = fromClient(client)) self->onInactivity();
        } catch (...) {}
    }

    static void subscriptionInactivityTrampoline(UA_Client* client, UA_UInt32 subId, void*) noexcept {
        try {
            // No publish response for a full keepalive period: probe the
            // subscription after this iteration (a service call is not allowed here).
            if (auto* self = fromClient(client)) self->pendingSubChecks_.emplace_back(subId, UA_STATUSCODE_GOOD);
        } catch (...) {}
    }

    static void subscriptionStatusChangeTrampoline(UA_Client*, UA_UInt32 subId, void* subContext,
                                                   UA_StatusChangeNotification* notification) noexcept {
        try {
            auto* self = static_cast<ClientImpl*>(subContext);
            if (!self || !notification) return;
            if (UA_StatusCode_isBad(notification->status)) {
                // BadTimeout: the subscription's lifetime expired on the server.
                self->pendingSubChecks_.emplace_back(subId, notification->status);
            } else {
                self->pendingSubEvents_.push_back(
                    SubscriptionStatusEvent{subId, StatusCode{notification->status}, false, "Status change"});
            }
        } catch (...) {}
    }

    static void subscriptionDeleteTrampoline(UA_Client*, UA_UInt32 subId, void* subContext) noexcept {
        try {
            if (auto* self = static_cast<ClientImpl*>(subContext)) self->onSubscriptionDeleted(subId);
        } catch (...) {}
    }

    static void dataChangeTrampoline(UA_Client*, UA_UInt32 subId, void*, UA_UInt32,
                                     void* monContext, UA_DataValue* value) noexcept {
        try {
            auto* ctx = static_cast<ItemContext*>(monContext);
            if (ctx && ctx->client) ctx->client->queueDataChange(subId, *ctx, value);
        } catch (...) {
            // A dropped value beats unwinding through open62541's C frames.
        }
    }

    static void eventTrampoline(UA_Client*, UA_UInt32 subId, void*, UA_UInt32, void* monContext,
                                size_t nEventFields, UA_Variant* eventFields) noexcept {
        try {
            auto* ctx = static_cast<ItemContext*>(monContext);
            if (ctx && ctx->client) ctx->client->queueEvent(subId, *ctx, nEventFields, eventFields);
        } catch (...) {}
    }

    /// open62541 1.4 calls this for every item it drops: rejected creates,
    /// failed create services, deletes and session cleanup. It is the only
    /// place an ItemContext is released (no manual delete anywhere else).
    static void itemDeleteTrampoline(UA_Client*, UA_UInt32, void*, UA_UInt32, void* monContext) noexcept {
        try {
            auto* ctx = static_cast<ItemContext*>(monContext);
            if (!ctx) return;
            ClientImpl* self = ctx->client;
            if (self) self->itemContexts_.erase(ctx);   // ctx is gone after this line
        } catch (...) {}
    }

    void onStateChange(UA_SecureChannelState channelState,
                       UA_SessionState sessionState,
                       UA_StatusCode connectStatus) {
        if (connectStatus != UA_STATUSCODE_GOOD) lastConnectStatus_ = connectStatus;
        const bool activated =
            (channelState == UA_SECURECHANNELSTATE_OPEN) &&
            (sessionState == UA_SESSIONSTATE_ACTIVATED) &&
            (connectStatus == UA_STATUSCODE_GOOD);
        if (activated) {
            // Completed by the lock holder (resume detection and subscription
            // cleanup need service calls). connected_ flips there.
            if (!connected_.load()) activationPending_ = true;
            return;
        }
        activationPending_ = false;
        if (!connected_.load()) return;
        connected_ = false;
        if (userDisconnecting_) return;
        SessionEvent event;
        event.kind = SessionEventKind::Lost;
        event.status = StatusCode{connectStatus != UA_STATUSCODE_GOOD ? connectStatus
                                                                      : UA_STATUSCODE_BADCONNECTIONCLOSED};
        event.message = "Session closed";
        pendingSessionEvents_.push_back(std::move(event));
        if (auto_reconnect_enabled_.load() && !endpointUrl_.empty()) {
            reconnect_pending_ = true;
        }
    }

    void onInactivity() {
        // One late keepalive is not a dead server: a busy PLC may answer after
        // the timeout. Only consecutive misses (or none of them interrupted by
        // data) force a reconnect.
        const int64_t now = steadyMs();
        const int64_t last = lastInactivityMs_.exchange(now);
        const int64_t window = 2 * (static_cast<int64_t>(kConnectivityCheckMs) + requestTimeoutMs_);
        const uint32_t strikes = (last != 0 && now - last <= window) ? inactivityStrikes_.load() + 1 : 1;
        inactivityStrikes_ = strikes;
        if (strikes < kInactivityStrikes) return;
        inactivityStrikes_ = 0;
        if (auto_reconnect_enabled_.load() && !endpointUrl_.empty()) {
            force_reconnect_ = true;
            reconnect_pending_ = true;
        }
    }

    void onSubscriptionDeleted(uint32_t subId) {
        // Our own deletes, an explicit disconnect and session teardown during
        // a reconnect are expected (the NewSession event lists dropped ids).
        if (suppressSubscriptionDeletes_ > 0 || userDisconnecting_ || !connected_.load()) return;
        if (subscriptions_.erase(subId) == 0) return;
        dropPendingFor(subId);
        pendingSubEvents_.push_back(SubscriptionStatusEvent{
            subId, StatusCode{UA_STATUSCODE_BADSUBSCRIPTIONIDINVALID}, true,
            "The server no longer knows the subscription"});
    }
#endif

    static int64_t steadyMs() noexcept {
        return std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now().time_since_epoch()).count();
    }

#ifdef USE_OPEN62541
    // Load a file into a UA_ByteString. Caller owns the result and must clear it.
    static bool loadFileToByteString(const std::string& path, UA_ByteString& out) {
        UA_ByteString_init(&out);
        if (path.empty()) return false;
        std::ifstream f(path, std::ios::binary | std::ios::ate);
        if (!f) return false;
        std::streamsize size = f.tellg();
        if (size <= 0) return false;
        f.seekg(0, std::ios::beg);
        out.data = static_cast<UA_Byte*>(UA_malloc(static_cast<size_t>(size)));
        if (!out.data) return false;
        out.length = static_cast<size_t>(size);
        if (!f.read(reinterpret_cast<char*>(out.data), size)) {
            UA_ByteString_clear(&out);
            return false;
        }
        return true;
    }

    static void clearSecret(UA_ByteString& key) {
        UA_ByteString_memZero(&key);
        UA_ByteString_clear(&key);
    }

    Result<void> applyEncryptionIfNeeded() {
        if (config_.securityMode == MessageSecurityMode::None) {
            return applyTokenEncryptionForNoneChannel();
        }
#ifndef UA_ENABLE_ENCRYPTION_MBEDTLS
        return Result<void>(
            StatusCode{StatusCode::BadServiceUnsupported},
            "open62541 was built without encryption support. "
            "Rebuild via setup_open62541.sh (UA_ENABLE_ENCRYPTION=MBEDTLS) "
            "to use Sign / Sign&Encrypt security modes.");
#else
        if (config_.certificatePath.empty() || config_.privateKeyPath.empty()) {
            return Result<void>(
                StatusCode{StatusCode::BadCertificateInvalid},
                "Sign/SignAndEncrypt requires certificatePath and privateKeyPath in ClientConfig");
        }
        UA_ByteString cert; UA_ByteString key;
        if (!loadFileToByteString(config_.certificatePath, cert)) {
            return Result<void>(StatusCode{StatusCode::BadCertificateInvalid},
                                "Failed to read client certificate from " + config_.certificatePath);
        }
        if (!loadFileToByteString(config_.privateKeyPath, key)) {
            UA_ByteString_clear(&cert);
            return Result<void>(StatusCode{StatusCode::BadCertificateInvalid},
                                "Failed to read private key from " + config_.privateKeyPath);
        }
        std::vector<UA_ByteString> trustBytes;
        trustBytes.reserve(config_.trustListPaths.size());
        for (const auto& p : config_.trustListPaths) {
            UA_ByteString b;
            if (loadFileToByteString(p, b)) {
                trustBytes.push_back(b);
            }
        }
        // SECURITY (fail closed): with a non-empty trust list open62541 validates
        // the server certificate against it. With an EMPTY trust list it falls
        // back to its AcceptAll verifier (no server-cert validation → no MITM
        // protection). Under Sign/Sign&Encrypt that is never acceptable, so
        // refuse rather than silently downgrade to AcceptAll. The Swift TOFU
        // flow always supplies trustListPaths; this is defense in depth.
        if (trustBytes.empty()) {
            UA_ByteString_clear(&cert);
            clearSecret(key);
            return Result<void>(
                StatusCode{StatusCode::BadSecurityChecksFailed},
                "Refusing an encrypted connection with no trusted server "
                "certificate (would disable server-certificate validation).");
        }
        UA_ClientConfig* cc = UA_Client_getConfig(client_);
        UA_StatusCode rc = UA_ClientConfig_setDefaultEncryption(
            cc, cert, key, trustBytes.data(), trustBytes.size(), nullptr, 0);
        UA_ByteString_clear(&cert);
        clearSecret(key);
        for (auto& b : trustBytes) UA_ByteString_clear(&b);
        if (rc != UA_STATUSCODE_GOOD) {
            return Result<void>(StatusCode{rc}, "Failed to initialize encryption");
        }
        // Pin the user's chosen SecurityMode + SecurityPolicy so open62541 does
        // not auto-select a different (e.g. weaker) endpoint than requested.
        cc->securityMode = static_cast<UA_MessageSecurityMode>(config_.securityMode);
        if (!config_.securityPolicy.empty()) {
            UA_String_clear(&cc->securityPolicyUri);
            cc->securityPolicyUri = UA_STRING_ALLOC(config_.securityPolicy.c_str());
        }
        return Result<void>();
#endif
    }

    /// A None endpoint can still require an encrypted UserName token
    /// (UserTokenPolicy.securityPolicyUri = Basic256Sha256, the default on many
    /// PLCs and gateways). open62541 only accepts such a policy when
    /// authSecurityPolicies exist, so load the instance certificate for the
    /// token encryption. The channel stays pinned to None: this must never
    /// become a silent upgrade to an encrypted channel without a trust check.
    Result<void> applyTokenEncryptionForNoneChannel() {
#ifdef UA_ENABLE_ENCRYPTION_MBEDTLS
        if (config_.authType != UserTokenType::UserName ||
            config_.certificatePath.empty() || config_.privateKeyPath.empty()) {
            return Result<void>();
        }
        UA_ClientConfig* cc = UA_Client_getConfig(client_);
        if (cc->authSecurityPoliciesSize > 0) return Result<void>();
        UA_ByteString cert; UA_ByteString key;
        if (!loadFileToByteString(config_.certificatePath, cert)) return Result<void>();
        if (!loadFileToByteString(config_.privateKeyPath, key)) {
            UA_ByteString_clear(&cert);
            return Result<void>();
        }
        const UA_StatusCode rc = UA_ClientConfig_setDefaultEncryption(cc, cert, key, nullptr, 0, nullptr, 0);
        UA_ByteString_clear(&cert);
        clearSecret(key);
        if (rc != UA_STATUSCODE_GOOD) {
            // Plain-text token policies still work; only encrypted ones fail.
            log_.append(LogLevel::Warning, LogCategory::Client,
                        "Could not prepare UserName token encryption: " + StatusCode{rc}.toString());
        }
        cc->securityMode = UA_MESSAGESECURITYMODE_NONE;
        UA_String_clear(&cc->securityPolicyUri);
        cc->securityPolicyUri = UA_STRING_ALLOC("http://opcfoundation.org/UA/SecurityPolicy#None");
#endif
        return Result<void>();
    }

    /// Put the configured user identity into the client config. It stays there,
    /// so reconnects (which re-activate or re-create the session) reuse it.
    Result<void> applyUserIdentity() {
        UA_ClientConfig* cc = UA_Client_getConfig(client_);
        switch (config_.authType) {
            case UserTokenType::Anonymous:
                UA_ExtensionObject_clear(&cc->userIdentityToken);
                return Result<void>();
            case UserTokenType::UserName: {
                const UA_StatusCode rc = UA_ClientConfig_setAuthenticationUsername(
                    cc, config_.username.c_str(), config_.password.c_str());
                if (rc != UA_STATUSCODE_GOOD) return Result<void>(StatusCode{rc});
                return Result<void>();
            }
            case UserTokenType::Certificate: {
                // X.509 user identity token. The channel must be encrypted
                // (applyEncryptionIfNeeded configured cert+key) so possession of
                // the private key is proven.
                if (config_.securityMode == MessageSecurityMode::None) {
                    return Result<void>(StatusCode{UA_STATUSCODE_BADSECURITYMODEREJECTED},
                        "Certificate login requires a Sign or Sign&Encrypt security mode.");
                }
#ifdef UA_ENABLE_ENCRYPTION_MBEDTLS
                if (!config_.userCertificatePath.empty() && !config_.userPrivateKeyPath.empty()) {
                    // A dedicated user certificate: token plus its own signing policies.
                    UA_ByteString userCert; UA_ByteString userKey;
                    if (!loadFileToByteString(config_.userCertificatePath, userCert)) {
                        return Result<void>(StatusCode{StatusCode::BadCertificateInvalid},
                            "Failed to read the user certificate from " + config_.userCertificatePath);
                    }
                    if (!loadFileToByteString(config_.userPrivateKeyPath, userKey)) {
                        UA_ByteString_clear(&userCert);
                        return Result<void>(StatusCode{StatusCode::BadCertificateInvalid},
                            "Failed to read the user private key from " + config_.userPrivateKeyPath);
                    }
                    const UA_StatusCode rc = UA_ClientConfig_setAuthenticationCert(cc, userCert, userKey);
                    UA_ByteString_clear(&userCert);
                    clearSecret(userKey);
                    if (rc != UA_STATUSCODE_GOOD) {
                        return Result<void>(StatusCode{rc}, "Failed to configure the user certificate");
                    }
                    return Result<void>();
                }
#endif
                UA_ByteString userCert;
                if (!loadFileToByteString(config_.certificatePath, userCert)) {
                    return Result<void>(StatusCode{StatusCode::BadCertificateInvalid},
                        "Certificate login requires a client certificate (certificatePath).");
                }
                UA_X509IdentityToken* tok = UA_X509IdentityToken_new();
                if (!tok) {
                    UA_ByteString_clear(&userCert);
                    return Result<void>(StatusCode{StatusCode::BadOutOfMemory});
                }
                tok->certificateData = userCert;   // ownership moves into the token
                UA_ExtensionObject_clear(&cc->userIdentityToken);
                UA_ExtensionObject_setValue(&cc->userIdentityToken, tok,
                                            &UA_TYPES[UA_TYPES_X509IDENTITYTOKEN]);
                return Result<void>();
            }
            case UserTokenType::IssuedToken:
                break;
        }
        return Result<void>(StatusCode{StatusCode::BadNotSupported},
                            "IssuedToken authentication not yet implemented");
    }

    /// Warning/Error lines open62541 logged since `mark` (the real reason
    /// behind BadSecurityChecksFailed and friends).
    std::string diagnosticsSince(uint64_t mark) const {
        std::string text;
        for (const auto& entry : log_.since(mark, 20, LogLevel::Warning)) {
            if (!text.empty()) text += '\n';
            text += entry.message;
        }
        return text;
    }

    /// Finish a session activation that open62541 reported via onStateChange.
    /// Runs under mutex_ (outside any open62541 callback) right after the call
    /// that activated the session, so nothing can create a subscription on the
    /// new session before stale state is gone.
    void completeActivationLocked(bool initial) {
        activationPending_ = false;
        UA_NodeId token; UA_NodeId_init(&token);
        UA_ByteString nonce; UA_ByteString_init(&nonce);
        const bool haveToken =
            UA_Client_getSessionAuthenticationToken(client_, &token, &nonce) == UA_STATUSCODE_GOOD;
        UA_ByteString_clear(&nonce);
        // Same AuthenticationToken = open62541 re-activated the session we had
        // (a pure channel drop): the server kept our subscriptions.
        const bool resumed = !initial && haveToken && hasSessionToken_ &&
                             UA_NodeId_equal(&token, &sessionToken_);
        UA_NodeId_clear(&sessionToken_);
        sessionToken_ = token;                 // takes ownership
        hasSessionToken_ = haveToken;

        connected_ = true;
        reconnect_backoff_ms_ = 1000;
        reconnect_attempt_ = 0;
        inactivityStrikes_ = 0;
        lastInactivityMs_ = 0;
        stats_.connectedSince = std::chrono::system_clock::now();

        SessionEvent event;
        if (initial) {
            stats_.connectAttempts++;
            event.kind = SessionEventKind::Connected;
            event.message = "Connected to " + endpointUrl_;
            pendingSessionEvents_.push_back(std::move(event));
            return;
        }
        stats_.reconnects++;
        // Events are queued before the service calls below, so a drop during
        // them (queued as Lost) is delivered last and wins.
        if (resumed) {
            event.kind = SessionEventKind::Resumed;
            event.message = "Session resumed";
            pendingSessionEvents_.push_back(std::move(event));
            // The server may still have dropped single subscriptions during a
            // long outage (lifetime expired). Find out now, not when values freeze.
            std::vector<uint32_t> ids;
            for (const auto& [id, _] : subscriptions_) ids.push_back(id);
            probeSubscriptionsLocked(ids);
            return;
        }
        // New session: forget every subscription of the old one — on the
        // server (if it still exists) and in open62541, whose delete callbacks
        // release the item contexts.
        std::vector<uint32_t> stale;
        stale.reserve(subscriptions_.size());
        for (const auto& [id, _] : subscriptions_) stale.push_back(id);
        subscriptions_.clear();
        pendingData_.clear();
        pendingEvents_.clear();
        pendingSubChecks_.clear();
        event.kind = SessionEventKind::NewSession;
        event.message = "Session activated";
        event.droppedSubscriptionIds = stale;
        pendingSessionEvents_.push_back(std::move(event));
        if (!stale.empty()) {
            ++suppressSubscriptionDeletes_;
            UA_DeleteSubscriptionsRequest request;
            UA_DeleteSubscriptionsRequest_init(&request);
            request.subscriptionIds = stale.data();          // borrowed, request not cleared
            request.subscriptionIdsSize = stale.size();
            UA_DeleteSubscriptionsResponse response = UA_Client_Subscriptions_delete(client_, request);
            UA_DeleteSubscriptionsResponse_clear(&response);
            --suppressSubscriptionDeletes_;
        }
    }

    /// SetPublishingMode with each subscription's current setting changes
    /// nothing but fails with BadSubscriptionIdInvalid for subscriptions the
    /// server no longer has. Requires mutex_.
    void probeSubscriptionsLocked(const std::vector<uint32_t>& ids) {
        for (const bool enabled : {true, false}) {
            std::vector<UA_UInt32> group;
            for (uint32_t id : ids) {
                auto it = subscriptions_.find(id);
                if (it != subscriptions_.end() && it->second.requested.publishingEnabled == enabled) {
                    group.push_back(id);
                }
            }
            if (group.empty()) continue;
            UA_SetPublishingModeRequest request;
            UA_SetPublishingModeRequest_init(&request);
            request.publishingEnabled = enabled;
            request.subscriptionIds = group.data();         // borrowed, request not cleared
            request.subscriptionIdsSize = group.size();
            UA_SetPublishingModeResponse response =
                UA_Client_Subscriptions_setPublishingMode(client_, request);
            if (response.responseHeader.serviceResult == UA_STATUSCODE_GOOD &&
                response.resultsSize == group.size()) {
                for (size_t i = 0; i < group.size(); ++i) {
                    if (response.results[i] == UA_STATUSCODE_BADSUBSCRIPTIONIDINVALID) {
                        forgetSubscriptionLocked(group[i], response.results[i],
                                                 "The server no longer knows the subscription");
                    }
                }
            }
            UA_SetPublishingModeResponse_clear(&response);
        }
    }

    /// Drop a subscription the server lost: open62541 removes its local state
    /// (and the item contexts) when the server answers BadSubscriptionIdInvalid.
    void forgetSubscriptionLocked(uint32_t id, UA_StatusCode status, const char* reason) {
        ++suppressSubscriptionDeletes_;
        (void)UA_Client_Subscriptions_deleteSingle(client_, id);
        --suppressSubscriptionDeletes_;
        subscriptions_.erase(id);
        dropPendingFor(id);
        pendingSubEvents_.push_back(SubscriptionStatusEvent{id, StatusCode{status}, true, reason});
    }

    /// A server that dropped a subscription while the session lives answers
    /// each publish with a ServiceFault BadNoSubscription. open62541 1.4 finds
    /// no subscription id in the fault, keeps the subscription and publishes
    /// again at once: a busy loop (a full core, a flood of log lines) until
    /// its inactivity check after publishingInterval x maxKeepAliveCount plus
    /// the request timeout. The logger counts these faults; the subscriptions
    /// are probed then, so the lost ones are forgotten (which ends the loop)
    /// and reported for re-creation. Faults that go on probe again after a
    /// growing pause (1 s to 30 s). Requires mutex_.
    void checkPublishFaultsLocked() {
        const uint64_t faults = log_.noSubscriptionFaults();
        if (faults == seenNoSubscriptionFaults_) return;
        seenNoSubscriptionFaults_ = faults;
        const int64_t now = steadyMs();
        if (now < nextFaultProbeMs_ || subscriptions_.empty()) return;
        faultProbeBackoffMs_ = (lastFaultProbeMs_ != 0 && now - lastFaultProbeMs_ < kFaultProbeMaxBackoffMs * 2)
            ? std::min(std::max<int64_t>(faultProbeBackoffMs_ * 2, kFaultProbeMinBackoffMs), kFaultProbeMaxBackoffMs)
            : kFaultProbeMinBackoffMs;
        lastFaultProbeMs_ = now;
        nextFaultProbeMs_ = now + faultProbeBackoffMs_;
        for (const auto& [id, _] : subscriptions_) pendingSubChecks_.emplace_back(id, UA_STATUSCODE_GOOD);
    }

    void processSubscriptionChecksLocked() {
        if (pendingSubChecks_.empty() || !connected_.load()) return;
        auto checks = std::exchange(pendingSubChecks_, {});
        std::vector<uint32_t> probe;
        for (const auto& [id, status] : checks) {
            if (!subscriptions_.contains(id)) continue;
            if (UA_StatusCode_isBad(status)) {
                forgetSubscriptionLocked(id, status, "The server closed the subscription");
            } else if (std::find(probe.begin(), probe.end(), id) == probe.end()) {
                probe.push_back(id);
            }
        }
        if (!probe.empty()) probeSubscriptionsLocked(probe);
    }
#endif

    // Connection management

    Result<void> connect(const std::string& endpointUrl) {
        PendingBatch batch;
        Result<void> result;
        {
            ServiceLock lock(*this, ServiceLock::Unconditional);
            if (connected_) {
                return Result<void>(StatusCode{StatusCode::BadInternalError}, "Already connected");
            }
            // A fresh connect re-arms the auto-reconnect machinery (a prior
            // disconnect() disabled it).
            armReconnect();
            reverseMode_ = false;
            endpointUrl_ = endpointUrl;
#ifdef USE_OPEN62541
            if (!client_) return Result<void>(StatusCode{StatusCode::BadOutOfMemory});
            reverseExpectedUri_.clear();
            UA_ClientConfig* cc = UA_Client_getConfig(client_);
            cc->noReconnect = false;
            // A GetEndpoints without a channel (open62541 falls back to
            // connectSecureChannel) leaves noSession set behind.
            cc->noSession = false;
            result = connectLocked([this] { return UA_Client_connect(client_, endpointUrl_.c_str()); });
#else
            connected_ = true;
            stats_.connectAttempts++;
            stats_.connectedSince = std::chrono::system_clock::now();
            pendingSessionEvents_.push_back(SessionEvent{SessionEventKind::Connected, StatusCode{}, 0, 0, false, {},
                                                         "Connected to " + endpointUrl});
#endif
            batch = takePendingLocked();
        }
        deliver(batch);
        return result;
    }

#ifdef USE_OPEN62541
    /// Shared by connect() and connectReverse(): configure security and the
    /// user token, run `establish` (blocking until activated or failed) and
    /// complete the activation. Requires mutex_.
    template <class Establish>
    Result<void> connectLocked(Establish&& establish) {
        connectLogMark_ = log_.sequence();
        lastConnectDiagnostics_.clear();
        lastConnectStatus_ = UA_STATUSCODE_GOOD;
        hasSessionToken_ = false;
        UA_NodeId_clear(&sessionToken_);
        if (auto enc = applyEncryptionIfNeeded(); !enc) return enc;
        if (auto auth = applyUserIdentity(); !auth) return auth;
        UA_StatusCode rc;
        {
            ServiceTimeoutScope connectTimeout(client_, config_.connectTimeout, requestTimeoutMs_);
            rc = establish();
        }
        if (rc != UA_STATUSCODE_GOOD || !activationPending_) {
            activationPending_ = false;
            lastConnectDiagnostics_ = diagnosticsSince(connectLogMark_);
            // No detail text: the caller prefixes "Connection failed", the
            // bridge appends the status name. Details: lastConnectDiagnostics().
            const UA_StatusCode reason = rc != UA_STATUSCODE_GOOD ? rc
                : (lastConnectStatus_ != UA_STATUSCODE_GOOD ? lastConnectStatus_ : UA_STATUSCODE_BADCONNECTIONCLOSED);
            return Result<void>(StatusCode{reason});
        }
        completeActivationLocked(true);
        return Result<void>();
    }
#endif

    /// Reverse connect (OPC UA Part 6 §7.1.3): open a listening socket and wait
    /// until a server connects to us and the session is activated. The wait is
    /// sliced so cancelReverseConnect()/disconnect() end it promptly.
    Result<void> connectReverse(uint16_t port, const std::vector<std::string>& listenHosts,
                                uint32_t timeoutMs, const std::string& expectedServerUri) {
#ifdef USE_OPEN62541
        // No reset at the start: the service may cancel before its queue
        // runs this call, and that cancel must still end the wait. The
        // latch is consumed when this call returns.
        reverseWaiting_ = true;
        struct WaitEnd {
            std::atomic<bool>& waiting;
            std::atomic<bool>& cancel;
            ~WaitEnd() { waiting = false; cancel = false; }
        } waitEnd{reverseWaiting_, reverseCancel_};
        {
            ServiceLock lock(*this, ServiceLock::Unconditional);
            if (connected_) {
                return Result<void>(StatusCode{StatusCode::BadInternalError}, "Already connected");
            }
            if (!client_) return Result<void>(StatusCode{StatusCode::BadOutOfMemory});
            if (config_.authType == UserTokenType::UserName &&
                config_.securityMode == MessageSecurityMode::None) {
                // Anyone can connect to the listening port. Over None the
                // expected server URI is only the ApplicationUri the peer
                // reports about itself, so it proves nothing: the password
                // would go to whoever connects first.
                return Result<void>(StatusCode{UA_STATUSCODE_BADSECURITYMODEINSUFFICIENT},
                    "Reverse connect with user name and password requires Sign or SignAndEncrypt");
            }
            armReconnect();
            reverseMode_ = true;
            reverseExpectedUri_ = expectedServerUri;
            reverseServerVerified_ = false;
            reversePort_ = port;
            reverseHosts_ = listenHosts;
            reverseTimeoutMs_ = timeoutMs > 0 ? timeoutMs : 60000;
            endpointUrl_ = "opc.tcp://reverse:" + std::to_string(port);
            // A dropped reverse connection must not trigger an outgoing
            // reconnect (the firewall blocks it); the worker listens again.
            UA_ClientConfig* cc = UA_Client_getConfig(client_);
            cc->noReconnect = true;
            // With an expected server, no session (and no credentials) until
            // the server identified itself: see verifyReverseServerLocked().
            cc->noSession = !expectedServerUri.empty();
            connectLogMark_ = log_.sequence();
            lastConnectDiagnostics_.clear();
            hasSessionToken_ = false;
            UA_NodeId_clear(&sessionToken_);
            if (auto enc = applyEncryptionIfNeeded(); !enc) return enc;
            if (auto auth = applyUserIdentity(); !auth) return auth;
            const UA_StatusCode rc = startReverseListeningLocked();
            if (rc != UA_STATUSCODE_GOOD) {
                lastConnectDiagnostics_ = diagnosticsSince(connectLogMark_);
                return Result<void>(StatusCode{rc}, "Could not listen for reverse connections on port " +
                                                    std::to_string(port));
            }
        }
        const int64_t deadline = steadyMs() + reverseTimeoutMs_;
        // Once GetEndpoints selected an endpoint, open62541 closes the first
        // reverse channel when it has to be reopened: Sign / SignAndEncrypt
        // (the first channel is None, the server certificate was unknown), or
        // in any mode when the ReverseHello's URL differs from the endpoint's
        // EndpointUrl. In reverse mode (noReconnect) that ends as
        // BadNotConnected. Listen again once: the selected endpoint survives
        // the close, so the next channel skips GetEndpoints and both checks.
        bool relistenedForSecurity = false;
        for (;;) {
            PendingBatch batch;
            Result<void> outcome(StatusCode{StatusCode::Good});
            bool finished = false;
            {
                ServiceLock lock(*this, ServiceLock::Unconditional);
                if (!client_) return Result<void>(StatusCode{StatusCode::BadInternalError});
                UA_Client_run_iterate(client_, kConnectSliceMs);
                UA_StatusCode cs = UA_STATUSCODE_GOOD;
                UA_SecureChannelState channelState = UA_SECURECHANNELSTATE_CLOSED;
                UA_Client_getState(client_, &channelState, nullptr, &cs);
                if (cs == UA_STATUSCODE_BADNOTCONNECTED && !relistenedForSecurity && !activationPending_ &&
                    channelState == UA_SECURECHANNELSTATE_CLOSED && !reverseCancel_.load() && steadyMs() < deadline) {
                    relistenedForSecurity = true;
                    log_.append(LogLevel::Info, LogCategory::Client,
                                "Reverse connect: listening again for the secure channel");
                    // Queued notifications go out with the next slice.
                    if (startReverseListeningLocked() == UA_STATUSCODE_GOOD) continue;
                }
                const UA_StatusCode verify = verifyReverseServerLocked();
                if (verify != UA_STATUSCODE_GOOD) {
                    // Rejected before CreateSession: nothing was activated,
                    // no credentials left the client, no events are queued.
                    lastConnectDiagnostics_ = diagnosticsSince(connectLogMark_);
                    UA_Client_disconnectSecureChannel(client_);   // also closes the listen socket
                    auto_reconnect_enabled_ = false;
                    outcome = verify == UA_STATUSCODE_BADSERVERURIINVALID
                        ? Result<void>(StatusCode{verify}, "A different server connected (expected " +
                                                           expectedServerUri + ", got " +
                                                           connectedServerUriLocked() + ")")
                        : Result<void>(StatusCode{verify});
                    finished = true;
                } else if (activationPending_) {
                    // The server's own URL (from its description), for display.
                    if (std::string url = connectedServerDiscoveryUrlLocked(); !url.empty()) endpointUrl_ = url;
                    completeActivationLocked(true);
                    finished = true;
                } else if (reverseCancel_.load() || cs != UA_STATUSCODE_GOOD || steadyMs() >= deadline) {
                    const UA_StatusCode reason = reverseCancel_.load() ? UA_STATUSCODE_BADREQUESTCANCELLEDBYCLIENT
                                               : (cs != UA_STATUSCODE_GOOD ? cs : UA_STATUSCODE_BADTIMEOUT);
                    lastConnectDiagnostics_ = diagnosticsSince(connectLogMark_);
                    UA_Client_disconnectSecureChannel(client_);   // also closes the listen socket
                    auto_reconnect_enabled_ = false;
                    outcome = Result<void>(StatusCode{reason});
                    finished = true;
                }
                batch = takePendingLocked();
            }
            deliver(batch);
            if (finished) return outcome;
        }
#else
        (void)port; (void)listenHosts; (void)timeoutMs; (void)expectedServerUri;
        return Result<void>(StatusCode{StatusCode::BadNotSupported}, "Reverse connect requires open62541");
#endif
    }

    void cancelReverseConnect() noexcept {
        reverseCancel_ = true;
    }

    Result<void> disconnect() {
        // Explicit disconnect must not trigger an auto-reconnect afterwards.
        auto_reconnect_enabled_ = false;
        reconnect_pending_ = false;
        // Ends a running reverse wait; otherwise clears a stale cancel so a
        // later connectReverse on this client is not cancelled at once.
        reverseCancel_ = reverseWaiting_.load();
        loopCv_.notify_all();
        PendingBatch batch;
        {
            ServiceLock lock(*this, ServiceLock::Unconditional);
            const bool wasConnected = connected_.load();
#ifdef USE_OPEN62541
            disconnectLocked();
#else
            connected_ = false;
            subscriptions_.clear();
#endif
            if (wasConnected) {
                pendingSessionEvents_.push_back(SessionEvent{SessionEventKind::Disconnected, StatusCode{}, 0, 0,
                                                             false, {}, "Disconnected"});
            }
            batch = takePendingLocked();
        }
        deliver(batch);
        return Result<void>();
    }

#ifdef USE_OPEN62541
    /// Tear down channel and session, also while a reconnect attempt is half
    /// done (not only when connected_). Requires mutex_.
    void disconnectLocked() {
        userDisconnecting_ = true;
        if (client_) {
            // CloseSession(deleteSubscriptions=true) cleans up the server (only
            // sent for an active session); open62541's session cleanup fires
            // every delete callback, which releases the item contexts. A
            // hanging server gets 2 s, not N per-subscription request timeouts.
            ServiceTimeoutScope closeTimeout(client_, std::min<UA_UInt32>(requestTimeoutMs_, kCloseSessionTimeoutMs),
                                             requestTimeoutMs_);
            UA_Client_disconnect(client_);
        }
        connected_ = false;
        activationPending_ = false;
        subscriptions_.clear();
        pendingData_.clear();
        pendingEvents_.clear();
        pendingSubChecks_.clear();
        pendingSubEvents_.clear();
        // Anything left was never handed to open62541 or was already dropped by it.
        itemContexts_.clear();
        hasSessionToken_ = false;
        UA_NodeId_clear(&sessionToken_);
        userDisconnecting_ = false;
    }

    UA_StatusCode startReverseListeningLocked() {
        std::vector<UA_String> hosts;
        hosts.reserve(reverseHosts_.size());
        for (const auto& h : reverseHosts_) {
            hosts.push_back(UA_String{h.size(), reinterpret_cast<UA_Byte*>(const_cast<char*>(h.data()))});
        }
        return UA_Client_startListeningForReverseConnect(client_, hosts.empty() ? nullptr : hosts.data(),
                                                         hosts.size(), reversePort_);
    }

    std::string connectedServerDiscoveryUrlLocked() {
        UA_Variant v; UA_Variant_init(&v);
        std::string url;
        if (UA_Client_getConnectionAttributeCopy(client_, UA_QUALIFIEDNAME(0, const_cast<char*>("serverDescription")),
                                                 &v) == UA_STATUSCODE_GOOD &&
            UA_Variant_hasScalarType(&v, &UA_TYPES[UA_TYPES_APPLICATIONDESCRIPTION])) {
            const auto* desc = static_cast<UA_ApplicationDescription*>(v.data);
            if (desc->discoveryUrlsSize > 0) url = uaString(desc->discoveryUrls[0]);
        }
        UA_Variant_clear(&v);
        return url;
    }

    std::string connectedServerUriLocked() {
        UA_Variant v; UA_Variant_init(&v);
        std::string uri;
        if (UA_Client_getConnectionAttributeCopy(client_, UA_QUALIFIEDNAME(0, const_cast<char*>("serverDescription")),
                                                 &v) == UA_STATUSCODE_GOOD &&
            UA_Variant_hasScalarType(&v, &UA_TYPES[UA_TYPES_APPLICATIONDESCRIPTION])) {
            uri = uaString(static_cast<UA_ApplicationDescription*>(v.data)->applicationUri);
        }
        UA_Variant_clear(&v);
        return uri;
    }

    /// Reverse connect with an expected server: open62541 holds the session
    /// back (noSession) until the channel is open and GetEndpoints told who
    /// is on the other end. Only a match lets CreateSession/ActivateSession
    /// (with the user's credentials) go out. Returns BadServerUriInvalid for
    /// another server, Good otherwise (also while still waiting). Requires mutex_.
    UA_StatusCode verifyReverseServerLocked() {
        if (!reverseMode_ || reverseExpectedUri_.empty() || reverseServerVerified_ || !client_) {
            return UA_STATUSCODE_GOOD;
        }
        UA_SecureChannelState channel = UA_SECURECHANNELSTATE_CLOSED;
        UA_StatusCode status = UA_STATUSCODE_GOOD;
        UA_Client_getState(client_, &channel, nullptr, &status);
        if (channel != UA_SECURECHANNELSTATE_OPEN || status != UA_STATUSCODE_GOOD) return UA_STATUSCODE_GOOD;
        const std::string uri = connectedServerUriLocked();
        if (uri.empty()) return UA_STATUSCODE_GOOD;   // endpoint selection still running
        if (uri != reverseExpectedUri_) return UA_STATUSCODE_BADSERVERURIINVALID;
        reverseServerVerified_ = true;
        UA_Client_getConfig(client_)->noSession = false;
        // open62541 advances a connect only on network activity: the answer to
        // this session-less FindServers starts CreateSession (or re-activates
        // the CREATED session of a reconnect).
        UA_FindServersRequest request;
        UA_FindServersRequest_init(&request);
        request.requestHeader.timeoutHint = requestTimeoutMs_;
        return __UA_Client_AsyncService(client_, &request, &UA_TYPES[UA_TYPES_FINDSERVERSREQUEST], nullptr,
                                        &UA_TYPES[UA_TYPES_FINDSERVERSRESPONSE], nullptr, nullptr);
    }
#endif

    bool isConnected() const {
        return connected_;
    }

    /// Re-arm auto-reconnect after ReconnectStopped and skip the current backoff.
    void retryReconnect() {
        auto_reconnect_enabled_ = true;
        reconnect_backoff_ms_ = 1000;
        retryNow_ = true;
        if (!connected_.load()) reconnect_pending_ = true;
        { std::lock_guard sync(loopMutex_); }
        loopCv_.notify_all();
    }

    void armReconnect() {
        auto_reconnect_enabled_ = true;
        reconnect_pending_ = false;
        reconnect_backoff_ms_ = 1000;
        reconnect_attempt_ = 0;
        retryNow_ = false;
        force_reconnect_ = false;
    }

    // Safe conversion from UA_String to std::string, guarding against null data
#ifdef USE_OPEN62541
    static std::string safeUAString(const UA_String& str) {
        return uaString(str);
    }
#endif

    // Browse

    Result<BrowseResult> browse(const BrowseDescription& desc) {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<BrowseResult>();

#ifdef USE_OPEN62541
        UA_BrowseDescription item;
        UA_BrowseDescription_init(&item);
        item.nodeId = nodeToUA(desc.nodeId);
        item.browseDirection = static_cast<UA_BrowseDirection>(desc.browseDirection);
        // Honor the requested reference-type filter (e.g. HasTypeDefinition i=40,
        // HasSubtype i=45). The "browse everything" callers pass References (i=31).
        item.referenceTypeId = nodeToUA(desc.referenceTypeId);
        item.includeSubtypes = desc.includeSubtypes;
        item.nodeClassMask = static_cast<uint32_t>(desc.nodeClassMask);
        item.resultMask = desc.resultMask;

        UA_BrowseRequest request;
        UA_BrowseRequest_init(&request);
        request.requestedMaxReferencesPerNode = desc.requestedMaxReferencesPerNode;
        request.nodesToBrowse = &item;                 // borrowed, request not cleared
        request.nodesToBrowseSize = 1;
        UA_BrowseResponse response = UA_Client_Service_browse(client_, request);
        UA_BrowseDescription_clear(&item);
        auto result = browseResultFrom(response.responseHeader.serviceResult,
                                       response.resultsSize, response.results, "Browse");
        track(response.responseHeader.serviceResult);
        UA_BrowseResponse_clear(&response);
        return result;
#else
        BrowseResult result;
        result.status = StatusCode{StatusCode::Good};
        // Simulation mode - return mock data for standard OPC UA nodes
        if (desc.nodeId.namespaceIndex == 0 && desc.nodeId.type == NodeIdType::Numeric) {
            uint32_t numericId = std::get<uint32_t>(desc.nodeId.identifier);

            if (numericId == 84) { // Objects folder
                result.references = {
                    createMockReference(85, "Server", NodeClass::Object),
                    createMockReference(2253, "DeviceSet", NodeClass::Object),
                    createMockReference(61, "FolderType", NodeClass::ObjectType)
                };
            } else if (numericId == 85) { // Server object
                result.references = {
                    createMockReference(2254, "ServerArray", NodeClass::Variable),
                    createMockReference(2255, "NamespaceArray", NodeClass::Variable),
                    createMockReference(2256, "ServerStatus", NodeClass::Variable),
                    createMockReference(2257, "ServiceLevel", NodeClass::Variable),
                    createMockReference(2994, "ServerCapabilities", NodeClass::Object),
                    createMockReference(2268, "ServerDiagnostics", NodeClass::Object)
                };
            } else if (numericId == 0) { // Root folder
                result.references = {
                    createMockReference(84, "Objects", NodeClass::Object),
                    createMockReference(85, "Types", NodeClass::Object),
                    createMockReference(86, "Views", NodeClass::Object)
                };
            }
        }
        return Result<BrowseResult>(std::move(result));
#endif
    }

#ifdef USE_OPEN62541
    /// Service result, then the per-operation result: a Bad operation status
    /// (BadNodeIdUnknown, BadNoContinuationPoints, BadContinuationPointInvalid …)
    /// is an error, not an empty folder.
    static Result<BrowseResult> browseResultFrom(UA_StatusCode serviceResult, size_t resultsSize,
                                                 const UA_BrowseResult* results, const char* what) {
        if (UA_StatusCode_isBad(serviceResult)) {
            return Result<BrowseResult>(StatusCode{serviceResult}, std::string(what) + " failed");
        }
        if (resultsSize == 0 || !results) {
            return Result<BrowseResult>(StatusCode{StatusCode::BadUnexpectedError},
                                        std::string(what));
        }
        const UA_BrowseResult& r = results[0];
        if (UA_StatusCode_isBad(r.statusCode)) {
            return Result<BrowseResult>(StatusCode{r.statusCode}, std::string(what) + " failed");
        }
        BrowseResult result;
        result.status = StatusCode{r.statusCode};
        result.references.reserve(r.referencesSize);
        for (size_t i = 0; i < r.referencesSize; ++i) {
            result.references.push_back(mapBrowseReference(r.references[i]));
        }
        if (r.continuationPoint.length > 0 && r.continuationPoint.data) {
            result.continuationPoint.assign(r.continuationPoint.data,
                                            r.continuationPoint.data + r.continuationPoint.length);
        }
        return Result<BrowseResult>(std::move(result));
    }

    // Map one UA_ReferenceDescription to our ReferenceDescription (shared by
    // browse and browseNext).
    static ReferenceDescription mapBrowseReference(const UA_ReferenceDescription& ref) {
        ReferenceDescription refDesc;
        refDesc.referenceTypeId = convertFromUANodeId(ref.referenceTypeId);
        refDesc.isForward = ref.isForward;
        refDesc.nodeId.nodeId = convertFromUANodeId(ref.nodeId.nodeId);
        refDesc.nodeId.namespaceUri = safeUAString(ref.nodeId.namespaceUri);
        refDesc.nodeId.serverIndex = ref.nodeId.serverIndex;
        refDesc.typeDefinition.nodeId = convertFromUANodeId(ref.typeDefinition.nodeId);
        refDesc.browseName.namespaceIndex = ref.browseName.namespaceIndex;
        refDesc.browseName.name = safeUAString(ref.browseName.name);
        refDesc.displayName.text = safeUAString(ref.displayName.text);
        refDesc.nodeClass = static_cast<NodeClass>(ref.nodeClass);
        return refDesc;
    }
#endif

    Result<BrowseResult> browseNextImpl(const std::vector<uint8_t>& continuationPoint, bool release = false) {
        if (continuationPoint.empty()) {
            return Result<BrowseResult>(BrowseResult{});  // nothing more to fetch
        }
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<BrowseResult>();
#ifdef USE_OPEN62541
        UA_BrowseNextRequest req;
        UA_BrowseNextRequest_init(&req);
        req.releaseContinuationPoints = release;
        UA_ByteString cp;
        cp.length = continuationPoint.size();
        cp.data = const_cast<UA_Byte*>(continuationPoint.data());  // borrowed
        req.continuationPoints = &cp;                               // request not cleared
        req.continuationPointsSize = 1;
        UA_BrowseNextResponse resp = UA_Client_Service_browseNext(client_, req);
        auto result = browseResultFrom(resp.responseHeader.serviceResult, resp.resultsSize,
                                       resp.results, release ? "Releasing the continuation point" : "BrowseNext");
        track(resp.responseHeader.serviceResult);
        UA_BrowseNextResponse_clear(&resp);
        return result;
#else
        return Result<BrowseResult>(StatusCode{StatusCode::BadServiceUnsupported},
                                    "browseNext requires USE_OPEN62541");
#endif
    }

    /// Free a continuation point on the server (BrowseNext with
    /// releaseContinuationPoints). Servers only have a handful per session.
    void releaseContinuationPoint(const std::vector<uint8_t>& continuationPoint) {
        (void)browseNextImpl(continuationPoint, /*release*/true);
    }

    /// Browse and follow BrowseNext (bounded); the last continuation point is
    /// always released when the walk stops early. `maxReferences` 0 = no limit
    /// besides the page guard. Errors (also mid-walk) are returned, not
    /// swallowed into a shorter list.
    Result<BrowseResult> browseAll(const BrowseDescription& desc, size_t maxReferences) {
        auto first = browse(desc);
        if (!first) return first;
        BrowseResult all = std::move(first).value();
        std::vector<uint8_t> cp = std::move(all.continuationPoint);
        all.continuationPoint.clear();
        for (int page = 0; !cp.empty(); ++page) {
            if (page >= kMaxBrowsePages || (maxReferences > 0 && all.references.size() >= maxReferences)) {
                releaseContinuationPoint(cp);
                all.truncated = true;
                break;
            }
            auto next = browseNextImpl(cp);
            if (!next) {
                // An invalid point is gone already; a lost session took it along.
                const uint32_t code = next.status().code;
                if (code != StatusCode::BadContinuationPointInvalid &&
                    code != StatusCode::BadServerNotConnected) {
                    releaseContinuationPoint(cp);
                }
                return Result<BrowseResult>(next.status(), next.errorMessage());
            }
            BrowseResult page_ = std::move(next).value();
            all.references.insert(all.references.end(),
                                  std::make_move_iterator(page_.references.begin()),
                                  std::make_move_iterator(page_.references.end()));
            cp = std::move(page_.continuationPoint);
        }
        if (maxReferences > 0 && all.references.size() > maxReferences) {
            all.references.resize(maxReferences);
            all.truncated = true;
        }
        return Result<BrowseResult>(std::move(all));
    }

#ifdef USE_OPEN62541
    /// Per-node result of a multi-node Browse/BrowseNext; a Bad status is kept
    /// in the slot instead of failing the call.
    static BrowseResult browseSlotFrom(const UA_BrowseResult& r) {
        BrowseResult result;
        result.status = StatusCode{r.statusCode};
        if (UA_StatusCode_isBad(r.statusCode)) return result;
        result.references.reserve(r.referencesSize);
        for (size_t i = 0; i < r.referencesSize; ++i) {
            result.references.push_back(mapBrowseReference(r.references[i]));
        }
        if (r.continuationPoint.length > 0 && r.continuationPoint.data) {
            result.continuationPoint.assign(r.continuationPoint.data,
                                            r.continuationPoint.data + r.continuationPoint.length);
        }
        return result;
    }

    /// One Browse request for `descriptions`; results 1:1, or the service error.
    Result<std::vector<BrowseResult>> browseRequest(std::span<const BrowseDescription> descriptions,
                                                    uint32_t maxReferencesPerNode) {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<std::vector<BrowseResult>>();
        std::vector<UA_BrowseDescription> items(descriptions.size());
        for (size_t i = 0; i < descriptions.size(); ++i) {
            const BrowseDescription& desc = descriptions[i];
            UA_BrowseDescription_init(&items[i]);
            items[i].nodeId = nodeToUA(desc.nodeId);
            items[i].browseDirection = static_cast<UA_BrowseDirection>(desc.browseDirection);
            items[i].referenceTypeId = nodeToUA(desc.referenceTypeId);
            items[i].includeSubtypes = desc.includeSubtypes;
            items[i].nodeClassMask = static_cast<uint32_t>(desc.nodeClassMask);
            items[i].resultMask = desc.resultMask;
        }
        UA_BrowseRequest request;
        UA_BrowseRequest_init(&request);
        request.requestedMaxReferencesPerNode = maxReferencesPerNode;
        request.nodesToBrowse = items.data();          // borrowed, request not cleared
        request.nodesToBrowseSize = items.size();
        UaOwned<UA_BrowseResponse, UA_TYPES_BROWSERESPONSE> response(UA_Client_Service_browse(client_, request));
        for (auto& item : items) UA_BrowseDescription_clear(&item);
        return browseSlots(response->responseHeader.serviceResult, response->resultsSize, response->results,
                           descriptions.size(), "Browse");
    }

    /// One BrowseNext for several continuation points; results 1:1, or the
    /// service error. `release` frees the points without reading on.
    Result<std::vector<BrowseResult>> browseNextRequest(const std::vector<std::vector<uint8_t>>& points,
                                                        bool release) {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<std::vector<BrowseResult>>();
        std::vector<UA_ByteString> borrowed(points.size());
        for (size_t i = 0; i < points.size(); ++i) {
            borrowed[i].length = points[i].size();
            borrowed[i].data = const_cast<UA_Byte*>(points[i].data());
        }
        UA_BrowseNextRequest request;
        UA_BrowseNextRequest_init(&request);
        request.releaseContinuationPoints = release;
        request.continuationPoints = borrowed.data();  // borrowed, request not cleared
        request.continuationPointsSize = borrowed.size();
        UaOwned<UA_BrowseNextResponse, UA_TYPES_BROWSENEXTRESPONSE> response(
            UA_Client_Service_browseNext(client_, request));
        return browseSlots(response->responseHeader.serviceResult, response->resultsSize, response->results,
                           points.size(), release ? "Releasing continuation points" : "BrowseNext");
    }

    Result<std::vector<BrowseResult>> browseSlots(UA_StatusCode serviceResult, size_t resultsSize,
                                                  const UA_BrowseResult* results, size_t expected,
                                                  const char* what) {
        track(serviceResult);
        if (UA_StatusCode_isBad(serviceResult)) {
            return Result<std::vector<BrowseResult>>(StatusCode{serviceResult}, std::string(what) + " failed");
        }
        if (resultsSize != expected || (expected > 0 && !results)) {
            return Result<std::vector<BrowseResult>>(StatusCode{StatusCode::BadUnexpectedError},
                                                     std::string(what) + " returned the wrong number of results");
        }
        std::vector<BrowseResult> slots;
        slots.reserve(resultsSize);
        for (size_t i = 0; i < resultsSize; ++i) slots.push_back(browseSlotFrom(results[i]));
        return Result<std::vector<BrowseResult>>(std::move(slots));
    }

    static bool isSessionLoss(uint32_t code) noexcept {
        return code == StatusCode::BadServerNotConnected || code == UA_STATUSCODE_BADCONNECTIONCLOSED
            || code == UA_STATUSCODE_BADSESSIONIDINVALID || code == UA_STATUSCODE_BADSECURECHANNELCLOSED;
    }

    /// Follows the continuation points of `slots` with batched BrowseNext.
    /// Points of nodes at their limit (or past the page guard) are released
    /// in one request. Fails only when the session is gone.
    Result<void> drainContinuationPoints(std::span<BrowseResult> slots, uint32_t maxTotalPerNode) {
        for (int page = 0;; ++page) {
            std::vector<size_t> next, stop;
            for (size_t i = 0; i < slots.size(); ++i) {
                if (slots[i].continuationPoint.empty()) continue;
                const bool full = maxTotalPerNode > 0 && slots[i].references.size() >= maxTotalPerNode;
                (full || page >= kMaxBrowsePages ? stop : next).push_back(i);
            }
            if (!stop.empty()) {
                std::vector<std::vector<uint8_t>> points;
                for (size_t i : stop) {
                    points.push_back(std::move(slots[i].continuationPoint));
                    slots[i].continuationPoint.clear();
                    slots[i].truncated = true;
                }
                // Best effort: a point the server already dropped is gone anyway.
                (void)browseNextRequest(points, /*release*/true);
            }
            if (next.empty()) return Result<void>();
            std::vector<std::vector<uint8_t>> points;
            points.reserve(next.size());
            for (size_t i : next) points.push_back(slots[i].continuationPoint);
            auto pageResult = browseNextRequest(points, /*release*/false);
            if (!pageResult) {
                const StatusCode status = pageResult.status();
                if (isSessionLoss(status.code)) return Result<void>(status, pageResult.errorMessage());
                // The request failed as a whole: those nodes fail, their
                // points are freed (best effort).
                (void)browseNextRequest(points, /*release*/true);
                for (size_t i : next) {
                    slots[i].status = status;
                    slots[i].references.clear();
                    slots[i].continuationPoint.clear();
                }
                return Result<void>();
            }
            auto pages = std::move(pageResult).value();
            for (size_t k = 0; k < next.size(); ++k) {
                BrowseResult& slot = slots[next[k]];
                BrowseResult& more = pages[k];
                if (more.status.isBad()) {
                    // BadContinuationPointInvalid and the like: the point is gone.
                    slot.status = more.status;
                    slot.references.clear();
                    slot.continuationPoint.clear();
                    continue;
                }
                slot.references.insert(slot.references.end(),
                                       std::make_move_iterator(more.references.begin()),
                                       std::make_move_iterator(more.references.end()));
                slot.continuationPoint = std::move(more.continuationPoint);
            }
        }
    }
#endif

    Result<std::vector<BrowseResult>> browseMultiple(const std::vector<BrowseDescription>& descriptions,
                                                     uint32_t maxReferencesPerNode, uint32_t maxTotalPerNode,
                                                     uint32_t maxNodesPerBrowse) {
        std::vector<BrowseResult> results;
        results.reserve(descriptions.size());
#ifdef USE_OPEN62541
        const size_t chunk = maxNodesPerBrowse > 0 ? maxNodesPerBrowse : 100;
        const std::span<const BrowseDescription> all(descriptions);
        for (size_t start = 0; start < all.size(); start += chunk) {
            auto first = browseRequest(all.subspan(start, std::min(chunk, all.size() - start)), maxReferencesPerNode);
            if (!first) return Result<std::vector<BrowseResult>>(first.status(), first.errorMessage());
            auto slots = std::move(first).value();
            auto drained = drainContinuationPoints(slots, maxTotalPerNode);
            if (!drained) return Result<std::vector<BrowseResult>>(drained.status(), drained.errorMessage());
            for (auto& slot : slots) {
                if (maxTotalPerNode > 0 && slot.references.size() > maxTotalPerNode) {
                    slot.references.resize(maxTotalPerNode);
                    slot.truncated = true;
                }
                results.push_back(std::move(slot));
            }
        }
#else
        (void)maxReferencesPerNode; (void)maxNodesPerBrowse;
        for (const auto& desc : descriptions) {
            auto one = browseAll(desc, maxTotalPerNode);
            if (one) {
                results.push_back(std::move(one).value());
            } else {
                BrowseResult failed;
                failed.status = one.status();
                results.push_back(std::move(failed));
            }
        }
#endif
        return Result<std::vector<BrowseResult>>(std::move(results));
    }

    /// TranslateBrowsePathsToNodeIds, one request per chunk of `maxPerCall`
    /// paths; each element follows HierarchicalReferences (and subtypes) forward.
    Result<std::vector<BrowsePathResult>> translateBrowsePaths(const NodeId& start,
                                                               const std::vector<std::vector<QualifiedName>>& paths,
                                                               uint32_t maxPerCall) {
        std::vector<BrowsePathResult> results;
        results.reserve(paths.size());
#ifdef USE_OPEN62541
        const size_t chunk = maxPerCall > 0 ? maxPerCall : std::max<size_t>(paths.size(), 1);
        for (size_t first = 0; first < paths.size(); first += chunk) {
            const size_t count = std::min(chunk, paths.size() - first);
            ServiceLock lock(*this);
            if (!lock.ready()) return notConnected<std::vector<BrowsePathResult>>();
            // Everything below is owned here and cleared on scope exit.
            std::vector<UA_BrowsePath> browsePaths(count);
            struct Cleanup {
                std::vector<UA_BrowsePath>& paths;
                ~Cleanup() { for (auto& p : paths) UA_BrowsePath_clear(&p); }
            } cleanup{browsePaths};
            for (size_t k = 0; k < count; ++k) {
                const auto& names = paths[first + k];
                UA_BrowsePath& bp = browsePaths[k];
                UA_BrowsePath_init(&bp);
                bp.startingNode = nodeToUA(start);
                if (names.empty()) continue;
                bp.relativePath.elements = static_cast<UA_RelativePathElement*>(
                    UA_Array_new(names.size(), &UA_TYPES[UA_TYPES_RELATIVEPATHELEMENT]));
                if (!bp.relativePath.elements) {
                    return Result<std::vector<BrowsePathResult>>(StatusCode{StatusCode::BadOutOfMemory});
                }
                bp.relativePath.elementsSize = names.size();
                for (size_t e = 0; e < names.size(); ++e) {
                    UA_RelativePathElement& element = bp.relativePath.elements[e];
                    element.referenceTypeId = UA_NODEID_NUMERIC(0, UA_NS0ID_HIERARCHICALREFERENCES);
                    element.isInverse = false;
                    element.includeSubtypes = true;
                    element.targetName = UA_QUALIFIEDNAME_ALLOC(names[e].namespaceIndex, names[e].name.c_str());
                }
            }
            UA_TranslateBrowsePathsToNodeIdsRequest request;
            UA_TranslateBrowsePathsToNodeIdsRequest_init(&request);
            request.browsePaths = browsePaths.data();       // borrowed, request not cleared
            request.browsePathsSize = browsePaths.size();
            UaOwned<UA_TranslateBrowsePathsToNodeIdsResponse, UA_TYPES_TRANSLATEBROWSEPATHSTONODEIDSRESPONSE>
                response(UA_Client_Service_translateBrowsePathsToNodeIds(client_, request));
            const UA_StatusCode serviceResult = response->responseHeader.serviceResult;
            track(serviceResult);
            if (UA_StatusCode_isBad(serviceResult)) {
                return Result<std::vector<BrowsePathResult>>(StatusCode{serviceResult},
                                                             "TranslateBrowsePathsToNodeIds failed");
            }
            if (response->resultsSize != count || !response->results) {
                return Result<std::vector<BrowsePathResult>>(StatusCode{StatusCode::BadUnexpectedError},
                    "TranslateBrowsePathsToNodeIds returned the wrong number of results");
            }
            for (size_t k = 0; k < count; ++k) {
                const UA_BrowsePathResult& r = response->results[k];
                BrowsePathResult out;
                out.status = StatusCode{r.statusCode};
                if (!UA_StatusCode_isBad(r.statusCode)) {
                    for (size_t t = 0; t < r.targetsSize; ++t) {
                        const UA_BrowsePathTarget& target = r.targets[t];
                        // Only targets resolved to the end on this server.
                        if (target.targetId.serverIndex != 0 || target.remainingPathIndex != UA_UINT32_MAX) continue;
                        out.targets.push_back(convertFromUANodeId(target.targetId.nodeId));
                    }
                }
                results.push_back(std::move(out));
            }
        }
#else
        (void)start;
        for (size_t k = 0; k < paths.size(); ++k) {
            results.push_back(BrowsePathResult{StatusCode{StatusCode::BadServiceUnsupported}, {}});
        }
        (void)maxPerCall;
#endif
        return Result<std::vector<BrowsePathResult>>(std::move(results));
    }

    // Read

    // Any attribute via the Read service (e.g. DataTypeDefinition, BrowseName).
    Result<DataValue> readAttribute(const NodeId& nodeId, AttributeId attributeId,
                                    const std::string& indexRange = std::string()) {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<DataValue>();
        DataValue dv;
#ifdef USE_OPEN62541
        UA_ReadValueId rvid;
        UA_ReadValueId_init(&rvid);
        rvid.nodeId = nodeToUA(nodeId);
        rvid.attributeId = static_cast<UA_UInt32>(attributeId);
        // NumericRange ("0:65535", "1:2,0:3"): borrowed, never freed here.
        if (!indexRange.empty()) {
            rvid.indexRange = UA_String{indexRange.size(),
                                        reinterpret_cast<UA_Byte*>(const_cast<char*>(indexRange.data()))};
        }
        UA_ReadRequest req;
        UA_ReadRequest_init(&req);
        req.nodesToRead = &rvid;                        // borrowed, request not cleared
        req.nodesToReadSize = 1;
        req.timestampsToReturn = UA_TIMESTAMPSTORETURN_BOTH;
        UA_ReadResponse resp = UA_Client_Service_read(client_, req);
        track(resp.responseHeader.serviceResult);
        if (resp.responseHeader.serviceResult != UA_STATUSCODE_GOOD) {
            dv.status = StatusCode{resp.responseHeader.serviceResult};
        } else if (resp.resultsSize == 1) {
            // Uncertain values keep value and timestamps; the status says how
            // far to trust them.
            dv = convertFromUADataValue(&resp.results[0]);
        } else {
            dv.status = StatusCode{StatusCode::BadUnexpectedError};
        }
        UA_ReadResponse_clear(&resp);
        UA_NodeId_clear(&rvid.nodeId);
#else
        (void)nodeId; (void)attributeId; (void)indexRange;
        dv.status = StatusCode{StatusCode::BadServiceUnsupported};
#endif
        return Result<DataValue>(std::move(dv));
    }

    Result<DataValue> readValue(const NodeId& nodeId) {
#ifdef USE_OPEN62541
        // One read path: Read service with both timestamps, so the value keeps
        // its SourceTimestamp, the server's ServerTimestamp and an Uncertain status.
        return readAttribute(nodeId, AttributeId::Value);
#else
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<DataValue>();
        (void)nodeId;
        DataValue dv;
        dv.value = Variant(42.0);
        dv.status = StatusCode{StatusCode::Good};
        dv.serverTimestamp = std::chrono::system_clock::now();
        dv.sourceTimestamp = std::chrono::system_clock::now();
        return Result<DataValue>(std::move(dv));
#endif
    }

    // Write

    Result<void> writeValue(const NodeId& nodeId, const Variant& value) {
        // An empty Variant would null the value on permissive servers.
        if (value.isEmpty()) {
            return Result<void>(StatusCode{StatusCode::BadTypeMismatch}, "Empty value");
        }
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<void>();

#ifdef USE_OPEN62541
        UA_Variant uaValue;
        UA_Variant_init(&uaValue);
        convertToUAVariant(value, &uaValue);

        UA_NodeId uaNodeId = nodeToUA(nodeId);
        UA_StatusCode retval = UA_Client_writeValueAttribute(client_, uaNodeId, &uaValue);
        UA_Variant_clear(&uaValue);
        UA_NodeId_clear(&uaNodeId);
        track(retval);

        if (retval != UA_STATUSCODE_GOOD) {
            return Result<void>(StatusCode{retval});
        }
#else
        (void)nodeId; (void)value;
#endif

        return Result<void>();
    }

#ifdef USE_OPEN62541
    /// Write any attribute (one request for all values, results in input order).
    Result<std::vector<StatusCode>> writeAttributesImpl(const std::vector<WriteValue>& values) {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<std::vector<StatusCode>>();
        std::vector<StatusCode> out;
        if (values.empty()) return Result<std::vector<StatusCode>>(out);

        UA_WriteRequest req;
        UA_WriteRequest_init(&req);
        req.nodesToWrite = static_cast<UA_WriteValue*>(
            UA_Array_new(values.size(), &UA_TYPES[UA_TYPES_WRITEVALUE]));
        if (!req.nodesToWrite) return Result<std::vector<StatusCode>>(StatusCode{StatusCode::BadOutOfMemory});
        req.nodesToWriteSize = values.size();
        for (size_t i = 0; i < values.size(); ++i) {
            const WriteValue& wv = values[i];
            UA_WriteValue& dst = req.nodesToWrite[i];
            dst.nodeId = nodeToUA(wv.nodeId);              // ownership -> request
            dst.attributeId = static_cast<UA_UInt32>(wv.attributeId);
            if (!wv.indexRange.empty()) dst.indexRange = UA_STRING_ALLOC(wv.indexRange.c_str());
            dst.value.hasValue = true;
            convertToUAVariant(wv.value.value, &dst.value.value);
            if (wv.value.hasStatus()) {
                dst.value.hasStatus = true;
                dst.value.status = wv.value.status.code;
            }
            if (wv.value.hasSourceTimestamp()) {
                dst.value.hasSourceTimestamp = true;
                dst.value.sourceTimestamp = uaTicksFromDateTime(wv.value.sourceTimestamp);
            }
        }
        UA_WriteResponse resp = UA_Client_Service_write(client_, req);
        UA_StatusCode rc = resp.responseHeader.serviceResult;
        track(rc);
        if (rc == UA_STATUSCODE_GOOD) {
            out.reserve(values.size());
            for (size_t i = 0; i < values.size(); ++i) {
                out.push_back(StatusCode{i < resp.resultsSize ? resp.results[i]
                                                               : StatusCode::BadUnexpectedError});
            }
        }
        UA_WriteRequest_clear(&req);
        UA_WriteResponse_clear(&resp);
        if (rc != UA_STATUSCODE_GOOD) {
            return Result<std::vector<StatusCode>>(StatusCode{rc}, "Write failed");
        }
        return Result<std::vector<StatusCode>>(std::move(out));
    }
#endif

    Result<NodeInfo> readNodeInfo(const NodeId& nodeId) {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<NodeInfo>();

        NodeInfo info;
        info.nodeId = nodeId;

#ifdef USE_OPEN62541
        // Every attribute the attribute views display, in one Read request.
        // Attributes a node class doesn't have come back Bad and stay nullopt.
        enum Idx : size_t {
            kNodeClass, kBrowseName, kDisplayName, kDescription, kWriteMask, kUserWriteMask,
            kIsAbstract, kSymmetric, kInverseName, kContainsNoLoops, kEventNotifier,
            kValue, kDataType, kValueRank, kArrayDimensions, kAccessLevel, kUserAccessLevel,
            kMinimumSamplingInterval, kHistorizing, kExecutable, kUserExecutable, kCount
        };
        static constexpr UA_UInt32 attrs[kCount] = {
            UA_ATTRIBUTEID_NODECLASS, UA_ATTRIBUTEID_BROWSENAME, UA_ATTRIBUTEID_DISPLAYNAME,
            UA_ATTRIBUTEID_DESCRIPTION, UA_ATTRIBUTEID_WRITEMASK, UA_ATTRIBUTEID_USERWRITEMASK,
            UA_ATTRIBUTEID_ISABSTRACT, UA_ATTRIBUTEID_SYMMETRIC, UA_ATTRIBUTEID_INVERSENAME,
            UA_ATTRIBUTEID_CONTAINSNOLOOPS, UA_ATTRIBUTEID_EVENTNOTIFIER,
            UA_ATTRIBUTEID_VALUE, UA_ATTRIBUTEID_DATATYPE, UA_ATTRIBUTEID_VALUERANK,
            UA_ATTRIBUTEID_ARRAYDIMENSIONS, UA_ATTRIBUTEID_ACCESSLEVEL, UA_ATTRIBUTEID_USERACCESSLEVEL,
            UA_ATTRIBUTEID_MINIMUMSAMPLINGINTERVAL, UA_ATTRIBUTEID_HISTORIZING,
            UA_ATTRIBUTEID_EXECUTABLE, UA_ATTRIBUTEID_USEREXECUTABLE,
        };
        UA_ReadRequest req;
        UA_ReadRequest_init(&req);
        req.timestampsToReturn = UA_TIMESTAMPSTORETURN_BOTH;
        req.nodesToRead = static_cast<UA_ReadValueId*>(UA_Array_new(kCount, &UA_TYPES[UA_TYPES_READVALUEID]));
        if (!req.nodesToRead) return Result<NodeInfo>(StatusCode{StatusCode::BadOutOfMemory});
        req.nodesToReadSize = kCount;
        for (size_t i = 0; i < kCount; ++i) {
            req.nodesToRead[i].nodeId = nodeToUA(nodeId);
            req.nodesToRead[i].attributeId = attrs[i];
        }
        UA_ReadResponse resp = UA_Client_Service_read(client_, req);
        const UA_StatusCode rc = resp.responseHeader.serviceResult;
        track(rc);
        if (rc == UA_STATUSCODE_GOOD && resp.resultsSize == kCount) {
            auto scalar = [&](size_t i, const UA_DataType* type) -> const void* {
                const UA_DataValue& dv = resp.results[i];
                if (!dv.hasValue || (dv.hasStatus && UA_StatusCode_isBad(dv.status))) return nullptr;
                return UA_Variant_hasScalarType(&dv.value, type) ? dv.value.data : nullptr;
            };
            auto boolean = [&](size_t i) -> std::optional<bool> {
                if (auto p = scalar(i, &UA_TYPES[UA_TYPES_BOOLEAN])) return *static_cast<const UA_Boolean*>(p);
                return std::nullopt;
            };
            auto byte = [&](size_t i) -> std::optional<uint8_t> {
                if (auto p = scalar(i, &UA_TYPES[UA_TYPES_BYTE])) return *static_cast<const UA_Byte*>(p);
                return std::nullopt;
            };
            auto uint32 = [&](size_t i) -> std::optional<uint32_t> {
                if (auto p = scalar(i, &UA_TYPES[UA_TYPES_UINT32])) return *static_cast<const UA_UInt32*>(p);
                return std::nullopt;
            };
            // Enums travel as Int32 on the wire.
            // An unknown node answers every attribute Bad: report that
            // status instead of an empty node of class Unspecified.
            const UA_DataValue& classValue = resp.results[kNodeClass];
            if (classValue.hasStatus && UA_StatusCode_isBad(classValue.status)) {
                const UA_StatusCode nodeStatus = classValue.status;
                UA_ReadRequest_clear(&req);
                UA_ReadResponse_clear(&resp);
                return Result<NodeInfo>(StatusCode{nodeStatus});
            }
            const void* nodeClass = scalar(kNodeClass, &UA_TYPES[UA_TYPES_INT32]);
            if (!nodeClass) nodeClass = scalar(kNodeClass, &UA_TYPES[UA_TYPES_NODECLASS]);
            if (nodeClass) info.nodeClass = static_cast<NodeClass>(*static_cast<const UA_Int32*>(nodeClass));
            if (auto p = static_cast<const UA_QualifiedName*>(scalar(kBrowseName, &UA_TYPES[UA_TYPES_QUALIFIEDNAME]))) {
                info.browseName.namespaceIndex = p->namespaceIndex;
                info.browseName.name = safeUAString(p->name);
            }
            if (auto p = static_cast<const UA_LocalizedText*>(scalar(kDisplayName, &UA_TYPES[UA_TYPES_LOCALIZEDTEXT]))) {
                info.displayName = convertFromUALocalizedText(*p);
            }
            if (auto p = static_cast<const UA_LocalizedText*>(scalar(kDescription, &UA_TYPES[UA_TYPES_LOCALIZEDTEXT]))) {
                info.description = convertFromUALocalizedText(*p);
            }
            info.writeMask = uint32(kWriteMask);
            info.userWriteMask = uint32(kUserWriteMask);
            info.isAbstract = boolean(kIsAbstract);
            info.symmetric = boolean(kSymmetric);
            if (auto p = static_cast<const UA_LocalizedText*>(scalar(kInverseName, &UA_TYPES[UA_TYPES_LOCALIZEDTEXT]))) {
                info.inverseName = convertFromUALocalizedText(*p);
            }
            info.containsNoLoops = boolean(kContainsNoLoops);
            info.eventNotifier = byte(kEventNotifier);
            if (info.nodeClass == NodeClass::Variable || info.nodeClass == NodeClass::VariableType) {
                if (resp.results[kValue].hasValue || resp.results[kValue].hasStatus) {
                    info.value = convertFromUADataValue(&resp.results[kValue]);
                }
                if (auto p = static_cast<const UA_NodeId*>(scalar(kDataType, &UA_TYPES[UA_TYPES_NODEID]))) {
                    info.dataType = convertFromUANodeId(*p);
                }
                if (auto p = scalar(kValueRank, &UA_TYPES[UA_TYPES_INT32])) {
                    info.valueRank = *static_cast<const UA_Int32*>(p);
                }
                const UA_DataValue& dims = resp.results[kArrayDimensions];
                if (dims.hasValue && !UA_Variant_isScalar(&dims.value) &&
                    dims.value.type == &UA_TYPES[UA_TYPES_UINT32] && dims.value.arrayLength > 0) {
                    auto* d = static_cast<const UA_UInt32*>(dims.value.data);
                    info.arrayDimensions = std::vector<uint32_t>(d, d + dims.value.arrayLength);
                }
                info.accessLevel = byte(kAccessLevel);
                info.userAccessLevel = byte(kUserAccessLevel);
                // Duration is a Double on the wire; some stacks tag it as Duration.
                const void* msi = scalar(kMinimumSamplingInterval, &UA_TYPES[UA_TYPES_DOUBLE]);
                if (!msi) msi = scalar(kMinimumSamplingInterval, &UA_TYPES[UA_TYPES_DURATION]);
                if (msi) info.minimumSamplingInterval = *static_cast<const UA_Double*>(msi);
                info.historizing = boolean(kHistorizing);
            }
            if (info.nodeClass == NodeClass::Method) {
                info.executable = boolean(kExecutable);
                info.userExecutable = boolean(kUserExecutable);
            }
        }
        UA_ReadRequest_clear(&req);
        UA_ReadResponse_clear(&resp);
        if (rc != UA_STATUSCODE_GOOD) {
            return Result<NodeInfo>(StatusCode{rc}, "Read failed");
        }
#else
        // Simulation mode
        info.nodeClass = NodeClass::Variable;
        info.browseName = QualifiedName{0, "SimulatedNode"};
        info.displayName = LocalizedText{"", "Simulated Node"};
        info.description = LocalizedText{"", "A simulated OPC UA node"};

        DataValue dv;
        dv.value = Variant(123.456);
        dv.status = StatusCode{StatusCode::Good};
        info.value = dv;
        info.dataType = NodeId(0, 11); // Double
        info.accessLevel = static_cast<uint8_t>(AccessLevel::CurrentRead | AccessLevel::CurrentWrite);
#endif

        return Result<NodeInfo>(std::move(info));
    }

    Result<MethodInfo> getMethodInfo(const NodeId& objectId, const NodeId& methodId) {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<MethodInfo>();

        MethodInfo info;
        info.objectId = objectId;
        info.methodId = methodId;

#ifdef USE_OPEN62541
        OwnedNodeId uaMethodId(nodeToUA(methodId));

        UA_LocalizedText displayName;
        UA_LocalizedText_init(&displayName);
        UA_StatusCode retval = UA_Client_readDisplayNameAttribute(client_, *uaMethodId, &displayName);
        if (retval == UA_STATUSCODE_GOOD) {
            info.displayName = safeUAString(displayName.text);
        } else {
            info.displayName = "Method";
        }
        UA_LocalizedText_clear(&displayName);

        UA_Boolean executable = false;
        if (UA_Client_readExecutableAttribute(client_, *uaMethodId, &executable) == UA_STATUSCODE_GOOD) {
            info.executable = executable;
        }
        UA_Boolean userExecutable = false;
        if (UA_Client_readUserExecutableAttribute(client_, *uaMethodId, &userExecutable) == UA_STATUSCODE_GOOD) {
            info.userExecutable = userExecutable;
        }

        auto readArgumentList = [&](const char* propertyName, std::vector<Argument>& out) {
            UA_RelativePathElement element;
            UA_RelativePathElement_init(&element);
            element.referenceTypeId = UA_NODEID_NUMERIC(0, UA_NS0ID_HASPROPERTY);
            element.isInverse = false;
            element.includeSubtypes = true;
            element.targetName = UA_QUALIFIEDNAME(0, const_cast<char*>(propertyName));

            // Stack request pointing at stack/borrowed data: never cleared.
            UA_BrowsePath browsePath;
            UA_BrowsePath_init(&browsePath);
            browsePath.startingNode = *uaMethodId;
            browsePath.relativePath.elementsSize = 1;
            browsePath.relativePath.elements = &element;

            UA_TranslateBrowsePathsToNodeIdsRequest request;
            UA_TranslateBrowsePathsToNodeIdsRequest_init(&request);
            request.browsePathsSize = 1;
            request.browsePaths = &browsePath;

            UaOwned<UA_TranslateBrowsePathsToNodeIdsResponse, UA_TYPES_TRANSLATEBROWSEPATHSTONODEIDSRESPONSE>
                response(UA_Client_Service_translateBrowsePathsToNodeIds(client_, request));

            if (response->resultsSize > 0 &&
                response->results[0].statusCode == UA_STATUSCODE_GOOD &&
                response->results[0].targetsSize > 0) {
                const UA_NodeId targetId = response->results[0].targets[0].targetId.nodeId;
                OwnedVariant value;
                if (UA_Client_readValueAttribute(client_, targetId, value.get()) == UA_STATUSCODE_GOOD &&
                    UA_Variant_hasArrayType(value.get(), &UA_TYPES[UA_TYPES_ARGUMENT])) {
                    auto* args = static_cast<UA_Argument*>(value->data);
                    for (size_t i = 0; i < value->arrayLength; ++i) {
                        Argument arg;
                        arg.name = safeUAString(args[i].name);
                        arg.dataType = convertFromUANodeId(args[i].dataType);
                        arg.valueRank = args[i].valueRank;
                        if (args[i].arrayDimensions && args[i].arrayDimensionsSize > 0) {
                            arg.arrayDimensions.assign(args[i].arrayDimensions,
                                                       args[i].arrayDimensions + args[i].arrayDimensionsSize);
                        }
                        arg.description = convertFromUALocalizedText(args[i].description);
                        out.push_back(std::move(arg));
                    }
                }
            }
        };

        readArgumentList("InputArguments", info.inputArguments);
        readArgumentList("OutputArguments", info.outputArguments);
#else
        info.displayName = "Method";
        info.executable = true;
        info.userExecutable = true;
#endif

        return Result<MethodInfo>(std::move(info));
    }

    // Call method implementation
    Result<CallMethodResult> callMethod(const NodeId& objectId, const NodeId& methodId,
                                         const std::vector<Variant>& inputs) {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<CallMethodResult>();

        CallMethodResult result;

#ifdef USE_OPEN62541
        // Call service directly (not UA_Client_call): keeps the per-argument
        // results and the outputs of Uncertain / Good-subcode calls.
        OwnedNodeId uaObjectId(nodeToUA(objectId));
        OwnedNodeId uaMethodId(nodeToUA(methodId));
        std::vector<UA_Variant> inputArgs(inputs.size());
        for (size_t i = 0; i < inputs.size(); ++i) {
            UA_Variant_init(&inputArgs[i]);
            convertToUAVariant(inputs[i], &inputArgs[i]);
        }
        struct ArgsGuard {
            std::vector<UA_Variant>& args;
            ~ArgsGuard() { for (auto& a : args) UA_Variant_clear(&a); }
        } argsGuard{inputArgs};

        // Request fields are borrowed (NodeIds/variants above): never cleared.
        UA_CallMethodRequest item;
        UA_CallMethodRequest_init(&item);
        item.objectId = *uaObjectId;
        item.methodId = *uaMethodId;
        item.inputArguments = inputArgs.data();
        item.inputArgumentsSize = inputArgs.size();
        UA_CallRequest request;
        UA_CallRequest_init(&request);
        request.methodsToCall = &item;
        request.methodsToCallSize = 1;

        UaOwned<UA_CallResponse, UA_TYPES_CALLRESPONSE> response(UA_Client_Service_call(client_, request));
        const UA_StatusCode serviceResult = response->responseHeader.serviceResult;
        track(serviceResult);
        if (serviceResult != UA_STATUSCODE_GOOD) {
            result.status = StatusCode{serviceResult};
        } else if (response->resultsSize != 1) {
            result.status = StatusCode{StatusCode::BadUnexpectedError};
        } else {
            const UA_CallMethodResult& r = response->results[0];
            result.status = StatusCode{r.statusCode};
            // Index = input argument position; servers may omit the list.
            for (size_t i = 0; i < r.inputArgumentResultsSize; ++i) {
                result.inputArgumentResults.push_back(StatusCode{r.inputArgumentResults[i]});
            }
            if (!UA_StatusCode_isBad(r.statusCode)) {
                for (size_t i = 0; i < r.outputArgumentsSize; ++i) {
                    result.outputArguments.push_back(convertFromUAVariant(r.outputArguments[i]));
                }
            }
        }
#else
        (void)objectId; (void)methodId; (void)inputs;
        result.status = StatusCode{StatusCode::Good};
        result.outputArguments.push_back(Variant(std::string("Method executed successfully")));
#endif

        return Result<CallMethodResult>(std::move(result));
    }

    // A&C: Acknowledge (i=9111) or Confirm (i=9113) a condition. The method is
    // invoked on the ConditionType method node with the condition instance as
    // the object; arguments are the EventId (ByteString) and a Comment
    // (LocalizedText), per OPC 10000-9.
    Result<CallMethodResult> acknowledgeCondition(const NodeId& conditionId,
                                                  const std::vector<uint8_t>& eventId,
                                                  const std::string& comment,
                                                  bool confirm) {
        std::vector<Variant> inputs;
        inputs.emplace_back(Variant::ByteString{eventId});
        inputs.emplace_back(LocalizedText{std::string(), comment});
        const NodeId methodId(0, confirm ? uint32_t(9113) : uint32_t(9111));
        return callMethod(conditionId, methodId, inputs);
    }

    // A&C: AddComment (i=9029) — EventId (ByteString) + Comment (LocalizedText).
    Result<CallMethodResult> addConditionComment(const NodeId& conditionId,
                                                 const std::vector<uint8_t>& eventId,
                                                 const std::string& comment) {
        std::vector<Variant> inputs;
        inputs.emplace_back(Variant::ByteString{eventId});
        inputs.emplace_back(LocalizedText{std::string(), comment});
        return callMethod(conditionId, NodeId(0, uint32_t(9029)), inputs);
    }

    // A&C: Enable (i=9027) / Disable (i=9028) — no arguments.
    Result<CallMethodResult> setConditionEnabled(const NodeId& conditionId, bool enable) {
        return callMethod(conditionId, NodeId(0, enable ? uint32_t(9027) : uint32_t(9028)), {});
    }

    // A&C: Shelving. action 1 = OneShotShelve (i=9211), 2 = TimedShelve
    // (i=9213, Duration arg), else Unshelve (i=9212).
    Result<CallMethodResult> shelveCondition(const NodeId& conditionId, int action, double duration) {
        std::vector<Variant> inputs;
        uint32_t methodNum;
        switch (action) {
            case 1: methodNum = 9211; break;
            case 2: methodNum = 9213; inputs.emplace_back(Variant(duration)); break;
            default: methodNum = 9212; break;
        }
        return callMethod(conditionId, NodeId(0, methodNum), inputs);
    }

#ifdef USE_OPEN62541
    // Deep copy into an encoded (ByteString/XML) ExtensionObject.
    static void toUAExtensionObject(const ExtensionObject& src, UA_ExtensionObject* dst) {
        UA_ExtensionObject_init(dst);
        dst->encoding = src.body.empty() ? UA_EXTENSIONOBJECT_ENCODED_NOBODY
                      : (src.isXml ? UA_EXTENSIONOBJECT_ENCODED_XML
                                   : UA_EXTENSIONOBJECT_ENCODED_BYTESTRING);
        dst->content.encoded.typeId = nodeToUA(src.typeId);
        if (!src.body.empty()) {
            UA_ByteString_allocBuffer(&dst->content.encoded.body, src.body.size());
            if (dst->content.encoded.body.data) {
                std::memcpy(dst->content.encoded.body.data, src.body.data(), src.body.size());
            }
        }
    }

    static UA_NodeId nodeToUA(const NodeId& n) {
        if (n.type == NodeIdType::Numeric)
            return UA_NODEID_NUMERIC(n.namespaceIndex, std::get<uint32_t>(n.identifier));
        if (n.type == NodeIdType::String)
            return UA_NODEID_STRING_ALLOC(n.namespaceIndex, std::get<std::string>(n.identifier).c_str());
        if (n.type == NodeIdType::Guid) {
            const auto& g = std::get<Guid>(n.identifier);
            UA_NodeId id; UA_NodeId_init(&id);
            id.namespaceIndex = n.namespaceIndex;
            id.identifierType = UA_NODEIDTYPE_GUID;
            id.identifier.guid.data1 = g.data1;
            id.identifier.guid.data2 = g.data2;
            id.identifier.guid.data3 = g.data3;
            std::memcpy(id.identifier.guid.data4, g.data4, 8);
            return id;  // value type — UA_NodeId_clear is a no-op
        }
        if (n.type == NodeIdType::ByteString) {
            const auto& b = std::get<std::vector<uint8_t>>(n.identifier);
            UA_NodeId id; UA_NodeId_init(&id);
            id.namespaceIndex = n.namespaceIndex;
            id.identifierType = UA_NODEIDTYPE_BYTESTRING;
            id.identifier.byteString.length = b.size();
            id.identifier.byteString.data =
                b.empty() ? nullptr : static_cast<UA_Byte*>(UA_malloc(b.size()));
            if (id.identifier.byteString.data)
                std::memcpy(id.identifier.byteString.data, b.data(), b.size());
            else
                id.identifier.byteString.length = 0;  // alloc failed → empty, not dangling
            return id;  // heap — caller clears via UA_NodeId_clear
        }
        return UA_NODEID_NULL;
    }

    // True batch Read — one UA_Read service request for all nodes (not a loop).
    Result<std::vector<DataValue>> readValuesImpl(const std::vector<NodeId>& nodeIds) {
        std::vector<std::pair<NodeId, AttributeId>> items;
        items.reserve(nodeIds.size());
        for (const auto& id : nodeIds) items.emplace_back(id, AttributeId::Value);
        return readAttributeBatchImpl(items);
    }

    /// Results are 1:1 with `items` (a failed item carries its Bad status).
    Result<std::vector<DataValue>> readAttributeBatchImpl(const std::vector<std::pair<NodeId, AttributeId>>& items) {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<std::vector<DataValue>>();
        std::vector<DataValue> out;
        if (items.empty()) return Result<std::vector<DataValue>>(out);

        UA_ReadRequest req;
        UA_ReadRequest_init(&req);
        req.timestampsToReturn = UA_TIMESTAMPSTORETURN_BOTH;
        req.nodesToRead = static_cast<UA_ReadValueId*>(
            UA_Array_new(items.size(), &UA_TYPES[UA_TYPES_READVALUEID]));
        if (!req.nodesToRead) return Result<std::vector<DataValue>>(StatusCode{StatusCode::BadOutOfMemory});
        req.nodesToReadSize = items.size();
        for (size_t i = 0; i < items.size(); ++i) {
            req.nodesToRead[i].attributeId = static_cast<UA_UInt32>(items[i].second);
            req.nodesToRead[i].nodeId = nodeToUA(items[i].first); // ownership -> request
        }
        UA_ReadResponse resp = UA_Client_Service_read(client_, req);
        UA_StatusCode rc = resp.responseHeader.serviceResult;
        track(rc);
        if (rc == UA_STATUSCODE_GOOD) {
            out.reserve(items.size());
            for (size_t i = 0; i < items.size(); ++i) {
                if (i < resp.resultsSize) {
                    out.push_back(convertFromUADataValue(&resp.results[i]));
                } else {
                    DataValue missing;
                    missing.status = StatusCode{StatusCode::BadUnexpectedError};
                    out.push_back(std::move(missing));
                }
            }
        }
        UA_ReadRequest_clear(&req);
        UA_ReadResponse_clear(&resp);
        if (rc != UA_STATUSCODE_GOOD) {
            return Result<std::vector<DataValue>>(StatusCode{rc}, "Read failed");
        }
        return Result<std::vector<DataValue>>(std::move(out));
    }

    // True batch Write — one UA_Write service request for all values.
    Result<std::vector<StatusCode>> writeValuesImpl(const std::vector<std::pair<NodeId, Variant>>& values) {
        std::vector<WriteValue> writes;
        writes.reserve(values.size());
        for (const auto& [nodeId, value] : values) {
            WriteValue wv;
            wv.nodeId = nodeId;
            wv.attributeId = AttributeId::Value;
            wv.value.value = value;
            writes.push_back(std::move(wv));
        }
        return writeAttributesImpl(writes);
    }
#endif

    // --- Remote NodeManagement (Gap 5) ---

    Result<NodeId> addObjectNodeRemote(const NodeId& parent, const NodeId& requested,
                                       uint16_t bnNs, const std::string& browseName,
                                       const std::string& displayName, const NodeId& typeDef) {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<NodeId>();
#ifdef USE_OPEN62541
        UA_NodeId uParent = nodeToUA(parent);
        UA_NodeId uReq = nodeToUA(requested);
        UA_NodeId uType = typeDef.isNull() ? UA_NODEID_NUMERIC(0, UA_NS0ID_BASEOBJECTTYPE) : nodeToUA(typeDef);
        UA_QualifiedName bn = UA_QUALIFIEDNAME_ALLOC(bnNs, browseName.c_str());
        UA_ObjectAttributes attr = UA_ObjectAttributes_default;
        attr.displayName = UA_LOCALIZEDTEXT_ALLOC("en-US", displayName.c_str());
        UA_NodeId outId; UA_NodeId_init(&outId);
        UA_StatusCode rc = UA_Client_addObjectNode(client_, uReq, uParent,
            UA_NODEID_NUMERIC(0, UA_NS0ID_ORGANIZES), bn, uType, attr, &outId);
        NodeId result = convertFromUANodeId(outId);
        UA_NodeId_clear(&uParent); UA_NodeId_clear(&uReq); UA_NodeId_clear(&uType);
        UA_NodeId_clear(&outId); UA_QualifiedName_clear(&bn); UA_ObjectAttributes_clear(&attr);
        if (rc != UA_STATUSCODE_GOOD) return Result<NodeId>(StatusCode{rc}, "addObjectNode failed");
        return Result<NodeId>(result);
#else
        (void)parent; (void)requested; (void)bnNs; (void)browseName; (void)displayName; (void)typeDef;
        return Result<NodeId>(StatusCode{StatusCode::BadNotSupported});
#endif
    }

    Result<NodeId> addVariableNodeRemote(const NodeId& parent, const NodeId& requested,
                                         uint16_t bnNs, const std::string& browseName,
                                         const std::string& displayName, const NodeId& dataType,
                                         const Variant& value) {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<NodeId>();
#ifdef USE_OPEN62541
        UA_NodeId uParent = nodeToUA(parent);
        UA_NodeId uReq = nodeToUA(requested);
        UA_QualifiedName bn = UA_QUALIFIEDNAME_ALLOC(bnNs, browseName.c_str());
        UA_VariableAttributes attr = UA_VariableAttributes_default;
        attr.displayName = UA_LOCALIZEDTEXT_ALLOC("en-US", displayName.c_str());
        attr.accessLevel = UA_ACCESSLEVELMASK_READ | UA_ACCESSLEVELMASK_WRITE;
        if (!dataType.isNull()) attr.dataType = nodeToUA(dataType);
        convertToUAVariant(value, &attr.value);
        UA_NodeId outId; UA_NodeId_init(&outId);
        UA_StatusCode rc = UA_Client_addVariableNode(client_, uReq, uParent,
            UA_NODEID_NUMERIC(0, UA_NS0ID_HASCOMPONENT), bn,
            UA_NODEID_NUMERIC(0, UA_NS0ID_BASEDATAVARIABLETYPE), attr, &outId);
        NodeId result = convertFromUANodeId(outId);
        UA_NodeId_clear(&uParent); UA_NodeId_clear(&uReq); UA_NodeId_clear(&outId);
        UA_QualifiedName_clear(&bn); UA_VariableAttributes_clear(&attr);
        if (rc != UA_STATUSCODE_GOOD) return Result<NodeId>(StatusCode{rc}, "addVariableNode failed");
        return Result<NodeId>(result);
#else
        (void)parent; (void)requested; (void)bnNs; (void)browseName; (void)displayName; (void)dataType; (void)value;
        return Result<NodeId>(StatusCode{StatusCode::BadNotSupported});
#endif
    }

    Result<void> deleteNodeRemote(const NodeId& nodeId, bool deleteTargetReferences) {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<void>();
#ifdef USE_OPEN62541
        UA_NodeId uNode = nodeToUA(nodeId);
        UA_StatusCode rc = UA_Client_deleteNode(client_, uNode, deleteTargetReferences);
        UA_NodeId_clear(&uNode);
        if (rc != UA_STATUSCODE_GOOD) return Result<void>(StatusCode{rc}, "deleteNode failed");
        return Result<void>();
#else
        (void)nodeId; (void)deleteTargetReferences;
        return Result<void>(StatusCode{StatusCode::BadNotSupported});
#endif
    }

    Result<void> addReferenceRemote(const NodeId& source, const NodeId& refType,
                                    const NodeId& target, bool isForward) {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<void>();
#ifdef USE_OPEN62541
        UA_NodeId uSrc = nodeToUA(source);
        UA_NodeId uRef = nodeToUA(refType);
        UA_ExpandedNodeId uTgt; UA_ExpandedNodeId_init(&uTgt);
        uTgt.nodeId = nodeToUA(target);
        UA_StatusCode rc = UA_Client_addReference(client_, uSrc, uRef, isForward,
            UA_STRING_NULL, uTgt, UA_NODECLASS_UNSPECIFIED);
        UA_NodeId_clear(&uSrc); UA_NodeId_clear(&uRef); UA_NodeId_clear(&uTgt.nodeId);
        if (rc != UA_STATUSCODE_GOOD) return Result<void>(StatusCode{rc}, "addReference failed");
        return Result<void>();
#else
        (void)source; (void)refType; (void)target; (void)isForward;
        return Result<void>(StatusCode{StatusCode::BadNotSupported});
#endif
    }

    // --- Query Service (experimental; many servers return BadServiceUnsupported) ---
    Result<std::vector<NodeId>> queryInstancesOfType(const NodeId& typeId, bool includeSubtypes,
                                                     uint32_t maxResults) {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<std::vector<NodeId>>();
#if defined(USE_OPEN62541) && defined(UA_ENABLE_QUERY)
        UA_QueryFirstRequest req;
        UA_QueryFirstRequest_init(&req);

        UA_NodeTypeDescription nodeType;
        UA_NodeTypeDescription_init(&nodeType);
        UA_NodeId tid = nodeToUA(typeId);
        nodeType.typeDefinitionNode.nodeId = tid;           // shallow; tid cleared below
        nodeType.includeSubTypes = includeSubtypes;

        UA_QueryDataDescription dd;
        UA_QueryDataDescription_init(&dd);
        dd.attributeId = UA_ATTRIBUTEID_NODEID;             // return each instance's NodeId
        nodeType.dataToReturnSize = 1;
        nodeType.dataToReturn = &dd;

        req.nodeTypesSize = 1;
        req.nodeTypes = &nodeType;
        req.maxDataSetsToReturn = maxResults;

        UA_QueryFirstResponse resp = UA_Client_Service_queryFirst(client_, req);   // req not owned
        UA_NodeId_clear(&tid);   // the only heap we allocated into the (stack) request

        UA_StatusCode rc = resp.responseHeader.serviceResult;
        std::vector<NodeId> out;
        if (rc == UA_STATUSCODE_GOOD) {
            out.reserve(resp.queryDataSetsSize);
            for (size_t i = 0; i < resp.queryDataSetsSize; ++i) {
                out.push_back(convertFromUANodeId(resp.queryDataSets[i].nodeId.nodeId));
            }
        }
        UA_QueryFirstResponse_clear(&resp);
        if (rc != UA_STATUSCODE_GOOD) return Result<std::vector<NodeId>>(StatusCode{rc}, "Query failed");
        return Result<std::vector<NodeId>>(std::move(out));
#else
        (void)typeId; (void)includeSubtypes; (void)maxResults;
        return Result<std::vector<NodeId>>(StatusCode{StatusCode::BadServiceUnsupported},
            "Query requires open62541 built with UA_ENABLE_QUERY.");
#endif
    }

    // Subscriptions

    Result<SubscriptionInfo> createSubscription(const SubscriptionParameters& params) {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<SubscriptionInfo>();

        SubscriptionInfo info;
        info.requested = params;
#ifdef USE_OPEN62541
        UA_CreateSubscriptionRequest request = UA_CreateSubscriptionRequest_default();
        request.requestedPublishingInterval = params.publishingInterval;
        request.requestedLifetimeCount = params.lifetimeCount;
        request.requestedMaxKeepAliveCount = params.maxKeepAliveCount;
        request.maxNotificationsPerPublish = params.maxNotificationsPerPublish;
        request.publishingEnabled = params.publishingEnabled;
        request.priority = params.priority;

        // Status-change and delete callbacks make server-side drops visible
        // (BadTimeout, BadNoSubscription …) instead of silently frozen values.
        UA_CreateSubscriptionResponse response = UA_Client_Subscriptions_create(
            client_, request, this,
            &ClientImpl::subscriptionStatusChangeTrampoline,
            &ClientImpl::subscriptionDeleteTrampoline);
        const UA_StatusCode rc = response.responseHeader.serviceResult;
        track(rc);
        info.subscriptionId = response.subscriptionId;
        info.revisedPublishingInterval = response.revisedPublishingInterval;
        info.revisedLifetimeCount = response.revisedLifetimeCount;
        info.revisedMaxKeepAliveCount = response.revisedMaxKeepAliveCount;
        UA_CreateSubscriptionResponse_clear(&response);
        if (rc != UA_STATUSCODE_GOOD) {
            return Result<SubscriptionInfo>(StatusCode{rc}, "CreateSubscription failed");
        }
#else
        info.subscriptionId = nextSubscriptionId_++;
        info.revisedPublishingInterval = params.publishingInterval;
        info.revisedLifetimeCount = params.lifetimeCount;
        info.revisedMaxKeepAliveCount = params.maxKeepAliveCount;
#endif

        subscriptions_[info.subscriptionId] = info;
        return Result<SubscriptionInfo>(info);
    }

    Result<void> deleteSubscription(uint32_t subscriptionId) {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<void>();

        if (!subscriptions_.contains(subscriptionId)) {
            return Result<void>(StatusCode{StatusCode::BadSubscriptionIdInvalid});
        }

#ifdef USE_OPEN62541
        ++suppressSubscriptionDeletes_;
        const UA_StatusCode retval = UA_Client_Subscriptions_deleteSingle(client_, subscriptionId);
        --suppressSubscriptionDeletes_;
        track(retval);
        // BadSubscriptionIdInvalid: the server dropped it already (open62541
        // removed its local state too) — the user's intent is fulfilled, and
        // the entry must not stay as an undeletable zombie.
        if (retval != UA_STATUSCODE_GOOD && retval != UA_STATUSCODE_BADSUBSCRIPTIONIDINVALID) {
            return Result<void>(StatusCode{retval});
        }
        dropPendingFor(subscriptionId);
#endif

        subscriptions_.erase(subscriptionId);
        return Result<void>();
    }

    Result<SubscriptionInfo> modifySubscription(uint32_t subscriptionId, const SubscriptionParameters& params) {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<SubscriptionInfo>();
        auto it = subscriptions_.find(subscriptionId);
        if (it == subscriptions_.end()) {
            return Result<SubscriptionInfo>(StatusCode{StatusCode::BadSubscriptionIdInvalid});
        }
#ifdef USE_OPEN62541
        UA_ModifySubscriptionRequest request;
        UA_ModifySubscriptionRequest_init(&request);
        request.subscriptionId = subscriptionId;
        request.requestedPublishingInterval = params.publishingInterval;
        request.requestedLifetimeCount = params.lifetimeCount;
        request.requestedMaxKeepAliveCount = params.maxKeepAliveCount;
        request.maxNotificationsPerPublish = params.maxNotificationsPerPublish;
        request.priority = params.priority;
        UA_ModifySubscriptionResponse response = UA_Client_Subscriptions_modify(client_, request);
        const UA_StatusCode rc = response.responseHeader.serviceResult;
        track(rc);
        if (rc == UA_STATUSCODE_GOOD) {
            // Publishing mode is not part of ModifySubscription (setPublishingMode).
            const bool enabled = it->second.requested.publishingEnabled;
            it->second.requested = params;
            it->second.requested.publishingEnabled = enabled;
            it->second.revisedPublishingInterval = response.revisedPublishingInterval;
            it->second.revisedLifetimeCount = response.revisedLifetimeCount;
            it->second.revisedMaxKeepAliveCount = response.revisedMaxKeepAliveCount;
        }
        UA_ModifySubscriptionResponse_clear(&response);
        if (rc != UA_STATUSCODE_GOOD) return Result<SubscriptionInfo>(StatusCode{rc}, "ModifySubscription failed");
#else
        it->second.requested = params;
        it->second.revisedPublishingInterval = params.publishingInterval;
        it->second.revisedLifetimeCount = params.lifetimeCount;
        it->second.revisedMaxKeepAliveCount = params.maxKeepAliveCount;
#endif
        return Result<SubscriptionInfo>(it->second);
    }

    Result<SubscriptionInfo> getSubscriptionInfo(uint32_t subscriptionId) const {
        ServiceLock lock(*this, ServiceLock::Unconditional);
        auto it = subscriptions_.find(subscriptionId);
        if (it == subscriptions_.end()) {
            return Result<SubscriptionInfo>(StatusCode{StatusCode::BadSubscriptionIdInvalid});
        }
        return Result<SubscriptionInfo>(it->second);
    }

    std::vector<SubscriptionInfo> getSubscriptions() const {
        ServiceLock lock(*this, ServiceLock::Unconditional);
        std::vector<SubscriptionInfo> out;
        out.reserve(subscriptions_.size());
        for (const auto& [_, info] : subscriptions_) out.push_back(info);
        return out;
    }

    // Monitored items

    /// Data-change items in as few CreateMonitoredItems requests as possible
    /// (chunks of `maxPerCall`, 0 = 500). Results are 1:1 with `requests`; a
    /// rejected item carries its status instead of being dropped. The mutex is
    /// released between chunks so the event loop keeps running.
    Result<std::vector<MonitoredItemCreateResult>> createMonitoredItems(
        uint32_t subscriptionId, const std::vector<MonitoredItemCreateRequest>& requests, uint32_t maxPerCall) {
        std::vector<MonitoredItemCreateResult> results;
        results.reserve(requests.size());
        size_t chunk = maxPerCall > 0 ? maxPerCall : kDefaultMonitoredItemsPerCall;
        bool retriedSmaller = false;
        size_t offset = 0;
        while (offset < requests.size()) {
            const size_t count = std::min(chunk, requests.size() - offset);
            auto part = createMonitoredItemsChunk(subscriptionId, std::span(requests).subspan(offset, count));
            if (!part) {
                // A server with a lower operation limit than announced: halve once.
                if (part.status().code == StatusCode::BadTooManyOperations && !retriedSmaller && chunk > 1) {
                    chunk = std::max<size_t>(1, chunk / 2);
                    retriedSmaller = true;
                    continue;
                }
                if (results.empty()) return part;
                // Later chunk failed as a whole: report it per item, keep the rest.
                for (size_t i = 0; i < requests.size() - offset; ++i) {
                    MonitoredItemCreateResult failed;
                    failed.status = part.status();
                    results.push_back(std::move(failed));
                }
                break;
            }
            for (auto& r : part.value()) results.push_back(std::move(r));
            offset += count;
        }
        return Result<std::vector<MonitoredItemCreateResult>>(std::move(results));
    }

    Result<std::vector<MonitoredItemCreateResult>> createMonitoredItemsChunk(
        uint32_t subscriptionId, std::span<const MonitoredItemCreateRequest> requests) {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<std::vector<MonitoredItemCreateResult>>();
        if (!subscriptions_.contains(subscriptionId)) {
            // Checked here so open62541's early BadSubscriptionIdInvalid return
            // (which skips the delete callbacks) is never reached.
            return Result<std::vector<MonitoredItemCreateResult>>(StatusCode{StatusCode::BadSubscriptionIdInvalid});
        }
        std::vector<MonitoredItemCreateResult> results(requests.size());
        if (requests.empty()) return Result<std::vector<MonitoredItemCreateResult>>(std::move(results));

#ifdef USE_OPEN62541
        UA_CreateMonitoredItemsRequest request;
        UA_CreateMonitoredItemsRequest_init(&request);
        request.subscriptionId = subscriptionId;
        request.timestampsToReturn = UA_TIMESTAMPSTORETURN_BOTH;
        request.itemsToCreate = static_cast<UA_MonitoredItemCreateRequest*>(
            UA_Array_new(requests.size(), &UA_TYPES[UA_TYPES_MONITOREDITEMCREATEREQUEST]));
        if (!request.itemsToCreate) {
            return Result<std::vector<MonitoredItemCreateResult>>(StatusCode{StatusCode::BadOutOfMemory});
        }
        request.itemsToCreateSize = requests.size();

        std::vector<void*> contexts(requests.size());
        std::vector<UA_Client_DataChangeNotificationCallback> callbacks(requests.size(), &ClientImpl::dataChangeTrampoline);
        std::vector<UA_Client_DeleteMonitoredItemCallback> deleteCallbacks(requests.size(), &ClientImpl::itemDeleteTrampoline);
        for (size_t i = 0; i < requests.size(); ++i) {
            const auto& req = requests[i];
            UA_MonitoredItemCreateRequest& item = request.itemsToCreate[i];
            item.itemToMonitor.nodeId = nodeToUA(req.nodeId);             // owned by request
            item.itemToMonitor.attributeId = static_cast<uint32_t>(req.attributeId);
            item.monitoringMode = static_cast<UA_MonitoringMode>(req.monitoringMode);
            item.requestedParameters.samplingInterval = req.parameters.samplingInterval;
            item.requestedParameters.queueSize = req.parameters.queueSize;
            item.requestedParameters.discardOldest = req.parameters.discardOldest;
            if (req.parameters.dataChangeFilter.has_value()) {
                const auto& f = *req.parameters.dataChangeFilter;
                UA_DataChangeFilter* uaFilter = UA_DataChangeFilter_new();
                if (uaFilter) {
                    uaFilter->trigger = static_cast<UA_DataChangeTrigger>(f.trigger);
                    uaFilter->deadbandType = static_cast<UA_UInt32>(f.deadbandType);
                    uaFilter->deadbandValue = f.deadbandValue;
                    UA_ExtensionObject_setValue(&item.requestedParameters.filter, uaFilter,
                                                &UA_TYPES[UA_TYPES_DATACHANGEFILTER]);
                }
            }
            contexts[i] = newItemContext(req.parameters.clientHandle, req.nodeId, {});
        }

        UA_CreateMonitoredItemsResponse response = UA_Client_MonitoredItems_createDataChanges(
            client_, request, contexts.data(), callbacks.data(), deleteCallbacks.data());
        UA_CreateMonitoredItemsRequest_clear(&request);
        const UA_StatusCode serviceResult = response.responseHeader.serviceResult;
        track(serviceResult);
        for (size_t i = 0; i < requests.size(); ++i) {
            if (serviceResult != UA_STATUSCODE_GOOD || i >= response.resultsSize) {
                results[i].status = StatusCode{serviceResult != UA_STATUSCODE_GOOD ? serviceResult
                                                                                   : UA_STATUSCODE_BADUNEXPECTEDERROR};
            } else {
                const UA_MonitoredItemCreateResult& r = response.results[i];
                results[i].status = StatusCode{r.statusCode};
                results[i].monitoredItemId = r.monitoredItemId;
                results[i].revisedSamplingInterval = r.revisedSamplingInterval;
                results[i].revisedQueueSize = r.revisedQueueSize;
            }
            // open62541 already released the context of a rejected item via the
            // delete callback; erase() is then a no-op (no other context can be
            // created at that address while we hold mutex_).
            if (results[i].status.code != StatusCode::Good) {
                itemContexts_.erase(static_cast<ItemContext*>(contexts[i]));
            }
        }
        UA_CreateMonitoredItemsResponse_clear(&response);
        if (serviceResult != UA_STATUSCODE_GOOD) {
            return Result<std::vector<MonitoredItemCreateResult>>(StatusCode{serviceResult},
                                                                  "CreateMonitoredItems failed");
        }
#else
        for (size_t i = 0; i < requests.size(); ++i) {
            results[i].status = StatusCode{StatusCode::Good};
            results[i].monitoredItemId = nextMonitoredItemId_++;
            results[i].revisedSamplingInterval = requests[i].parameters.samplingInterval;
            results[i].revisedQueueSize = requests[i].parameters.queueSize;
        }
#endif
        return Result<std::vector<MonitoredItemCreateResult>>(std::move(results));
    }

    Result<MonitoredItemCreateResult> createMonitoredItem(uint32_t subscriptionId,
                                                           const MonitoredItemCreateRequest& request) {
        auto many = createMonitoredItemsChunk(subscriptionId, std::span(&request, 1));
        if (!many) return Result<MonitoredItemCreateResult>(many.status(), many.errorMessage());
        return Result<MonitoredItemCreateResult>(std::move(many.value().front()));
    }

    /// One DeleteMonitoredItems request per chunk; results 1:1 with the ids.
    /// Good and BadMonitoredItemIdInvalid both mean "gone".
    Result<std::vector<StatusCode>> deleteMonitoredItems(uint32_t subscriptionId,
                                                         const std::vector<uint32_t>& ids,
                                                         uint32_t maxPerCall) {
        std::vector<StatusCode> results;
        results.reserve(ids.size());
        const size_t chunk = maxPerCall > 0 ? maxPerCall : kDefaultMonitoredItemsPerCall;
        for (size_t offset = 0; offset < ids.size(); offset += chunk) {
            const size_t count = std::min(chunk, ids.size() - offset);
            ServiceLock lock(*this);
            if (!lock.ready()) {
                if (results.empty()) return notConnected<std::vector<StatusCode>>();
                results.resize(ids.size(), StatusCode{StatusCode::BadServerNotConnected});
                break;
            }
#ifdef USE_OPEN62541
            std::vector<UA_UInt32> part(ids.begin() + static_cast<std::ptrdiff_t>(offset),
                                        ids.begin() + static_cast<std::ptrdiff_t>(offset + count));
            UA_DeleteMonitoredItemsRequest request;
            UA_DeleteMonitoredItemsRequest_init(&request);
            request.subscriptionId = subscriptionId;
            request.monitoredItemIds = part.data();              // borrowed, request not cleared
            request.monitoredItemIdsSize = part.size();
            UA_DeleteMonitoredItemsResponse response = UA_Client_MonitoredItems_delete(client_, request);
            const UA_StatusCode serviceResult = response.responseHeader.serviceResult;
            track(serviceResult);
            for (size_t i = 0; i < count; ++i) {
                if (serviceResult != UA_STATUSCODE_GOOD) results.push_back(StatusCode{serviceResult});
                else if (i < response.resultsSize) results.push_back(StatusCode{response.results[i]});
                else results.push_back(StatusCode{StatusCode::BadUnexpectedError});
            }
            UA_DeleteMonitoredItemsResponse_clear(&response);
            if (serviceResult != UA_STATUSCODE_GOOD && offset == 0 && count == ids.size()) {
                return Result<std::vector<StatusCode>>(StatusCode{serviceResult}, "DeleteMonitoredItems failed");
            }
#else
            (void)subscriptionId;
            for (size_t i = 0; i < count; ++i) results.push_back(StatusCode{StatusCode::Good});
#endif
        }
        return Result<std::vector<StatusCode>>(std::move(results));
    }

#ifdef USE_OPEN62541
    ItemContext* newItemContext(uint32_t clientHandle, const NodeId& nodeId,
                                std::vector<std::string> fieldNames) {
        auto owned = std::make_unique<ItemContext>();
        owned->client = this;
        owned->clientHandle = clientHandle;
        owned->nodeId = nodeId;
        owned->fieldNames = std::move(fieldNames);
        ItemContext* raw = owned.get();
        itemContexts_.emplace(raw, std::move(owned));
        return raw;
    }

    /// Build the ContentFilter of an event monitor. N conditions become a
    /// chain of ANDs: element i (< N-1) = AND(condition i, element i+1), the
    /// last AND takes the last two conditions. All operands are owned by `cf`.
    static void buildWhereClause(const std::vector<ContentFilterElement>& conds, UA_ContentFilter& cf) {
        const size_t n = conds.size();
        if (n == 0) return;
        const size_t ands = n - 1;
        const size_t total = ands + n;
        cf.elements = static_cast<UA_ContentFilterElement*>(
            UA_Array_new(total, &UA_TYPES[UA_TYPES_CONTENTFILTERELEMENT]));
        if (!cf.elements) return;
        cf.elementsSize = total;
        auto elementOperand = [](UA_ExtensionObject& dst, size_t index) {
            UA_ElementOperand* eop = UA_ElementOperand_new();
            if (!eop) return;
            eop->index = static_cast<UA_UInt32>(index);
            UA_ExtensionObject_setValue(&dst, eop, &UA_TYPES[UA_TYPES_ELEMENTOPERAND]);
        };
        for (size_t i = 0; i < ands; ++i) {
            UA_ContentFilterElement& el = cf.elements[i];
            el.filterOperator = UA_FILTEROPERATOR_AND;
            el.filterOperands = static_cast<UA_ExtensionObject*>(
                UA_Array_new(2, &UA_TYPES[UA_TYPES_EXTENSIONOBJECT]));
            if (!el.filterOperands) continue;
            el.filterOperandsSize = 2;
            elementOperand(el.filterOperands[0], ands + i);
            elementOperand(el.filterOperands[1], i + 1 < ands ? i + 1 : ands + i + 1);
        }
        for (size_t ci = 0; ci < n; ++ci) {
            const auto& wc = conds[ci];
            UA_ContentFilterElement& el = cf.elements[ands + ci];
            el.filterOperator = static_cast<UA_FilterOperator>(wc.op);
            if (wc.fieldName.empty()) {
                // OfType: one LiteralOperand(NodeId).
                el.filterOperands = static_cast<UA_ExtensionObject*>(
                    UA_Array_new(1, &UA_TYPES[UA_TYPES_EXTENSIONOBJECT]));
                if (!el.filterOperands) continue;
                el.filterOperandsSize = 1;
                UA_LiteralOperand* lit = UA_LiteralOperand_new();
                if (!lit) continue;
                UA_NodeId opNodeId = nodeToUA(wc.operandNodeId);
                UA_Variant_setScalarCopy(&lit->value, &opNodeId, &UA_TYPES[UA_TYPES_NODEID]);
                UA_NodeId_clear(&opNodeId);
                UA_ExtensionObject_setValue(&el.filterOperands[0], lit, &UA_TYPES[UA_TYPES_LITERALOPERAND]);
            } else {
                // Comparison: SimpleAttributeOperand (field on BaseEventType) + LiteralOperand.
                el.filterOperands = static_cast<UA_ExtensionObject*>(
                    UA_Array_new(2, &UA_TYPES[UA_TYPES_EXTENSIONOBJECT]));
                if (!el.filterOperands) continue;
                el.filterOperandsSize = 2;
                UA_SimpleAttributeOperand* sao = UA_SimpleAttributeOperand_new();
                if (sao) {
                    sao->typeDefinitionId = UA_NODEID_NUMERIC(0, UA_NS0ID_BASEEVENTTYPE);
                    sao->attributeId = UA_ATTRIBUTEID_VALUE;
                    sao->browsePath = static_cast<UA_QualifiedName*>(
                        UA_Array_new(1, &UA_TYPES[UA_TYPES_QUALIFIEDNAME]));
                    if (sao->browsePath) {
                        sao->browsePathSize = 1;
                        sao->browsePath[0] = UA_QUALIFIEDNAME_ALLOC(0, wc.fieldName.c_str());
                    }
                    UA_ExtensionObject_setValue(&el.filterOperands[0], sao,
                                                &UA_TYPES[UA_TYPES_SIMPLEATTRIBUTEOPERAND]);
                }
                UA_LiteralOperand* lit = UA_LiteralOperand_new();
                if (lit) {
                    convertToUAVariant(wc.literalValue, &lit->value);
                    UA_ExtensionObject_setValue(&el.filterOperands[1], lit, &UA_TYPES[UA_TYPES_LITERALOPERAND]);
                }
            }
        }
    }

    /// Bad select/where clause results of an EventFilterResult, named by the
    /// field key (select) or the condition position (where).
    static std::vector<FilterIssue> filterIssuesFrom(const UA_ExtensionObject& filterResult,
                                                     const std::vector<std::string>& fieldNames,
                                                     size_t whereConditions) {
        std::vector<FilterIssue> issues;
        if ((filterResult.encoding != UA_EXTENSIONOBJECT_DECODED &&
             filterResult.encoding != UA_EXTENSIONOBJECT_DECODED_NODELETE) ||
            filterResult.content.decoded.type != &UA_TYPES[UA_TYPES_EVENTFILTERRESULT] ||
            !filterResult.content.decoded.data) {
            return issues;
        }
        const auto* r = static_cast<const UA_EventFilterResult*>(filterResult.content.decoded.data);
        for (size_t i = 0; i < r->selectClauseResultsSize; ++i) {
            if (!UA_StatusCode_isBad(r->selectClauseResults[i])) continue;
            issues.push_back(FilterIssue{i < fieldNames.size() ? fieldNames[i] : "Select #" + std::to_string(i + 1),
                                         StatusCode{r->selectClauseResults[i]}});
        }
        const size_t ands = whereConditions > 0 ? whereConditions - 1 : 0;
        for (size_t i = 0; i < r->whereClauseResult.elementResultsSize; ++i) {
            const UA_StatusCode sc = r->whereClauseResult.elementResults[i].statusCode;
            if (!UA_StatusCode_isBad(sc)) continue;
            const std::string name = i >= ands ? "Where #" + std::to_string(i - ands + 1) : "Where (AND)";
            issues.push_back(FilterIssue{name, StatusCode{sc}});
        }
        return issues;
    }
#endif

    Result<MonitoredItemCreateResult> createEventMonitor(uint32_t subscriptionId,
                                                         const NodeId& nodeId,
                                                         const EventFilter& filter,
                                                         const MonitoringParameters& params) {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<MonitoredItemCreateResult>();

        if (!subscriptions_.contains(subscriptionId)) {
            return Result<MonitoredItemCreateResult>(StatusCode{StatusCode::BadSubscriptionIdInvalid});
        }

        MonitoredItemCreateResult result;

#ifdef USE_OPEN62541
        // Explicit clauses keep their type, namespace and attribute; without
        // any the default set (incl. condition states) is selected.
        std::vector<SimpleAttributeOperand> clauses = filter.selectClauses;
        if (clauses.empty()) {
            for (const auto& key : defaultEventFieldKeys()) {
                clauses.push_back(eventFieldOperand(key));
            }
        }
        std::vector<std::string> fieldNames;
        fieldNames.reserve(clauses.size());
        for (const auto& clause : clauses) {
            fieldNames.push_back(eventFieldKey(clause));
        }

        UA_EventFilter* eventFilter = UA_EventFilter_new();
        if (!eventFilter) return Result<MonitoredItemCreateResult>(StatusCode{StatusCode::BadOutOfMemory});
        eventFilter->selectClauses = static_cast<UA_SimpleAttributeOperand*>(
            UA_Array_new(clauses.size(), &UA_TYPES[UA_TYPES_SIMPLEATTRIBUTEOPERAND]));
        if (eventFilter->selectClauses) eventFilter->selectClausesSize = clauses.size();
        for (size_t i = 0; i < eventFilter->selectClausesSize; ++i) {
            const auto& clause = clauses[i];
            UA_SimpleAttributeOperand& sao = eventFilter->selectClauses[i];
            sao.typeDefinitionId = clause.typeDefinitionId.isNull()
                ? UA_NODEID_NUMERIC(0, UA_NS0ID_BASEEVENTTYPE)
                : nodeToUA(clause.typeDefinitionId);
            sao.attributeId = static_cast<UA_UInt32>(clause.attributeId);
            if (!clause.browsePath.empty()) {
                sao.browsePath = static_cast<UA_QualifiedName*>(
                    UA_Array_new(clause.browsePath.size(), &UA_TYPES[UA_TYPES_QUALIFIEDNAME]));
                if (sao.browsePath) {
                    sao.browsePathSize = clause.browsePath.size();
                    for (size_t k = 0; k < clause.browsePath.size(); ++k) {
                        sao.browsePath[k] = UA_QUALIFIEDNAME_ALLOC(clause.browsePath[k].namespaceIndex,
                                                                   clause.browsePath[k].name.c_str());
                    }
                }
            }
        }
        buildWhereClause(filter.whereClause, eventFilter->whereClause);

        UA_MonitoredItemCreateRequest monRequest;
        UA_MonitoredItemCreateRequest_init(&monRequest);
        monRequest.itemToMonitor.nodeId = nodeToUA(nodeId);
        monRequest.itemToMonitor.attributeId = UA_ATTRIBUTEID_EVENTNOTIFIER;
        monRequest.monitoringMode = UA_MONITORINGMODE_REPORTING;
        monRequest.requestedParameters.samplingInterval = params.samplingInterval;
        monRequest.requestedParameters.queueSize = params.queueSize;
        monRequest.requestedParameters.discardOldest = params.discardOldest;
        // The request owns the filter from here on (freed by the clear below).
        UA_ExtensionObject_setValue(&monRequest.requestedParameters.filter, eventFilter,
                                    &UA_TYPES[UA_TYPES_EVENTFILTER]);

        ItemContext* context = newItemContext(params.clientHandle, nodeId, fieldNames);
        UaOwned<UA_MonitoredItemCreateResult, UA_TYPES_MONITOREDITEMCREATERESULT> uaResult(
            UA_Client_MonitoredItems_createEvent(client_, subscriptionId, UA_TIMESTAMPSTORETURN_BOTH,
                                                 monRequest, context, &ClientImpl::eventTrampoline,
                                                 &ClientImpl::itemDeleteTrampoline));
        UA_MonitoredItemCreateRequest_clear(&monRequest);
        track(uaResult->statusCode);

        result.status = StatusCode{uaResult->statusCode};
        result.monitoredItemId = uaResult->monitoredItemId;
        result.revisedSamplingInterval = uaResult->revisedSamplingInterval;
        result.revisedQueueSize = uaResult->revisedQueueSize;
        result.filterIssues = filterIssuesFrom(uaResult->filterResult, fieldNames, filter.whereClause.size());

        // Rejected: open62541 has already released the context through the
        // delete callback; erase() is a no-op then.
        if (result.status.code != StatusCode::Good) itemContexts_.erase(context);
#else
        (void)nodeId; (void)filter;
        result.status = StatusCode{StatusCode::Good};
        result.monitoredItemId = nextMonitoredItemId_++;
        result.revisedSamplingInterval = params.samplingInterval;
        result.revisedQueueSize = params.queueSize;
#endif

        return Result<MonitoredItemCreateResult>(std::move(result));
    }

    // Server information

    Result<ServerInfo> getServerInfo() {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<ServerInfo>();

        ServerInfo info;

#ifdef USE_OPEN62541
        // Everything here is best effort: a missing piece stays empty instead
        // of failing the whole call.
        auto attribute = [this](const char* key, const UA_DataType* type, auto&& use) {
            UA_Variant v; UA_Variant_init(&v);
            // Copy variant: the shallow one points into state a reconnect frees.
            if (UA_Client_getConnectionAttributeCopy(client_, UA_QUALIFIEDNAME(0, const_cast<char*>(key)), &v) ==
                    UA_STATUSCODE_GOOD &&
                UA_Variant_hasScalarType(&v, type)) {
                use(v.data);
            }
            UA_Variant_clear(&v);
        };
        attribute("serverDescription", &UA_TYPES[UA_TYPES_APPLICATIONDESCRIPTION], [&](void* data) {
            info.application = applicationFromUA(*static_cast<UA_ApplicationDescription*>(data));
        });
        attribute("securityPolicyUri", &UA_TYPES[UA_TYPES_STRING], [&](void* data) {
            info.activeSecurityPolicyUri = uaString(*static_cast<UA_String*>(data));
        });
        attribute("securityMode", &UA_TYPES[UA_TYPES_MESSAGESECURITYMODE], [&](void* data) {
            info.activeSecurityMode = static_cast<MessageSecurityMode>(*static_cast<UA_MessageSecurityMode*>(data));
        });
        info.serverUri = info.application.applicationUri;

        // NamespaceArray, ServerArray and BuildInfo in one Read.
        static constexpr UA_UInt32 ids[] = {
            UA_NS0ID_SERVER_NAMESPACEARRAY, UA_NS0ID_SERVER_SERVERARRAY,
            UA_NS0ID_SERVER_SERVERSTATUS_BUILDINFO_PRODUCTURI,
            UA_NS0ID_SERVER_SERVERSTATUS_BUILDINFO_MANUFACTURERNAME,
            UA_NS0ID_SERVER_SERVERSTATUS_BUILDINFO_PRODUCTNAME,
            UA_NS0ID_SERVER_SERVERSTATUS_BUILDINFO_SOFTWAREVERSION,
            UA_NS0ID_SERVER_SERVERSTATUS_BUILDINFO_BUILDNUMBER,
            UA_NS0ID_SERVER_SERVERSTATUS_BUILDINFO_BUILDDATE,
        };
        constexpr size_t count = std::size(ids);
        UA_ReadValueId rvids[count];
        for (size_t i = 0; i < count; ++i) {
            UA_ReadValueId_init(&rvids[i]);
            rvids[i].nodeId = UA_NODEID_NUMERIC(0, ids[i]);
            rvids[i].attributeId = UA_ATTRIBUTEID_VALUE;
        }
        UA_ReadRequest req;
        UA_ReadRequest_init(&req);
        req.nodesToRead = rvids;                               // stack, request not cleared
        req.nodesToReadSize = count;
        UA_ReadResponse resp = UA_Client_Service_read(client_, req);
        track(resp.responseHeader.serviceResult);
        if (resp.responseHeader.serviceResult == UA_STATUSCODE_GOOD && resp.resultsSize == count) {
            auto strings = [&](size_t i) {
                std::vector<std::string> out;
                const UA_DataValue& dv = resp.results[i];
                if (dv.hasValue && UA_Variant_hasArrayType(&dv.value, &UA_TYPES[UA_TYPES_STRING])) {
                    auto* s = static_cast<const UA_String*>(dv.value.data);
                    for (size_t k = 0; k < dv.value.arrayLength; ++k) out.push_back(uaString(s[k]));
                }
                return out;
            };
            auto string = [&](size_t i) {
                const UA_DataValue& dv = resp.results[i];
                return (dv.hasValue && UA_Variant_hasScalarType(&dv.value, &UA_TYPES[UA_TYPES_STRING]))
                    ? uaString(*static_cast<const UA_String*>(dv.value.data)) : std::string();
            };
            info.namespaceArray = strings(0);
            info.serverArray = strings(1);
            info.buildInfo.productUri = string(2);
            info.buildInfo.manufacturerName = string(3);
            info.buildInfo.productName = string(4);
            info.buildInfo.softwareVersion = string(5);
            info.buildInfo.buildNumber = string(6);
            const UA_DataValue& date = resp.results[7];
            if (date.hasValue && UA_Variant_hasScalarType(&date.value, &UA_TYPES[UA_TYPES_DATETIME])) {
                const UA_DateTime ticks = *static_cast<const UA_DateTime*>(date.value.data);
                if (ticks > 0) info.buildInfo.buildDate = dateTimeFromUaTicks(ticks);
            }
        }
        UA_ReadResponse_clear(&resp);
        // Some servers leave the name in their EndpointDescription empty.
        if (info.application.applicationName.text.empty() && !info.buildInfo.productName.empty()) {
            info.application.applicationName.text = info.buildInfo.productName;
        }
        if (info.application.productUri.empty()) info.application.productUri = info.buildInfo.productUri;

        // Endpoints over the open SecureChannel only. If the Read above lost
        // the channel, open62541 would fall back to a blocking connect under
        // mutex_ and a UA_Client_disconnect that destroys the session we want
        // to resume: then the endpoints stay empty.
        const std::string channelUrl = endpointUrl_;
        UA_SecureChannelState channelState = UA_SECURECHANNELSTATE_CLOSED;
        UA_Client_getState(client_, &channelState, nullptr, nullptr);
        if (!channelUrl.empty() && connected_.load() && channelState == UA_SECURECHANNELSTATE_OPEN) {
            size_t epCount = 0;
            UA_EndpointDescription* eps = nullptr;
            if (UA_Client_getEndpoints(client_, channelUrl.c_str(), &epCount, &eps) == UA_STATUSCODE_GOOD) {
                for (size_t i = 0; i < epCount; ++i) info.endpoints.push_back(endpointFromUA(eps[i]));
            }
            if (eps) UA_Array_delete(eps, epCount, &UA_TYPES[UA_TYPES_ENDPOINTDESCRIPTION]);
        }
#else
        // Simulation mode
        info.application.applicationName = LocalizedText{"", "Simulated OPC UA Server"};
        info.application.applicationUri = "urn:opcua:server:simulated";
        info.application.productUri = "urn:opcua:server:simulated";

        EndpointDescription ep;
        ep.endpointUrl = endpointUrl_;
        ep.securityMode = MessageSecurityMode::None;
        ep.securityPolicyUri = "http://opcfoundation.org/UA/SecurityPolicy#None";

        UserTokenPolicy anonPolicy;
        anonPolicy.policyId = "anonymous";
        anonPolicy.tokenType = UserTokenType::Anonymous;
        ep.userIdentityTokens.push_back(anonPolicy);

        UserTokenPolicy userPolicy;
        userPolicy.policyId = "username";
        userPolicy.tokenType = UserTokenType::UserName;
        ep.userIdentityTokens.push_back(userPolicy);

        info.endpoints.push_back(ep);

        info.namespaceArray = {
            "http://opcfoundation.org/UA/",
            "urn:opcua:server:simulated"
        };
#endif

        return Result<ServerInfo>(std::move(info));
    }

    Result<std::vector<std::string>> getNamespaceArray() {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<std::vector<std::string>>();

        std::vector<std::string> namespaces;

#ifdef USE_OPEN62541
        OwnedVariant value;
        const UA_StatusCode retval = UA_Client_readValueAttribute(
            client_, UA_NODEID_NUMERIC(0, UA_NS0ID_SERVER_NAMESPACEARRAY), value.get());
        track(retval);
        if (UA_StatusCode_isBad(retval)) {
            return Result<std::vector<std::string>>(StatusCode{retval}, "Read NamespaceArray failed");
        }
        if (UA_Variant_hasArrayType(value.get(), &UA_TYPES[UA_TYPES_STRING])) {
            auto* strings = static_cast<UA_String*>(value->data);
            for (size_t i = 0; i < value->arrayLength; ++i) {
                namespaces.push_back(safeUAString(strings[i]));
            }
        }
#else
        // Simulation mode
        namespaces = {
            "http://opcfoundation.org/UA/",
            "urn:opcua:server:simulated",
            "http://example.org/custom"
        };
#endif

        return Result<std::vector<std::string>>(std::move(namespaces));
    }

    // History

    /// Stop every HistoryRead started before this call after its current
    /// page, also one still waiting for mutex_. Lock-free: the read holds
    /// mutex_ while it pages. A generation instead of a flag, so a cancel is
    /// never lost by a read that resets it on entry.
    void cancelHistoryRead() noexcept {
        historyGeneration_.fetch_add(1, std::memory_order_relaxed);
    }

#if defined(USE_OPEN62541) && defined(UA_ENABLE_HISTORIZING)
    /// Shared state of a paging HistoryRead. The callback is captureless (C
    /// function pointer), so everything travels through this struct.
    template <class Item>
    struct HistoryContext {
        ClientImpl* self = nullptr;
        std::vector<Item>* out = nullptr;
        size_t limit = 0;
        uint64_t generation = 0;   // historyGeneration_ at entry; a change = cancelled
        HistoryCancelToken token;  // this read only; may be null
        bool more = false;
        bool failed = false;
    };

    /// Callback result: keep paging only while below the limit and not
    /// cancelled. Returning false makes open62541 release the continuation point.
    template <class Item>
    static UA_Boolean keepPaging(HistoryContext<Item>& ctx, bool continuationAvailable) {
        const bool full = ctx.out->size() >= ctx.limit;
        const bool cancelled =
            ctx.self->historyGeneration_.load(std::memory_order_relaxed) != ctx.generation ||
            (ctx.token && ctx.token->load(std::memory_order_relaxed));
        if ((full || cancelled) && continuationAvailable) ctx.more = true;
        return !full && !cancelled;
    }

    static size_t historyLimit(uint32_t maxValues) {
        return maxValues == 0 ? Client::kDefaultHistoryValueLimit : maxValues;
    }

    Result<HistoryReadResult> historyReadRawImpl(const NodeId& nodeId,
                                                 DateTime startTime,
                                                 DateTime endTime,
                                                 uint32_t maxValues,
                                                 HistoryCancelToken token) {
        // The pages run under mutex_ (open62541 drives the loop); the total
        // limit and cancelHistoryRead() bound how long that is. The generation
        // is taken before the lock, so a cancel while waiting counts.
        const uint64_t generation = historyGeneration_.load(std::memory_order_relaxed);
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<HistoryReadResult>();

        HistoryReadResult outResult;
        outResult.status = StatusCode{StatusCode::Good};
        HistoryContext<DataValue> ctx{this, &outResult.dataValues, historyLimit(maxValues), generation,
                                      std::move(token)};

        auto cb = [](UA_Client*, const UA_NodeId*, UA_Boolean moreDataAvailable,
                     const UA_ExtensionObject* data, void* c) -> UA_Boolean {
            auto& hc = *static_cast<HistoryContext<DataValue>*>(c);
            try {
                if (data && data->encoding == UA_EXTENSIONOBJECT_DECODED &&
                    data->content.decoded.type == &UA_TYPES[UA_TYPES_HISTORYDATA] && data->content.decoded.data) {
                    auto* hist = static_cast<const UA_HistoryData*>(data->content.decoded.data);
                    const size_t room = hc.limit > hc.out->size() ? hc.limit - hc.out->size() : 0;
                    const size_t take = std::min(room, hist->dataValuesSize);
                    if (take < hist->dataValuesSize) hc.more = true;
                    hc.out->reserve(hc.out->size() + take);
                    for (size_t i = 0; i < take; ++i) {
                        // Same converter as Read/Subscriptions: every builtin
                        // type, arrays, structures, full timestamp precision.
                        hc.out->push_back(hc.self->convertFromUADataValue(&hist->dataValues[i]));
                    }
                }
                return keepPaging(hc, moreDataAvailable);
            } catch (...) {
                hc.failed = true;
                return false;
            }
        };

        OwnedNodeId uaNode(nodeToUA(nodeId));
        auto readRaw = [&](UA_TimestampsToReturn timestamps) {
            return UA_Client_HistoryRead_raw(
                client_, uaNode.get(), cb, toUaDate(startTime), toUaDate(endTime), UA_STRING_NULL, UA_FALSE,
                static_cast<UA_UInt32>(std::min<size_t>(ctx.limit, kHistoryPageSize)), timestamps, &ctx);
        };
        UA_StatusCode rc = readRaw(UA_TIMESTAMPSTORETURN_BOTH);
        // Servers that cannot return both timestamps for a node (open62541's
        // memory backend among them) still serve the source timestamps.
        if (rc == UA_STATUSCODE_BADTIMESTAMPNOTSUPPORTED && !ctx.failed && outResult.dataValues.empty()) {
            ctx.more = false;
            rc = readRaw(UA_TIMESTAMPSTORETURN_SOURCE);
        }
        track(rc);
        if (ctx.failed) {
            return Result<HistoryReadResult>(StatusCode{StatusCode::BadOutOfMemory}, "HistoryReadRaw");
        }
        // GoodNoData / GoodMoreData are no errors.
        if (UA_StatusCode_isBad(rc)) {
            return Result<HistoryReadResult>(StatusCode{rc}, "HistoryReadRaw");
        }
        outResult.moreDataAvailable = ctx.more;
        return Result<HistoryReadResult>(std::move(outResult));
    }

    // HistoryRead for events over a time range. Returns the historical events
    // as EventNotification records (same shape as live event monitoring).
    Result<std::vector<EventNotification>> historyReadEventsImpl(const NodeId& nodeId,
                                                                 DateTime startTime,
                                                                 DateTime endTime,
                                                                 uint32_t maxEvents,
                                                                 bool* moreDataAvailable,
                                                                 HistoryCancelToken token) {
        if (moreDataAvailable) *moreDataAvailable = false;
        const uint64_t generation = historyGeneration_.load(std::memory_order_relaxed);
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<std::vector<EventNotification>>();

        static const std::vector<std::string> fieldNames = {
            "EventId", "EventType", "SourceNode", "SourceName", "Time", "Message", "Severity"
        };

        UA_EventFilter filter;
        UA_EventFilter_init(&filter);
        filter.selectClauses = static_cast<UA_SimpleAttributeOperand*>(
            UA_Array_new(fieldNames.size(), &UA_TYPES[UA_TYPES_SIMPLEATTRIBUTEOPERAND]));
        if (!filter.selectClauses) {
            return Result<std::vector<EventNotification>>(StatusCode{StatusCode::BadOutOfMemory});
        }
        filter.selectClausesSize = fieldNames.size();
        for (size_t i = 0; i < fieldNames.size(); ++i) {
            filter.selectClauses[i].typeDefinitionId = UA_NODEID_NUMERIC(0, UA_NS0ID_BASEEVENTTYPE);
            filter.selectClauses[i].attributeId = UA_ATTRIBUTEID_VALUE;
            filter.selectClauses[i].browsePath =
                static_cast<UA_QualifiedName*>(UA_Array_new(1, &UA_TYPES[UA_TYPES_QUALIFIEDNAME]));
            if (!filter.selectClauses[i].browsePath) continue;
            filter.selectClauses[i].browsePathSize = 1;
            filter.selectClauses[i].browsePath[0] = UA_QUALIFIEDNAME_ALLOC(0, fieldNames[i].c_str());
        }

        std::vector<EventNotification> events;
        HistoryContext<EventNotification> ctx{this, &events, historyLimit(maxEvents), generation,
                                              std::move(token)};

        auto cb = [](UA_Client*, const UA_NodeId*, UA_Boolean moreAvailable,
                     const UA_ExtensionObject* data, void* c) -> UA_Boolean {
            auto& hc = *static_cast<HistoryContext<EventNotification>*>(c);
            try {
                if (data && data->encoding == UA_EXTENSIONOBJECT_DECODED &&
                    data->content.decoded.type == &UA_TYPES[UA_TYPES_HISTORYEVENT] && data->content.decoded.data) {
                    auto* he = static_cast<const UA_HistoryEvent*>(data->content.decoded.data);
                    for (size_t e = 0; e < he->eventsSize; ++e) {
                        if (hc.out->size() >= hc.limit) { hc.more = true; break; }
                        const UA_HistoryEventFieldList& fl = he->events[e];
                        EventNotification n{};
                        const size_t count = std::min(fl.eventFieldsSize, fieldNames.size());
                        for (size_t i = 0; i < count; ++i) {
                            const auto& name = fieldNames[i];
                            Variant v = hc.self->convertFromUAVariant(fl.eventFields[i]);
                            hc.self->applyEventField(n, name, v);
                            n.eventFields.push_back({name, std::move(v)});
                        }
                        // No Time field stays unset (DateTime{}): "now" would
                        // date a historical event to the moment of reading.
                        hc.out->push_back(std::move(n));
                    }
                }
                return keepPaging(hc, moreAvailable);
            } catch (...) {
                hc.failed = true;
                return false;
            }
        };

        OwnedNodeId uaNode(nodeToUA(nodeId));
        const UA_StatusCode rc = UA_Client_HistoryRead_events(
            client_, uaNode.get(), cb, toUaDate(startTime), toUaDate(endTime), UA_STRING_NULL, filter,
            static_cast<UA_UInt32>(std::min<size_t>(ctx.limit, kHistoryPageSize)),
            UA_TIMESTAMPSTORETURN_BOTH, &ctx);
        UA_EventFilter_clear(&filter);
        track(rc);
        if (ctx.failed) {
            return Result<std::vector<EventNotification>>(StatusCode{StatusCode::BadOutOfMemory},
                                                          "HistoryReadEvents");
        }
        if (UA_StatusCode_isBad(rc)) {
            return Result<std::vector<EventNotification>>(StatusCode{rc}, "HistoryReadEvents");
        }
        if (moreDataAvailable) *moreDataAvailable = ctx.more;
        return Result<std::vector<EventNotification>>(std::move(events));
    }

    // HistoryUpdate: insert a single data value at sourceTime into a node's history.
    Result<void> historyUpdateInsertImpl(const NodeId& nodeId, const Variant& value,
                                         DateTime sourceTime, bool replace = false) {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<void>();
        OwnedNodeId uaNode(nodeToUA(nodeId));

        UaOwned<UA_DataValue, UA_TYPES_DATAVALUE> dv;
        convertToUAVariant(value, &dv->value);
        dv->hasValue = true;
        dv->sourceTimestamp = toUaDate(sourceTime);
        dv->hasSourceTimestamp = true;
        dv->status = UA_STATUSCODE_GOOD;
        dv->hasStatus = true;

        const UA_StatusCode rc = replace ? UA_Client_HistoryUpdate_replace(client_, uaNode.get(), dv.get())
                                         : UA_Client_HistoryUpdate_insert(client_, uaNode.get(), dv.get());
        track(rc);
        if (rc != UA_STATUSCODE_GOOD) {
            return Result<void>(StatusCode{rc},
                replace ? "HistoryUpdate ReplaceData failed"
                        : "HistoryUpdate InsertData failed");
        }
        return Result<void>();
    }

    Result<void> historyDeleteRawImpl(const NodeId& nodeId, DateTime startTime, DateTime endTime) {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<void>();
        OwnedNodeId uaNode(nodeToUA(nodeId));
        const UA_StatusCode rc = UA_Client_HistoryUpdate_deleteRaw(client_, uaNode.get(),
                                                                   toUaDate(startTime), toUaDate(endTime));
        track(rc);
        if (rc != UA_STATUSCODE_GOOD) {
            return Result<void>(StatusCode{rc}, "HistoryUpdate DeleteRawModified failed");
        }
        return Result<void>();
    }

    /// HistoryUpdate with DeleteAtTimeDetails; statuses 1:1 with `times`.
    Result<std::vector<StatusCode>> historyDeleteAtTimeImpl(const NodeId& nodeId,
                                                            const std::vector<DateTime>& times) {
        if (times.empty()) return Result<std::vector<StatusCode>>(std::vector<StatusCode>{});
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<std::vector<StatusCode>>();
        OwnedNodeId uaNode(nodeToUA(nodeId));
        std::vector<UA_DateTime> reqTimes;
        reqTimes.reserve(times.size());
        for (const DateTime& t : times) reqTimes.push_back(toUaDate(t));

        UA_DeleteAtTimeDetails details;             // borrows node and times
        UA_DeleteAtTimeDetails_init(&details);
        details.nodeId = *uaNode.get();
        details.reqTimes = reqTimes.data();
        details.reqTimesSize = reqTimes.size();
        UA_ExtensionObject update;
        UA_ExtensionObject_init(&update);
        update.encoding = UA_EXTENSIONOBJECT_DECODED_NODELETE;
        update.content.decoded.type = &UA_TYPES[UA_TYPES_DELETEATTIMEDETAILS];
        update.content.decoded.data = &details;
        UA_HistoryUpdateRequest request;
        UA_HistoryUpdateRequest_init(&request);
        request.historyUpdateDetails = &update;     // borrowed, request not cleared
        request.historyUpdateDetailsSize = 1;

        UaOwned<UA_HistoryUpdateResponse, UA_TYPES_HISTORYUPDATERESPONSE> response(
            UA_Client_Service_historyUpdate(client_, request));
        const UA_StatusCode serviceResult = response->responseHeader.serviceResult;
        track(serviceResult);
        if (UA_StatusCode_isBad(serviceResult)) {
            return Result<std::vector<StatusCode>>(StatusCode{serviceResult}, "HistoryUpdate failed");
        }
        if (response->resultsSize != 1 || !response->results) {
            return Result<std::vector<StatusCode>>(StatusCode{StatusCode::BadUnexpectedError},
                                                   "HistoryUpdate");
        }
        const UA_HistoryUpdateResult& r = response->results[0];
        if (UA_StatusCode_isBad(r.statusCode)) {
            return Result<std::vector<StatusCode>>(StatusCode{r.statusCode}, "HistoryUpdate DeleteAtTime failed");
        }
        std::vector<StatusCode> statuses;
        statuses.reserve(times.size());
        for (size_t i = 0; i < times.size(); ++i) {
            // A server that reports no per-time results applied the node status to all.
            statuses.push_back(StatusCode{i < r.operationResultsSize ? r.operationResults[i] : r.statusCode});
        }
        return Result<std::vector<StatusCode>>(std::move(statuses));
    }

    /// HistoryRead with ReadProcessedDetails, paging through continuation
    /// points (released when the limit or a cancel stops the read).
    Result<HistoryReadResult> historyReadProcessedImpl(const NodeId& nodeId, DateTime startTime,
                                                       DateTime endTime, double processingIntervalMs,
                                                       const NodeId& aggregateType, uint32_t maxValues,
                                                       HistoryCancelToken token) {
        const uint64_t generation = historyGeneration_.load(std::memory_order_relaxed);
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<HistoryReadResult>();

        OwnedNodeId uaNode(nodeToUA(nodeId));
        OwnedNodeId uaAggregate(nodeToUA(aggregateType));
        UA_ReadProcessedDetails details;            // borrows the aggregate id
        UA_ReadProcessedDetails_init(&details);
        details.startTime = toUaDate(startTime);
        details.endTime = toUaDate(endTime);
        details.processingInterval = std::isfinite(processingIntervalMs) && processingIntervalMs > 0
            ? processingIntervalMs : 0;
        details.aggregateType = uaAggregate.get();
        details.aggregateTypeSize = 1;
        details.aggregateConfiguration.useServerCapabilitiesDefaults = true;

        UA_HistoryReadValueId item;                 // borrows node and point
        UA_HistoryReadValueId_init(&item);
        item.nodeId = *uaNode.get();
        UA_HistoryReadRequest request;
        UA_HistoryReadRequest_init(&request);
        request.historyReadDetails.encoding = UA_EXTENSIONOBJECT_DECODED_NODELETE;
        request.historyReadDetails.content.decoded.type = &UA_TYPES[UA_TYPES_READPROCESSEDDETAILS];
        request.historyReadDetails.content.decoded.data = &details;
        request.timestampsToReturn = UA_TIMESTAMPSTORETURN_BOTH;
        request.nodesToRead = &item;
        request.nodesToReadSize = 1;

        HistoryReadResult out;
        out.status = StatusCode{StatusCode::Good};
        const size_t limit = historyLimit(maxValues);
        std::vector<uint8_t> point;
        for (int page = 0;; ++page) {
            item.continuationPoint.data = point.empty() ? nullptr : point.data();
            item.continuationPoint.length = point.size();
            UaOwned<UA_HistoryReadResponse, UA_TYPES_HISTORYREADRESPONSE> response(
                UA_Client_Service_historyRead(client_, request));
            const UA_StatusCode serviceResult = response->responseHeader.serviceResult;
            track(serviceResult);
            if (UA_StatusCode_isBad(serviceResult)) {
                return Result<HistoryReadResult>(StatusCode{serviceResult}, "HistoryReadProcessed");
            }
            if (response->resultsSize != 1 || !response->results) {
                return Result<HistoryReadResult>(StatusCode{StatusCode::BadUnexpectedError},
                                                 "HistoryReadProcessed");
            }
            const UA_HistoryReadResult& r = response->results[0];
            // Same fallback as the raw read: retry the first page once with
            // source timestamps only.
            if (r.statusCode == UA_STATUSCODE_BADTIMESTAMPNOTSUPPORTED && page == 0 &&
                request.timestampsToReturn == UA_TIMESTAMPSTORETURN_BOTH) {
                request.timestampsToReturn = UA_TIMESTAMPSTORETURN_SOURCE;
                page = -1;
                continue;
            }
            if (UA_StatusCode_isBad(r.statusCode)) {
                return Result<HistoryReadResult>(StatusCode{r.statusCode}, "HistoryReadProcessed");
            }
            const UA_ExtensionObject& data = r.historyData;
            if (data.encoding >= UA_EXTENSIONOBJECT_DECODED &&
                data.content.decoded.type == &UA_TYPES[UA_TYPES_HISTORYDATA] && data.content.decoded.data) {
                auto* hist = static_cast<const UA_HistoryData*>(data.content.decoded.data);
                const size_t take = std::min(limit - out.dataValues.size(), hist->dataValuesSize);
                if (take < hist->dataValuesSize) out.moreDataAvailable = true;
                for (size_t i = 0; i < take; ++i) {
                    out.dataValues.push_back(convertFromUADataValue(&hist->dataValues[i]));
                }
            }
            point.assign(r.continuationPoint.data, r.continuationPoint.data + r.continuationPoint.length);
            if (point.empty()) break;
            const bool cancelled = historyGeneration_.load(std::memory_order_relaxed) != generation
                || (token && token->load(std::memory_order_relaxed));
            if (out.dataValues.size() >= limit || cancelled || page >= kMaxBrowsePages) {
                // Free the server's point instead of letting it time out.
                out.moreDataAvailable = true;
                item.continuationPoint.data = point.data();
                item.continuationPoint.length = point.size();
                request.releaseContinuationPoints = true;
                UaOwned<UA_HistoryReadResponse, UA_TYPES_HISTORYREADRESPONSE> released(
                    UA_Client_Service_historyRead(client_, request));
                break;
            }
        }
        return Result<HistoryReadResult>(std::move(out));
    }
#endif

#ifdef USE_OPEN62541
    static UA_DateTime toUaDate(DateTime t) noexcept {
        return uaTicksFromDateTime(t);
    }

    /// Live ModifyMonitoredItems via UA_Client_MonitoredItems_modify. Updates
    /// sampling interval, queue size, discardOldest and (importantly) the
    /// DataChangeFilter without recreating the MonitoredItem — useful for
    /// re-tuning subscriptions on the fly from the UI.
    Result<MonitoredItemCreateResult> modifyMonitoredItemImpl(uint32_t subscriptionId,
                                                               uint32_t monitoredItemId,
                                                               const MonitoringParameters& params) {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<MonitoredItemCreateResult>();

        UA_ModifyMonitoredItemsRequest request;
        UA_ModifyMonitoredItemsRequest_init(&request);
        request.subscriptionId = subscriptionId;
        request.timestampsToReturn = UA_TIMESTAMPSTORETURN_BOTH;
        request.itemsToModify = static_cast<UA_MonitoredItemModifyRequest*>(
            UA_Array_new(1, &UA_TYPES[UA_TYPES_MONITOREDITEMMODIFYREQUEST]));
        if (!request.itemsToModify) return Result<MonitoredItemCreateResult>(StatusCode{StatusCode::BadOutOfMemory});
        request.itemsToModifySize = 1;

        UA_MonitoredItemModifyRequest& item = request.itemsToModify[0];
        item.monitoredItemId = monitoredItemId;
        item.requestedParameters.clientHandle = params.clientHandle;
        item.requestedParameters.samplingInterval = params.samplingInterval;
        item.requestedParameters.queueSize = params.queueSize;
        item.requestedParameters.discardOldest = params.discardOldest;

        if (params.dataChangeFilter.has_value()) {
            const auto& f = *params.dataChangeFilter;
            UA_DataChangeFilter* uaFilter = UA_DataChangeFilter_new();
            if (uaFilter) {
                uaFilter->trigger = static_cast<UA_DataChangeTrigger>(f.trigger);
                uaFilter->deadbandType = static_cast<UA_UInt32>(f.deadbandType);
                uaFilter->deadbandValue = f.deadbandValue;
                UA_ExtensionObject_setValue(&item.requestedParameters.filter,
                                            uaFilter,
                                            &UA_TYPES[UA_TYPES_DATACHANGEFILTER]);
            }
        }

        UA_ModifyMonitoredItemsResponse response = UA_Client_MonitoredItems_modify(client_, request);

        UA_StatusCode serviceStatus = response.responseHeader.serviceResult;
        // A response without a result for the item is malformed, not a success.
        UA_StatusCode itemStatus = UA_STATUSCODE_BADUNEXPECTEDERROR;
        MonitoredItemCreateResult revised;
        revised.monitoredItemId = monitoredItemId;
        if (response.resultsSize > 0) {
            itemStatus = response.results[0].statusCode;
            revised.revisedSamplingInterval = response.results[0].revisedSamplingInterval;
            revised.revisedQueueSize = response.results[0].revisedQueueSize;
        }
        revised.status = StatusCode{itemStatus};
        track(serviceStatus);

        UA_ModifyMonitoredItemsRequest_clear(&request);
        UA_ModifyMonitoredItemsResponse_clear(&response);

        if (serviceStatus != UA_STATUSCODE_GOOD) {
            return Result<MonitoredItemCreateResult>(StatusCode{serviceStatus},
                                                     "ModifyMonitoredItems failed");
        }
        if (itemStatus != UA_STATUSCODE_GOOD) {
            return Result<MonitoredItemCreateResult>(StatusCode{itemStatus},
                                                     "ModifyMonitoredItems: per-item failure");
        }
        return Result<MonitoredItemCreateResult>(std::move(revised));
    }

    Result<void> deleteMonitoredItemImpl(uint32_t subscriptionId, uint32_t monitoredItemId) {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<void>();
        UA_StatusCode retval = UA_Client_MonitoredItems_deleteSingle(
            client_, subscriptionId, monitoredItemId);
        track(retval);
        if (retval != UA_STATUSCODE_GOOD) {
            return Result<void>(StatusCode{retval});
        }
        return Result<void>();
    }

    Result<void> setMonitoringModeImpl(uint32_t subscriptionId, uint32_t monitoredItemId,
                                       MonitoringMode mode) {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<void>();
        UA_SetMonitoringModeRequest request;
        UA_SetMonitoringModeRequest_init(&request);
        request.subscriptionId = subscriptionId;
        request.monitoringMode = static_cast<UA_MonitoringMode>(static_cast<uint32_t>(mode));
        UA_UInt32 itemIds[1] = { monitoredItemId };
        request.monitoredItemIds = itemIds;          // stack array — do not clear request
        request.monitoredItemIdsSize = 1;
        UA_SetMonitoringModeResponse response =
            UA_Client_MonitoredItems_setMonitoringMode(client_, request);
        UA_StatusCode retval = response.responseHeader.serviceResult;
        if (retval == UA_STATUSCODE_GOOD && response.resultsSize == 1) {
            retval = response.results[0];
        }
        UA_SetMonitoringModeResponse_clear(&response);
        track(retval);
        if (retval != UA_STATUSCODE_GOOD) {
            return Result<void>(StatusCode{retval});
        }
        return Result<void>();
    }

    Result<void> setPublishingModeImpl(uint32_t subscriptionId, bool enabled) {
        ServiceLock lock(*this);
        if (!lock.ready()) return notConnected<void>();
        UA_SetPublishingModeRequest request;
        UA_SetPublishingModeRequest_init(&request);
        request.publishingEnabled = enabled;
        UA_UInt32 subIds[1] = { subscriptionId };
        request.subscriptionIds = subIds;            // stack array — do not clear request
        request.subscriptionIdsSize = 1;
        UA_SetPublishingModeResponse response =
            UA_Client_Subscriptions_setPublishingMode(client_, request);
        UA_StatusCode retval = response.responseHeader.serviceResult;
        if (retval == UA_STATUSCODE_GOOD && response.resultsSize == 1) {
            retval = response.results[0];
        }
        UA_SetPublishingModeResponse_clear(&response);
        track(retval);
        if (retval != UA_STATUSCODE_GOOD) {
            return Result<void>(StatusCode{retval});
        }
        if (auto it = subscriptions_.find(subscriptionId); it != subscriptions_.end()) {
            it->second.requested.publishingEnabled = enabled;
        }
        return Result<void>();
    }
#endif

    // Callbacks (copied per delivery, so setting them is safe at any time)

    void setConnectionStateCallback(ConnectionStateCallback cb) {
        ServiceLock lock(*this, ServiceLock::Unconditional);
        connectionCallback_ = std::move(cb);
    }

    void setDataChangeCallback(DataChangeCallback cb) {
        ServiceLock lock(*this, ServiceLock::Unconditional);
        dataChangeCallback_ = std::move(cb);
    }

    void setEventCallback(EventCallback cb) {
        ServiceLock lock(*this, ServiceLock::Unconditional);
        eventCallback_ = std::move(cb);
    }

    void setErrorCallback(ErrorCallback cb) {
        ServiceLock lock(*this, ServiceLock::Unconditional);
        errorCallback_ = std::move(cb);
    }

    void setSessionEventCallback(SessionEventCallback cb) {
        ServiceLock lock(*this, ServiceLock::Unconditional);
        sessionEventCallback_ = std::move(cb);
    }

    void setSubscriptionStatusCallback(SubscriptionStatusCallback cb) {
        ServiceLock lock(*this, ServiceLock::Unconditional);
        subscriptionStatusCallback_ = std::move(cb);
    }

    // Notification queues
    //
    // Notifications arrive inside open62541 (worker slices and synchronous
    // service calls, always under mutex_). They are collected per subscription
    // and handed out once per worker iteration — one callback per publish batch
    // instead of one per value, and the bridge converts outside mutex_.

    struct PendingBatch {
        std::vector<std::pair<uint32_t, std::vector<DataChangeNotification>>> data;
        std::vector<std::pair<uint32_t, std::vector<EventNotification>>> events;
        std::vector<SessionEvent> session;
        std::vector<SubscriptionStatusEvent> subscriptions;
        ConnectionStateCallback onConnection;
        DataChangeCallback onData;
        EventCallback onEvent;
        ErrorCallback onError;
        SessionEventCallback onSession;
        SubscriptionStatusCallback onSubscription;

        [[nodiscard]] bool empty() const noexcept {
            return data.empty() && events.empty() && session.empty() && subscriptions.empty();
        }
    };

    template <class T>
    static std::vector<T>& batchFor(std::vector<std::pair<uint32_t, std::vector<T>>>& queue, uint32_t subId) {
        for (auto& [id, list] : queue) {
            if (id == subId) return list;
        }
        return queue.emplace_back(subId, std::vector<T>{}).second;
    }

    void dropPendingFor(uint32_t subId) {
        std::erase_if(pendingData_, [subId](const auto& entry) { return entry.first == subId; });
        std::erase_if(pendingEvents_, [subId](const auto& entry) { return entry.first == subId; });
    }

    PendingBatch takePendingLocked() {
        PendingBatch batch;
        batch.data.swap(pendingData_);
        batch.events.swap(pendingEvents_);
        batch.session.swap(pendingSessionEvents_);
        batch.subscriptions.swap(pendingSubEvents_);
        if (batch.empty()) return batch;
        if (!batch.data.empty() || !batch.events.empty()) stats_.messagesReceived++;
        batch.onConnection = connectionCallback_;
        batch.onData = dataChangeCallback_;
        batch.onEvent = eventCallback_;
        batch.onError = errorCallback_;
        batch.onSession = sessionEventCallback_;
        batch.onSubscription = subscriptionStatusCallback_;
        return batch;
    }

    /// Hand a batch to the application. Never called with mutex_ held.
    static void deliver(PendingBatch& batch) noexcept {
        if (batch.empty()) return;
        try {
            for (const auto& event : batch.session) {
                if (batch.onConnection) {
                    switch (event.kind) {
                        case SessionEventKind::Connected:
                        case SessionEventKind::Resumed:
                        case SessionEventKind::NewSession:
                            batch.onConnection(true, event.message);
                            break;
                        case SessionEventKind::Lost:
                        case SessionEventKind::Disconnected:
                        // Nothing retries any more: the application must leave
                        // its "Reconnecting…" state (message starts with
                        // "Reconnect stopped").
                        case SessionEventKind::ReconnectStopped:
                            batch.onConnection(false, event.message);
                            break;
                        // A routine failed attempt during an outage is no
                        // error for the user (an alert per attempt would recur
                        // for the whole outage): session callback only.
                        case SessionEventKind::ReconnectFailed:
                            break;
                    }
                }
                // Only the permanent stop needs the user's attention.
                if (event.kind == SessionEventKind::ReconnectStopped && batch.onError) {
                    batch.onError(event.status, event.message);
                }
                if (batch.onSession) batch.onSession(event);
            }
            for (const auto& event : batch.subscriptions) {
                if (batch.onSubscription) batch.onSubscription(event);
            }
            if (batch.onData) {
                for (const auto& [subId, list] : batch.data) batch.onData(subId, list);
            }
            if (batch.onEvent) {
                for (const auto& [subId, list] : batch.events) batch.onEvent(subId, list);
            }
        } catch (...) {
            // An application callback must not take the worker down.
        }
    }

    void flushPending() {
        PendingBatch batch;
        {
            ServiceLock lock(*this, ServiceLock::Unconditional);
            batch = takePendingLocked();
        }
        deliver(batch);
    }

#ifdef USE_OPEN62541
    void queueDataChange(uint32_t subId, const ItemContext& ctx, const UA_DataValue* value) {
        inactivityStrikes_ = 0;   // data is a sign of life
        DataChangeNotification n;
        n.clientHandle = ctx.clientHandle;
        n.nodeId = ctx.nodeId;
        n.value = convertFromUADataValue(value);
        // SourceTimestamp first: when the value changed at the source.
        if (n.value.hasSourceTimestamp()) {
            n.timestamp = n.value.sourceTimestamp;
        } else if (n.value.hasServerTimestamp()) {
            n.timestamp = n.value.serverTimestamp;
        } else {
            n.timestamp = std::chrono::system_clock::now();
        }
        batchFor(pendingData_, subId).push_back(std::move(n));
        stats_.subscriptionNotifications++;
    }

    void queueEvent(uint32_t subId, const ItemContext& ctx, size_t nEventFields, const UA_Variant* eventFields) {
        inactivityStrikes_ = 0;
        EventNotification n{};
        n.clientHandle = ctx.clientHandle;
        const size_t count = std::min(nEventFields, ctx.fieldNames.size());
        for (size_t i = 0; i < count; ++i) {
            const auto& name = ctx.fieldNames[i];
            Variant value = convertFromUAVariant(eventFields[i]);
            applyEventField(n, name, value);
            n.eventFields.push_back({name, std::move(value)});
        }
        if (n.timestamp == DateTime{}) n.timestamp = std::chrono::system_clock::now();
        batchFor(pendingEvents_, subId).push_back(std::move(n));
        stats_.subscriptionNotifications++;
    }
#endif

    static void applyEventField(EventNotification& n, const std::string& name, const Variant& value) {
        // A field the server left empty stays empty (toString() of an empty
        // Variant is the debug text "(null)").
        if (name == "EventType") {
            n.eventType = value.isEmpty() ? std::string() : value.toString();
        } else if (name == "Message") {
            n.message = value.isEmpty() ? std::string() : value.toString();
        } else if (name == "Severity" && value.is<uint16_t>()) {
            n.severity = value.get<uint16_t>();
        } else if (name == "SourceNode" && value.is<NodeId>()) {
            n.sourceNode = value.get<NodeId>();
        } else if (name == "Time" && value.is<DateTime>()) {
            // The OPC UA null time (1601-01-01) means "not set": left unset,
            // so a live event falls back to its arrival time.
            if (value.get<DateTime>() > dateTimeFromUaTicks(0)) n.timestamp = value.get<DateTime>();
        } else if (name == "ConditionId" && value.is<NodeId>()) {
            n.conditionId = value.get<NodeId>();
        } else if (name == "EventId" && value.is<Variant::ByteString>()) {
            n.eventId = value.get<Variant::ByteString>().data;
        }
    }

    // Processing

    /// One event-loop slice plus delivery of what it produced. Public
    /// runIterate() and the worker share it. Returns false when there was
    /// nothing to iterate (no session).
    bool iterateOnce(uint32_t timeoutMs) {
        PendingBatch batch;
        bool iterated = false;
        {
            std::lock_guard lock(mutex_);
#ifdef USE_OPEN62541
            if (client_ && connected_) {
                UA_Client_run_iterate(client_, timeoutMs);
                iterated = true;
            }
            if (client_ && activationPending_) completeActivationLocked(false);
            if (client_ && connected_) checkPublishFaultsLocked();
            if (client_ && connected_) processSubscriptionChecksLocked();
#else
            (void)timeoutMs;
#endif
            batch = takePendingLocked();
        }
        deliver(batch);
        return iterated;
    }

    void runIterate(uint16_t timeoutMs) {
#ifdef USE_OPEN62541
        (void)iterateOnce(timeoutMs);
#else
        std::this_thread::sleep_for(std::chrono::milliseconds(timeoutMs));
        flushPending();
#endif
    }

    /// Idempotent: a second start is a no-op instead of std::terminate on a
    /// still-joinable thread.
    void runAsync() {
        std::lock_guard guard(threadMutex_);
        if (worker_.joinable()) return;
        running_ = true;
        worker_ = std::jthread([this](std::stop_token stop) { workerLoop(stop); });
    }

    void stopAsync() {
        std::lock_guard guard(threadMutex_);
        if (!worker_.joinable()) {
            running_ = false;
            return;
        }
        worker_.request_stop();
        { std::lock_guard sync(loopMutex_); }
        loopCv_.notify_all();
        if (worker_.get_id() == std::this_thread::get_id()) {
            // Called from a callback on the worker itself (e.g. the last owner
            // released inside a callback): joining would deadlock. The worker
            // checks its stop token right after every delivery and then
            // touches nothing of this object any more.
            worker_.detach();
        } else {
            worker_.join();
            workerThreadId_ = std::thread::id{};
            // A reconnect interrupted by a plain stop resumes on the next runAsync().
            std::lock_guard lock(mutex_);
            if (!connected_.load() && auto_reconnect_enabled_.load() && !endpointUrl_.empty()) {
                reconnect_pending_ = true;
            }
        }
        worker_ = std::jthread{};
        running_ = false;
    }

    bool isRunning() const {
        return running_;
    }

    bool isWorkerThread() const noexcept {
        return workerThreadId_.load() == std::this_thread::get_id();
    }

    void workerLoop(std::stop_token stop) {
#if defined(__APPLE__)
        pthread_setname_np("com.opcplayer.opcua.async");
#elif defined(__linux__)
        pthread_setname_np(pthread_self(), "opcua.async");
#endif
        workerThreadId_ = std::this_thread::get_id();
        while (!stop.stop_requested()) {
            yieldToServiceCalls(stop);
            const bool iterated = iterateOnce(kIterateTimeoutMs);
            if (stop.stop_requested()) return;   // see stopAsync(): `this` may be gone
#ifdef USE_OPEN62541
            if (reconnect_pending_.exchange(false)) {
                runReconnect(stop);
                continue;
            }
#endif
            if (!iterated) {
                // No session: wait instead of spinning on mutex_.
                std::unique_lock lk(loopMutex_);
                loopCv_.wait_for(lk, stop, std::chrono::milliseconds(50),
                                 [this] { return reconnect_pending_.load() || retryNow_.load(); });
            }
        }
    }

    /// Let queued service calls take mutex_ before the next slice (bounded,
    /// so publish processing never starves either).
    void yieldToServiceCalls(std::stop_token stop) {
        if (pendingCalls_.load(std::memory_order_acquire) == 0) return;
        std::unique_lock lk(loopMutex_);
        loopCv_.wait_for(lk, stop, std::chrono::milliseconds(100),
                         [this] { return pendingCalls_.load(std::memory_order_acquire) == 0; });
    }

#ifdef USE_OPEN62541
    /// Backoff-delayed reconnect on the worker: 1 s doubling to 30 s, cut short
    /// by retryReconnect(), ended at once by stopAsync()/disconnect().
    void runReconnect(std::stop_token stop) {
        // A stale request (the session came back meanwhile) must not stall
        // the event loop for a backoff period.
        if (connected_.load() && !force_reconnect_.load()) return;
        if (force_reconnect_.exchange(false)) {
            PendingBatch batch;
            {
                std::lock_guard lock(mutex_);
                // Silent server: close only the channel. The session stays
                // CREATED, so the next connect re-activates it if the server
                // still holds it (no restore, no data gap).
                if (client_) {
                    ServiceTimeoutScope scope(client_, kCloseSessionTimeoutMs, requestTimeoutMs_);
                    UA_Client_disconnectSecureChannel(client_);
                }
                // Our own drop (queued as Lost) is this very reconnect, not a
                // new request. Cleared before the attempt, never after it: a
                // drop detected once the attempt succeeded must survive.
                reconnect_pending_ = false;
                batch = takePendingLocked();
            }
            deliver(batch);
            if (stop.stop_requested()) return;
        }
        const uint32_t wait = reconnect_backoff_ms_.load();
        {
            std::unique_lock lk(loopMutex_);
            loopCv_.wait_for(lk, stop, std::chrono::milliseconds(wait),
                             [this] { return retryNow_.load() || !auto_reconnect_enabled_.load(); });
        }
        if (stop.stop_requested()) return;   // stopAsync() re-arms the attempt
        retryNow_ = false;
        if (!auto_reconnect_enabled_.load()) return;
        if (connected_.load()) return;   // came back meanwhile

        const uint32_t attempt = ++reconnect_attempt_;
        const UA_StatusCode rc = reconnectOnce(stop);
        if (stop.stop_requested()) return;
        // Resumed/NewSession already delivered. reconnect_pending_ stays as
        // is: a drop another thread saw after the activation needs its turn.
        if (rc == UA_STATUSCODE_GOOD) return;
        // disconnect() may have won mutex_ between two slices; the attempt
        // then fails with an arbitrary status that must not re-arm anything.
        if (rc == UA_STATUSCODE_BADREQUESTCANCELLEDBYCLIENT || !auto_reconnect_enabled_.load()) return;

        // Credentials, trust and security configuration do not heal by
        // retrying; a clock-skew certificate error gets a few attempts.
        const bool permanent = isPermanentConnectError(StatusCode{rc}) ||
                               (rc == UA_STATUSCODE_BADCERTIFICATETIMEINVALID && attempt >= 3);
        SessionEvent event;
        event.status = StatusCode{rc};
        event.attempt = attempt;
        if (permanent) {
            auto_reconnect_enabled_ = false;
            event.kind = SessionEventKind::ReconnectStopped;
            event.willRetry = false;
            event.message = "Reconnect stopped after attempt " + std::to_string(attempt) + ": " +
                            StatusCode{rc}.toString();
        } else {
            const uint32_t next = std::min<uint32_t>(std::max<uint32_t>(wait * 2, 1000), 30000);
            reconnect_backoff_ms_ = next;
            reconnect_pending_ = true;
            event.kind = SessionEventKind::ReconnectFailed;
            event.willRetry = true;
            event.nextRetryMs = next;
            event.message = "Reconnect attempt " + std::to_string(attempt) + " failed: " +
                            StatusCode{rc}.toString();
        }
        PendingBatch batch;
        {
            std::lock_guard lock(mutex_);
            lastConnectDiagnostics_ = diagnosticsSince(connectLogMark_);
            pendingSessionEvents_.push_back(std::move(event));
            batch = takePendingLocked();
        }
        deliver(batch);
    }

    /// One reconnect attempt, asynchronous in open62541 and driven in short
    /// slices so mutex_ is free in between and a stop/disconnect is noticed
    /// within one slice instead of after connectTimeout.
    UA_StatusCode reconnectOnce(std::stop_token stop) {
        UA_StatusCode rc = UA_STATUSCODE_GOOD;
        int64_t deadline = 0;
        {
            std::lock_guard lock(mutex_);
            if (!client_) return UA_STATUSCODE_BADINTERNALERROR;
            const int64_t budget = reverseMode_ ? static_cast<int64_t>(reverseTimeoutMs_)
                                                : std::max<int64_t>(config_.connectTimeout, 1000);
            deadline = steadyMs() + budget;
            connectLogMark_ = log_.sequence();
            lastConnectStatus_ = UA_STATUSCODE_GOOD;
            reverseServerVerified_ = false;
            UA_Client_getConfig(client_)->noSession = reverseMode_ && !reverseExpectedUri_.empty();
            rc = reverseMode_ ? startReverseListeningLocked()
                              : UA_Client_connectAsync(client_, endpointUrl_.c_str());
        }
        while (rc == UA_STATUSCODE_GOOD) {
            if (stop.stop_requested() || !auto_reconnect_enabled_.load()) {
                return UA_STATUSCODE_BADREQUESTCANCELLEDBYCLIENT;
            }
            PendingBatch batch;
            bool done = false;
            {
                std::lock_guard lock(mutex_);
                // disconnect() clears the flag before it takes mutex_.
                if (!auto_reconnect_enabled_.load()) return UA_STATUSCODE_BADREQUESTCANCELLEDBYCLIENT;
                UA_Client_run_iterate(client_, kConnectSliceMs);
                const UA_StatusCode verify = verifyReverseServerLocked();
                if (activationPending_) completeActivationLocked(false);
                if (connected_) {
                    done = true;
                } else if (verify != UA_STATUSCODE_GOOD) {
                    rc = verify;
                    UA_Client_disconnectSecureChannel(client_);
                } else {
                    UA_StatusCode status = UA_STATUSCODE_GOOD;
                    UA_Client_getState(client_, nullptr, nullptr, &status);
                    if (status != UA_STATUSCODE_GOOD) rc = status;
                    else if (steadyMs() >= deadline) rc = UA_STATUSCODE_BADTIMEOUT;
                    if (rc != UA_STATUSCODE_GOOD) {
                        // End the half-open attempt; a CREATED session survives
                        // for a later resume.
                        UA_Client_disconnectSecureChannel(client_);
                    }
                }
                batch = takePendingLocked();
            }
            deliver(batch);
            if (done) return UA_STATUSCODE_GOOD;
            if (stop.stop_requested()) return UA_STATUSCODE_BADREQUESTCANCELLEDBYCLIENT;
        }
        return rc;
    }
#endif

    // Getters
    // Reachable from the public API on any thread while the worker mutates
    // config_/endpointUrl_/stats_/subscriptions_ under mutex_, so they lock too.
    // They are never called from inside a mutex_-holding impl method.
    ClientConfig getConfig() const { ServiceLock l(*this, ServiceLock::Unconditional); return config_; }
    void setConfig(const ClientConfig& cfg) { ServiceLock l(*this, ServiceLock::Unconditional); config_ = cfg; }
    std::string getEndpointUrl() const { ServiceLock l(*this, ServiceLock::Unconditional); return endpointUrl_; }
    Client::Statistics getStatistics() const { ServiceLock l(*this, ServiceLock::Unconditional); return stats_; }
    void resetStatistics() { ServiceLock l(*this, ServiceLock::Unconditional); stats_ = Client::Statistics{}; }
    std::vector<uint32_t> getSubscriptionIds() const {
        ServiceLock l(*this, ServiceLock::Unconditional);
        std::vector<uint32_t> ids;
        ids.reserve(subscriptions_.size());
        for (const auto& [id, _] : subscriptions_) {
            ids.push_back(id);
        }
        return ids;
    }
    std::string lastConnectDiagnostics() const {
        ServiceLock l(*this, ServiceLock::Unconditional);
        return lastConnectDiagnostics_;
    }

    // Communication log (own lock, never mutex_)
    std::vector<LogEntry> communicationLog(uint64_t afterSequence, size_t maxEntries) const {
        return log_.since(afterSequence, maxEntries);
    }
    void setCommunicationLogLevel(LogLevel level) noexcept { log_.setMinLevel(level); }

private:

#ifndef USE_OPEN62541
    ReferenceDescription createMockReference(uint32_t nodeId, const std::string& name, NodeClass nodeClass) {
        ReferenceDescription ref;
        ref.referenceTypeId = NodeId(0, static_cast<uint32_t>(ReferenceTypeId::Organizes));
        ref.isForward = true;
        ref.nodeId.nodeId = NodeId(0, nodeId);
        ref.browseName = QualifiedName{0, name};
        ref.displayName = LocalizedText{"", name};
        ref.nodeClass = nodeClass;
        return ref;
    }
#endif

#ifdef USE_OPEN62541
    static DateTime convertFromUADateTime(UA_DateTime dt) noexcept {
        return dateTimeFromUaTicks(dt);
    }

    // Counterpart of nodeToUA for all four identifier types (browse targets,
    // DataTypes, event SourceNode/ConditionId, NodeId values).
    static NodeId convertFromUANodeId(const UA_NodeId& nodeId) {
        switch (nodeId.identifierType) {
        case UA_NODEIDTYPE_NUMERIC:
            return NodeId(nodeId.namespaceIndex, nodeId.identifier.numeric);
        case UA_NODEIDTYPE_STRING:
            return NodeId(nodeId.namespaceIndex, safeUAString(nodeId.identifier.string));
        case UA_NODEIDTYPE_GUID: {
            const UA_Guid& ug = nodeId.identifier.guid;
            Guid g;
            g.data1 = ug.data1;
            g.data2 = ug.data2;
            g.data3 = ug.data3;
            std::memcpy(g.data4, ug.data4, 8);
            return NodeId(nodeId.namespaceIndex, g);
        }
        case UA_NODEIDTYPE_BYTESTRING: {
            const UA_ByteString& bs = nodeId.identifier.byteString;
            std::vector<uint8_t> bytes;
            if (bs.data && bs.length > 0) bytes.assign(bs.data, bs.data + bs.length);
            return NodeId(nodeId.namespaceIndex, std::move(bytes));
        }
        default:
            return NodeId();
        }
    }

    static LocalizedText convertFromUALocalizedText(const UA_LocalizedText& text) {
        return LocalizedText{uaString(text.locale), uaString(text.text)};
    }

    // Re-encode a structure open62541 already decoded (known ns0 types), so
    // every structured value reaches Swift as encoding id + binary body.
    ExtensionObject extensionObjectFromDecoded(const void* data, const UA_DataType* type) {
        ExtensionObject eo;
        eo.typeId = convertFromUANodeId(type->binaryEncodingId);
        UA_ByteString buf;
        UA_ByteString_init(&buf);
        if (UA_encodeBinary(data, type, &buf) == UA_STATUSCODE_GOOD && buf.data) {
            eo.body.assign(buf.data, buf.data + buf.length);
        }
        UA_ByteString_clear(&buf);
        return eo;
    }

    ExtensionObject convertFromUAExtensionObject(const UA_ExtensionObject& src) {
        if (src.encoding == UA_EXTENSIONOBJECT_DECODED ||
            src.encoding == UA_EXTENSIONOBJECT_DECODED_NODELETE) {
            if (src.content.decoded.type && src.content.decoded.data) {
                return extensionObjectFromDecoded(src.content.decoded.data, src.content.decoded.type);
            }
            return ExtensionObject{};
        }
        ExtensionObject eo;
        eo.typeId = convertFromUANodeId(src.content.encoded.typeId);
        eo.isXml = src.encoding == UA_EXTENSIONOBJECT_ENCODED_XML;
        const UA_ByteString& b = src.content.encoded.body;
        if (b.data && b.length > 0) {
            eo.body.assign(b.data, b.data + b.length);
        }
        return eo;
    }
    Variant convertFromUAVariant(const UA_Variant& value) {
        if (!value.data || !value.type) {
            return Variant();
        }

        // Array values: build the matching std::vector<T> for the common element
        // types so the UI shows the whole array, not just element[0]. Other
        // element types fall back to a std::vector<Variant> of per-element
        // scalar conversions (covers Guid/ByteString/StatusCode/QualifiedName…).
        if (!UA_Variant_isScalar(&value)) {
            Variant array = convertFromUAArray(value);
            // Matrix shape, only when it describes exactly this array.
            if (value.arrayDimensionsSize > 1 && value.arrayDimensions) {
                uint64_t product = 1;
                bool fits = true;
                for (size_t i = 0; i < value.arrayDimensionsSize && fits; ++i) {
                    product *= value.arrayDimensions[i];
                    fits = product <= value.arrayLength || value.arrayDimensions[i] == 0;
                }
                if (fits && product == value.arrayLength) {
                    array.setArrayDimensions(std::vector<uint32_t>(
                        value.arrayDimensions, value.arrayDimensions + value.arrayDimensionsSize));
                }
            }
            return array;
        }
        return convertFromUAScalar(value);
    }

    /// Builtin type id of a UA_DataType, nullopt for non-builtin types.
    static std::optional<BuiltinTypeId> builtinTypeOf(const UA_DataType* type) {
        if (!type) return std::nullopt;
        if (type->typeKind <= UA_DATATYPEKIND_DIAGNOSTICINFO) {
            return static_cast<BuiltinTypeId>(type->typeKind + 1);
        }
        if (type->typeKind == UA_DATATYPEKIND_ENUM) return BuiltinTypeId::Int32;
        if (type->typeKind == UA_DATATYPEKIND_STRUCTURE || type->typeKind == UA_DATATYPEKIND_OPTSTRUCT ||
            type->typeKind == UA_DATATYPEKIND_UNION) {
            return BuiltinTypeId::ExtensionObject;
        }
        return std::nullopt;
    }

    /// Builtin UA_DataType for a type id (UA_TYPES starts with the 25 builtins).
    static const UA_DataType* uaBuiltinType(BuiltinTypeId id) {
        const auto index = static_cast<size_t>(id) - 1;
        if (index > UA_TYPES_DIAGNOSTICINFO) return nullptr;
        const UA_DataType* type = &UA_TYPES[index];
        return type->typeKind == index ? type : nullptr;
    }

    Variant convertFromUAArray(const UA_Variant& value) {
        {
            const size_t n = value.arrayLength;
            if (value.type == &UA_TYPES[UA_TYPES_BOOLEAN]) {
                auto* p = static_cast<UA_Boolean*>(value.data);
                std::vector<bool> v; v.reserve(n);
                for (size_t i = 0; i < n; ++i) v.push_back(p[i] != 0);
                return Variant(std::move(v));
            } else if (value.type == &UA_TYPES[UA_TYPES_SBYTE]) {
                auto* p = static_cast<UA_SByte*>(value.data);
                return Variant(std::vector<int8_t>(p, p + n));
            } else if (value.type == &UA_TYPES[UA_TYPES_BYTE]) {
                auto* p = static_cast<UA_Byte*>(value.data);
                return Variant(std::vector<uint8_t>(p, p + n));
            } else if (value.type == &UA_TYPES[UA_TYPES_INT16]) {
                auto* p = static_cast<UA_Int16*>(value.data);
                return Variant(std::vector<int16_t>(p, p + n));
            } else if (value.type == &UA_TYPES[UA_TYPES_UINT16]) {
                auto* p = static_cast<UA_UInt16*>(value.data);
                return Variant(std::vector<uint16_t>(p, p + n));
            } else if (value.type == &UA_TYPES[UA_TYPES_INT32]) {
                auto* p = static_cast<UA_Int32*>(value.data);
                return Variant(std::vector<int32_t>(p, p + n));
            } else if (value.type == &UA_TYPES[UA_TYPES_UINT32]) {
                auto* p = static_cast<UA_UInt32*>(value.data);
                return Variant(std::vector<uint32_t>(p, p + n));
            } else if (value.type == &UA_TYPES[UA_TYPES_INT64]) {
                auto* p = static_cast<UA_Int64*>(value.data);
                return Variant(std::vector<int64_t>(p, p + n));
            } else if (value.type == &UA_TYPES[UA_TYPES_UINT64]) {
                auto* p = static_cast<UA_UInt64*>(value.data);
                return Variant(std::vector<uint64_t>(p, p + n));
            } else if (value.type == &UA_TYPES[UA_TYPES_FLOAT]) {
                auto* p = static_cast<UA_Float*>(value.data);
                return Variant(std::vector<float>(p, p + n));
            } else if (value.type == &UA_TYPES[UA_TYPES_DOUBLE]) {
                auto* p = static_cast<UA_Double*>(value.data);
                return Variant(std::vector<double>(p, p + n));
            } else if (value.type == &UA_TYPES[UA_TYPES_STRING]) {
                auto* p = static_cast<UA_String*>(value.data);
                std::vector<std::string> v; v.reserve(n);
                for (size_t i = 0; i < n; ++i) v.push_back(safeUAString(p[i]));
                return Variant(std::move(v));
            }
            // Generic fallback: wrap each element as a scalar Variant.
            std::vector<Variant> v; v.reserve(n);
            const size_t elemSize = value.type->memSize;
            auto* base = static_cast<uint8_t*>(value.data);
            for (size_t i = 0; i < n; ++i) {
                UA_Variant scalar;
                UA_Variant_init(&scalar);
                scalar.type = value.type;
                scalar.data = base + i * elemSize;   // non-owning view
                scalar.arrayLength = 0;
                scalar.storageType = UA_VARIANT_DATA_NODELETE;
                v.push_back(convertFromUAVariant(scalar));
            }
            Variant array(std::move(v));
            // Variant[] stays Variant[]; anything else is written back typed.
            array.setArrayElementType(value.type == &UA_TYPES[UA_TYPES_VARIANT]
                                          ? std::optional(BuiltinTypeId::Variant)
                                          : builtinTypeOf(value.type));
            return array;
        }
    }

    Variant convertFromUAScalar(const UA_Variant& value) {
        if (value.type == &UA_TYPES[UA_TYPES_BOOLEAN]) {
            return Variant(*static_cast<UA_Boolean*>(value.data) != 0);
        } else if (value.type == &UA_TYPES[UA_TYPES_SBYTE]) {
            return Variant(*static_cast<UA_SByte*>(value.data));
        } else if (value.type == &UA_TYPES[UA_TYPES_BYTE]) {
            return Variant(*static_cast<UA_Byte*>(value.data));
        } else if (value.type == &UA_TYPES[UA_TYPES_INT16]) {
            return Variant(*static_cast<UA_Int16*>(value.data));
        } else if (value.type == &UA_TYPES[UA_TYPES_UINT16]) {
            return Variant(*static_cast<UA_UInt16*>(value.data));
        } else if (value.type == &UA_TYPES[UA_TYPES_INT32]) {
            return Variant(*static_cast<UA_Int32*>(value.data));
        } else if (value.type == &UA_TYPES[UA_TYPES_UINT32]) {
            return Variant(*static_cast<UA_UInt32*>(value.data));
        } else if (value.type == &UA_TYPES[UA_TYPES_INT64]) {
            return Variant(*static_cast<UA_Int64*>(value.data));
        } else if (value.type == &UA_TYPES[UA_TYPES_UINT64]) {
            return Variant(*static_cast<UA_UInt64*>(value.data));
        } else if (value.type == &UA_TYPES[UA_TYPES_FLOAT]) {
            return Variant(*static_cast<UA_Float*>(value.data));
        } else if (value.type == &UA_TYPES[UA_TYPES_DOUBLE]) {
            return Variant(*static_cast<UA_Double*>(value.data));
        } else if (value.type == &UA_TYPES[UA_TYPES_STRING]) {
            UA_String* str = static_cast<UA_String*>(value.data);
            return Variant(safeUAString(*str));
        } else if (value.type == &UA_TYPES[UA_TYPES_LOCALIZEDTEXT]) {
            auto lt = static_cast<UA_LocalizedText*>(value.data);
            return Variant(convertFromUALocalizedText(*lt));
        } else if (value.type == &UA_TYPES[UA_TYPES_DATETIME]) {
            auto dt = *static_cast<UA_DateTime*>(value.data);
            return Variant(convertFromUADateTime(dt));
        } else if (value.type == &UA_TYPES[UA_TYPES_NODEID]) {
            auto id = static_cast<UA_NodeId*>(value.data);
            return Variant(convertFromUANodeId(*id));
        } else if (value.type == &UA_TYPES[UA_TYPES_BYTESTRING]) {
            auto bs = static_cast<UA_ByteString*>(value.data);
            std::vector<uint8_t> bytes;
            if (bs->data && bs->length > 0) {
                bytes.assign(bs->data, bs->data + bs->length);
            }
            return Variant(Variant::ByteString{std::move(bytes)});
        } else if (value.type == &UA_TYPES[UA_TYPES_STATUSCODE]) {
            auto sc = *static_cast<UA_StatusCode*>(value.data);
            return Variant(StatusCode{sc});
        } else if (value.type == &UA_TYPES[UA_TYPES_GUID]) {
            auto g = static_cast<UA_Guid*>(value.data);
            Guid guid;
            guid.data1 = g->data1;
            guid.data2 = g->data2;
            guid.data3 = g->data3;
            for (int i = 0; i < 8; ++i) guid.data4[i] = g->data4[i];
            return Variant(guid);
        } else if (value.type == &UA_TYPES[UA_TYPES_QUALIFIEDNAME]) {
            auto qn = static_cast<UA_QualifiedName*>(value.data);
            QualifiedName q;
            q.namespaceIndex = qn->namespaceIndex;
            q.name = safeUAString(qn->name);
            return Variant(q);
        } else if (value.type == &UA_TYPES[UA_TYPES_EXTENSIONOBJECT]) {
            return Variant(convertFromUAExtensionObject(*static_cast<UA_ExtensionObject*>(value.data)));
        } else if (value.type == &UA_TYPES[UA_TYPES_VARIANT]) {
            return convertFromUAVariant(*static_cast<UA_Variant*>(value.data));
        } else if (value.type == &UA_TYPES[UA_TYPES_DATAVALUE]) {
            auto dv = static_cast<UA_DataValue*>(value.data);
            return dv->hasValue ? convertFromUAVariant(dv->value) : Variant();
        } else if (value.type == &UA_TYPES[UA_TYPES_XMLELEMENT]) {
            return Variant(safeUAString(*static_cast<UA_String*>(value.data)));
        } else if (value.type == &UA_TYPES[UA_TYPES_EXPANDEDNODEID]) {
            auto en = static_cast<UA_ExpandedNodeId*>(value.data);
            ExpandedNodeId e;
            e.nodeId = convertFromUANodeId(en->nodeId);
            e.namespaceUri = safeUAString(en->namespaceUri);
            e.serverIndex = en->serverIndex;
            return Variant(e);
        } else if (value.type->typeKind == UA_DATATYPEKIND_ENUM) {
            return Variant(static_cast<int32_t>(*static_cast<UA_Int32*>(value.data)));
        } else if (value.type->typeKind == UA_DATATYPEKIND_STRUCTURE ||
                   value.type->typeKind == UA_DATATYPEKIND_OPTSTRUCT ||
                   value.type->typeKind == UA_DATATYPEKIND_UNION) {
            return Variant(extensionObjectFromDecoded(value.data, value.type));
        }
        return Variant();
    }

    DataValue convertFromUADataValue(const UA_DataValue* value) {
        DataValue dv;
        if (!value) {
            dv.status = StatusCode{StatusCode::BadUnexpectedError};
            return dv;
        }
        if (value->hasValue) {
            dv.value = convertFromUAVariant(value->value);
        }
        dv.status = StatusCode{value->status};
        // Full 100 ns precision (to the system_clock resolution); a zero
        // timestamp is "not set", not 1601.
        if (hasTimestamp(value->hasSourceTimestamp, value->sourceTimestamp)) {
            dv.sourceTimestamp = convertFromUADateTime(value->sourceTimestamp);
            if (value->hasSourcePicoseconds) dv.sourcePicoseconds = value->sourcePicoseconds;
        }
        if (hasTimestamp(value->hasServerTimestamp, value->serverTimestamp)) {
            dv.serverTimestamp = convertFromUADateTime(value->serverTimestamp);
            if (value->hasServerPicoseconds) dv.serverPicoseconds = value->serverPicoseconds;
        }
        return dv;
    }

    static void convertToUAVariant(const Variant& src, UA_Variant* dst) {
        std::visit([dst, &src](auto&& arg) {
            using T = std::decay_t<decltype(arg)>;
            if constexpr (std::is_same_v<T, std::monostate>) {
                // Empty variant — leave dst as initialized-but-empty
            } else if constexpr (std::is_same_v<T, bool>) {
                UA_Boolean val = arg;
                UA_Variant_setScalarCopy(dst, &val, &UA_TYPES[UA_TYPES_BOOLEAN]);
            } else if constexpr (std::is_same_v<T, int8_t>) {
                UA_SByte val = arg;
                UA_Variant_setScalarCopy(dst, &val, &UA_TYPES[UA_TYPES_SBYTE]);
            } else if constexpr (std::is_same_v<T, uint8_t>) {
                UA_Byte val = arg;
                UA_Variant_setScalarCopy(dst, &val, &UA_TYPES[UA_TYPES_BYTE]);
            } else if constexpr (std::is_same_v<T, int16_t>) {
                UA_Int16 val = arg;
                UA_Variant_setScalarCopy(dst, &val, &UA_TYPES[UA_TYPES_INT16]);
            } else if constexpr (std::is_same_v<T, uint16_t>) {
                UA_UInt16 val = arg;
                UA_Variant_setScalarCopy(dst, &val, &UA_TYPES[UA_TYPES_UINT16]);
            } else if constexpr (std::is_same_v<T, int32_t>) {
                UA_Int32 val = arg;
                UA_Variant_setScalarCopy(dst, &val, &UA_TYPES[UA_TYPES_INT32]);
            } else if constexpr (std::is_same_v<T, uint32_t>) {
                UA_UInt32 val = arg;
                UA_Variant_setScalarCopy(dst, &val, &UA_TYPES[UA_TYPES_UINT32]);
            } else if constexpr (std::is_same_v<T, int64_t>) {
                UA_Int64 val = arg;
                UA_Variant_setScalarCopy(dst, &val, &UA_TYPES[UA_TYPES_INT64]);
            } else if constexpr (std::is_same_v<T, uint64_t>) {
                UA_UInt64 val = arg;
                UA_Variant_setScalarCopy(dst, &val, &UA_TYPES[UA_TYPES_UINT64]);
            } else if constexpr (std::is_same_v<T, float>) {
                UA_Float val = arg;
                UA_Variant_setScalarCopy(dst, &val, &UA_TYPES[UA_TYPES_FLOAT]);
            } else if constexpr (std::is_same_v<T, double>) {
                UA_Double val = arg;
                UA_Variant_setScalarCopy(dst, &val, &UA_TYPES[UA_TYPES_DOUBLE]);
            } else if constexpr (std::is_same_v<T, std::string>) {
                UA_String str = UA_STRING_ALLOC(arg.c_str());
                UA_Variant_setScalarCopy(dst, &str, &UA_TYPES[UA_TYPES_STRING]);
                UA_String_clear(&str);
            } else if constexpr (std::is_same_v<T, DateTime>) {
                UA_DateTime val = uaTicksFromDateTime(arg);
                UA_Variant_setScalarCopy(dst, &val, &UA_TYPES[UA_TYPES_DATETIME]);
            } else if constexpr (std::is_same_v<T, Variant::ByteString>) {
                UA_ByteString bs;
                UA_ByteString_init(&bs);
                if (!arg.data.empty()) {
                    bs.length = arg.data.size();
                    bs.data = static_cast<UA_Byte*>(UA_malloc(bs.length));
                    if (bs.data) {
                        std::memcpy(bs.data, arg.data.data(), bs.length);
                    } else {
                        bs.length = 0;
                    }
                }
                UA_Variant_setScalarCopy(dst, &bs, &UA_TYPES[UA_TYPES_BYTESTRING]);
                UA_ByteString_clear(&bs);
            } else if constexpr (std::is_same_v<T, NodeId>) {
                UA_NodeId id = nodeToUA(arg);
                UA_Variant_setScalarCopy(dst, &id, &UA_TYPES[UA_TYPES_NODEID]);
                UA_NodeId_clear(&id);
            } else if constexpr (std::is_same_v<T, Guid>) {
                UA_Guid g;
                g.data1 = arg.data1; g.data2 = arg.data2; g.data3 = arg.data3;
                std::memcpy(g.data4, arg.data4, 8);
                UA_Variant_setScalarCopy(dst, &g, &UA_TYPES[UA_TYPES_GUID]);
            } else if constexpr (std::is_same_v<T, StatusCode>) {
                UA_StatusCode sc = arg.code;
                UA_Variant_setScalarCopy(dst, &sc, &UA_TYPES[UA_TYPES_STATUSCODE]);
            } else if constexpr (std::is_same_v<T, QualifiedName>) {
                UA_QualifiedName qn;
                qn.namespaceIndex = arg.namespaceIndex;
                qn.name = UA_STRING_ALLOC(arg.name.c_str());
                UA_Variant_setScalarCopy(dst, &qn, &UA_TYPES[UA_TYPES_QUALIFIEDNAME]);
                UA_QualifiedName_clear(&qn);
            } else if constexpr (std::is_same_v<T, LocalizedText>) {
                UA_LocalizedText lt;
                lt.locale = UA_STRING_ALLOC(arg.locale.c_str());
                lt.text = UA_STRING_ALLOC(arg.text.c_str());
                UA_Variant_setScalarCopy(dst, &lt, &UA_TYPES[UA_TYPES_LOCALIZEDTEXT]);
                UA_LocalizedText_clear(&lt);
            } else if constexpr (std::is_same_v<T, ExtensionObject>) {
                UA_ExtensionObject eo;
                toUAExtensionObject(arg, &eo);
                UA_Variant_setScalarCopy(dst, &eo, &UA_TYPES[UA_TYPES_EXTENSIONOBJECT]);
                UA_ExtensionObject_clear(&eo);
            } else if constexpr (std::is_same_v<T, ExpandedNodeId>) {
                // Without this branch the value went out as an empty Variant
                // and the server stored null.
                UA_ExpandedNodeId en;
                UA_ExpandedNodeId_init(&en);
                en.nodeId = nodeToUA(arg.nodeId);
                if (!arg.namespaceUri.empty()) en.namespaceUri = UA_STRING_ALLOC(arg.namespaceUri.c_str());
                en.serverIndex = arg.serverIndex;
                UA_Variant_setScalarCopy(dst, &en, &UA_TYPES[UA_TYPES_EXPANDEDNODEID]);
                UA_ExpandedNodeId_clear(&en);
            }
            // Array variants: marshal the common skalare element types as
            // 1-D UA_Variant arrays via UA_Variant_setArrayCopy. Strings need
            // a tiny indirection because std::vector<std::string> is not
            // memory-compatible with UA_String[].
            else if constexpr (std::is_same_v<T, std::vector<bool>>) {
                // std::vector<bool> is a bit-packed proxy and std::vector<UA_Boolean>
                // is *also* bit-packed when UA_Boolean is typedef'd to bool on Apple
                // Clang. Use a plain malloc'd UA_Boolean[] so we get a contiguous
                // pointer for UA_Variant_setArrayCopy.
                const size_t n = arg.size();
                UA_Boolean* buf = static_cast<UA_Boolean*>(UA_malloc(n));
                if (buf) {
                    for (size_t i = 0; i < n; ++i) buf[i] = arg[i] ? UA_TRUE : UA_FALSE;
                    UA_Variant_setArrayCopy(dst, buf, n, &UA_TYPES[UA_TYPES_BOOLEAN]);
                    UA_free(buf);
                }
            } else if constexpr (std::is_same_v<T, std::vector<int8_t>>) {
                UA_Variant_setArrayCopy(dst, arg.data(), arg.size(), &UA_TYPES[UA_TYPES_SBYTE]);
            } else if constexpr (std::is_same_v<T, std::vector<uint8_t>>) {
                UA_Variant_setArrayCopy(dst, arg.data(), arg.size(), &UA_TYPES[UA_TYPES_BYTE]);
            } else if constexpr (std::is_same_v<T, std::vector<int16_t>>) {
                UA_Variant_setArrayCopy(dst, arg.data(), arg.size(), &UA_TYPES[UA_TYPES_INT16]);
            } else if constexpr (std::is_same_v<T, std::vector<uint16_t>>) {
                UA_Variant_setArrayCopy(dst, arg.data(), arg.size(), &UA_TYPES[UA_TYPES_UINT16]);
            } else if constexpr (std::is_same_v<T, std::vector<int32_t>>) {
                UA_Variant_setArrayCopy(dst, arg.data(), arg.size(), &UA_TYPES[UA_TYPES_INT32]);
            } else if constexpr (std::is_same_v<T, std::vector<uint32_t>>) {
                UA_Variant_setArrayCopy(dst, arg.data(), arg.size(), &UA_TYPES[UA_TYPES_UINT32]);
            } else if constexpr (std::is_same_v<T, std::vector<int64_t>>) {
                UA_Variant_setArrayCopy(dst, arg.data(), arg.size(), &UA_TYPES[UA_TYPES_INT64]);
            } else if constexpr (std::is_same_v<T, std::vector<uint64_t>>) {
                UA_Variant_setArrayCopy(dst, arg.data(), arg.size(), &UA_TYPES[UA_TYPES_UINT64]);
            } else if constexpr (std::is_same_v<T, std::vector<float>>) {
                UA_Variant_setArrayCopy(dst, arg.data(), arg.size(), &UA_TYPES[UA_TYPES_FLOAT]);
            } else if constexpr (std::is_same_v<T, std::vector<double>>) {
                UA_Variant_setArrayCopy(dst, arg.data(), arg.size(), &UA_TYPES[UA_TYPES_DOUBLE]);
            } else if constexpr (std::is_same_v<T, std::vector<std::string>>) {
                // Build a contiguous array of UA_String, then setArrayCopy
                // does a deep copy that includes the data pointers.
                std::vector<UA_String> buf(arg.size());
                for (size_t i = 0; i < arg.size(); ++i) {
                    buf[i] = UA_STRING_ALLOC(arg[i].c_str());
                }
                UA_Variant_setArrayCopy(dst, buf.data(), buf.size(), &UA_TYPES[UA_TYPES_STRING]);
                for (auto& s : buf) UA_String_clear(&s);
            }
            else if constexpr (std::is_same_v<T, std::vector<DateTime>>) {
                std::vector<UA_DateTime> buf; buf.reserve(arg.size());
                for (const auto& tp : arg) buf.push_back(uaTicksFromDateTime(tp));
                UA_Variant_setArrayCopy(dst, buf.data(), buf.size(), &UA_TYPES[UA_TYPES_DATETIME]);
            } else if constexpr (std::is_same_v<T, std::vector<NodeId>>) {
                std::vector<UA_NodeId> buf; buf.reserve(arg.size());
                for (const auto& n : arg) buf.push_back(nodeToUA(n));
                UA_Variant_setArrayCopy(dst, buf.data(), buf.size(), &UA_TYPES[UA_TYPES_NODEID]);
                for (auto& n : buf) UA_NodeId_clear(&n);
            } else if constexpr (std::is_same_v<T, std::vector<Variant>>) {
                // A typed element array (DateTime[], Guid[] …) when the element
                // type is known, else Variant[]. Only an untyped array guesses
                // ExtensionObject[] from its elements: an explicit Variant[]
                // (read from the server as such) must go back as Variant[].
                const auto elementType = src.arrayElementType();
                const bool explicitVariant = elementType == BuiltinTypeId::Variant;
                const UA_DataType* typed = elementType && !explicitVariant
                    ? uaBuiltinType(*elementType) : nullptr;
                if (typed && setTypedArray(arg, typed, dst)) return;
                bool allExt = !explicitVariant && !arg.empty();
                for (const auto& el : arg) allExt = allExt && el.template is<ExtensionObject>();
                if (allExt) {
                    std::vector<UA_ExtensionObject> buf(arg.size());
                    for (size_t i = 0; i < arg.size(); ++i) {
                        toUAExtensionObject(arg[i].template get<ExtensionObject>(), &buf[i]);
                    }
                    UA_Variant_setArrayCopy(dst, buf.data(), buf.size(), &UA_TYPES[UA_TYPES_EXTENSIONOBJECT]);
                    for (auto& eo : buf) UA_ExtensionObject_clear(&eo);
                } else {
                    std::vector<UA_Variant> buf(arg.size());
                    for (size_t i = 0; i < arg.size(); ++i) {
                        UA_Variant_init(&buf[i]);
                        convertToUAVariant(arg[i], &buf[i]);
                    }
                    UA_Variant_setArrayCopy(dst, buf.data(), buf.size(), &UA_TYPES[UA_TYPES_VARIANT]);
                    for (auto& v : buf) UA_Variant_clear(&v);
                }
            }
        }, src.rawValue());

        // Matrix shape travels with the array (UA_Variant_setArrayCopy does
        // not set it); a mismatching shape is dropped rather than sent.
        const auto& dims = src.arrayDimensions();
        if (dims.size() > 1 && dst->data && !UA_Variant_isScalar(dst)) {
            uint64_t product = 1;
            for (uint32_t d : dims) product *= d;
            if (product == dst->arrayLength) {
                void* copy = nullptr;
                if (UA_Array_copy(dims.data(), dims.size(), &copy, &UA_TYPES[UA_TYPES_UINT32]) == UA_STATUSCODE_GOOD) {
                    dst->arrayDimensions = static_cast<UA_UInt32*>(copy);
                    dst->arrayDimensionsSize = dims.size();
                }
            }
        }
    }

    /// Every element converted to a scalar of exactly `type`, copied into one
    /// typed array owned by `dst`. False (dst untouched) on any mismatch.
    static bool setTypedArray(const std::vector<Variant>& elements, const UA_DataType* type, UA_Variant* dst) {
        void* buffer = UA_Array_new(elements.size(), type);
        if (!buffer) return false;
        auto* bytes = static_cast<uint8_t*>(buffer);
        for (size_t i = 0; i < elements.size(); ++i) {
            UA_Variant scalar;
            UA_Variant_init(&scalar);
            convertToUAVariant(elements[i], &scalar);
            const bool matches = scalar.type == type && UA_Variant_isScalar(&scalar) && scalar.data;
            if (matches) UA_copy(scalar.data, bytes + i * type->memSize, type);
            UA_Variant_clear(&scalar);
            if (!matches) {
                UA_Array_delete(buffer, elements.size(), type);
                return false;
            }
        }
        UA_Variant_setArray(dst, buffer, elements.size(), type);
        return true;
    }

    UA_Client* client_ = nullptr;
    UA_UInt32 requestTimeoutMs_ = 5000;  // service timeout restored after connect/disconnect

    // Session identity for resume detection (owned UA_NodeId, under mutex_).
    UA_NodeId sessionToken_ = UA_NODEID_NULL;
    bool hasSessionToken_ = false;
    UA_StatusCode lastConnectStatus_ = UA_STATUSCODE_GOOD;
#endif

    ClientConfig config_;
    std::string endpointUrl_;
    std::atomic<bool> connected_{false};
    std::atomic<bool> running_{false};

    // mutex_ serializes every open62541 call (see Threading model above).
    mutable std::mutex mutex_;
    // Service calls waiting for mutex_; the worker yields while > 0.
    mutable std::atomic<int> pendingCalls_{0};
    // Wakes the worker (pending calls drained, retry, stop). Never held while
    // acquiring mutex_; lock order is mutex_ → loopMutex_ only.
    mutable std::mutex loopMutex_;
    mutable std::condition_variable_any loopCv_;
    // Serializes runAsync/stopAsync.
    std::mutex threadMutex_;
    std::jthread worker_;
    /// Id of the running worker (lock-free; read by isWorkerThread()).
    std::atomic<std::thread::id> workerThreadId_{};

    // Auto-reconnect bookkeeping. The state callback marks an unexpected drop,
    // the worker performs the backoff-delayed, sliced reconnect.
    std::atomic<bool> auto_reconnect_enabled_{true};
    std::atomic<bool> reconnect_pending_{false};
    /// Set after consecutive missed keepalives: close the silent channel first.
    std::atomic<bool> force_reconnect_{false};
    std::atomic<bool> retryNow_{false};
    std::atomic<uint32_t> reconnect_backoff_ms_{1000};
    std::atomic<uint32_t> reconnect_attempt_{0};
    std::atomic<uint32_t> inactivityStrikes_{0};
    std::atomic<int64_t> lastInactivityMs_{0};

    // Reverse connect (worker re-listens instead of dialing out).
    bool reverseMode_ = false;
    uint16_t reversePort_ = 0;
    std::vector<std::string> reverseHosts_;
    uint32_t reverseTimeoutMs_ = 60000;
    std::string reverseExpectedUri_;       // empty = any server is accepted
    bool reverseServerVerified_ = false;   // this attempt's peer matched reverseExpectedUri_
    std::atomic<bool> reverseCancel_{false};
    std::atomic<bool> reverseWaiting_{false};   // connectReverse() is running

    // Members below are only touched under mutex_ (incl. open62541 callbacks).
    bool activationPending_ = false;
    bool userDisconnecting_ = false;
    int suppressSubscriptionDeletes_ = 0;
    std::map<uint32_t, SubscriptionInfo> subscriptions_;
    std::unordered_map<ItemContext*, std::unique_ptr<ItemContext>> itemContexts_;
    std::vector<std::pair<uint32_t, std::vector<DataChangeNotification>>> pendingData_;
    std::vector<std::pair<uint32_t, std::vector<EventNotification>>> pendingEvents_;
    std::vector<SessionEvent> pendingSessionEvents_;
    std::vector<SubscriptionStatusEvent> pendingSubEvents_;
    /// (subscription, status): Bad = known lost, Good = probe it.
    std::vector<std::pair<uint32_t, uint32_t>> pendingSubChecks_;
    /// BadNoSubscription faults already looked at, and the probe pause.
    static constexpr int64_t kFaultProbeMinBackoffMs = 1000;
    static constexpr int64_t kFaultProbeMaxBackoffMs = 30000;
    uint64_t seenNoSubscriptionFaults_ = 0;
    int64_t lastFaultProbeMs_ = 0;
    int64_t nextFaultProbeMs_ = 0;
    int64_t faultProbeBackoffMs_ = 0;
    uint32_t nextSubscriptionId_ = 1;
    uint32_t nextMonitoredItemId_ = 1;
    uint64_t connectLogMark_ = 0;
    std::string lastConnectDiagnostics_;

    std::atomic<uint64_t> historyGeneration_{0};

    ConnectionStateCallback connectionCallback_;
    DataChangeCallback dataChangeCallback_;
    EventCallback eventCallback_;
    ErrorCallback errorCallback_;
    SessionEventCallback sessionEventCallback_;
    SubscriptionStatusCallback subscriptionStatusCallback_;

    mutable Client::Statistics stats_;

    // UA_Client_delete in the destructor body may still log; members are
    // destroyed only after that body.
    mutable LogBuffer log_{kCommunicationLogCapacity};
};

// Client Implementation (Public Interface)

Client::Client() : impl_(std::make_unique<ClientImpl>()) {}

Client::Client(const ClientConfig& config) : impl_(std::make_unique<ClientImpl>(config)) {}

Client::~Client() = default;

Client::Client(Client&&) noexcept = default;
Client& Client::operator=(Client&&) noexcept = default;

void Client::setConfig(const ClientConfig& config) {
    impl_->setConfig(config);
}

ClientConfig Client::getConfig() const {
    return impl_->getConfig();
}

Result<void> Client::connect(const std::string& endpointUrl) {
    return impl_->connect(endpointUrl);
}

Result<void> Client::connectReverse(uint16_t port, const std::vector<std::string>& listenHosts,
                                    uint32_t timeoutMs, const std::string& expectedServerUri) {
    return impl_->connectReverse(port, listenHosts, timeoutMs, expectedServerUri);
}

void Client::cancelReverseConnect() noexcept {
    impl_->cancelReverseConnect();
}

Result<void> Client::disconnect() {
    return impl_->disconnect();
}

bool Client::isConnected() const noexcept {
    return impl_->isConnected();
}

void Client::retryReconnect() {
    impl_->retryReconnect();
}

std::string Client::getEndpointUrl() const {
    return impl_->getEndpointUrl();
}

Result<ServerInfo> Client::getServerInfo() const {
    return impl_->getServerInfo();
}

std::string Client::lastConnectDiagnostics() const {
    return impl_->lastConnectDiagnostics();
}

std::vector<LogEntry> Client::communicationLog(uint64_t afterSequence, size_t maxEntries) const {
    return impl_->communicationLog(afterSequence, maxEntries);
}

void Client::setCommunicationLogLevel(LogLevel level) noexcept {
    impl_->setCommunicationLogLevel(level);
}

std::vector<LogEntry> Client::discoveryLog(uint64_t afterSequence) {
    return discoveryLogBuffer().since(afterSequence, 0);
}

Result<BrowseResult> Client::browse(const BrowseDescription& description) {
    return impl_->browse(description);
}

Result<BrowseResult> Client::browseNext(const std::vector<uint8_t>& continuationPoint) {
    return impl_->browseNextImpl(continuationPoint);
}

Result<BrowseResult> Client::browseAll(const BrowseDescription& description, size_t maxReferences) {
    return impl_->browseAll(description, maxReferences);
}

void Client::releaseContinuationPoint(const std::vector<uint8_t>& continuationPoint) {
    impl_->releaseContinuationPoint(continuationPoint);
}

Result<std::vector<BrowseResult>> Client::browseMultiple(const std::vector<BrowseDescription>& descriptions) {
    // 1:1 with the input: a failed browse keeps its slot with the Bad status.
    std::vector<BrowseResult> results;
    results.reserve(descriptions.size());
    for (const auto& desc : descriptions) {
        auto result = impl_->browse(desc);
        if (result) {
            results.push_back(std::move(result).value());
        } else {
            BrowseResult failed;
            failed.status = result.status();
            results.push_back(std::move(failed));
        }
    }
    return Result<std::vector<BrowseResult>>(std::move(results));
}

Result<std::vector<BrowseResult>> Client::browseMultiple(const std::vector<BrowseDescription>& descriptions,
                                                         uint32_t maxReferencesPerNode, uint32_t maxTotalPerNode,
                                                         uint32_t maxNodesPerBrowse) {
    return impl_->browseMultiple(descriptions, maxReferencesPerNode, maxTotalPerNode, maxNodesPerBrowse);
}

Result<std::vector<NodeId>> Client::translateBrowsePath(const NodeId& startNode, const std::vector<QualifiedName>& path) {
    auto results = impl_->translateBrowsePaths(startNode, {path}, 0);
    if (!results) return Result<std::vector<NodeId>>(results.status(), results.errorMessage());
    auto all = std::move(results).value();
    if (all.empty()) return Result<std::vector<NodeId>>(StatusCode{StatusCode::BadUnexpectedError});
    if (all[0].status.isBad()) {
        return Result<std::vector<NodeId>>(all[0].status, "TranslateBrowsePathsToNodeIds failed");
    }
    return Result<std::vector<NodeId>>(std::move(all[0].targets));
}

Result<std::vector<BrowsePathResult>> Client::translateBrowsePaths(const NodeId& startNode,
                                                                   const std::vector<std::vector<QualifiedName>>& paths,
                                                                   uint32_t maxPerCall) {
    return impl_->translateBrowsePaths(startNode, paths, maxPerCall);
}

Result<std::vector<ReferenceDescription>> Client::browseChildren(const NodeId& nodeId) {
    BrowseDescription desc;
    desc.nodeId = nodeId;
    desc.browseDirection = BrowseDirection::Forward;
    // i=31 References = the root of all reference types → browse every reference.
    desc.referenceTypeId = NodeId(0, 31);
    desc.includeSubtypes = true;
    auto result = impl_->browseAll(desc, 0);
    if (!result) return Result<std::vector<ReferenceDescription>>(result.status(), result.errorMessage());
    return Result<std::vector<ReferenceDescription>>(std::move(std::move(result).value().references));
}

Result<std::vector<ReferenceDescription>> Client::browseReferences(const NodeId& nodeId, BrowseDirection direction) {
    BrowseDescription desc;
    desc.nodeId = nodeId;
    desc.browseDirection = direction;
    // i=31 References = all reference types.
    desc.referenceTypeId = NodeId(0, 31);
    desc.includeSubtypes = true;
    auto result = impl_->browseAll(desc, 0);
    if (!result) return Result<std::vector<ReferenceDescription>>(result.status(), result.errorMessage());
    return Result<std::vector<ReferenceDescription>>(std::move(std::move(result).value().references));
}

Result<DataValue> Client::readValue(const NodeId& nodeId) {
    return impl_->readValue(nodeId);
}

Result<std::vector<DataValue>> Client::readValues(const std::vector<NodeId>& nodeIds) {
#ifdef USE_OPEN62541
    return impl_->readValuesImpl(nodeIds);
#else
    std::vector<DataValue> values;
    for (const auto& nodeId : nodeIds) {
        auto result = impl_->readValue(nodeId);
        DataValue dv;
        if (result) dv = result.value(); else dv.status = result.status();
        values.push_back(std::move(dv));
    }
    return Result<std::vector<DataValue>>(std::move(values));
#endif
}

Result<DataValue> Client::readAttribute(const NodeId& nodeId, AttributeId attributeId) {
    return impl_->readAttribute(nodeId, attributeId);
}

Result<DataValue> Client::readAttribute(const NodeId& nodeId, AttributeId attributeId, const std::string& indexRange) {
    return impl_->readAttribute(nodeId, attributeId, indexRange);
}

Result<std::vector<DataValue>> Client::readAttributeBatch(const std::vector<std::pair<NodeId, AttributeId>>& items) {
#ifdef USE_OPEN62541
    return impl_->readAttributeBatchImpl(items);
#else
    std::vector<DataValue> values;
    for (const auto& [nodeId, attributeId] : items) {
        auto result = impl_->readAttribute(nodeId, attributeId);
        DataValue dv;
        if (result) dv = result.value(); else dv.status = result.status();
        values.push_back(std::move(dv));
    }
    return Result<std::vector<DataValue>>(std::move(values));
#endif
}

Result<std::vector<DataValue>> Client::readAttributes(const NodeId& nodeId, const std::vector<AttributeId>& attributeIds) {
    // One Read request, results 1:1 with attributeIds.
    std::vector<std::pair<NodeId, AttributeId>> items;
    items.reserve(attributeIds.size());
    for (const auto& attributeId : attributeIds) items.emplace_back(nodeId, attributeId);
    return readAttributeBatch(items);
}

Result<NodeInfo> Client::readNodeInfo(const NodeId& nodeId) {
    return impl_->readNodeInfo(nodeId);
}

Result<std::vector<NodeInfo>> Client::readNodeInfoMultiple(const std::vector<NodeId>& nodeIds) {
    // 1:1 with the input; a failed node keeps its NodeId and stays otherwise empty.
    std::vector<NodeInfo> infos;
    infos.reserve(nodeIds.size());
    for (const auto& nodeId : nodeIds) {
        auto result = impl_->readNodeInfo(nodeId);
        if (result) {
            infos.push_back(std::move(result).value());
        } else {
            NodeInfo failed;
            failed.nodeId = nodeId;
            infos.push_back(std::move(failed));
        }
    }
    return Result<std::vector<NodeInfo>>(std::move(infos));
}

Result<void> Client::writeValue(const NodeId& nodeId, const Variant& value) {
    return impl_->writeValue(nodeId, value);
}

Result<std::vector<StatusCode>> Client::writeValues(const std::vector<std::pair<NodeId, Variant>>& values) {
#ifdef USE_OPEN62541
    return impl_->writeValuesImpl(values);
#else
    std::vector<StatusCode> results;
    for (const auto& [nodeId, value] : values) {
        auto result = impl_->writeValue(nodeId, value);
        results.push_back(result ? StatusCode{StatusCode::Good} : result.status());
    }
    return Result<std::vector<StatusCode>>(std::move(results));
#endif
}

Result<void> Client::writeAttribute(const NodeId& nodeId, AttributeId attributeId, const DataValue& value) {
    WriteValue wv;
    wv.nodeId = nodeId;
    wv.attributeId = attributeId;
    wv.value = value;
    auto results = writeAttributes({wv});
    if (!results) return Result<void>(results.status(), results.errorMessage());
    const StatusCode status = results.value().empty() ? StatusCode{StatusCode::BadUnexpectedError}
                                                      : results.value().front();
    if (!status.isGood()) return Result<void>(status);
    return Result<void>();
}

Result<std::vector<StatusCode>> Client::writeAttributes(const std::vector<WriteValue>& writeValues) {
#ifdef USE_OPEN62541
    return impl_->writeAttributesImpl(writeValues);
#else
    std::vector<StatusCode> results;
    for (const auto& wv : writeValues) {
        if (wv.attributeId != AttributeId::Value) {
            results.push_back(StatusCode{StatusCode::BadNotSupported});
            continue;
        }
        auto result = impl_->writeValue(wv.nodeId, wv.value.value);
        results.push_back(result ? StatusCode{StatusCode::Good} : result.status());
    }
    return Result<std::vector<StatusCode>>(std::move(results));
#endif
}

Result<MethodInfo> Client::getMethodInfo(const NodeId& objectId, const NodeId& methodId) {
    return impl_->getMethodInfo(objectId, methodId);
}

Result<CallMethodResult> Client::acknowledgeCondition(const NodeId& conditionId,
                                                      const std::vector<uint8_t>& eventId,
                                                      const std::string& comment,
                                                      bool confirm) {
    return impl_->acknowledgeCondition(conditionId, eventId, comment, confirm);
}

Result<CallMethodResult> Client::addConditionComment(const NodeId& conditionId,
                                                     const std::vector<uint8_t>& eventId,
                                                     const std::string& comment) {
    return impl_->addConditionComment(conditionId, eventId, comment);
}

Result<CallMethodResult> Client::setConditionEnabled(const NodeId& conditionId, bool enable) {
    return impl_->setConditionEnabled(conditionId, enable);
}

Result<CallMethodResult> Client::shelveCondition(const NodeId& conditionId, int action, double duration) {
    return impl_->shelveCondition(conditionId, action, duration);
}

Result<CallMethodResult> Client::callMethod(const NodeId& objectId, const NodeId& methodId,
                                             const std::vector<Variant>& inputs) {
    return impl_->callMethod(objectId, methodId, inputs);
}

Result<std::vector<CallMethodResult>> Client::callMethods(const std::vector<CallMethodRequest>& requests) {
    // 1:1 with the input; a failed call keeps its slot with the Bad status.
    std::vector<CallMethodResult> results;
    results.reserve(requests.size());
    for (const auto& req : requests) {
        auto result = impl_->callMethod(req.objectId, req.methodId, req.inputArguments);
        if (result) {
            results.push_back(std::move(result).value());
        } else {
            CallMethodResult failed;
            failed.status = result.status();
            results.push_back(std::move(failed));
        }
    }
    return Result<std::vector<CallMethodResult>>(std::move(results));
}

Result<uint32_t> Client::createSubscription(const SubscriptionParameters& params) {
    auto result = impl_->createSubscription(params);
    if (!result) return Result<uint32_t>(result.status(), result.errorMessage());
    return Result<uint32_t>(result.value().subscriptionId);
}

Result<SubscriptionInfo> Client::createSubscriptionDetailed(const SubscriptionParameters& params) {
    return impl_->createSubscription(params);
}

Result<void> Client::deleteSubscription(uint32_t subscriptionId) {
    return impl_->deleteSubscription(subscriptionId);
}

Result<SubscriptionInfo> Client::modifySubscription(uint32_t subscriptionId, const SubscriptionParameters& params) {
    return impl_->modifySubscription(subscriptionId, params);
}

Result<void> Client::setPublishingMode(uint32_t subscriptionId, bool enabled) {
#ifdef USE_OPEN62541
    return impl_->setPublishingModeImpl(subscriptionId, enabled);
#else
    (void)subscriptionId; (void)enabled;
    return Result<void>(StatusCode{StatusCode::BadServiceUnsupported},
                        "setPublishingMode requires open62541");
#endif
}

std::vector<uint32_t> Client::getSubscriptionIds() const {
    return impl_->getSubscriptionIds();
}

Result<SubscriptionParameters> Client::getSubscriptionParameters(uint32_t subscriptionId) const {
    auto info = impl_->getSubscriptionInfo(subscriptionId);
    if (!info) return Result<SubscriptionParameters>(info.status(), info.errorMessage());
    return Result<SubscriptionParameters>(info.value().requested);
}

Result<SubscriptionInfo> Client::getSubscriptionInfo(uint32_t subscriptionId) const {
    return impl_->getSubscriptionInfo(subscriptionId);
}

std::vector<SubscriptionInfo> Client::getSubscriptions() const {
    return impl_->getSubscriptions();
}

Result<MonitoredItemCreateResult> Client::createMonitoredItem(uint32_t subscriptionId,
                                                               const MonitoredItemCreateRequest& request) {
    return impl_->createMonitoredItem(subscriptionId, request);
}

Result<std::vector<MonitoredItemCreateResult>> Client::createMonitoredItems(
    uint32_t subscriptionId,
    const std::vector<MonitoredItemCreateRequest>& requests,
    uint32_t maxPerCall) {
    return impl_->createMonitoredItems(subscriptionId, requests, maxPerCall);
}

Result<void> Client::deleteMonitoredItem(uint32_t subscriptionId, uint32_t monitoredItemId) {
#ifdef USE_OPEN62541
    return impl_->deleteMonitoredItemImpl(subscriptionId, monitoredItemId);
#else
    (void)subscriptionId; (void)monitoredItemId;
    return Result<void>(StatusCode{StatusCode::BadServiceUnsupported},
                        "deleteMonitoredItem requires USE_OPEN62541");
#endif
}

Result<std::vector<StatusCode>> Client::deleteMonitoredItems(uint32_t subscriptionId,
                                                              const std::vector<uint32_t>& monitoredItemIds,
                                                              uint32_t maxPerCall) {
    return impl_->deleteMonitoredItems(subscriptionId, monitoredItemIds, maxPerCall);
}

Result<void> Client::setMonitoringMode(uint32_t subscriptionId, uint32_t monitoredItemId, MonitoringMode mode) {
#ifdef USE_OPEN62541
    return impl_->setMonitoringModeImpl(subscriptionId, monitoredItemId, mode);
#else
    (void)subscriptionId; (void)monitoredItemId; (void)mode;
    return Result<void>(StatusCode{StatusCode::BadServiceUnsupported},
                        "setMonitoringMode requires USE_OPEN62541");
#endif
}

Result<MonitoredItemCreateResult> Client::modifyMonitoredItem(uint32_t subscriptionId, uint32_t monitoredItemId,
                                                               const MonitoringParameters& params) {
#ifdef USE_OPEN62541
    return impl_->modifyMonitoredItemImpl(subscriptionId, monitoredItemId, params);
#else
    (void)subscriptionId; (void)monitoredItemId; (void)params;
    return Result<MonitoredItemCreateResult>(
        StatusCode{StatusCode::BadServiceUnsupported},
        "modifyMonitoredItem requires USE_OPEN62541");
#endif
}

Result<MonitoredItemCreateResult> Client::createEventMonitor(uint32_t subscriptionId, const NodeId& nodeId,
                                                              const EventFilter& filter,
                                                              const MonitoringParameters& params) {
    return impl_->createEventMonitor(subscriptionId, nodeId, filter, params);
}

Result<std::vector<HistoryReadResult>> Client::readHistory(const std::vector<HistoryReadValueId>& nodesToRead,
                                                           const ReadRawModifiedDetails& details) {
    // Convenience: delegate to per-node readHistoryRaw and accumulate.
    std::vector<HistoryReadResult> out;
    out.reserve(nodesToRead.size());
    for (const auto& read : nodesToRead) {
        auto single = readHistoryRaw(read.nodeId, details.startTime, details.endTime,
                                     details.numValuesPerNode);
        if (single) {
            out.push_back(std::move(single).value());
        } else {
            HistoryReadResult bad;
            bad.status = single.status();
            out.push_back(std::move(bad));
        }
    }
    return Result<std::vector<HistoryReadResult>>(std::move(out));
}

Result<HistoryReadResult> Client::readHistoryRaw(const NodeId& nodeId, DateTime startTime,
                                                  DateTime endTime, uint32_t maxValues,
                                                  HistoryCancelToken cancel) {
#if defined(USE_OPEN62541) && defined(UA_ENABLE_HISTORIZING)
    return impl_->historyReadRawImpl(nodeId, startTime, endTime, maxValues, std::move(cancel));
#else
    (void)nodeId; (void)startTime; (void)endTime; (void)maxValues; (void)cancel;
    return Result<HistoryReadResult>(
        StatusCode{StatusCode::BadHistoryOperationUnsupported},
        "HistoryRead requires open62541 with UA_ENABLE_HISTORIZING. "
        "Rebuild via setup_open62541.sh.");
#endif
}

Result<HistoryReadResult> Client::readHistoryProcessed(const NodeId& nodeId, DateTime startTime, DateTime endTime,
                                                        double processingIntervalMs, const NodeId& aggregateType,
                                                        uint32_t maxValues, HistoryCancelToken cancel) {
#if defined(USE_OPEN62541) && defined(UA_ENABLE_HISTORIZING)
    return impl_->historyReadProcessedImpl(nodeId, startTime, endTime, processingIntervalMs, aggregateType,
                                           maxValues, std::move(cancel));
#else
    (void)nodeId; (void)startTime; (void)endTime; (void)processingIntervalMs; (void)aggregateType;
    (void)maxValues; (void)cancel;
    return Result<HistoryReadResult>(StatusCode{StatusCode::BadHistoryOperationUnsupported},
        "HistoryRead requires open62541 with UA_ENABLE_HISTORIZING.");
#endif
}

Result<std::vector<StatusCode>> Client::historyDeleteAtTime(const NodeId& nodeId, const std::vector<DateTime>& times) {
#if defined(USE_OPEN62541) && defined(UA_ENABLE_HISTORIZING)
    return impl_->historyDeleteAtTimeImpl(nodeId, times);
#else
    (void)nodeId; (void)times;
    return Result<std::vector<StatusCode>>(StatusCode{StatusCode::BadHistoryOperationUnsupported},
        "HistoryUpdate requires open62541 with UA_ENABLE_HISTORIZING.");
#endif
}

void Client::cancelHistoryRead() noexcept {
    impl_->cancelHistoryRead();
}

Result<NodeId> Client::addObjectNode(const NodeId& parent, const NodeId& requested,
                                     uint16_t browseNameNs, const std::string& browseName,
                                     const std::string& displayName, const NodeId& typeDefinition) {
    return impl_->addObjectNodeRemote(parent, requested, browseNameNs, browseName, displayName, typeDefinition);
}

Result<NodeId> Client::addVariableNode(const NodeId& parent, const NodeId& requested,
                                       uint16_t browseNameNs, const std::string& browseName,
                                       const std::string& displayName, const NodeId& dataType,
                                       const Variant& value) {
    return impl_->addVariableNodeRemote(parent, requested, browseNameNs, browseName, displayName, dataType, value);
}

Result<void> Client::deleteNode(const NodeId& nodeId, bool deleteTargetReferences) {
    return impl_->deleteNodeRemote(nodeId, deleteTargetReferences);
}

Result<void> Client::addReference(const NodeId& source, const NodeId& refType,
                                  const NodeId& target, bool isForward) {
    return impl_->addReferenceRemote(source, refType, target, isForward);
}

Result<std::vector<NodeId>> Client::queryInstancesOfType(const NodeId& typeId,
                                                         bool includeSubtypes,
                                                         uint32_t maxResults) {
    return impl_->queryInstancesOfType(typeId, includeSubtypes, maxResults);
}

Result<std::vector<EventNotification>> Client::readHistoryEvents(const NodeId& nodeId,
                                                                DateTime startTime,
                                                                DateTime endTime,
                                                                uint32_t maxEvents,
                                                                bool* moreDataAvailable,
                                                                HistoryCancelToken cancel) {
#if defined(USE_OPEN62541) && defined(UA_ENABLE_HISTORIZING)
    return impl_->historyReadEventsImpl(nodeId, startTime, endTime, maxEvents, moreDataAvailable,
                                        std::move(cancel));
#else
    (void)nodeId; (void)startTime; (void)endTime; (void)maxEvents; (void)cancel;
    if (moreDataAvailable) *moreDataAvailable = false;
    return Result<std::vector<EventNotification>>(
        StatusCode{StatusCode::BadHistoryOperationUnsupported},
        "HistoryReadEvents requires open62541 with UA_ENABLE_HISTORIZING.");
#endif
}
Result<void> Client::historyUpdateInsert(const NodeId& nodeId, const Variant& value,
                                         DateTime sourceTime) {
#if defined(USE_OPEN62541) && defined(UA_ENABLE_HISTORIZING)
    return impl_->historyUpdateInsertImpl(nodeId, value, sourceTime, /*replace*/false);
#else
    (void)nodeId; (void)value; (void)sourceTime;
    return Result<void>(StatusCode{StatusCode::BadHistoryOperationUnsupported},
        "HistoryUpdate requires open62541 with UA_ENABLE_HISTORIZING.");
#endif
}

Result<void> Client::historyUpdateReplace(const NodeId& nodeId, const Variant& value,
                                          DateTime sourceTime) {
#if defined(USE_OPEN62541) && defined(UA_ENABLE_HISTORIZING)
    return impl_->historyUpdateInsertImpl(nodeId, value, sourceTime, /*replace*/true);
#else
    (void)nodeId; (void)value; (void)sourceTime;
    return Result<void>(StatusCode{StatusCode::BadHistoryOperationUnsupported},
        "HistoryUpdate requires open62541 with UA_ENABLE_HISTORIZING.");
#endif
}

Result<void> Client::historyDeleteRaw(const NodeId& nodeId, DateTime startTime, DateTime endTime) {
#if defined(USE_OPEN62541) && defined(UA_ENABLE_HISTORIZING)
    return impl_->historyDeleteRawImpl(nodeId, startTime, endTime);
#else
    (void)nodeId; (void)startTime; (void)endTime;
    return Result<void>(StatusCode{StatusCode::BadHistoryOperationUnsupported},
        "HistoryUpdate requires open62541 with UA_ENABLE_HISTORIZING.");
#endif
}

Result<std::vector<std::string>> Client::getNamespaceArray() {
    return impl_->getNamespaceArray();
}

Result<uint16_t> Client::getNamespaceIndex(const std::string& namespaceUri) {
    auto result = getNamespaceArray();
    if (result) {
        const auto& ns = result.value();
        for (size_t i = 0; i < ns.size(); ++i) {
            if (ns[i] == namespaceUri) {
                return Result<uint16_t>(static_cast<uint16_t>(i));
            }
        }
    }
    return Result<uint16_t>(StatusCode{StatusCode::BadNotFound});
}

Result<std::string> Client::getNamespaceUri(uint16_t index) {
    auto result = getNamespaceArray();
    if (result && index < result.value().size()) {
        return Result<std::string>(result.value()[index]);
    }
    return Result<std::string>(StatusCode{StatusCode::BadNotFound});
}

Result<NodeId> Client::getTypeDefinition(const NodeId& nodeId) {
    // Browse for HasTypeDefinition reference (ReferenceType i=40).
    BrowseDescription desc;
    desc.nodeId = nodeId;
    desc.browseDirection = BrowseDirection::Forward;
    desc.referenceTypeId = NodeId(0, 40);
    desc.includeSubtypes = false;
    desc.nodeClassMask = NodeClass::Unspecified;
    desc.resultMask = 0x3F;
    auto result = impl_->browse(desc);
    if (!result) {
        return Result<NodeId>(result.status(), result.errorMessage());
    }
    if (result.value().references.empty()) {
        return Result<NodeId>(
            StatusCode{StatusCode::BadNotFound},
            "No HasTypeDefinition reference found");
    }
    // ReferenceDescription.nodeId is an ExpandedNodeId; unwrap to its NodeId.
    return Result<NodeId>(result.value().references.front().nodeId.nodeId);
}

Result<std::vector<NodeId>> Client::getSubtypes(const NodeId& typeNodeId) {
    // Browse for HasSubtype references (ReferenceType i=45) in forward direction.
    BrowseDescription desc;
    desc.nodeId = typeNodeId;
    desc.browseDirection = BrowseDirection::Forward;
    desc.referenceTypeId = NodeId(0, 45);
    desc.includeSubtypes = true;
    desc.nodeClassMask = NodeClass::Unspecified;
    desc.resultMask = 0x3F;
    auto result = impl_->browse(desc);
    if (!result) {
        return Result<std::vector<NodeId>>(result.status(), result.errorMessage());
    }
    std::vector<NodeId> subtypes;
    subtypes.reserve(result.value().references.size());
    for (const auto& ref : result.value().references) {
        subtypes.push_back(ref.nodeId.nodeId);
    }
    return Result<std::vector<NodeId>>(std::move(subtypes));
}

Result<bool> Client::isSubtypeOf(const NodeId& typeNodeId, const NodeId& baseTypeNodeId) {
    // Walk inverse HasSubtype refs (i=45 in inverse direction) up to a depth limit.
    if (typeNodeId == baseTypeNodeId) {
        return Result<bool>(true);
    }
    constexpr int kMaxDepth = 32;
    NodeId current = typeNodeId;
    for (int depth = 0; depth < kMaxDepth; ++depth) {
        BrowseDescription desc;
        desc.nodeId = current;
        desc.browseDirection = BrowseDirection::Inverse;
        desc.referenceTypeId = NodeId(0, 45);
        desc.includeSubtypes = false;
        desc.nodeClassMask = NodeClass::Unspecified;
        desc.resultMask = 0x3F;
        auto result = impl_->browse(desc);
        if (!result) {
            return Result<bool>(result.status(), result.errorMessage());
        }
        if (result.value().references.empty()) {
            return Result<bool>(false);
        }
        current = result.value().references.front().nodeId.nodeId;
        if (current == baseTypeNodeId) {
            return Result<bool>(true);
        }
    }
    return Result<bool>(false);
}

Result<std::string> Client::getDataTypeName(const NodeId& dataTypeId) {
    // Standard OPC UA data types
    if (dataTypeId.namespaceIndex == 0 && dataTypeId.type == NodeIdType::Numeric) {
        uint32_t id = std::get<uint32_t>(dataTypeId.identifier);
        switch (id) {
            case 1: return Result<std::string>("Boolean");
            case 2: return Result<std::string>("SByte");
            case 3: return Result<std::string>("Byte");
            case 4: return Result<std::string>("Int16");
            case 5: return Result<std::string>("UInt16");
            case 6: return Result<std::string>("Int32");
            case 7: return Result<std::string>("UInt32");
            case 8: return Result<std::string>("Int64");
            case 9: return Result<std::string>("UInt64");
            case 10: return Result<std::string>("Float");
            case 11: return Result<std::string>("Double");
            case 12: return Result<std::string>("String");
            case 13: return Result<std::string>("DateTime");
            case 14: return Result<std::string>("Guid");
            case 15: return Result<std::string>("ByteString");
            default: return Result<std::string>("Unknown");
        }
    }
    return Result<std::string>("Unknown");
}

Result<BuiltinTypeId> Client::getBuiltinType(const NodeId& dataTypeId) {
    if (dataTypeId.namespaceIndex == 0 && dataTypeId.type == NodeIdType::Numeric) {
        uint32_t id = std::get<uint32_t>(dataTypeId.identifier);
        if (id >= 1 && id <= 25) {
            return Result<BuiltinTypeId>(static_cast<BuiltinTypeId>(id));
        }
    }
    return Result<BuiltinTypeId>(BuiltinTypeId::Variant);
}

void Client::setConnectionStateCallback(ConnectionStateCallback callback) {
    impl_->setConnectionStateCallback(std::move(callback));
}

void Client::setDataChangeCallback(DataChangeCallback callback) {
    impl_->setDataChangeCallback(std::move(callback));
}

void Client::setEventCallback(EventCallback callback) {
    impl_->setEventCallback(std::move(callback));
}

void Client::setErrorCallback(ErrorCallback callback) {
    impl_->setErrorCallback(std::move(callback));
}

void Client::setSessionEventCallback(SessionEventCallback callback) {
    impl_->setSessionEventCallback(std::move(callback));
}

void Client::setSubscriptionStatusCallback(SubscriptionStatusCallback callback) {
    impl_->setSubscriptionStatusCallback(std::move(callback));
}

void Client::runIterate(uint16_t timeoutMs) {
    impl_->runIterate(timeoutMs);
}

void Client::runAsync() {
    impl_->runAsync();
}

void Client::stopAsync() {
    impl_->stopAsync();
}

bool Client::isRunning() const {
    return impl_->isRunning();
}

bool Client::isWorkerThread() const noexcept {
    return impl_ && impl_->isWorkerThread();
}

Client::Statistics Client::getStatistics() const {
    return impl_->getStatistics();
}

void Client::resetStatistics() {
    impl_->resetStatistics();
}

// Static discovery methods

#ifdef USE_OPEN62541
namespace {
/// Temporary discovery client whose log lands in discoveryLog().
struct DiscoveryClient {
    UA_Client* client = UA_Client_new();
    DiscoveryClient() {
        if (!client) return;
        UA_ClientConfig* cc = UA_Client_getConfig(client);
        UA_ClientConfig_setDefault(cc);
        routeLogging(cc, &discoveryLogBuffer());
    }
    ~DiscoveryClient() { if (client) UA_Client_delete(client); }
    DiscoveryClient(const DiscoveryClient&) = delete;
    DiscoveryClient& operator=(const DiscoveryClient&) = delete;
};
} // namespace
#endif

Result<std::vector<ApplicationDescription>> Client::findServers(const std::string& discoveryUrl) {
#ifdef USE_OPEN62541
    DiscoveryClient tmp;
    if (!tmp.client) {
        return Result<std::vector<ApplicationDescription>>(StatusCode{StatusCode::BadOutOfMemory});
    }
    size_t count = 0;
    UA_ApplicationDescription* apps = nullptr;
    UA_StatusCode rv = UA_Client_findServers(tmp.client, discoveryUrl.c_str(),
                                             0, nullptr, 0, nullptr, &count, &apps);
    if (rv != UA_STATUSCODE_GOOD) {
        return Result<std::vector<ApplicationDescription>>(StatusCode{rv});
    }
    std::vector<ApplicationDescription> out;
    out.reserve(count);
    for (size_t i = 0; i < count; ++i) out.push_back(applicationFromUA(apps[i]));
    UA_Array_delete(apps, count, &UA_TYPES[UA_TYPES_APPLICATIONDESCRIPTION]);
    return Result<std::vector<ApplicationDescription>>(std::move(out));
#else
    // Simulation mode for clients without open62541 linked.
    ApplicationDescription app;
    app.applicationName = LocalizedText{"", "Simulated Server"};
    app.applicationUri = "urn:opcua:server:simulated";
    app.discoveryUrls.push_back(discoveryUrl);
    return Result<std::vector<ApplicationDescription>>({app});
#endif
}

Result<std::vector<ServerOnNetwork>> Client::findServersOnNetwork(const std::string& discoveryUrl) {
#ifdef USE_OPEN62541
    DiscoveryClient tmp;
    if (!tmp.client) {
        return Result<std::vector<ServerOnNetwork>>(StatusCode{StatusCode::BadOutOfMemory});
    }
    size_t count = 0;
    UA_ServerOnNetwork* records = nullptr;
    UA_StatusCode rv = UA_Client_findServersOnNetwork(tmp.client, discoveryUrl.c_str(),
                                                      0, 0, 0, nullptr, &count, &records);
    if (rv != UA_STATUSCODE_GOOD) {
        return Result<std::vector<ServerOnNetwork>>(StatusCode{rv});
    }
    std::vector<ServerOnNetwork> out;
    out.reserve(count);
    for (const auto& record : std::span(records, count)) {
        ServerOnNetwork server;
        server.recordId = record.recordId;
        server.serverName = uaString(record.serverName);
        server.discoveryUrl = uaString(record.discoveryUrl);
        for (const auto& capability : std::span(record.serverCapabilities, record.serverCapabilitiesSize)) {
            server.serverCapabilities.push_back(uaString(capability));
        }
        out.push_back(std::move(server));
    }
    UA_Array_delete(records, count, &UA_TYPES[UA_TYPES_SERVERONNETWORK]);
    return Result<std::vector<ServerOnNetwork>>(std::move(out));
#else
    (void)discoveryUrl;
    return Result<std::vector<ServerOnNetwork>>(StatusCode{StatusCode::BadServiceUnsupported});
#endif
}

Result<std::vector<EndpointDescription>> Client::getEndpoints(const std::string& endpointUrl) {
#ifdef USE_OPEN62541
    DiscoveryClient tmp;
    if (!tmp.client) {
        return Result<std::vector<EndpointDescription>>(StatusCode{StatusCode::BadOutOfMemory});
    }
    size_t epCount = 0;
    UA_EndpointDescription* eps = nullptr;
    UA_StatusCode rv = UA_Client_getEndpoints(tmp.client, endpointUrl.c_str(), &epCount, &eps);
    if (rv != UA_STATUSCODE_GOOD) {
        return Result<std::vector<EndpointDescription>>(StatusCode{rv});
    }
    std::vector<EndpointDescription> out;
    out.reserve(epCount);
    for (size_t i = 0; i < epCount; ++i) out.push_back(endpointFromUA(eps[i]));
    UA_Array_delete(eps, epCount, &UA_TYPES[UA_TYPES_ENDPOINTDESCRIPTION]);
    return Result<std::vector<EndpointDescription>>(std::move(out));
#else
    // Simulation mode
    EndpointDescription ep;
    ep.endpointUrl = endpointUrl;
    ep.securityMode = MessageSecurityMode::None;
    ep.securityPolicyUri = "http://opcfoundation.org/UA/SecurityPolicy#None";

    UserTokenPolicy anonPolicy;
    anonPolicy.policyId = "anonymous";
    anonPolicy.tokenType = UserTokenType::Anonymous;
    ep.userIdentityTokens.push_back(anonPolicy);

    UserTokenPolicy userPolicy;
    userPolicy.policyId = "username";
    userPolicy.tokenType = UserTokenType::UserName;
    ep.userIdentityTokens.push_back(userPolicy);

    std::vector<EndpointDescription> endpoints{ep};

    EndpointDescription secureEp;
    secureEp.endpointUrl = endpointUrl;
    secureEp.securityMode = MessageSecurityMode::SignAndEncrypt;
    secureEp.securityPolicyUri = "http://opcfoundation.org/UA/SecurityPolicy#Basic256Sha256";
    secureEp.userIdentityTokens = ep.userIdentityTokens;
    endpoints.push_back(secureEp);

    return Result<std::vector<EndpointDescription>>(endpoints);
#endif
}

// Utilities

namespace utils {

NodeId parseNodeId(const std::string& str) {
    return NodeId::fromString(str);
}

std::string nodeIdToString(const NodeId& nodeId) {
    return nodeId.toString();
}

Variant variantFromString(const std::string& str, BuiltinTypeId typeHint) {
    // std::sto* throw std::invalid_argument / std::out_of_range on malformed
    // input. This is fed by arbitrary UI / wire text, so a non-numeric entry
    // must NOT throw across the ObjC++/Swift boundary (that terminates the app)
    // — fall back to a string Variant instead.
    try {
        switch (typeHint) {
            case BuiltinTypeId::Boolean:
                return Variant(str == "true" || str == "1");
            case BuiltinTypeId::Int32:
                return Variant(static_cast<int32_t>(std::stoi(str)));
            case BuiltinTypeId::UInt32:
                return Variant(static_cast<uint32_t>(std::stoul(str)));
            case BuiltinTypeId::Int64:
                return Variant(static_cast<int64_t>(std::stoll(str)));
            case BuiltinTypeId::UInt64:
                return Variant(static_cast<uint64_t>(std::stoull(str)));
            case BuiltinTypeId::Float:
                return Variant(std::stof(str));
            case BuiltinTypeId::Double:
                return Variant(std::stod(str));
            default:
                return Variant(str);
        }
    } catch (const std::exception&) {
        return Variant(str);
    }
}

std::string variantToString(const Variant& variant) {
    return variant.toString();
}

std::string variantToJson(const Variant& variant) {
    std::ostringstream ss;
    ss << "{\"type\":\"" << variant.typeToString() << "\",\"value\":";

    if (variant.is<std::string>()) {
        ss << "\"" << variant.get<std::string>() << "\"";
    } else if (variant.is<bool>()) {
        ss << (variant.get<bool>() ? "true" : "false");
    } else {
        ss << variant.toString();
    }

    ss << "}";
    return ss.str();
}

DateTime now() {
    return std::chrono::system_clock::now();
}

DateTime fromUnixTimestamp(int64_t timestamp) {
    return std::chrono::system_clock::from_time_t(static_cast<time_t>(timestamp));
}

int64_t toUnixTimestamp(DateTime dt) {
    return static_cast<int64_t>(std::chrono::system_clock::to_time_t(dt));
}

std::string formatDateTime(DateTime dt, const std::string& format) {
    auto time_t_val = std::chrono::system_clock::to_time_t(dt);
    std::ostringstream ss;
    // Use thread-safe localtime_r on POSIX systems
#if defined(_WIN32)
    std::tm tm_buf;
    localtime_s(&tm_buf, &time_t_val);
    ss << std::put_time(&tm_buf, format.c_str());
#else
    std::tm tm_buf;
    localtime_r(&time_t_val, &tm_buf);
    ss << std::put_time(&tm_buf, format.c_str());
#endif
    return ss.str();
}

// X.509 Certificate Validation Utilities

namespace {

// ASN.1 DER tag constants
constexpr uint8_t ASN1_SEQUENCE = 0x30;
constexpr uint8_t ASN1_SET = 0x31;
constexpr uint8_t ASN1_INTEGER = 0x02;
constexpr uint8_t ASN1_BIT_STRING = 0x03;
[[maybe_unused]] constexpr uint8_t ASN1_OCTET_STRING = 0x04;
[[maybe_unused]] constexpr uint8_t ASN1_NULL = 0x05;
constexpr uint8_t ASN1_OID = 0x06;
constexpr uint8_t ASN1_UTF8_STRING = 0x0C;
constexpr uint8_t ASN1_PRINTABLE_STRING = 0x13;
constexpr uint8_t ASN1_IA5_STRING = 0x16;
constexpr uint8_t ASN1_UTC_TIME = 0x17;
constexpr uint8_t ASN1_GENERALIZED_TIME = 0x18;
constexpr uint8_t ASN1_CONTEXT_0 = 0xA0;
[[maybe_unused]] constexpr uint8_t ASN1_CONTEXT_3 = 0xA3;

// Structure for certificate validity period
struct CertificateValidity {
    std::chrono::system_clock::time_point notBefore;
    std::chrono::system_clock::time_point notAfter;
    bool valid{false};
};

// Structure for parsed certificate info
struct ParsedCertificateInfo {
    std::string subjectCN;
    std::string issuerCN;
    std::string serialNumber;
    CertificateValidity validity;
    size_t keySize{0};
    bool selfSigned{false};
    bool structureValid{false};
};

// Parse ASN.1 DER length
// Returns: (length, bytes consumed) or (0, 0) on error
std::pair<size_t, size_t> parseAsn1Length(const uint8_t* data, size_t dataLen) {
    if (dataLen < 1) {
        return {0, 0};
    }

    uint8_t firstByte = data[0];

    if (firstByte < 0x80) {
        // Short form: length is directly encoded
        return {firstByte, 1};
    }

    if (firstByte == 0x80) {
        // Indefinite length - not supported in DER
        return {0, 0};
    }

    // Long form: first byte indicates number of length bytes
    size_t numLengthBytes = firstByte & 0x7F;

    if (numLengthBytes > 4 || numLengthBytes + 1 > dataLen) {
        return {0, 0};
    }

    size_t length = 0;
    for (size_t i = 0; i < numLengthBytes; ++i) {
        length = (length << 8) | data[1 + i];
    }

    return {length, 1 + numLengthBytes};
}

// Parse ASN.1 DER element header
// Returns: (tag, contentLength, headerLength) or (0, 0, 0) on error
std::tuple<uint8_t, size_t, size_t> parseAsn1Header(const uint8_t* data, size_t dataLen) {
    if (dataLen < 2) {
        return {0, 0, 0};
    }

    uint8_t tag = data[0];
    auto [contentLen, lenBytes] = parseAsn1Length(data + 1, dataLen - 1);

    if (lenBytes == 0) {
        return {0, 0, 0};
    }

    return {tag, contentLen, 1 + lenBytes};
}

// Parse UTC time (YYMMDDhhmmssZ) or Generalized time (YYYYMMDDhhmmssZ)
std::chrono::system_clock::time_point parseAsn1Time(const uint8_t* data, size_t len, uint8_t tag) {
    if (len < 13) {
        return std::chrono::system_clock::time_point{};
    }

    std::string timeStr(reinterpret_cast<const char*>(data), len);
    std::tm tm = {};

    // ASN.1 time fields come from an untrusted certificate; non-digit content
    // would make std::stoi throw. Treat any malformed field as an unknown time
    // rather than letting the exception escape (DoS on cert parsing).
    size_t offset = 0;
    try {
        if (tag == ASN1_UTC_TIME) {
            // Format: YYMMDDhhmmssZ
            int year = std::stoi(timeStr.substr(0, 2));
            // RFC 5280: Years >= 50 are 19xx, years < 50 are 20xx
            tm.tm_year = (year >= 50) ? year : (100 + year);
            offset = 2;
        } else if (tag == ASN1_GENERALIZED_TIME) {
            // Format: YYYYMMDDhhmmssZ
            tm.tm_year = std::stoi(timeStr.substr(0, 4)) - 1900;
            offset = 4;
        } else {
            return std::chrono::system_clock::time_point{};
        }

        tm.tm_mon = std::stoi(timeStr.substr(offset, 2)) - 1;
        tm.tm_mday = std::stoi(timeStr.substr(offset + 2, 2));
        tm.tm_hour = std::stoi(timeStr.substr(offset + 4, 2));
        tm.tm_min = std::stoi(timeStr.substr(offset + 6, 2));
        tm.tm_sec = std::stoi(timeStr.substr(offset + 8, 2));
    } catch (const std::exception&) {
        return std::chrono::system_clock::time_point{};
    }

    // Convert to time_point (assuming UTC)
#if defined(_WIN32)
    time_t time = _mkgmtime(&tm);
#else
    time_t time = timegm(&tm);
#endif

    return std::chrono::system_clock::from_time_t(time);
}

// Extract string from ASN.1 string types
std::string extractAsn1String(const uint8_t* data, size_t len, uint8_t tag) {
    switch (tag) {
        case ASN1_UTF8_STRING:
        case ASN1_PRINTABLE_STRING:
        case ASN1_IA5_STRING:
            return std::string(reinterpret_cast<const char*>(data), len);
        default:
            return "";
    }
}

// Parse X.509 Name and extract Common Name (CN)
std::string extractCommonName(const uint8_t* data, size_t len) {
    // OID for Common Name: 2.5.4.3 = 0x55, 0x04, 0x03
    static const uint8_t CN_OID[] = {0x55, 0x04, 0x03};

    size_t pos = 0;
    while (pos < len) {
        auto [setTag, setLen, setHeader] = parseAsn1Header(data + pos, len - pos);
        if (setTag != ASN1_SET || setLen == 0 || pos + setHeader + setLen > len) {
            break;
        }
        pos += setHeader;

        size_t setEnd = pos + setLen;
        while (pos < setEnd && pos < len) {
            auto [seqTag, seqLen, seqHeader] = parseAsn1Header(data + pos, len - pos);
            if (seqTag != ASN1_SEQUENCE || seqLen == 0 || pos + seqHeader + seqLen > len) {
                break;
            }
            pos += seqHeader;

            auto [oidTag, oidLen, oidHeader] = parseAsn1Header(data + pos, len - pos);
            if (oidTag != ASN1_OID || pos + oidHeader + oidLen > len) {
                pos += seqLen - seqHeader;
                continue;
            }
            pos += oidHeader;

            // Check if this is CN OID
            if (oidLen == sizeof(CN_OID) && pos + oidLen <= len &&
                std::memcmp(data + pos, CN_OID, sizeof(CN_OID)) == 0) {
                pos += oidLen;

                if (pos >= len) break;
                auto [valTag, valLen, valHeader] = parseAsn1Header(data + pos, len - pos);
                if (pos + valHeader + valLen > len) break;
                pos += valHeader;

                return extractAsn1String(data + pos, valLen, valTag);
            }

            pos = setEnd;
        }
    }

    return "";
}

// Parse the TBSCertificate structure and extract key information
ParsedCertificateInfo parseTbsCertificate(const uint8_t* data, size_t len) {
    ParsedCertificateInfo info;
    size_t pos = 0;

    // TBSCertificate is a SEQUENCE
    auto [tbsTag, tbsLen, tbsHeader] = parseAsn1Header(data, len);
    if (tbsTag != ASN1_SEQUENCE) {
        return info;
    }
    pos += tbsHeader;

    // Version (optional, context-specific [0])
    if (pos >= len) return info;
    auto [vTag, vLen, vHeader] = parseAsn1Header(data + pos, len - pos);
    if (vTag == ASN1_CONTEXT_0) {
        if (pos + vHeader + vLen > len) return info;
        pos += vHeader + vLen;  // Skip version
    }

    // Serial Number (INTEGER)
    if (pos >= len) return info;
    auto [serialTag, serialLen, serialHeader] = parseAsn1Header(data + pos, len - pos);
    if (serialTag == ASN1_INTEGER) {
        if (pos + serialHeader + serialLen > len) return info;
        pos += serialHeader;
        std::ostringstream ss;
        for (size_t i = 0; i < serialLen && i < 20; ++i) {
            ss << std::hex << std::setfill('0') << std::setw(2)
               << static_cast<int>(data[pos + i]);
        }
        info.serialNumber = ss.str();
        pos += serialLen;
    }

    // Signature Algorithm (SEQUENCE)
    if (pos >= len) return info;
    auto [sigAlgTag, sigAlgLen, sigAlgHeader] = parseAsn1Header(data + pos, len - pos);
    if (sigAlgTag == ASN1_SEQUENCE) {
        if (pos + sigAlgHeader + sigAlgLen > len) return info;
        pos += sigAlgHeader + sigAlgLen;  // Skip signature algorithm
    }

    // Issuer (SEQUENCE of RDNs)
    if (pos >= len) return info;
    auto [issuerTag, issuerLen, issuerHeader] = parseAsn1Header(data + pos, len - pos);
    if (issuerTag == ASN1_SEQUENCE) {
        if (pos + issuerHeader + issuerLen > len) return info;
        pos += issuerHeader;
        info.issuerCN = extractCommonName(data + pos, issuerLen);
        pos += issuerLen;
    }

    // Validity (SEQUENCE containing notBefore and notAfter)
    if (pos >= len) return info;
    auto [validityTag, validityLen, validityHeader] = parseAsn1Header(data + pos, len - pos);
    if (validityTag == ASN1_SEQUENCE) {
        if (pos + validityHeader + validityLen > len) return info;
        pos += validityHeader;

        // notBefore
        if (pos >= len) return info;
        auto [nbTag, nbLen, nbHeader] = parseAsn1Header(data + pos, len - pos);
        if (nbTag == ASN1_UTC_TIME || nbTag == ASN1_GENERALIZED_TIME) {
            if (pos + nbHeader + nbLen > len) return info;
            pos += nbHeader;
            info.validity.notBefore = parseAsn1Time(data + pos, nbLen, nbTag);
            pos += nbLen;
        }

        // notAfter
        if (pos >= len) return info;
        auto [naTag, naLen, naHeader] = parseAsn1Header(data + pos, len - pos);
        if (naTag == ASN1_UTC_TIME || naTag == ASN1_GENERALIZED_TIME) {
            if (pos + naHeader + naLen > len) return info;
            pos += naHeader;
            info.validity.notAfter = parseAsn1Time(data + pos, naLen, naTag);
            pos += naLen;
        }

        info.validity.valid = true;
    }

    // Subject (SEQUENCE of RDNs)
    if (pos >= len) return info;
    auto [subjectTag, subjectLen, subjectHeader] = parseAsn1Header(data + pos, len - pos);
    if (subjectTag == ASN1_SEQUENCE) {
        if (pos + subjectHeader + subjectLen > len) return info;
        pos += subjectHeader;
        info.subjectCN = extractCommonName(data + pos, subjectLen);
        pos += subjectLen;
    }

    // Check if self-signed (issuer CN == subject CN)
    info.selfSigned = (!info.issuerCN.empty() && info.issuerCN == info.subjectCN);

    // SubjectPublicKeyInfo (SEQUENCE)
    if (pos >= len) return info;
    auto [spkiTag, spkiLen, spkiHeader] = parseAsn1Header(data + pos, len - pos);
    if (spkiTag == ASN1_SEQUENCE) {
        if (pos + spkiHeader + spkiLen > len) return info;
        pos += spkiHeader;

        // Algorithm identifier (SEQUENCE)
        if (pos >= len) return info;
        auto [algTag, algLen, algHeader] = parseAsn1Header(data + pos, len - pos);
        if (algTag == ASN1_SEQUENCE) {
            if (pos + algHeader + algLen > len) return info;
            pos += algHeader + algLen;
        }

        // Public key (BIT STRING)
        if (pos >= len) return info;
        auto [pkTag, pkLen, pkHeader] = parseAsn1Header(data + pos, len - pos);
        if (pkTag == ASN1_BIT_STRING && pkLen > 0) {
            // Approximate key size from bit string length
            // This is a rough estimate; actual key parsing would be more complex
            info.keySize = (pkLen - 1) * 8;  // -1 for unused bits byte
        }
    }

    info.structureValid = true;
    return info;
}

// Parse X.509 DER certificate
ParsedCertificateInfo parseX509Certificate(const std::vector<uint8_t>& certificate) {
    ParsedCertificateInfo info;

    if (certificate.size() < 10) {
        return info;
    }

    const uint8_t* data = certificate.data();
    size_t len = certificate.size();

    // Certificate is a SEQUENCE containing:
    // - tbsCertificate (SEQUENCE)
    // - signatureAlgorithm (SEQUENCE)
    // - signatureValue (BIT STRING)
    auto [certTag, certLen, certHeader] = parseAsn1Header(data, len);
    if (certTag != ASN1_SEQUENCE) {
        return info;
    }

    size_t pos = certHeader;

    auto [tbsTag, tbsLen, tbsHeader] = parseAsn1Header(data + pos, len - pos);
    if (tbsTag != ASN1_SEQUENCE) {
        return info;
    }

    info = parseTbsCertificate(data + pos, tbsLen + tbsHeader);

    return info;
}

} // anonymous namespace

bool validateCertificate(const std::vector<uint8_t>& certificate) {
    if (certificate.empty()) {
        return false;
    }

    // Check for DER encoding marker (SEQUENCE tag)
    if (certificate[0] != ASN1_SEQUENCE) {
        return false;
    }

    ParsedCertificateInfo info = parseX509Certificate(certificate);

    if (!info.structureValid) {
        return false;
    }

    if (info.validity.valid) {
        auto now = std::chrono::system_clock::now();

        // Check notBefore - certificate should not be used before this time
        if (info.validity.notBefore > now) {
            return false;
        }

        // Check notAfter - certificate should not be used after this time
        if (info.validity.notAfter < now) {
            return false;
        }
    }

    // Basic structure validation passed and certificate is within validity period
    return true;
}

std::string getCertificateInfo(const std::vector<uint8_t>& certificate) {
    if (certificate.empty()) {
        return "No certificate";
    }

    ParsedCertificateInfo info = parseX509Certificate(certificate);

    if (!info.structureValid) {
        return "Invalid certificate structure (" +
               std::to_string(certificate.size()) + " bytes)";
    }

    std::ostringstream ss;
    ss << "X.509 Certificate:\n";

    if (!info.subjectCN.empty()) {
        ss << "  Subject CN: " << info.subjectCN << "\n";
    }

    if (!info.issuerCN.empty()) {
        ss << "  Issuer CN: " << info.issuerCN << "\n";
    }

    if (!info.serialNumber.empty()) {
        ss << "  Serial: " << info.serialNumber << "\n";
    }

    if (info.validity.valid) {
        auto formatTime = [](const std::chrono::system_clock::time_point& tp) {
            auto time_t_val = std::chrono::system_clock::to_time_t(tp);
            std::tm tm_buf;
#if defined(_WIN32)
            gmtime_s(&tm_buf, &time_t_val);
#else
            gmtime_r(&time_t_val, &tm_buf);
#endif
            std::ostringstream ts;
            ts << std::put_time(&tm_buf, "%Y-%m-%d %H:%M:%S UTC");
            return ts.str();
        };

        ss << "  Valid From: " << formatTime(info.validity.notBefore) << "\n";
        ss << "  Valid Until: " << formatTime(info.validity.notAfter) << "\n";

        auto now = std::chrono::system_clock::now();
        if (info.validity.notAfter < now) {
            ss << "  Status: EXPIRED\n";
        } else if (info.validity.notBefore > now) {
            ss << "  Status: NOT YET VALID\n";
        } else {
            ss << "  Status: Valid\n";
        }
    }

    if (info.keySize > 0) {
        ss << "  Key Size: ~" << info.keySize << " bits\n";
    }

    if (info.selfSigned) {
        ss << "  Self-Signed: Yes\n";
    }

    ss << "  Size: " << certificate.size() << " bytes";

    return ss.str();
}

#ifdef USE_OPEN62541
namespace {
/// Write `data` to a fresh temp file next to `path` (O_EXCL with `mode`, so a
/// key is never world-readable, not even briefly) and return its path, or an
/// empty string on failure. The caller renames it into place.
std::string writeTempFile(const std::string& path, const UA_ByteString& data, mode_t mode) {
    const std::string tmp = path + ".tmp-" + std::to_string(::getpid());
    ::unlink(tmp.c_str());
    const int fd = ::open(tmp.c_str(), O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, mode);
    if (fd < 0) return {};
    size_t written = 0;
    bool ok = true;
    while (written < data.length) {
        const ssize_t n = ::write(fd, data.data + written, data.length - written);
        if (n < 0) {
            if (errno == EINTR) continue;
            ok = false;
            break;
        }
        written += static_cast<size_t>(n);
    }
    ok = ok && ::fsync(fd) == 0;
    ok = (::close(fd) == 0) && ok;
    if (ok) return tmp;
    ::unlink(tmp.c_str());
    return {};
}

/// Replace certificate and key as a pair: both temp files are written first,
/// then renamed (certificate, then key). If the key rename fails the old
/// certificate is put back, so a certificate never ends up paired with a
/// foreign key (every secured connect would fail until the next regeneration).
bool replaceCertificateAndKey(const std::string& certPath, const UA_ByteString& cert,
                              const std::string& keyPath, const UA_ByteString& key) {
    const std::string certTmp = writeTempFile(certPath, cert, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH);
    if (certTmp.empty()) return false;
    const std::string keyTmp = writeTempFile(keyPath, key, S_IRUSR | S_IWUSR);
    if (keyTmp.empty()) {
        ::unlink(certTmp.c_str());
        return false;
    }
    // Hard link as the rollback copy: the target name never goes missing.
    const std::string certBackup = certPath + ".bak-" + std::to_string(::getpid());
    ::unlink(certBackup.c_str());
    const bool hadCert = ::link(certPath.c_str(), certBackup.c_str()) == 0;
    if (::rename(certTmp.c_str(), certPath.c_str()) != 0) {
        ::unlink(certTmp.c_str());
        ::unlink(keyTmp.c_str());
        if (hadCert) ::unlink(certBackup.c_str());
        return false;
    }
    if (::rename(keyTmp.c_str(), keyPath.c_str()) != 0) {
        ::unlink(keyTmp.c_str());
        if (hadCert) ::rename(certBackup.c_str(), certPath.c_str());
        else ::unlink(certPath.c_str());
        return false;
    }
    if (hadCert) ::unlink(certBackup.c_str());
    return true;
}
} // namespace
#endif

bool generateSelfSignedCertificate(const std::string& certPath,
                                   const std::string& keyPath,
                                   const std::string& applicationUri,
                                   const std::string& commonName) {
#ifdef USE_OPEN62541
    const std::string cnElem  = "CN=" + (commonName.empty() ? std::string("iOPCPlayer@localhost") : commonName);
    const std::string uriElem = "URI:" + (applicationUri.empty() ? std::string(kClientApplicationUri) : applicationUri);

    UA_String subject[3];
    subject[0] = UA_STRING_ALLOC("C=DE");
    subject[1] = UA_STRING_ALLOC("O=iOPCPlayer");
    subject[2] = UA_STRING_ALLOC(cnElem.c_str());
    UA_String san[2];
    san[0] = UA_STRING_ALLOC("DNS:localhost");
    san[1] = UA_STRING_ALLOC(uriElem.c_str());

    // 2048 bit: faster keygen than the 4096-bit default. Validity: re-trusting
    // a new certificate on every plant server each year is not workable; five
    // years keeps notAfter well before 2050 (UTCTime) for picky PLC stacks.
    UA_UInt16 keySizeBits = 2048;
    UA_UInt16 expiresInDays = kClientCertificateValidityDays;
    UA_KeyValuePair kvp[2];
    kvp[0].key = UA_QUALIFIEDNAME(0, const_cast<char*>("key-size-bits"));
    UA_Variant_setScalar(&kvp[0].value, &keySizeBits, &UA_TYPES[UA_TYPES_UINT16]);
    kvp[1].key = UA_QUALIFIEDNAME(0, const_cast<char*>("expires-in-days"));
    UA_Variant_setScalar(&kvp[1].value, &expiresInDays, &UA_TYPES[UA_TYPES_UINT16]);
    UA_KeyValueMap params;
    params.mapSize = 2;
    params.map = kvp;

    UA_ByteString privKey = UA_BYTESTRING_NULL;
    UA_ByteString cert = UA_BYTESTRING_NULL;
    UA_StatusCode rc = UA_CreateCertificate(UA_Log_Stdout, subject, 3, san, 2,
        UA_CERTIFICATEFORMAT_DER, &params, &privKey, &cert);

    for (auto& s : subject) UA_String_clear(&s);
    for (auto& s : san)     UA_String_clear(&s);

    const bool ok = rc == UA_STATUSCODE_GOOD && replaceCertificateAndKey(certPath, cert, keyPath, privKey);
    if (ok) {
        // Defense in depth if the file pre-existed with a wider mode on a
        // file system that ignores the create mode.
        ::chmod(keyPath.c_str(), S_IRUSR | S_IWUSR);
    }
    UA_ByteString_memZero(&privKey);
    UA_ByteString_clear(&privKey);
    UA_ByteString_clear(&cert);
    return ok;
#else
    (void)certPath; (void)keyPath; (void)applicationUri; (void)commonName;
    return false;
#endif
}

} // namespace utils

} // namespace opcua
