//
//  OPCUAServer.cpp
//  OPC_player
//
//  Embedded OPC UA simulation server implementation using open62541.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

#include "OPCUAServer.hpp"
#include <algorithm>
#include <array>
#include <atomic>
#include <cctype>
#include <cerrno>
#include <charconv>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <ctime>
#include <deque>
#include <fstream>
#include <iomanip>
#include <iterator>
#include <locale>
#include <mutex>
#include <optional>
#include <sstream>
#include <thread>
#include <unordered_map>
#include <unordered_set>

#include <arpa/inet.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <os/log.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

#ifdef USE_OPEN62541
#include "open62541.h"
#endif

namespace opcua {

namespace {

// Loopback probe: does anything accept TCP connections on `port`? A listener
// that also binds with SO_REUSEPORT (any default open62541 server) would
// otherwise share the port silently, and a listener on only one of ::1 /
// 127.0.0.1 would leave the other family to us.
bool acceptsConnections(const sockaddr* addr, socklen_t len) {
    const int fd = ::socket(addr->sa_family, SOCK_STREAM, 0);
    if (fd < 0) return false;
    const int flags = ::fcntl(fd, F_GETFL, 0);
    if (flags >= 0) ::fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    bool open = false;
    if (::connect(fd, addr, len) == 0) {
        open = true;
    } else if (errno == EINPROGRESS) {
        pollfd p{fd, POLLOUT, 0};
        if (::poll(&p, 1, 250) == 1) {
            int err = 0;
            socklen_t errLen = sizeof(err);
            if (::getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &errLen) == 0 && err == 0) open = true;
        }
        // Timeout or ECONNREFUSED: nobody listens there.
    }
    ::close(fd);
    return open;
}

bool portAcceptsConnections(uint16_t port) {
    sockaddr_in v4{};
    v4.sin_family = AF_INET;
    v4.sin_port = htons(port);
    v4.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (acceptsConnections(reinterpret_cast<const sockaddr*>(&v4), sizeof(v4))) return true;
    sockaddr_in6 v6{};
    v6.sin6_family = AF_INET6;
    v6.sin6_port = htons(port);
    v6.sin6_addr = in6addr_loopback;
    return acceptsConnections(reinterpret_cast<const sockaddr*>(&v6), sizeof(v6));
}

// Exclusive bind probe after a failed startup: EADDRINUSE = another process
// holds the port, EACCES/EPERM = the sandbox or the OS denies it.
[[maybe_unused]] int bindProbeErrno(uint16_t port) {
    const int fd = ::socket(AF_INET6, SOCK_STREAM, 0);
    if (fd < 0) return errno;
    int off = 0;
    ::setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, sizeof(off));
    sockaddr_in6 any{};
    any.sin6_family = AF_INET6;
    any.sin6_port = htons(port);
    any.sin6_addr = in6addr_any;
    const int rc = ::bind(fd, reinterpret_cast<const sockaddr*>(&any), sizeof(any));
    const int err = rc == 0 ? 0 : errno;
    ::close(fd);
    return err;
}

} // namespace

#ifdef USE_OPEN62541
namespace {

// EventLoop wait per worker iteration. Right after a bridge mutation the worker
// iterates with a short wait so back-to-back calls (model load) stay fast.
constexpr UA_UInt32 kIdleIterateMs = 50;
constexpr UA_UInt32 kBurstIterateMs = 1;
constexpr int64_t kBurstWindowMs = 100;

// Model loads on a live server yield the EventLoop between chunks so sessions
// and keepalives (also of the app's own client) keep being served.
constexpr size_t kChunkOperations = 1000;
constexpr int64_t kChunkBudgetMs = 15;
// Upper bound for waiting on the worker's iteration between chunks.
constexpr int64_t kYieldWaitMs = 5;

// Simulation tick: bounded work per tick, the rest continues round-robin.
constexpr size_t kTickWriteBudget = 5000;
constexpr int64_t kTickTimeBudgetUs = 20'000;
constexpr uint32_t kMinSimIntervalMs = 100;
constexpr uint32_t kMaxSimIntervalMs = 10'000;
constexpr int64_t kEventIntervalMs = 3000;
constexpr int64_t kAlarmPhaseMs = 15'000;

// Bounded history for long sessions: ~100 B per value, so at most ~50 MB.
constexpr size_t kHistoryValuesPerNode = 1000;
constexpr size_t kMaxHistorizedNodes = 500;
// The default gathering cannot unregister NodeIds, so reloads with new ids
// accumulate slots (and slow its linear lookup); past this the instance is
// rebuilt on the next start.
constexpr size_t kMaxGatheredNodes = 4 * kMaxHistorizedNodes;

// History store per node. open62541's circular memory backend is unusable
// with HistoryUpdate: an Insert bypasses its ring bookkeeping, the next stored
// value counts a slot that was never filled and HistoryRead then dereferences
// it (crash of the whole app). The sorted memory backend handles Insert,
// Replace and Delete correctly; it is capped here by dropping the oldest values.
//
// Its TimestampsToReturn check only looks at the oldest value and refuses
// Both unless that one has both timestamps. A client Write without
// SourceTimestamp (open62541 adds none) used to break every later Both read,
// so the gathering stamps both timestamps on every stored value, and the
// backend accepts every timestamp choice (the copy returns what a value has).

/// Function pointers of open62541's memory backend (they are the same for
/// every instance), used by the wrappers below.
const UA_HistoryDataBackend& memoryHistoryFunctions() {
    static const UA_HistoryDataBackend functions = [] {
        UA_HistoryDataBackend backend = UA_HistoryDataBackend_Memory(1, 1);
        UA_HistoryDataBackend copy = backend;
        if (backend.deleteMembers) backend.deleteMembers(&backend);
        copy.context = nullptr;
        return copy;
    }();
    return functions;
}

/// The time the memory backend sorts a value by.
UA_DateTime historySortTime(const UA_DataValue& value) {
    if (value.hasSourceTimestamp) return value.sourceTimestamp;
    return value.hasServerTimestamp ? value.serverTimestamp : 0;
}

/// Drops the oldest values while the node holds more than `keep`. A tenth of
/// the window goes at once, so the array move is amortized over many writes.
void trimHistory(UA_Server* server, void* context, const UA_NodeId* sessionId, void* sessionContext,
                 const UA_NodeId* nodeId, size_t keep) {
    const UA_HistoryDataBackend& f = memoryHistoryFunctions();
    const size_t end = f.getEnd(server, context, sessionId, sessionContext, nodeId);
    if (end <= keep) return;
    const size_t first = f.firstIndex(server, context, sessionId, sessionContext, nodeId);
    const size_t drop = std::max<size_t>(end - keep, kHistoryValuesPerNode / 10);
    const size_t cut = std::min(first + drop, end - 1);
    const UA_DataValue* oldest = f.getDataValue(server, context, sessionId, sessionContext, nodeId, first);
    const UA_DataValue* kept = f.getDataValue(server, context, sessionId, sessionContext, nodeId, cut);
    if (!oldest || !kept) return;
    const UA_DateTime from = historySortTime(*oldest);
    const UA_DateTime until = historySortTime(*kept);
    // A range removes every value before `until`; equal times remove one value.
    f.removeDataValue(server, context, sessionId, sessionContext, nodeId, from, std::max(from, until));
}

UA_StatusCode cappedSetHistoryData(UA_Server* server, void* context, const UA_NodeId* sessionId,
                                   void* sessionContext, const UA_NodeId* nodeId, UA_Boolean historizing,
                                   const UA_DataValue* value) {
    trimHistory(server, context, sessionId, sessionContext, nodeId, kHistoryValuesPerNode - 1);
    return memoryHistoryFunctions().serverSetHistoryData(server, context, sessionId, sessionContext, nodeId,
                                                         historizing, value);
}

UA_StatusCode cappedInsertDataValue(UA_Server* server, void* context, const UA_NodeId* sessionId,
                                    void* sessionContext, const UA_NodeId* nodeId, const UA_DataValue* value) {
    const UA_StatusCode rc = memoryHistoryFunctions().insertDataValue(server, context, sessionId, sessionContext,
                                                                      nodeId, value);
    if (UA_StatusCode_isGood(rc)) trimHistory(server, context, sessionId, sessionContext, nodeId, kHistoryValuesPerNode);
    return rc;
}

UA_StatusCode cappedUpdateDataValue(UA_Server* server, void* context, const UA_NodeId* sessionId,
                                    void* sessionContext, const UA_NodeId* nodeId, const UA_DataValue* value) {
    const UA_StatusCode rc = memoryHistoryFunctions().updateDataValue(server, context, sessionId, sessionContext,
                                                                      nodeId, value);
    if (UA_StatusCode_isGood(rc)) trimHistory(server, context, sessionId, sessionContext, nodeId, kHistoryValuesPerNode);
    return rc;
}

UA_Boolean historyTimestampsSupported(UA_Server*, void*, const UA_NodeId*, void*, const UA_NodeId*,
                                      const UA_TimestampsToReturn which) {
    return which == UA_TIMESTAMPSTORETURN_SOURCE || which == UA_TIMESTAMPSTORETURN_SERVER ||
           which == UA_TIMESTAMPSTORETURN_BOTH;
}

/// Archives that keep only source timestamps (descriptor flag
/// historySourceTimestampsOnly) refuse Both, as real servers do.
UA_Boolean historySourceTimestampsOnly(UA_Server*, void*, const UA_NodeId*, void*, const UA_NodeId*,
                                       const UA_TimestampsToReturn which) {
    return which == UA_TIMESTAMPSTORETURN_SOURCE;
}

/// A sorted, capped memory store for one historizing node.
UA_HistoryDataBackend makeHistoryBackend(bool sourceTimestampsOnly) {
    UA_HistoryDataBackend backend = UA_HistoryDataBackend_Memory(1, kHistoryValuesPerNode);
    if (!backend.context) return backend;
    backend.serverSetHistoryData = &cappedSetHistoryData;
    backend.insertDataValue = &cappedInsertDataValue;
    backend.updateDataValue = &cappedUpdateDataValue;
    backend.timestampsToReturnSupported = sourceTimestampsOnly ? &historySourceTimestampsOnly
                                                               : &historyTimestampsSupported;
    return backend;
}

using GatheringSetValue = decltype(UA_HistoryDataGathering::setValue);
std::atomic<GatheringSetValue> defaultGatheringSetValue{nullptr};

void stampedGatheringSetValue(UA_Server* server, void* context, const UA_NodeId* sessionId,
                              void* sessionContext, const UA_NodeId* nodeId,
                              UA_Boolean historizing, const UA_DataValue* value) {
    const GatheringSetValue forward = defaultGatheringSetValue.load(std::memory_order_acquire);
    if (!forward || !value) return;
    // Shallow copy: only the timestamp fields change, the variant stays borrowed.
    UA_DataValue stamped = *value;
    if (!stamped.hasServerTimestamp) {
        stamped.serverTimestamp = UA_DateTime_now();
        stamped.hasServerTimestamp = true;
    }
    if (!stamped.hasSourceTimestamp) {
        stamped.sourceTimestamp = stamped.serverTimestamp;
        stamped.hasSourceTimestamp = true;
    }
    forward(server, context, sessionId, sessionContext, nodeId, historizing, &stamped);
}

const char* const kDefaultApplicationUri = "urn:iOPCPlayer:SimulationServer";

int64_t steadyMillis() {
    return std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
}

int64_t steadyMicros() {
    return std::chrono::duration_cast<std::chrono::microseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
}

// Build a UA_NodeId (caller owns; must clear).
UA_NodeId toUA(const NodeId& n) {
    switch (n.type) {
        case NodeIdType::Numeric:
            return UA_NODEID_NUMERIC(n.namespaceIndex, std::get<uint32_t>(n.identifier));
        case NodeIdType::String:
            return UA_NODEID_STRING_ALLOC(n.namespaceIndex,
                                          std::get<std::string>(n.identifier).c_str());
        case NodeIdType::Guid: {
            const auto& g = std::get<Guid>(n.identifier);
            UA_Guid ug;
            ug.data1 = g.data1; ug.data2 = g.data2; ug.data3 = g.data3;
            std::memcpy(ug.data4, g.data4, 8);
            return UA_NODEID_GUID(n.namespaceIndex, ug);
        }
        case NodeIdType::ByteString: {
            const auto& b = std::get<std::vector<uint8_t>>(n.identifier);
            UA_NodeId id;
            UA_NodeId_init(&id);
            id.namespaceIndex = n.namespaceIndex;
            id.identifierType = UA_NODEIDTYPE_BYTESTRING;
            if (!b.empty()) {
                id.identifier.byteString.data = static_cast<UA_Byte*>(UA_malloc(b.size()));
                if (id.identifier.byteString.data) {
                    std::memcpy(id.identifier.byteString.data, b.data(), b.size());
                    id.identifier.byteString.length = b.size();
                }
            }
            return id;
        }
    }
    return UA_NODEID_NULL;
}

// Model namespace index -> server namespace index. ns0 is fixed; indices
// outside the model's table stay as they are (the server rejects unknown ones).
uint16_t mapNamespace(uint16_t ns, const std::vector<uint16_t>& map) {
    return (ns == 0 || ns >= map.size()) ? ns : map[ns];
}

NodeId mapNodeId(const NodeId& n, const std::vector<uint16_t>& map) {
    if (n.isNull()) return n;
    NodeId m = n;
    m.namespaceIndex = mapNamespace(n.namespaceIndex, map);
    return m;
}

UA_DateTime toUADateTime(DateTime tp) {
    using Ticks = std::chrono::duration<int64_t, std::ratio<1, 10000000>>;  // 100 ns
    return UA_DATETIME_UNIX_EPOCH +
        std::chrono::duration_cast<Ticks>(tp.time_since_epoch()).count();
}

// Copy a Variant into a UA_Variant with its exact scalar type. Leaves `dst`
// empty for monostate and array alternatives.
void fillVariantExact(const Variant& src, UA_Variant* dst, const std::vector<uint16_t>& nsMap) {
    UA_Variant_init(dst);
    std::visit([dst, &nsMap](const auto& v) {
        using T = std::decay_t<decltype(v)>;
        auto setCopy = [dst](const void* p, size_t typeIndex) {
            UA_Variant_setScalarCopy(dst, p, &UA_TYPES[typeIndex]);
        };
        if constexpr (std::is_same_v<T, bool>) {
            UA_Boolean x = v; setCopy(&x, UA_TYPES_BOOLEAN);
        } else if constexpr (std::is_same_v<T, int8_t>) {
            UA_SByte x = v; setCopy(&x, UA_TYPES_SBYTE);
        } else if constexpr (std::is_same_v<T, uint8_t>) {
            UA_Byte x = v; setCopy(&x, UA_TYPES_BYTE);
        } else if constexpr (std::is_same_v<T, int16_t>) {
            UA_Int16 x = v; setCopy(&x, UA_TYPES_INT16);
        } else if constexpr (std::is_same_v<T, uint16_t>) {
            UA_UInt16 x = v; setCopy(&x, UA_TYPES_UINT16);
        } else if constexpr (std::is_same_v<T, int32_t>) {
            UA_Int32 x = v; setCopy(&x, UA_TYPES_INT32);
        } else if constexpr (std::is_same_v<T, uint32_t>) {
            UA_UInt32 x = v; setCopy(&x, UA_TYPES_UINT32);
        } else if constexpr (std::is_same_v<T, int64_t>) {
            UA_Int64 x = v; setCopy(&x, UA_TYPES_INT64);
        } else if constexpr (std::is_same_v<T, uint64_t>) {
            UA_UInt64 x = v; setCopy(&x, UA_TYPES_UINT64);
        } else if constexpr (std::is_same_v<T, float>) {
            UA_Float x = v; setCopy(&x, UA_TYPES_FLOAT);
        } else if constexpr (std::is_same_v<T, double>) {
            UA_Double x = v; setCopy(&x, UA_TYPES_DOUBLE);
        } else if constexpr (std::is_same_v<T, std::string>) {
            UA_String* s = UA_String_new();
            if (!s) return;
            *s = UA_STRING_ALLOC(v.c_str());
            UA_Variant_setScalar(dst, s, &UA_TYPES[UA_TYPES_STRING]);
        } else if constexpr (std::is_same_v<T, DateTime>) {
            UA_DateTime x = toUADateTime(v); setCopy(&x, UA_TYPES_DATETIME);
        } else if constexpr (std::is_same_v<T, Guid>) {
            UA_Guid g;
            g.data1 = v.data1; g.data2 = v.data2; g.data3 = v.data3;
            std::memcpy(g.data4, v.data4, 8);
            setCopy(&g, UA_TYPES_GUID);
        } else if constexpr (std::is_same_v<T, Variant::ByteString>) {
            UA_ByteString bs;
            bs.length = v.data.size();
            bs.data = const_cast<UA_Byte*>(v.data.data());  // borrowed; setCopy deep-copies
            if (bs.length == 0) bs.data = nullptr;
            setCopy(&bs, UA_TYPES_BYTESTRING);
        } else if constexpr (std::is_same_v<T, NodeId>) {
            UA_NodeId* n = UA_NodeId_new();
            if (!n) return;
            *n = toUA(mapNodeId(v, nsMap));
            UA_Variant_setScalar(dst, n, &UA_TYPES[UA_TYPES_NODEID]);
        } else if constexpr (std::is_same_v<T, ExpandedNodeId>) {
            UA_ExpandedNodeId* e = UA_ExpandedNodeId_new();
            if (!e) return;
            e->nodeId = toUA(mapNodeId(v.nodeId, nsMap));
            UA_Variant_setScalar(dst, e, &UA_TYPES[UA_TYPES_EXPANDEDNODEID]);
        } else if constexpr (std::is_same_v<T, StatusCode>) {
            UA_StatusCode x = v.code; setCopy(&x, UA_TYPES_STATUSCODE);
        } else if constexpr (std::is_same_v<T, QualifiedName>) {
            UA_QualifiedName* q = UA_QualifiedName_new();
            if (!q) return;
            q->namespaceIndex = mapNamespace(v.namespaceIndex, nsMap);
            q->name = UA_STRING_ALLOC(v.name.c_str());
            UA_Variant_setScalar(dst, q, &UA_TYPES[UA_TYPES_QUALIFIEDNAME]);
        } else if constexpr (std::is_same_v<T, LocalizedText>) {
            UA_LocalizedText* t = UA_LocalizedText_new();
            if (!t) return;
            t->locale = UA_STRING_ALLOC(v.locale.c_str());
            t->text = UA_STRING_ALLOC(v.text.c_str());
            UA_Variant_setScalar(dst, t, &UA_TYPES[UA_TYPES_LOCALIZEDTEXT]);
        }
    }, src.rawValue());
}

std::string trimmed(const std::string& s) {
    size_t b = 0, e = s.size();
    while (b < e && std::isspace(static_cast<unsigned char>(s[b]))) ++b;
    while (e > b && std::isspace(static_cast<unsigned char>(s[e - 1]))) --e;
    return s.substr(b, e - b);
}

// Lossless textual form of a scalar, used to re-parse it into another type.
std::string scalarText(const Variant& v) {
    if (v.is<std::string>()) return v.get<std::string>();
    if (v.is<bool>()) return v.get<bool>() ? "true" : "false";
    if (v.is<double>() || v.is<float>()) {
        const double d = v.is<double>() ? v.get<double>() : static_cast<double>(v.get<float>());
        char buf[64];
        const auto res = std::to_chars(buf, buf + sizeof(buf), d);
        return res.ec == std::errc() ? std::string(buf, res.ptr) : v.toString();
    }
    if (v.is<LocalizedText>()) return v.get<LocalizedText>().text;
    return v.toString();
}

// Element texts of an array value (string literals parsed per element), or
// nullopt for scalars.
std::optional<std::vector<std::string>> arrayItems(const Variant& v) {
    if (const auto* strings = std::get_if<std::vector<std::string>>(&v.rawValue())) return *strings;
    if (const auto* variants = std::get_if<std::vector<Variant>>(&v.rawValue())) {
        std::vector<std::string> out;
        out.reserve(variants->size());
        for (const auto& e : *variants) out.push_back(scalarText(e));
        return out;
    }
    if (!v.isArray()) return std::nullopt;
    // Other typed vectors: go through the textual form element by element.
    std::vector<std::string> out;
    std::visit([&out](const auto& x) {
        using T = std::decay_t<decltype(x)>;
        if constexpr (requires { x.size(); typename T::value_type; } &&
                      !std::is_same_v<T, std::string> &&
                      !std::is_same_v<T, Variant::ByteString>) {
            for (const auto& e : x) {
                using E = std::decay_t<decltype(e)>;
                if constexpr (std::is_constructible_v<Variant, E>) out.push_back(scalarText(Variant(E(e))));
            }
        }
    }, v.rawValue());
    return out;
}

bool parseBool(const std::string& text, UA_Boolean& out) {
    std::string s = trimmed(text);
    for (char& c : s) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    if (s == "true" || s == "1" || s == "yes" || s == "on") { out = true; return true; }
    if (s == "false" || s == "0" || s == "no" || s == "off" || s.empty()) { out = false; return true; }
    return false;
}

template <typename T>
bool parseInteger(const std::string& text, T& out) {
    const std::string s = trimmed(text);
    if (s.empty()) return false;
    const char* first = s.data();
    const char* last = first + s.size();
    if (*first == '+') ++first;
    const auto res = std::from_chars(first, last, out);
    return res.ec == std::errc() && res.ptr == last;
}

bool parseReal(const std::string& text, double& out) {
    std::istringstream is(trimmed(text));
    is.imbue(std::locale::classic());
    is >> out;
    return !is.fail() && (is >> std::ws).eof() && std::isfinite(out);
}

// ISO 8601 "YYYY-MM-DD[T ]HH:MM:SS", interpreted as UTC.
bool parseDateTime(const std::string& text, UA_DateTime& out) {
    std::string s = trimmed(text);
    for (char& c : s) if (c == 'T') c = ' ';
    std::tm tm{};
    std::istringstream is(s);
    is.imbue(std::locale::classic());
    is >> std::get_time(&tm, "%Y-%m-%d %H:%M:%S");
    if (is.fail()) return false;
    const time_t t = timegm(&tm);
    out = UA_DATETIME_UNIX_EPOCH + static_cast<UA_DateTime>(t) * UA_DATETIME_SEC;
    return true;
}

// "low..high" (the editor's Range notation).
bool parseRange(const std::string& text, UA_Range& out) {
    const std::string s = trimmed(text);
    const size_t sep = s.find("..");
    if (sep == std::string::npos) return false;
    double low = 0, high = 0;
    if (!parseReal(s.substr(0, sep), low) || !parseReal(s.substr(sep + 2), high)) return false;
    out.low = low;
    out.high = high;
    return true;
}

// Default value for a builtin type: zero / false / "" / null, DateTime = now.
void* defaultScalar(const UA_DataType* type) {
    void* p = UA_new(type);
    if (p && type == &UA_TYPES[UA_TYPES_DATETIME]) {
        *static_cast<UA_DateTime*>(p) = UA_DateTime_now();
    }
    return p;
}

// Parse `text` into a new value of `type`; nullptr if it is not a valid literal.
// NodeIds and QualifiedNames are written with model namespace indices.
void* parseScalar(const std::string& text, const UA_DataType* type, const std::vector<uint16_t>& nsMap) {
    void* p = UA_new(type);
    if (!p) return nullptr;
    bool ok = false;
    if (type == &UA_TYPES[UA_TYPES_RANGE]) {
        ok = parseRange(text, *static_cast<UA_Range*>(p));
        if (!ok) { UA_delete(p, type); return nullptr; }
        return p;
    }
    switch (type->typeKind) {
        case UA_DATATYPEKIND_BOOLEAN: ok = parseBool(text, *static_cast<UA_Boolean*>(p)); break;
        case UA_DATATYPEKIND_SBYTE:   ok = parseInteger(text, *static_cast<UA_SByte*>(p)); break;
        case UA_DATATYPEKIND_BYTE:    ok = parseInteger(text, *static_cast<UA_Byte*>(p)); break;
        case UA_DATATYPEKIND_INT16:   ok = parseInteger(text, *static_cast<UA_Int16*>(p)); break;
        case UA_DATATYPEKIND_UINT16:  ok = parseInteger(text, *static_cast<UA_UInt16*>(p)); break;
        case UA_DATATYPEKIND_INT32:   ok = parseInteger(text, *static_cast<UA_Int32*>(p)); break;
        case UA_DATATYPEKIND_UINT32:  ok = parseInteger(text, *static_cast<UA_UInt32*>(p)); break;
        case UA_DATATYPEKIND_INT64:   ok = parseInteger(text, *static_cast<UA_Int64*>(p)); break;
        case UA_DATATYPEKIND_UINT64:  ok = parseInteger(text, *static_cast<UA_UInt64*>(p)); break;
        case UA_DATATYPEKIND_FLOAT: {
            double d = 0;
            ok = parseReal(text, d) && std::fabs(d) <= 3.402823466e38;
            if (ok) *static_cast<UA_Float*>(p) = static_cast<UA_Float>(d);
            break;
        }
        case UA_DATATYPEKIND_DOUBLE:  ok = parseReal(text, *static_cast<UA_Double*>(p)); break;
        case UA_DATATYPEKIND_STRING:
        case UA_DATATYPEKIND_XMLELEMENT:
            *static_cast<UA_String*>(p) = UA_STRING_ALLOC(text.c_str());
            ok = true;
            break;
        case UA_DATATYPEKIND_DATETIME: ok = parseDateTime(text, *static_cast<UA_DateTime*>(p)); break;
        case UA_DATATYPEKIND_GUID: {
            const std::string s = trimmed(text);
            const Guid g = Guid::fromString(s);
            ok = !s.empty() && (g != Guid{} || s.find_first_not_of("{}-0 ") == std::string::npos);
            if (ok) {
                auto* ug = static_cast<UA_Guid*>(p);
                ug->data1 = g.data1; ug->data2 = g.data2; ug->data3 = g.data3;
                std::memcpy(ug->data4, g.data4, 8);
            }
            break;
        }
        case UA_DATATYPEKIND_BYTESTRING: {
            auto* bs = static_cast<UA_ByteString*>(p);
            UA_String in = UA_STRING(const_cast<char*>(text.c_str()));
            if (UA_ByteString_fromBase64(bs, &in) != UA_STATUSCODE_GOOD) {
                UA_ByteString_clear(bs);
                *bs = UA_BYTESTRING_ALLOC(text.c_str());  // raw UTF-8 bytes
            }
            ok = true;
            break;
        }
        case UA_DATATYPEKIND_NODEID:
            *static_cast<UA_NodeId*>(p) = toUA(mapNodeId(NodeId::fromString(trimmed(text)), nsMap));
            ok = true;
            break;
        case UA_DATATYPEKIND_EXPANDEDNODEID:
            static_cast<UA_ExpandedNodeId*>(p)->nodeId =
                toUA(mapNodeId(NodeId::fromString(trimmed(text)), nsMap));
            ok = true;
            break;
        case UA_DATATYPEKIND_STATUSCODE: {
            try {
                size_t used = 0;
                const std::string s = trimmed(text);
                const unsigned long v = std::stoul(s, &used, 0);
                ok = used == s.size() && v <= 0xFFFFFFFFul;
                if (ok) *static_cast<UA_StatusCode*>(p) = static_cast<UA_StatusCode>(v);
            } catch (const std::exception&) {
                ok = false;
            }
            break;
        }
        case UA_DATATYPEKIND_QUALIFIEDNAME: {
            auto* q = static_cast<UA_QualifiedName*>(p);
            const std::string s = trimmed(text);
            const size_t colon = s.find(':');
            UA_UInt16 ns = 0;
            if (colon != std::string::npos && parseInteger(s.substr(0, colon), ns)) {
                q->namespaceIndex = mapNamespace(ns, nsMap);
                q->name = UA_STRING_ALLOC(s.substr(colon + 1).c_str());
            } else {
                q->name = UA_STRING_ALLOC(s.c_str());
            }
            ok = true;
            break;
        }
        case UA_DATATYPEKIND_LOCALIZEDTEXT:
            static_cast<UA_LocalizedText*>(p)->text = UA_STRING_ALLOC(text.c_str());
            ok = true;
            break;
        default:
            break;
    }
    if (!ok) {
        UA_delete(p, type);
        return nullptr;
    }
    return p;
}

// How a variable's value is derived from its DataType.
struct ValueType {
    enum class Kind { Builtin, Any, NoDefault };
    Kind kind = Kind::Any;
    const UA_DataType* type = nullptr;  // Builtin only
    bool isEnum = false;
};

// Walk the DataType hierarchy (inverse HasSubtype) up to the builtin type it
// encodes. Enumerations are Int32; abstract Number/Integer/UInteger default to
// Double/Int32/UInt32; Range is the one structure with a literal notation;
// other structures have no generic default.
ValueType resolveValueType(UA_Server* server, const UA_NodeId& dataType) {
    if (UA_NodeId_isNull(&dataType)) return {ValueType::Kind::Any, nullptr, false};

    ValueType result{ValueType::Kind::NoDefault, nullptr, false};
    UA_NodeId cur;
    UA_NodeId_copy(&dataType, &cur);
    for (int depth = 0; depth < 32; ++depth) {
        if (cur.namespaceIndex == 0 && cur.identifierType == UA_NODEIDTYPE_NUMERIC) {
            const UA_UInt32 id = cur.identifier.numeric;
            UA_UInt32 builtin = 0;
            if (id >= UA_NS0ID_BOOLEAN && id <= UA_NS0ID_LOCALIZEDTEXT) builtin = id;
            else if (id == UA_NS0ID_ENUMERATION) { builtin = UA_NS0ID_INT32; result.isEnum = true; }
            else if (id == UA_NS0ID_NUMBER)      builtin = UA_NS0ID_DOUBLE;
            else if (id == UA_NS0ID_INTEGER)     builtin = UA_NS0ID_INT32;
            else if (id == UA_NS0ID_UINTEGER)    builtin = UA_NS0ID_UINT32;
            else if (id == UA_NS0ID_RANGE) {
                result = {ValueType::Kind::Builtin, &UA_TYPES[UA_TYPES_RANGE], false};
                break;
            }
            else if (id == UA_NS0ID_BASEDATATYPE) { result = {ValueType::Kind::Any, nullptr, false}; break; }
            else if (id == UA_NS0ID_STRUCTURE || id == UA_NS0ID_DATAVALUE ||
                     id == UA_NS0ID_DIAGNOSTICINFO) break;
            if (builtin != 0) {
                const UA_NodeId typeId = UA_NODEID_NUMERIC(0, builtin);
                if (const UA_DataType* t = UA_findDataType(&typeId))
                    result = {ValueType::Kind::Builtin, t, result.isEnum};
                break;
            }
        }
        UA_BrowseDescription bd;
        UA_BrowseDescription_init(&bd);
        bd.nodeId = cur;  // borrowed, bd is not cleared
        bd.browseDirection = UA_BROWSEDIRECTION_INVERSE;
        bd.referenceTypeId = UA_NODEID_NUMERIC(0, UA_NS0ID_HASSUBTYPE);
        bd.includeSubtypes = false;
        bd.resultMask = UA_BROWSERESULTMASK_NONE;
        UA_BrowseResult br = UA_Server_browse(server, 1, &bd);
        UA_NodeId next;
        UA_NodeId_init(&next);
        const bool found = br.statusCode == UA_STATUSCODE_GOOD && br.referencesSize > 0;
        if (found) UA_NodeId_copy(&br.references[0].nodeId.nodeId, &next);
        UA_BrowseResult_clear(&br);
        UA_NodeId_clear(&cur);
        cur = next;
        if (!found) break;
    }
    UA_NodeId_clear(&cur);
    return result;
}

// True when `type` is `ancestor` (ns=0 numeric) or one of its subtypes.
bool isSubtypeOf(UA_Server* server, const UA_NodeId& type, UA_UInt32 ancestor) {
    if (UA_NodeId_isNull(&type)) return false;
    UA_NodeId cur;
    UA_NodeId_copy(&type, &cur);
    bool hit = false;
    for (int depth = 0; depth < 32 && !hit; ++depth) {
        if (cur.namespaceIndex == 0 && cur.identifierType == UA_NODEIDTYPE_NUMERIC &&
            cur.identifier.numeric == ancestor) {
            hit = true;
            break;
        }
        UA_BrowseDescription bd;
        UA_BrowseDescription_init(&bd);
        bd.nodeId = cur;
        bd.browseDirection = UA_BROWSEDIRECTION_INVERSE;
        bd.referenceTypeId = UA_NODEID_NUMERIC(0, UA_NS0ID_HASSUBTYPE);
        bd.includeSubtypes = false;
        bd.resultMask = UA_BROWSERESULTMASK_NONE;
        UA_BrowseResult br = UA_Server_browse(server, 1, &bd);
        UA_NodeId next;
        UA_NodeId_init(&next);
        const bool found = br.statusCode == UA_STATUSCODE_GOOD && br.referencesSize > 0;
        if (found) UA_NodeId_copy(&br.references[0].nodeId.nodeId, &next);
        UA_BrowseResult_clear(&br);
        UA_NodeId_clear(&cur);
        cur = next;
        if (!found) break;
    }
    UA_NodeId_clear(&cur);
    return hit;
}

// Default value of a matrix (ValueRank >= 2) without a usable literal, so
// clients see the shape and can edit it at once. Fixed ArrayDimensions give a
// zero-filled matrix of exactly that shape; open (0) or oversized ones give a
// 1 x … x 1 matrix: a zero dimension is not decodable on the wire, and the
// variable's ArrayDimensions still accept writes of any shape.
void buildDefaultMatrix(const ServerNodeDescriptor& desc, const UA_DataType* elemType, UA_Variant* out) {
    UA_Variant_init(out);
    if (!elemType || desc.valueRank < 2) return;
    const auto rank = static_cast<size_t>(desc.valueRank);
    // Upper bound for a generated default; larger shapes start as 1 x … x 1.
    constexpr size_t kMaxDefaultElements = 65'536;
    size_t count = 1;
    bool fixedShape = desc.arrayDimensions.size() == rank;
    if (fixedShape) {
        for (const uint32_t d : desc.arrayDimensions) {
            if (d == 0 || count > kMaxDefaultElements / d) { fixedShape = false; break; }
            count *= d;
        }
    }
    if (!fixedShape) count = 1;
    auto* dims = static_cast<UA_UInt32*>(UA_Array_new(rank, &UA_TYPES[UA_TYPES_UINT32]));
    if (!dims) return;
    void* arr = UA_Array_new(count, elemType);  // zeroed = the type's default
    if (!arr) {
        UA_Array_delete(dims, rank, &UA_TYPES[UA_TYPES_UINT32]);
        return;
    }
    if (elemType == &UA_TYPES[UA_TYPES_DATETIME]) {
        const UA_DateTime now = UA_DateTime_now();
        for (size_t i = 0; i < count; ++i) static_cast<UA_DateTime*>(arr)[i] = now;
    }
    for (size_t i = 0; i < rank; ++i) dims[i] = fixedShape ? desc.arrayDimensions[i] : 1;
    UA_Variant_setArray(out, arr, count, elemType);
    out->arrayDimensions = dims;
    out->arrayDimensionsSize = rank;
}

// Initial value for a Variable/VariableType matching its DataType and
// ValueRank, so the server's type check accepts it. An empty value is left
// only where no generic default exists (accepted via allowEmptyVariables).
// `invalidItems` counts literals that did not parse and got the default.
void buildInitialValue(UA_Server* server, const ServerNodeDescriptor& desc,
                       const std::vector<uint16_t>& nsMap, UA_Variant* out, size_t& invalidItems) {
    UA_Variant_init(out);
    UA_NodeId dt = desc.dataType.isNull() ? UA_NODEID_NULL : toUA(mapNodeId(desc.dataType, nsMap));
    const ValueType vt = resolveValueType(server, dt);
    // Enumerations travel as Int32 but must carry the enum's own DataType to
    // pass the type check (the enum is registered as a custom type).
    const UA_DataType* enumType = vt.isEnum
        ? UA_findDataTypeWithCustom(&dt, UA_Server_getConfig(server)->customDataTypes) : nullptr;
    if (enumType && enumType->typeKind != UA_DATATYPEKIND_ENUM) enumType = nullptr;
    UA_NodeId_clear(&dt);
    struct EnumRetype {
        UA_Variant* v;
        const UA_DataType* type;
        ~EnumRetype() { if (type && v->type == &UA_TYPES[UA_TYPES_INT32]) v->type = type; }
    } retype{out, enumType};

    const int32_t rank = desc.valueRank;
    const auto items = arrayItems(desc.value);
    const bool needsArray = rank == UA_VALUERANK_ONE_OR_MORE_DIMENSIONS || rank >= 1;

    // Arrays: parse each element for the DataType.
    if (items && (needsArray || rank == UA_VALUERANK_ANY ||
                  rank == UA_VALUERANK_SCALAR_OR_ONE_DIMENSION)) {
        const size_t n = items->size();
        const UA_DataType* elemType = vt.kind == ValueType::Kind::Builtin ? vt.type
            : vt.kind == ValueType::Kind::Any ? &UA_TYPES[UA_TYPES_STRING] : nullptr;
        if (!elemType) return;  // structures without a literal notation
        if (n == 0) {
            // An empty matrix literal has no shape: without ArrayDimensions
            // open62541 sees one dimension and rejects it for rank >= 2.
            if (rank >= 2) {
                buildDefaultMatrix(desc, elemType, out);
                return;
            }
            out->type = elemType;
            out->data = UA_EMPTY_ARRAY_SENTINEL;
            out->arrayLength = 0;
            return;
        }
        void* arr = UA_Array_new(n, elemType);
        if (!arr) return;
        for (size_t i = 0; i < n; ++i) {
            void* p = parseScalar((*items)[i], elemType, nsMap);
            if (!p) { ++invalidItems; p = defaultScalar(elemType); }
            if (!p) continue;
            // Shallow move of the parsed element into the array slot.
            std::memcpy(static_cast<char*>(arr) + i * elemType->memSize, p, elemType->memSize);
            UA_free(p);
        }
        UA_Variant_setArray(out, arr, n, elemType);
        // A matrix needs matching dimensions; otherwise keep the flat array only
        // for rank 1 / OneOrMore and use the default matrix for rank >= 2.
        if (rank >= 2) {
            size_t product = desc.arrayDimensions.empty() ? 0 : 1;
            for (uint32_t d : desc.arrayDimensions) product *= d;
            if (desc.arrayDimensions.size() == static_cast<size_t>(rank) && product == n) {
                out->arrayDimensions = static_cast<UA_UInt32*>(
                    UA_Array_new(desc.arrayDimensions.size(), &UA_TYPES[UA_TYPES_UINT32]));
                if (out->arrayDimensions) {
                    std::copy(desc.arrayDimensions.begin(), desc.arrayDimensions.end(), out->arrayDimensions);
                    out->arrayDimensionsSize = desc.arrayDimensions.size();
                }
            } else {
                UA_Variant_clear(out);
                ++invalidItems;
                buildDefaultMatrix(desc, elemType, out);
            }
        }
        return;
    }

    if (rank >= 2) {
        // Structures without a literal notation stay empty (allowEmptyVariables).
        if (vt.kind == ValueType::Kind::Builtin) buildDefaultMatrix(desc, vt.type, out);
        return;
    }

    // Scalar given as a one-element list (e.g. a single quoted value).
    Variant single;
    if (items) {
        if (!items->empty()) single = Variant(items->front());
    } else {
        single = desc.value;
    }

    UA_Variant scalar;
    UA_Variant_init(&scalar);
    switch (vt.kind) {
        case ValueType::Kind::NoDefault:
            return;
        case ValueType::Kind::Any:
            fillVariantExact(single, &scalar, nsMap);
            break;
        case ValueType::Kind::Builtin: {
            if (needsArray && single.isEmpty()) {
                out->type = vt.type;
                out->data = UA_EMPTY_ARRAY_SENTINEL;
                out->arrayLength = 0;
                return;
            }
            UA_Variant given;
            fillVariantExact(single, &given, nsMap);
            if (given.type == vt.type && UA_Variant_isScalar(&given)) {
                scalar = given;  // take ownership
            } else {
                UA_Variant_clear(&given);
                void* p = single.isEmpty() ? nullptr : parseScalar(scalarText(single), vt.type, nsMap);
                if (!p && !single.isEmpty()) ++invalidItems;
                if (!p && vt.type != &UA_TYPES[UA_TYPES_RANGE]) p = defaultScalar(vt.type);
                if (p) UA_Variant_setScalar(&scalar, p, vt.type);
            }
            break;
        }
    }

    if (needsArray && scalar.type && UA_Variant_isScalar(&scalar)) {
        UA_Variant_setArrayCopy(out, scalar.data, 1, scalar.type);
        UA_Variant_clear(&scalar);
        return;
    }
    *out = scalar;
}

bool isSimulatable(const UA_DataType* t) {
    if (!t) return false;
    switch (t->typeKind) {
        case UA_DATATYPEKIND_BOOLEAN: case UA_DATATYPEKIND_SBYTE: case UA_DATATYPEKIND_BYTE:
        case UA_DATATYPEKIND_INT16:   case UA_DATATYPEKIND_UINT16: case UA_DATATYPEKIND_INT32:
        case UA_DATATYPEKIND_UINT32:  case UA_DATATYPEKIND_INT64:  case UA_DATATYPEKIND_UINT64:
        case UA_DATATYPEKIND_FLOAT:   case UA_DATATYPEKIND_DOUBLE:   case UA_DATATYPEKIND_ENUM:
            return true;
        default:
            return false;
    }
}

// Numeric view of a simulatable scalar (the variable's initial value).
double scalarAsDouble(const UA_Variant& v) {
    if (!v.type || !v.data) return 0;
    switch (v.type->typeKind) {
        case UA_DATATYPEKIND_BOOLEAN: return *static_cast<UA_Boolean*>(v.data) ? 1 : 0;
        case UA_DATATYPEKIND_SBYTE:   return *static_cast<UA_SByte*>(v.data);
        case UA_DATATYPEKIND_BYTE:    return *static_cast<UA_Byte*>(v.data);
        case UA_DATATYPEKIND_INT16:   return *static_cast<UA_Int16*>(v.data);
        case UA_DATATYPEKIND_UINT16:  return *static_cast<UA_UInt16*>(v.data);
        case UA_DATATYPEKIND_INT32:
        case UA_DATATYPEKIND_ENUM:    return *static_cast<UA_Int32*>(v.data);
        case UA_DATATYPEKIND_UINT32:  return *static_cast<UA_UInt32*>(v.data);
        case UA_DATATYPEKIND_INT64:   return static_cast<double>(*static_cast<UA_Int64*>(v.data));
        case UA_DATATYPEKIND_UINT64:  return static_cast<double>(*static_cast<UA_UInt64*>(v.data));
        case UA_DATATYPEKIND_FLOAT:   return *static_cast<UA_Float*>(v.data);
        case UA_DATATYPEKIND_DOUBLE:  return *static_cast<UA_Double*>(v.data);
        default: return 0;
    }
}

int64_t scalarAsInt64(const UA_Variant& v) {
    if (!v.type || !v.data) return 0;
    switch (v.type->typeKind) {
        case UA_DATATYPEKIND_INT64:  return *static_cast<UA_Int64*>(v.data);
        case UA_DATATYPEKIND_UINT64: return static_cast<int64_t>(*static_cast<UA_UInt64*>(v.data));
        default: {
            const double d = scalarAsDouble(v);
            return std::isfinite(d) ? static_cast<int64_t>(d) : 0;
        }
    }
}

// Valid values of an Enumeration DataType from its EnumStrings / EnumValues.
std::vector<int32_t> enumValuesOfType(UA_Server* server, const UA_NodeId& dataType) {
    std::vector<int32_t> values;
    UA_Variant v;
    UA_Variant_init(&v);
    if (UA_Server_readObjectProperty(server, dataType,
            UA_QUALIFIEDNAME(0, const_cast<char*>("EnumStrings")), &v) == UA_STATUSCODE_GOOD &&
        v.type == &UA_TYPES[UA_TYPES_LOCALIZEDTEXT]) {
        for (size_t i = 0; i < v.arrayLength && i < 1'000'000; ++i) values.push_back(static_cast<int32_t>(i));
    }
    UA_Variant_clear(&v);
    if (!values.empty()) return values;
    if (UA_Server_readObjectProperty(server, dataType,
            UA_QUALIFIEDNAME(0, const_cast<char*>("EnumValues")), &v) == UA_STATUSCODE_GOOD) {
        if (v.type == &UA_TYPES[UA_TYPES_ENUMVALUETYPE]) {
            const auto* ev = static_cast<const UA_EnumValueType*>(v.data);
            for (size_t i = 0; i < v.arrayLength; ++i) values.push_back(static_cast<int32_t>(ev[i].value));
        } else if (v.type == &UA_TYPES[UA_TYPES_EXTENSIONOBJECT]) {
            const auto* eo = static_cast<const UA_ExtensionObject*>(v.data);
            for (size_t i = 0; i < v.arrayLength; ++i) {
                if (eo[i].encoding >= UA_EXTENSIONOBJECT_DECODED &&
                    eo[i].content.decoded.type == &UA_TYPES[UA_TYPES_ENUMVALUETYPE]) {
                    values.push_back(static_cast<int32_t>(
                        static_cast<const UA_EnumValueType*>(eo[i].content.decoded.data)->value));
                }
            }
        }
    }
    UA_Variant_clear(&v);
    return values;
}

// Stop a started EventLoop that the server lifecycle did not stop (failed
// startup), so the server can be deleted.
void stopEventLoop(UA_Server* server) {
    UA_EventLoop* el = UA_Server_getConfig(server)->eventLoop;
    if (!el || el->state == UA_EVENTLOOPSTATE_FRESH || el->state == UA_EVENTLOOPSTATE_STOPPED)
        return;
    el->stop(el);
    for (int i = 0; i < 50 && el->state != UA_EVENTLOOPSTATE_STOPPED &&
                    el->state != UA_EVENTLOOPSTATE_FRESH; ++i) {
        if (el->run(el, 100) != UA_STATUSCODE_GOOD) break;
    }
}

std::optional<std::vector<uint8_t>> readFileBytes(const std::string& path) {
    std::ifstream f(path, std::ios::binary);
    if (!f) return std::nullopt;
    std::vector<uint8_t> data((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
    if (data.empty()) return std::nullopt;
    return data;
}

bool writeFileBytes(const std::string& path, const UA_ByteString& bytes, bool privateKey) {
    {
        std::ofstream f(path, std::ios::binary | std::ios::trunc);
        if (!f) return false;
        f.write(reinterpret_cast<const char*>(bytes.data), static_cast<std::streamsize>(bytes.length));
        if (!f.good()) return false;
    }
    if (privateKey) ::chmod(path.c_str(), S_IRUSR | S_IWUSR);
    return true;
}

// Stable short hash for per-ApplicationUri certificate file names.
std::string fnv1aHex(const std::string& s) {
    uint64_t h = 1469598103934665603ull;
    for (unsigned char c : s) { h ^= c; h *= 1099511628211ull; }
    char buf[17];
    std::snprintf(buf, sizeof(buf), "%016llx", static_cast<unsigned long long>(h));
    return buf;
}

// Hostname and non-loopback, non-link-local addresses for LAN endpoint URLs.
std::vector<std::string> lanEndpointUrls(uint16_t port) {
    std::vector<std::string> urls;
    const std::string suffix = ":" + std::to_string(port);
    char host[256] = {};
    if (::gethostname(host, sizeof(host) - 1) == 0 && host[0] != '\0') {
        std::string h(host);
        if (h.find('.') == std::string::npos) h += ".local";
        urls.push_back("opc.tcp://" + h + suffix);
    }
    ifaddrs* list = nullptr;
    if (::getifaddrs(&list) == 0) {
        for (ifaddrs* a = list; a; a = a->ifa_next) {
            if (!a->ifa_addr || !(a->ifa_flags & IFF_UP) || (a->ifa_flags & IFF_LOOPBACK)) continue;
            char buf[INET6_ADDRSTRLEN] = {};
            if (a->ifa_addr->sa_family == AF_INET) {
                const auto* in = reinterpret_cast<const sockaddr_in*>(a->ifa_addr);
                if (::inet_ntop(AF_INET, &in->sin_addr, buf, sizeof(buf)))
                    urls.push_back("opc.tcp://" + std::string(buf) + suffix);
            } else if (a->ifa_addr->sa_family == AF_INET6) {
                const auto* in6 = reinterpret_cast<const sockaddr_in6*>(a->ifa_addr);
                if (IN6_IS_ADDR_LINKLOCAL(&in6->sin6_addr)) continue;
                if (::inet_ntop(AF_INET6, &in6->sin6_addr, buf, sizeof(buf)))
                    urls.push_back("opc.tcp://[" + std::string(buf) + "]" + suffix);
            }
        }
        ::freeifaddrs(list);
    }
    std::sort(urls.begin() + (urls.empty() ? 0 : 1), urls.end());
    urls.erase(std::unique(urls.begin(), urls.end()), urls.end());
    return urls;
}

os_log_t simServerLog() {
    static os_log_t log = os_log_create("com.LucasAapps.iOPCPlayer", "simserver.core");
    return log;
}

const char* logLevelName(UA_LogLevel level) {
    switch (level) {
        case UA_LOGLEVEL_INFO:    return "info";
        case UA_LOGLEVEL_WARNING: return "warning";
        case UA_LOGLEVEL_ERROR:   return "error";
        case UA_LOGLEVEL_FATAL:   return "fatal";
        default:                  return "debug";
    }
}

const char* logCategoryName(UA_LogCategory category) {
    switch (category) {
        case UA_LOGCATEGORY_NETWORK:        return "network";
        case UA_LOGCATEGORY_SECURECHANNEL:  return "channel";
        case UA_LOGCATEGORY_SESSION:        return "session";
        case UA_LOGCATEGORY_SERVER:         return "server";
        case UA_LOGCATEGORY_CLIENT:         return "client";
        case UA_LOGCATEGORY_USERLAND:       return "model";
        case UA_LOGCATEGORY_SECURITYPOLICY: return "security";
        case UA_LOGCATEGORY_EVENTLOOP:      return "eventloop";
        case UA_LOGCATEGORY_PUBSUB:         return "pubsub";
        case UA_LOGCATEGORY_DISCOVERY:      return "discovery";
        default:                            return "server";
    }
}

} // namespace
#endif

// ServerImpl
//
// Lock order (acquire left to right, never in reverse):
//
//   mutex_  ->  loopMutex_  ->  open62541 locks (service lock, EventLoop/timer)
//
// * mutex_ serializes the public API (model, lifecycle, PubSub state). The
//   worker never takes it, so stop() may hold it while joining the worker.
// * loopMutex_ gives exclusive access to the UA_Server: the worker holds it
//   while iterating the EventLoop, bridge threads hold it (LoopGuard) around
//   every UA_Server_* call, so the two never run inside open62541 at the same
//   time. open62541 1.4 needs this: cyclic callbacks (our tick, housekeeping,
//   PubSub publishing) run under the EventLoop's timer lock and then take the
//   service lock, whereas API calls from another thread take the service lock
//   first and the timer lock second (e.g. PubSub registering its publish timer).
// * simVars_, conditions_ and the other simulation state are touched only under
//   loopMutex_ (by the tick on the worker, or by a bridge thread holding a
//   LoopGuard / before the worker exists), so the tick iterates them directly.
// * logMutex_ is a leaf guarding the log ring; the logger callback runs on any
//   thread and takes nothing else.

class ServerImpl {
public:
    ServerImpl() {
#ifdef USE_OPEN62541
        logger_.log = &ServerImpl::logTrampoline;
        logger_.context = this;
        logger_.clear = nullptr;  // owned by ServerImpl, outlives every server instance
#endif
    }

    ~ServerImpl() {
        stop();
#ifdef USE_OPEN62541
        std::lock_guard<std::mutex> lock(mutex_);
        destroyServerLocked();
#endif
    }

    void setApplicationName(const std::string& name) {
        std::lock_guard<std::mutex> lock(mutex_);
        applicationName_ = name;  // applied when the server instance is built
    }

    void setSecurityOptions(const ServerSecurityOptions& options) {
        std::lock_guard<std::mutex> lock(mutex_);
        security_ = options;      // applied when the server instance is (re)built
    }

    void setMaxSubscriptionsPerSession(uint32_t count) {
        std::lock_guard<std::mutex> lock(mutex_);
        maxSubscriptionsPerSession_ = count;  // applied when the server instance is built
    }

    void setSimulateValues(bool on) noexcept { simulateValues_ = on; }
    void setSimulateEvents(bool on) noexcept { simulateEvents_ = on; }

    // Type and origin of the periodic event, as model NodeIds (mapped into the
    // server's namespaces when fired); null means BaseEventType / Server.
    void setEventSimulation(const NodeId& eventType, const NodeId& source) {
#ifdef USE_OPEN62541
        std::lock_guard<std::mutex> lock(mutex_);
        LoopGuard guard(*this);
        eventType_ = eventType;
        eventSource_ = source;
        eventFallbackWarned_ = false;
#else
        (void)eventType;
        (void)source;
#endif
    }
    bool simulatingValues() const noexcept { return simulateValues_.load(); }
    bool simulatingEvents() const noexcept { return simulateEvents_.load(); }
    uint32_t simulationInterval() const noexcept { return simIntervalMs_.load(); }
    uint64_t lastTickMicros() const noexcept { return lastTickMicros_.load(); }

    void setSimulationInterval(uint32_t ms) {
#ifdef USE_OPEN62541
        const uint32_t clamped = std::clamp(ms, kMinSimIntervalMs, kMaxSimIntervalMs);
        std::lock_guard<std::mutex> lock(mutex_);
        simIntervalMs_ = clamped;
        if (server_ && simCallbackRegistered_) {
            LoopGuard guard(*this);
            UA_Server_changeRepeatedCallbackInterval(server_, simCallbackId_,
                                                     static_cast<UA_Double>(clamped));
        }
#else
        simIntervalMs_ = ms;
#endif
    }

    // --- PubSub publisher: publish the simulated numeric/bool variables as a
    // UADP DataSet over UDP multicast, so external subscribers receive them. ---
    Result<void> enablePublisher(double intervalMs, const std::string& url, const PubSubIdentifiers& ids) {
#ifdef USE_OPEN62541
        std::lock_guard<std::mutex> lock(mutex_);
        if (!running_ || !server_)
            return Result<void>(StatusCode{StatusCode::BadServerNotConnected}, "Server not running");
        if (!std::isfinite(intervalMs) || intervalMs <= 0)
            return Result<void>(StatusCode{StatusCode::BadInvalidArgument}, "Invalid publishing interval");
        if (publisherEnabled_) return Result<void>();

        LoopGuard guard(*this);
        if (simVars_.empty())
            return Result<void>(StatusCode{StatusCode::BadNothingToDo},
                "No simulated numeric or boolean variables to publish");

        UA_PubSubConnectionConfig cc;
        memset(&cc, 0, sizeof(cc));
        cc.name = UA_STRING(const_cast<char*>("iOPCPlayer Publisher"));
        cc.enabled = true;
        cc.transportProfileUri = UA_STRING(const_cast<char*>(
            "http://opcfoundation.org/UA-Profile/Transport/pubsub-udp-uadp"));
        setPublisherId(ids, cc);
        UA_NetworkAddressUrlDataType netAddr;
        memset(&netAddr, 0, sizeof(netAddr));
        netAddr.url = UA_STRING(const_cast<char*>(url.c_str()));
        UA_Variant_setScalar(&cc.address, &netAddr, &UA_TYPES[UA_TYPES_NETWORKADDRESSURLDATATYPE]);
        UA_StatusCode rc = UA_Server_addPubSubConnection(server_, &cc, &pubConnId_);
        if (rc != UA_STATUSCODE_GOOD)
            return Result<void>(StatusCode{rc}, "addPubSubConnection failed");

        UA_PublishedDataSetConfig pdsConfig;
        memset(&pdsConfig, 0, sizeof(pdsConfig));
        pdsConfig.publishedDataSetType = UA_PUBSUB_DATASET_PUBLISHEDITEMS;
        pdsConfig.name = UA_STRING(const_cast<char*>("iOPCPlayer DataSet"));
        UA_AddPublishedDataSetResult pdsRes = UA_Server_addPublishedDataSet(server_, &pdsConfig, &pubDataSetId_);
        if (pdsRes.addResult != UA_STATUSCODE_GOOD) {
            disablePublisherLocked();
            return Result<void>(StatusCode{pdsRes.addResult}, "addPublishedDataSet failed");
        }

        for (const auto& sv : simVars_) {
            UA_DataSetFieldConfig f;
            memset(&f, 0, sizeof(f));
            f.dataSetFieldType = UA_PUBSUB_DATASETFIELD_VARIABLE;
            f.field.variable.fieldNameAlias = UA_STRING(const_cast<char*>(sv->name.c_str()));  // copied
            f.field.variable.promotedField = false;
            f.field.variable.publishParameters.publishedVariable = sv->id;
            f.field.variable.publishParameters.attributeId = UA_ATTRIBUTEID_VALUE;
            UA_NodeId fId;
            UA_NodeId_init(&fId);
            const UA_DataSetFieldResult fr = UA_Server_addDataSetField(server_, pubDataSetId_, &f, &fId);
            if (fr.result != UA_STATUSCODE_GOOD) {
                disablePublisherLocked();
                return Result<void>(StatusCode{fr.result}, "addDataSetField failed for " + sv->name);
            }
        }

        UA_WriterGroupConfig wg;
        memset(&wg, 0, sizeof(wg));
        wg.name = UA_STRING(const_cast<char*>("iOPCPlayer WriterGroup"));
        wg.publishingInterval = intervalMs;
        wg.enabled = false;
        wg.writerGroupId = ids.writerGroupId;
        wg.encodingMimeType = UA_PUBSUB_ENCODING_UADP;
        rc = UA_Server_addWriterGroup(server_, pubConnId_, &wg, &pubWriterGroupId_);
        if (rc != UA_STATUSCODE_GOOD) { disablePublisherLocked(); return Result<void>(StatusCode{rc}, "addWriterGroup failed"); }

        UA_DataSetWriterConfig dsw;
        memset(&dsw, 0, sizeof(dsw));
        dsw.name = UA_STRING(const_cast<char*>("iOPCPlayer DataSetWriter"));
        dsw.dataSetWriterId = ids.dataSetWriterId;
        dsw.keyFrameCount = 10;
        UA_NodeId dswId;
        rc = UA_Server_addDataSetWriter(server_, pubWriterGroupId_, pubDataSetId_, &dsw, &dswId);
        if (rc != UA_STATUSCODE_GOOD) { disablePublisherLocked(); return Result<void>(StatusCode{rc}, "addDataSetWriter failed"); }

        rc = UA_Server_setWriterGroupOperational(server_, pubWriterGroupId_);
        if (rc != UA_STATUSCODE_GOOD) { disablePublisherLocked(); return Result<void>(StatusCode{rc}, "setWriterGroupOperational failed"); }

        publisherEnabled_ = true;
        return Result<void>();
#else
        (void)intervalMs; (void)url; (void)ids;
        return Result<void>(StatusCode{StatusCode::BadServiceUnsupported}, "PubSub not available");
#endif
    }

    void disablePublisher() {
#ifdef USE_OPEN62541
        std::lock_guard<std::mutex> lock(mutex_);
        LoopGuard guard(*this);
        disablePublisherLocked();
#endif
    }

    bool publisherEnabled() const noexcept { return publisherEnabled_.load(); }

    // Subscriber: receive a UADP DataSet and mirror each field into a variable
    // under a "PubSubSubscribed" folder, so the client can browse the values.
    // Without field definitions the own publisher's DataSet is expected.
    Result<void> enableSubscriber(const std::string& url, const PubSubIdentifiers& ids,
                                  const std::vector<PubSubFieldDefinition>& fieldDefs) {
#ifdef USE_OPEN62541
        std::lock_guard<std::mutex> lock(mutex_);
        if (!running_ || !server_)
            return Result<void>(StatusCode{StatusCode::BadServerNotConnected}, "Server not running");
        if (subscriberEnabled_) return Result<void>();

        LoopGuard guard(*this);

        std::vector<std::string> names;
        std::vector<const UA_DataType*> types;
        if (fieldDefs.empty()) {
            for (const auto& sv : simVars_) { names.push_back(sv->name); types.push_back(sv->type); }
            if (types.empty())
                return Result<void>(StatusCode{StatusCode::BadNothingToDo},
                    "No published variables to mirror; load a model with numeric or boolean variables");
        } else {
            for (const auto& f : fieldDefs) {
                const UA_NodeId typeId = UA_NODEID_NUMERIC(0, f.builtinType);
                const UA_DataType* t = UA_findDataType(&typeId);
                if (!t || f.builtinType == 0 || f.builtinType > 25)
                    return Result<void>(StatusCode{StatusCode::BadInvalidArgument},
                        "Unsupported field type for " + f.name);
                names.push_back(f.name.empty() ? "Field" + std::to_string(names.size()) : f.name);
                types.push_back(t);
            }
        }
        const size_t n = types.size();

        // Mirror folder
        UA_ObjectAttributes fa = UA_ObjectAttributes_default;
        fa.displayName = UA_LOCALIZEDTEXT(const_cast<char*>("en-US"), const_cast<char*>("PubSubSubscribed"));
        UA_Server_addObjectNode(server_, UA_NODEID_NULL,
            UA_NODEID_NUMERIC(0, UA_NS0ID_OBJECTSFOLDER),
            UA_NODEID_NUMERIC(0, UA_NS0ID_ORGANIZES),
            UA_QUALIFIEDNAME(1, const_cast<char*>("PubSubSubscribed")),
            UA_NODEID_NUMERIC(0, UA_NS0ID_BASEOBJECTTYPE), fa, nullptr, &subFolderId_);

        std::vector<UA_FieldMetaData> meta(n);
        std::vector<UA_FieldTargetVariable> targets(n);
        for (auto& id : subTargetVars_) UA_NodeId_clear(&id);
        subTargetVars_.clear();
        subTargetVars_.resize(n);

        for (size_t i = 0; i < n; ++i) {
            UA_VariableAttributes va = UA_VariableAttributes_default;
            va.displayName = UA_LOCALIZEDTEXT(const_cast<char*>("en-US"), const_cast<char*>(names[i].c_str()));
            va.dataType = types[i]->typeId;
            va.accessLevel = UA_ACCESSLEVELMASK_READ;
            UA_NodeId targetId;
            UA_NodeId_init(&targetId);
            UA_Server_addVariableNode(server_, UA_NODEID_NULL, subFolderId_,
                UA_NODEID_NUMERIC(0, UA_NS0ID_HASCOMPONENT),
                UA_QUALIFIEDNAME(1, const_cast<char*>(names[i].c_str())),
                UA_NODEID_NUMERIC(0, UA_NS0ID_BASEDATAVARIABLETYPE), va, nullptr, &targetId);
            subTargetVars_[i] = targetId;

            UA_FieldMetaData_init(&meta[i]);
            meta[i].name = UA_STRING(const_cast<char*>(names[i].c_str()));
            meta[i].builtInType = static_cast<UA_Byte>(types[i]->typeKind + 1);
            meta[i].dataType = types[i]->typeId;
            meta[i].valueRank = UA_VALUERANK_SCALAR;

            memset(&targets[i], 0, sizeof(UA_FieldTargetVariable));
            targets[i].targetVariable.attributeId = UA_ATTRIBUTEID_VALUE;
            UA_NodeId_copy(&targetId, &targets[i].targetVariable.targetNodeId);
        }
        // Count received DataSets via writes into the first mirror variable.
        subscriberReceived_ = 0;
        if (n > 0) {
            UA_Server_setNodeContext(server_, subTargetVars_[0], this);
            UA_ValueCallback cb{nullptr, &ServerImpl::subscriberWriteTrampoline};
            UA_Server_setVariableNode_valueCallback(server_, subTargetVars_[0], cb);
        }

        auto cleanupTargets = [&]() {
            for (auto& t : targets) UA_NodeId_clear(&t.targetVariable.targetNodeId);
        };

        UA_PubSubConnectionConfig cc;
        memset(&cc, 0, sizeof(cc));
        cc.name = UA_STRING(const_cast<char*>("iOPCPlayer Subscriber"));
        cc.enabled = true;
        cc.transportProfileUri = UA_STRING(const_cast<char*>(
            "http://opcfoundation.org/UA-Profile/Transport/pubsub-udp-uadp"));
        cc.publisherIdType = UA_PUBLISHERIDTYPE_UINT16;
        cc.publisherId.uint16 = 2235;
        UA_NetworkAddressUrlDataType netAddr;
        memset(&netAddr, 0, sizeof(netAddr));
        netAddr.url = UA_STRING(const_cast<char*>(url.c_str()));
        UA_Variant_setScalar(&cc.address, &netAddr, &UA_TYPES[UA_TYPES_NETWORKADDRESSURLDATATYPE]);
        UA_StatusCode rc = UA_Server_addPubSubConnection(server_, &cc, &subConnId_);
        if (rc != UA_STATUSCODE_GOOD) { cleanupTargets(); disableSubscriberLocked(); return Result<void>(StatusCode{rc}, "addPubSubConnection (sub) failed"); }

        UA_ReaderGroupConfig rg;
        memset(&rg, 0, sizeof(rg));
        rg.name = UA_STRING(const_cast<char*>("iOPCPlayer ReaderGroup"));
        rc = UA_Server_addReaderGroup(server_, subConnId_, &rg, &subReaderGroupId_);
        if (rc != UA_STATUSCODE_GOOD) { cleanupTargets(); disableSubscriberLocked(); return Result<void>(StatusCode{rc}, "addReaderGroup failed"); }

        UA_DataSetReaderConfig drc;
        memset(&drc, 0, sizeof(drc));
        drc.name = UA_STRING(const_cast<char*>("iOPCPlayer Reader"));
        // The PublisherId must match in value AND type (publisherIdIsMatching).
        UA_Byte idByte = static_cast<UA_Byte>(ids.numericId);
        UA_UInt16 id16 = static_cast<UA_UInt16>(ids.numericId);
        UA_UInt32 id32 = static_cast<UA_UInt32>(ids.numericId);
        UA_UInt64 id64 = ids.numericId;
        UA_String idString = UA_STRING(const_cast<char*>(ids.stringId.c_str()));
        switch (ids.kind) {
            case PubSubIdentifiers::PublisherIdKind::Byte:   UA_Variant_setScalar(&drc.publisherId, &idByte, &UA_TYPES[UA_TYPES_BYTE]); break;
            case PubSubIdentifiers::PublisherIdKind::UInt16: UA_Variant_setScalar(&drc.publisherId, &id16, &UA_TYPES[UA_TYPES_UINT16]); break;
            case PubSubIdentifiers::PublisherIdKind::UInt32: UA_Variant_setScalar(&drc.publisherId, &id32, &UA_TYPES[UA_TYPES_UINT32]); break;
            case PubSubIdentifiers::PublisherIdKind::UInt64: UA_Variant_setScalar(&drc.publisherId, &id64, &UA_TYPES[UA_TYPES_UINT64]); break;
            case PubSubIdentifiers::PublisherIdKind::String: UA_Variant_setScalar(&drc.publisherId, &idString, &UA_TYPES[UA_TYPES_STRING]); break;
        }
        drc.writerGroupId = ids.writerGroupId;
        drc.dataSetWriterId = ids.dataSetWriterId;
        drc.dataSetMetaData.name = UA_STRING(const_cast<char*>("iOPCPlayer DataSet"));
        drc.dataSetMetaData.fieldsSize = n;
        drc.dataSetMetaData.fields = meta.data();
        drc.subscribedDataSetType = UA_PUBSUB_SDS_TARGET;
        UA_NodeId readerId;
        UA_NodeId_init(&readerId);
        rc = UA_Server_addDataSetReader(server_, subReaderGroupId_, &drc, &readerId);
        if (rc != UA_STATUSCODE_GOOD) { cleanupTargets(); disableSubscriberLocked(); return Result<void>(StatusCode{rc}, "addDataSetReader failed"); }

        rc = UA_Server_DataSetReader_createTargetVariables(server_, readerId, n, targets.data());
        cleanupTargets();
        if (rc != UA_STATUSCODE_GOOD) { disableSubscriberLocked(); return Result<void>(StatusCode{rc}, "createTargetVariables failed"); }

        rc = UA_Server_setReaderGroupOperational(server_, subReaderGroupId_);
        if (rc != UA_STATUSCODE_GOOD) { disableSubscriberLocked(); return Result<void>(StatusCode{rc}, "setReaderGroupOperational failed"); }

        subscriberEnabled_ = true;
        return Result<void>();
#else
        (void)url; (void)ids; (void)fieldDefs;
        return Result<void>(StatusCode{StatusCode::BadServiceUnsupported}, "PubSub not available");
#endif
    }

    void disableSubscriber() {
#ifdef USE_OPEN62541
        std::lock_guard<std::mutex> lock(mutex_);
        LoopGuard guard(*this);
        disableSubscriberLocked();
#endif
    }

    bool subscriberEnabled() const noexcept { return subscriberEnabled_.load(); }
    uint64_t subscriberReceivedCount() const noexcept { return subscriberReceived_.load(); }

    Result<void> start(uint16_t port) {
        std::lock_guard<std::mutex> lock(mutex_);
        if (running_) {
            return Result<void>(StatusCode{StatusCode::BadInternalError}, "Server already running");
        }
        lastStartFailure_ = ServerStartFailure::None;
        port_ = port;

        // A listener that shares the port via SO_REUSEPORT (e.g. a generated
        // open62541 server) or holds only one loopback family would let both
        // "run"; refuse instead of silently testing the wrong server.
        if (portAcceptsConnections(port)) {
            lastStartFailure_ = ServerStartFailure::PortInUse;
            return Result<void>(StatusCode{StatusCode::BadResourceUnavailable},
                "Port " + std::to_string(port) + " is already in use by another server on this Mac");
        }
#ifdef USE_OPEN62541
        // Port, security and the model's ApplicationUri (= namespace 1) are fixed
        // when the instance is built; a change needs a fresh instance with the
        // model re-applied.
        if (server_ && (builtPort_ != port || builtSecurity_ != security_ ||
                        builtApplicationUri_ != desiredApplicationUri() || historyRebuildPending_)) {
            destroyServerLocked();
        }
        if (!server_) {
            auto built = buildServerLocked(port, {}, nullptr);
            if (!built) return built;
        }

        // Run startup synchronously so a failed socket bind (port already in
        // use, or the sandbox denying it) surfaces as a real error instead of
        // a phantom "Running" state.
        UA_StatusCode startupRc = UA_Server_run_startup(server_);
        if (startupRc != UA_STATUSCODE_GOOD) {
            // A failed startup can leave a started EventLoop and a registered
            // housekeeping timer behind; rebuild from the model next time.
            destroyServerLocked();
            const int err = bindProbeErrno(port);
            if (err == EADDRINUSE) {
                lastStartFailure_ = ServerStartFailure::PortInUse;
                return Result<void>(StatusCode{startupRc},
                    "Port " + std::to_string(port) + " is already in use");
            }
            if (err == EACCES || err == EPERM) {
                lastStartFailure_ = ServerStartFailure::PermissionDenied;
                return Result<void>(StatusCode{startupRc},
                    "Listening on port " + std::to_string(port) + " is not permitted");
            }
            lastStartFailure_ = ServerStartFailure::Other;
            return Result<void>(StatusCode{startupRc}, "Server startup failed; see the server log");
        }

        // The worker is not running yet, so no LoopGuard is needed here.
        if (!simCallbackRegistered_) {
            UA_Server_addRepeatedCallback(server_, &ServerImpl::simulationTickTrampoline,
                this, static_cast<UA_Double>(simIntervalMs_.load()), &simCallbackId_);
            simCallbackRegistered_ = true;
        }
        simTick_ = 0;
        simEpochMs_ = steadyMillis();
        lastEventMs_ = simEpochMs_;

        runFlag_ = true;
        running_ = true;
        worker_ = std::thread([this]() { workerLoop(); });
        return Result<void>();
#else
        running_ = true;
        return Result<void>();
#endif
    }

    ServerStartFailure lastStartFailure() const noexcept { return lastStartFailure_.load(); }

    void stop() {
        std::lock_guard<std::mutex> lock(mutex_);
        if (!running_) return;
#ifdef USE_OPEN62541
        {
            // Tear PubSub down while the EventLoop still runs so its sockets
            // close cleanly; run_shutdown would only disable the connections
            // and leave stale "enabled" state for the next start.
            LoopGuard guard(*this);
            disablePublisherLocked();
            disableSubscriberLocked();
            // Otherwise the next start of this instance would dial again.
            removeReverseConnectsLocked();
        }
        {
            LoopGuard guard(*this);
            runFlag_ = false;
        }
        loopCv_.notify_all();
        if (worker_.joinable()) {
            worker_.join();  // the worker runs UA_Server_run_shutdown
        }
#endif
        running_ = false;
    }

    bool isRunning() const noexcept { return running_.load(); }
    uint16_t port() const noexcept { return port_.load(); }

    std::string endpointUrl() const {
        return "opc.tcp://localhost:" + std::to_string(port_.load());
    }

    std::vector<std::string> remoteEndpointUrls() const {
        std::lock_guard<std::mutex> lock(mutex_);
        return remoteUrls_;
    }

    std::vector<ServerEndpointInfo> endpoints() const {
        std::lock_guard<std::mutex> lock(mutex_);
        return endpointInfos_;
    }

    std::vector<std::string> namespaceArray() {
        std::vector<std::string> out;
#ifdef USE_OPEN62541
        std::lock_guard<std::mutex> lock(mutex_);
        if (!server_) return out;
        LoopGuard guard(*this);
        UA_Variant v;
        UA_Variant_init(&v);
        if (UA_Server_readValue(server_, UA_NODEID_NUMERIC(0, UA_NS0ID_SERVER_NAMESPACEARRAY), &v)
                == UA_STATUSCODE_GOOD && v.type == &UA_TYPES[UA_TYPES_STRING]) {
            const auto* s = static_cast<const UA_String*>(v.data);
            for (size_t i = 0; i < v.arrayLength; ++i)
                out.emplace_back(reinterpret_cast<const char*>(s[i].data), s[i].length);
        }
        UA_Variant_clear(&v);
#endif
        return out;
    }

    void clearCustomNodes() {
        std::lock_guard<std::mutex> lock(mutex_);
#ifdef USE_OPEN62541
        clearModelLocked();
#else
        customNodes_.clear();
        modelNodes_.clear();
        modelRefs_.clear();
        failures_.clear();
        updateCounts();
#endif
    }

    Result<void> loadModel(std::vector<ServerNodeDescriptor> nodes, std::vector<ServerReference> refs,
                           std::vector<std::string> namespaces, const ServerLoadProgress& progress,
                           const std::atomic<bool>* cancel) {
        std::lock_guard<std::mutex> lock(mutex_);
#ifdef USE_OPEN62541
        clearModelLocked();
#else
        customNodes_.clear();
#endif
        modelNodes_ = std::move(nodes);
        modelRefs_ = std::move(refs);
        modelNamespaces_ = std::move(namespaces);
#ifdef USE_OPEN62541
        if (server_ && !running_ && builtApplicationUri_ != desiredApplicationUri()) {
            // Namespace 1 is the ApplicationUri; rebuild with the model's URI on start.
            destroyServerLocked();
        }
        if (!server_) {
            updateCounts();
            if (progress) progress(1, 1);
            return Result<void>();  // queued; applied by buildServerLocked() in start()
        }
        if (!applyModelLocked(progress, cancel)) {
            clearModelLocked();
            return Result<void>(StatusCode{UA_STATUSCODE_BADREQUESTCANCELLEDBYCLIENT}, "Model load cancelled");
        }
        return Result<void>();
#else
        (void)progress; (void)cancel;
        for (const auto& d : modelNodes_) customNodes_.push_back(d.nodeId);
        updateCounts();
        return Result<void>();
#endif
    }

    Result<void> addNode(const ServerNodeDescriptor& desc) {
        std::lock_guard<std::mutex> lock(mutex_);
        modelNodes_.push_back(desc);
#ifdef USE_OPEN62541
        if (!server_) {
            // Queued; applied by buildServerLocked() in start().
            updateCounts();
            return Result<void>();
        }
        Result<void> r;
        {
            LoopGuard guard(*this);
            if (nsMap_.empty()) rebuildNamespaceMapLocked();
            r = addSingleNodeLocked(desc);
        }
        if (!r) recordFailure(false, desc.nodeId, NodeId(), NodeId(), r);
        updateCounts();
        return r;
#else
        customNodes_.push_back(desc.nodeId);
        updateCounts();
        return Result<void>();
#endif
    }

    Result<void> addReference(const NodeId& source, const NodeId& refType,
                              const NodeId& target, bool isForward) {
        std::lock_guard<std::mutex> lock(mutex_);
        const ServerReference ref{source, refType, target, isForward};
        modelRefs_.push_back(ref);
#ifdef USE_OPEN62541
        if (!server_) {
            return Result<void>();  // queued; applied after the queued nodes
        }
        Result<void> r;
        {
            LoopGuard guard(*this);
            r = addReferenceLocked(ref);
        }
        if (!r) recordFailure(true, source, refType, target, r);
        return r;
#else
        return Result<void>();
#endif
    }

    size_t customNodeCount() const noexcept { return customNodeCount_.load(); }
    size_t pendingNodeCount() const noexcept { return pendingNodeCount_.load(); }

    std::vector<ServerLoadFailure> loadFailures() const {
        std::lock_guard<std::mutex> lock(mutex_);
        return failures_;
    }

    std::vector<std::string> logLines() const {
        std::lock_guard<std::mutex> lock(logMutex_);
        return {logRing_.begin(), logRing_.end()};
    }
    uint64_t logGeneration() const noexcept { return logGeneration_.load(); }

private:
    void updateCounts() {
        customNodeCount_ = customNodes_.size();
#ifdef USE_OPEN62541
        pendingNodeCount_ = server_ ? 0 : modelNodes_.size();
#else
        pendingNodeCount_ = 0;
#endif
    }

    void recordFailure(bool isReference, const NodeId& node, const NodeId& refType,
                       const NodeId& target, const Result<void>& r) {
        ServerLoadFailure f;
        f.isReference = isReference;
        f.nodeId = node;
        f.referenceType = refType;
        f.target = target;
        f.status = r.status();
        f.message = r.errorMessage();
        failures_.push_back(std::move(f));
    }

    void appendLog(int level, const char* category, const char* text) {
        std::time_t now = std::time(nullptr);
        std::tm tm{};
        localtime_r(&now, &tm);
        char stamp[16];
        std::strftime(stamp, sizeof(stamp), "%H:%M:%S", &tm);
        std::string line = std::string(stamp) + " [" + category + "] " + text;
        {
            std::lock_guard<std::mutex> lk(logMutex_);
            logRing_.push_back(std::move(line));
            while (logRing_.size() > kLogCapacity) logRing_.pop_front();
        }
        ++logGeneration_;
        (void)level;
    }

    static constexpr size_t kLogCapacity = 1000;   // server log lines kept for the UI

#ifdef USE_OPEN62541
    // A driven variable. Lives in a unique_ptr so writable variables can carry
    // a stable pointer to it as node context (client-write detection).
    struct SimVar {
        ServerImpl* owner = nullptr;
        UA_NodeId id;
        const UA_DataType* type = nullptr;
        std::string name;
        double base = 0;          // initial value: offset of waves and counters
        int64_t baseInt = 0;
        double amplitude = 1;
        double omega = 0.2;       // rad/s
        double phase = 0;
        uint64_t steps = 0;       // updates written so far
        uint32_t hash = 0;
        std::vector<int32_t> enumValues;
        bool paused = false;      // a client wrote the variable

        SimVar() { UA_NodeId_init(&id); }
        ~SimVar() { UA_NodeId_clear(&id); }
        SimVar(const SimVar&) = delete;
        SimVar& operator=(const SimVar&) = delete;
    };

    struct ConditionEntry {
        NodeId id;          // server namespace
        NodeId source;
        bool isAlarm = false;
        bool active = false;
        int64_t nextToggleMs = 0;
    };

    enum class NodeState : uint8_t { Pending, Begun, Done, Failed, Skipped };

    // Exclusive access to the UA_Server against the worker's EventLoop
    // iteration. Pending guards take precedence over the next iteration.
    class LoopGuard {
    public:
        explicit LoopGuard(ServerImpl& s) : s_(s) {
            s_.pendingMutations_.fetch_add(1);
            s_.loopMutex_.lock();
            s_.pendingMutations_.fetch_sub(1);
        }
        ~LoopGuard() {
            s_.lastMutationMs_.store(steadyMillis());
            s_.loopMutex_.unlock();
            s_.loopCv_.notify_all();
        }
        LoopGuard(const LoopGuard&) = delete;
        LoopGuard& operator=(const LoopGuard&) = delete;
    private:
        ServerImpl& s_;
    };

    static void logTrampoline(void* context, UA_LogLevel level, UA_LogCategory category,
                              const char* msg, va_list args) {
        // The library is built with TRACE logging; keep only what helps users.
        if (level < UA_LOGLEVEL_INFO || !context || !msg) return;
        char buf[1024];
        std::vsnprintf(buf, sizeof(buf), msg, args);
        const os_log_type_t type = level >= UA_LOGLEVEL_ERROR ? OS_LOG_TYPE_ERROR
            : level >= UA_LOGLEVEL_WARNING ? OS_LOG_TYPE_DEFAULT : OS_LOG_TYPE_INFO;
        os_log_with_type(simServerLog(), type, "[%{public}s] %{public}s", logCategoryName(category), buf);
        std::string text = level >= UA_LOGLEVEL_WARNING
            ? std::string(logLevelName(level)) + ": " + buf : std::string(buf);
        static_cast<ServerImpl*>(context)->appendLog(static_cast<int>(level),
                                                     logCategoryName(category), text.c_str());
    }

    void logModel(UA_LogLevel level, const std::string& text) {
        if (level >= UA_LOGLEVEL_WARNING)
            UA_LOG_WARNING(&logger_, UA_LOGCATEGORY_USERLAND, "%s", text.c_str());
        else
            UA_LOG_INFO(&logger_, UA_LOGCATEGORY_USERLAND, "%s", text.c_str());
    }

    // Worker: iterate the EventLoop while holding loopMutex_, yielding it to
    // bridge mutations between iterations; shut down under the same lock.
    void workerLoop() {
        UA_EventLoop* el = UA_Server_getConfig(server_)->eventLoop;
        std::unique_lock<std::mutex> lk(loopMutex_);
        for (;;) {
            loopCv_.wait(lk, [this] { return pendingMutations_.load() == 0 || !runFlag_.load(); });
            if (!runFlag_.load()) break;
            const bool burst = steadyMillis() - lastMutationMs_.load() < kBurstWindowMs;
            const UA_StatusCode rc = el->run(el, burst ? kBurstIterateMs : kIdleIterateMs);
            {
                // Chunked loads wait for this before taking the loop again.
                std::lock_guard<std::mutex> il(iterMutex_);
                loopIterations_.fetch_add(1);
            }
            iterCv_.notify_all();
            if (rc != UA_STATUSCODE_GOOD) {
                // Avoid a hot loop if the EventLoop refuses to iterate.
                loopCv_.wait_for(lk, std::chrono::milliseconds(kIdleIterateMs));
            }
        }
        UA_Server_run_shutdown(server_);
    }

    // Between load chunks: a released LoopGuard alone does not let the worker
    // in, because the next guard raises pendingMutations_ again within
    // microseconds. Wait (bounded) until the worker has completed one
    // iteration past `seen`, so sessions, keepalives and publishing go on.
    // Call without holding a LoopGuard; `seen` is read while holding one.
    void yieldToWorker(uint64_t seen) {
        if (!runFlag_.load()) return;
        std::unique_lock<std::mutex> lk(iterMutex_);
        iterCv_.wait_for(lk, std::chrono::milliseconds(kYieldWaitMs), [&] {
            return loopIterations_.load() != seen || !runFlag_.load();
        });
    }

    std::string desiredApplicationUri() const {
        if (modelNamespaces_.size() > 1 && !modelNamespaces_[1].empty()) return modelNamespaces_[1];
        return kDefaultApplicationUri;
    }

    // Register the model's namespace table and build the model -> server index
    // map. ns1 is the instance's ApplicationUri; a model with another ns1 URI
    // (loaded into a running server) gets it appended as a further namespace.
    void rebuildNamespaceMapLocked() {
        nsMap_.clear();
        if (modelNamespaces_.empty()) return;  // identity (legacy single-node API)
        nsMap_.assign(modelNamespaces_.size(), 0);
        for (size_t i = 1; i < modelNamespaces_.size(); ++i) {
            const std::string& uri = modelNamespaces_[i];
            if (uri.empty()) { nsMap_[i] = static_cast<uint16_t>(i); continue; }
            if (i == 1 && uri == builtApplicationUri_) { nsMap_[i] = 1; continue; }
            nsMap_[i] = UA_Server_addNamespace(server_, uri.c_str());
        }
    }

    NodeId mapped(const NodeId& n) const { return mapNodeId(n, nsMap_); }

    // Create the UA_Server for `port` and apply the queued model.
    Result<void> buildServerLocked(uint16_t port, const ServerLoadProgress& progress,
                                   const std::atomic<bool>* cancel) {
        const ServerSecurityOptions sec = security_;
        const std::string appUri = desiredApplicationUri();
        // Never expose the writable model to the network without encryption
        // and a login (the UI enforces this too).
        if (sec.allowRemote && (!sec.enableEncryption || sec.users.empty() || sec.allowAnonymous)) {
            lastStartFailure_ = ServerStartFailure::Other;
            return Result<void>(StatusCode{StatusCode::BadSecurityChecksFailed},
                "Network access requires encryption and a user login");
        }

        UA_ServerConfig cfg;
        std::memset(&cfg, 0, sizeof(cfg));
        // Before setMinimal/setDefault: the EventLoop and PKI take the logger
        // from the config, so bind and certificate errors reach the app's log.
        cfg.logging = &logger_;

        UA_StatusCode rc = UA_STATUSCODE_GOOD;
        if (sec.enableEncryption) {
            UA_ByteString cert = UA_BYTESTRING_NULL;
            UA_ByteString key = UA_BYTESTRING_NULL;
            if (!loadOrCreateCertificate(sec.certificateDirectory, appUri, cert, key)) {
                lastStartFailure_ = ServerStartFailure::Certificate;
                return Result<void>(StatusCode{StatusCode::BadCertificateInvalid},
                    "Could not create the server certificate");
            }
            std::vector<UA_ByteString> trust;
            for (const auto& path : sec.trustedCertificatePaths) {
                if (auto bytes = readFileBytes(path)) {
                    UA_ByteString b;
                    if (UA_ByteString_allocBuffer(&b, bytes->size()) == UA_STATUSCODE_GOOD) {
                        std::memcpy(b.data, bytes->data(), bytes->size());
                        trust.push_back(b);
                    }
                }
            }
            rc = UA_ServerConfig_setDefaultWithSecurityPolicies(&cfg, port, &cert, &key,
                trust.empty() ? nullptr : trust.data(), trust.size(), nullptr, 0, nullptr, 0);
            UA_ByteString_clear(&cert);
            UA_ByteString_clear(&key);
            for (auto& b : trust) UA_ByteString_clear(&b);
            if (rc != UA_STATUSCODE_GOOD) {
                UA_ServerConfig_clean(&cfg);
                lastStartFailure_ = ServerStartFailure::Certificate;
                return Result<void>(StatusCode{rc}, "Secure server configuration failed");
            }
            if (sec.acceptAllClientCertificates) {
                if (cfg.secureChannelPKI.clear) cfg.secureChannelPKI.clear(&cfg.secureChannelPKI);
                UA_CertificateVerification_AcceptAll(&cfg.secureChannelPKI);
                if (cfg.sessionPKI.clear) cfg.sessionPKI.clear(&cfg.sessionPKI);
                UA_CertificateVerification_AcceptAll(&cfg.sessionPKI);
            }
            if (!sec.allowNoneEndpoint) removeNoneEndpoints(cfg);
        } else {
            rc = UA_ServerConfig_setMinimal(&cfg, port, nullptr);
            if (rc != UA_STATUSCODE_GOOD) {
                UA_ServerConfig_clean(&cfg);
                return Result<void>(StatusCode{rc}, "Server configuration failed");
            }
        }

        // SECURITY: bind to loopback unless LAN access was opted into. The
        // defaults listen on all interfaces (0.0.0.0/::), which would expose
        // the modeled, writable address space to the whole network.
        UA_Array_delete(cfg.serverUrls, cfg.serverUrlsSize, &UA_TYPES[UA_TYPES_STRING]);
        cfg.serverUrls = UA_String_new();
        cfg.serverUrlsSize = 0;
        if (!cfg.serverUrls) {
            // Never fall back to an empty list (= all interfaces).
            UA_ServerConfig_clean(&cfg);
            return Result<void>(StatusCode{StatusCode::BadOutOfMemory}, "Server configuration failed");
        }
        const std::string listenUrl = sec.allowRemote
            ? "opc.tcp://:" + std::to_string(port)          // all interfaces
            : "opc.tcp://localhost:" + std::to_string(port);
        cfg.serverUrls[0] = UA_STRING_ALLOC(listenUrl.c_str());
        cfg.serverUrlsSize = 1;

        std::vector<std::string> remoteUrls;
        if (sec.allowRemote) {
            // An empty-host listen URL is not announced as discovery URL;
            // announce the concrete host names and addresses instead.
            remoteUrls = lanEndpointUrls(port);
            std::vector<std::string> discovery{"opc.tcp://localhost:" + std::to_string(port)};
            discovery.insert(discovery.end(), remoteUrls.begin(), remoteUrls.end());
            UA_Array_delete(cfg.applicationDescription.discoveryUrls,
                            cfg.applicationDescription.discoveryUrlsSize, &UA_TYPES[UA_TYPES_STRING]);
            cfg.applicationDescription.discoveryUrls = static_cast<UA_String*>(
                UA_Array_new(discovery.size(), &UA_TYPES[UA_TYPES_STRING]));
            cfg.applicationDescription.discoveryUrlsSize = 0;
            if (cfg.applicationDescription.discoveryUrls) {
                for (size_t i = 0; i < discovery.size(); ++i)
                    cfg.applicationDescription.discoveryUrls[i] = UA_STRING_ALLOC(discovery[i].c_str());
                cfg.applicationDescription.discoveryUrlsSize = discovery.size();
            }
        }

        // Namespace 1 = ApplicationUri: the model's own namespace, so NodeIds in
        // the client match the editor (ns=1;…).
        UA_String_clear(&cfg.applicationDescription.applicationUri);
        cfg.applicationDescription.applicationUri = UA_STRING_ALLOC(appUri.c_str());
        if (!applicationName_.empty()) {
            UA_LocalizedText_clear(&cfg.applicationDescription.applicationName);
            cfg.applicationDescription.applicationName =
                UA_LOCALIZEDTEXT_ALLOC("en-US", applicationName_.c_str());
        }

        // Users: anonymous stays possible unless explicitly disabled with at
        // least one user configured (never lock everybody out).
        const bool allowAnonymous = sec.allowAnonymous || sec.users.empty();
        if (!sec.users.empty() || !allowAnonymous) {
            std::vector<UA_UsernamePasswordLogin> logins;
            for (const auto& [user, password] : sec.users) {
                UA_UsernamePasswordLogin l;
                l.username = UA_STRING(const_cast<char*>(user.c_str()));      // copied
                l.password = UA_STRING(const_cast<char*>(password.c_str()));  // copied
                logins.push_back(l);
            }
            rc = UA_AccessControl_default(&cfg, allowAnonymous, nullptr, logins.size(),
                                          logins.empty() ? nullptr : logins.data());
            if (rc != UA_STATUSCODE_GOOD) {
                UA_ServerConfig_clean(&cfg);
                return Result<void>(StatusCode{rc}, "User configuration failed");
            }
        }
        // Without encryption a password would travel in clear text; only allowed
        // for loopback testing (the app requires encryption for LAN access).
        if (!sec.users.empty() && !sec.enableEncryption && !sec.allowRemote)
            cfg.allowNonePolicyPassword = true;

        // Variables of structured / custom DataTypes have no generic default.
        cfg.allowEmptyVariables = UA_RULEHANDLING_ACCEPT;

        // A reverse connection is closed once by a client that has to reopen
        // its channel (Sign / SignAndEncrypt after GetEndpoints) and listens
        // again: dial back within seconds, not after open62541's 15 s.
        cfg.reverseReconnectInterval = 2000;

        if (maxSubscriptionsPerSession_ > 0) cfg.maxSubscriptionsPerSession = maxSubscriptionsPerSession_;

        // Bounded in-memory history for historizing variables.
        gathering_ = UA_HistoryDataGathering_Default(64);
        if (gathering_.setValue && gathering_.setValue != &stampedGatheringSetValue) {
            defaultGatheringSetValue.store(gathering_.setValue, std::memory_order_release);
            gathering_.setValue = &stampedGatheringSetValue;
        }
        cfg.historyDatabase = UA_HistoryDatabase_default(gathering_);
        cfg.accessHistoryDataCapability = true;
        cfg.maxReturnDataValues = 0;

        server_ = UA_Server_newWithConfig(&cfg);  // takes over cfg
        if (!server_) {
            return Result<void>(StatusCode{StatusCode::BadOutOfMemory}, "Server creation failed");
        }
        builtPort_ = port;
        builtSecurity_ = sec;
        builtApplicationUri_ = appUri;
        remoteUrls_ = std::move(remoteUrls);
        simCallbackRegistered_ = false;
        simCallbackId_ = 0;
        captureEndpointsLocked();

        failures_.clear();
        customNodes_.clear();
        (void)applyModelLocked(progress, cancel);  // no cancel during a build
        return Result<void>();
    }

    static void removeNoneEndpoints(UA_ServerConfig& cfg) {
        // Keep the None SecurityPolicy itself: GetEndpoints runs over a None
        // channel. Only the session endpoint is removed.
        const UA_String none = UA_STRING(const_cast<char*>("http://opcfoundation.org/UA/SecurityPolicy#None"));
        size_t kept = 0;
        for (size_t i = 0; i < cfg.endpointsSize; ++i) {
            if (UA_String_equal(&cfg.endpoints[i].securityPolicyUri, &none)) {
                UA_EndpointDescription_clear(&cfg.endpoints[i]);
                continue;
            }
            if (kept != i) cfg.endpoints[kept] = cfg.endpoints[i];
            ++kept;
        }
        if (kept == 0) return;  // never remove the last endpoint
        cfg.endpointsSize = kept;
    }

    bool loadOrCreateCertificate(const std::string& dir, const std::string& appUri,
                                 UA_ByteString& cert, UA_ByteString& key) {
        if (dir.empty()) return false;
        // One certificate per ApplicationUri (its SubjectAltName must match),
        // kept so the client's trust decision survives restarts.
        const std::string stem = dir + "/simserver_" + fnv1aHex(appUri);
        const std::string certPath = stem + "_cert.der";
        const std::string keyPath = stem + "_key.der";
        auto certBytes = readFileBytes(certPath);
        auto keyBytes = readFileBytes(keyPath);
        if (!certBytes || !keyBytes) {
            ::mkdir(dir.c_str(), S_IRWXU);
            const std::string uriElem = "URI:" + appUri;
            UA_String subject[3] = {
                UA_STRING_ALLOC("C=DE"), UA_STRING_ALLOC("O=iOPCPlayer"),
                UA_STRING_ALLOC("CN=iOPCPlayer Simulation Server")
            };
            UA_String san[2] = { UA_STRING_ALLOC("DNS:localhost"), UA_STRING_ALLOC(uriElem.c_str()) };
            UA_UInt16 keySizeBits = 2048;
            UA_UInt16 days = 3650;
            UA_KeyValuePair kvp[2];
            kvp[0].key = UA_QUALIFIEDNAME(0, const_cast<char*>("key-size-bits"));
            UA_Variant_setScalar(&kvp[0].value, &keySizeBits, &UA_TYPES[UA_TYPES_UINT16]);
            kvp[1].key = UA_QUALIFIEDNAME(0, const_cast<char*>("expires-in-days"));
            UA_Variant_setScalar(&kvp[1].value, &days, &UA_TYPES[UA_TYPES_UINT16]);
            UA_KeyValueMap params{2, kvp};
            UA_ByteString newKey = UA_BYTESTRING_NULL;
            UA_ByteString newCert = UA_BYTESTRING_NULL;
            const UA_StatusCode rc = UA_CreateCertificate(&logger_, subject, 3, san, 2,
                UA_CERTIFICATEFORMAT_DER, &params, &newKey, &newCert);
            for (auto& s : subject) UA_String_clear(&s);
            for (auto& s : san) UA_String_clear(&s);
            if (rc != UA_STATUSCODE_GOOD) {
                UA_ByteString_clear(&newKey);
                UA_ByteString_clear(&newCert);
                return false;
            }
            const bool saved = writeFileBytes(certPath, newCert, false) && writeFileBytes(keyPath, newKey, true);
            (void)saved;  // an unsaved certificate still works for this run
            cert = newCert;
            key = newKey;
            return true;
        }
        if (UA_ByteString_allocBuffer(&cert, certBytes->size()) != UA_STATUSCODE_GOOD) return false;
        std::memcpy(cert.data, certBytes->data(), certBytes->size());
        if (UA_ByteString_allocBuffer(&key, keyBytes->size()) != UA_STATUSCODE_GOOD) {
            UA_ByteString_clear(&cert);
            return false;
        }
        std::memcpy(key.data, keyBytes->data(), keyBytes->size());
        return true;
    }

    void captureEndpointsLocked() {
        endpointInfos_.clear();
        if (!server_) return;
        const UA_ServerConfig* cfg = UA_Server_getConfig(server_);
        std::vector<int32_t> tokenTypes;
        for (size_t i = 0; i < cfg->accessControl.userTokenPoliciesSize; ++i) {
            const int32_t t = static_cast<int32_t>(cfg->accessControl.userTokenPolicies[i].tokenType);
            if (std::find(tokenTypes.begin(), tokenTypes.end(), t) == tokenTypes.end()) tokenTypes.push_back(t);
        }
        for (size_t i = 0; i < cfg->endpointsSize; ++i) {
            ServerEndpointInfo info;
            const UA_String& uri = cfg->endpoints[i].securityPolicyUri;
            info.securityPolicyUri.assign(reinterpret_cast<const char*>(uri.data), uri.length);
            info.securityMode = static_cast<uint8_t>(cfg->endpoints[i].securityMode);
            info.userTokenTypes = tokenTypes;
            endpointInfos_.push_back(std::move(info));
        }
    }

    // Delete the (stopped) server instance. The model stays queued.
    void destroyServerLocked() {
        if (!server_) return;
        stopEventLoop(server_);
        UA_Server_delete(server_);
        server_ = nullptr;
        reverseHandles_.clear();
        for (auto& t : enumTypes_) UA_NodeId_clear(&t->typeId);
        enumTypeLists_.clear();
        enumTypes_.clear();
        for (auto& t : structTypes_) {
            UA_NodeId_clear(&t->type.typeId);
            UA_NodeId_clear(&t->type.binaryEncodingId);
        }
        structTypes_.clear();
        for (auto& t : proxyTypes_) UA_NodeId_clear(&t->typeId);
        proxyTypes_.clear();
        proxyByKey_.clear();
        // The gathering does not own the per-node backends.
        for (auto& [key, b] : historyBackends_) if (b.deleteMembers) b.deleteMembers(&b);
        historyBackends_.clear();
        historyRebuildPending_ = false;
        builtPort_ = 0;
        builtApplicationUri_.clear();
        endpointInfos_.clear();
        remoteUrls_.clear();
        nsMap_.clear();
        simCallbackRegistered_ = false;
        simCallbackId_ = 0;
        UA_NodeId_init(&pubConnId_);
        UA_NodeId_init(&pubWriterGroupId_);
        UA_NodeId_init(&pubDataSetId_);
        UA_NodeId_init(&subConnId_);
        UA_NodeId_init(&subReaderGroupId_);
        UA_NodeId_init(&subFolderId_);
        for (auto& id : subTargetVars_) UA_NodeId_clear(&id);
        subTargetVars_.clear();
        publisherEnabled_ = false;
        subscriberEnabled_ = false;
        resetSimulationStateLocked();
        customNodes_.clear();
        auxNodes_.clear();
        updateCounts();
    }

    void resetSimulationStateLocked() {
        modelHistorized_.clear();
        historyCapWarned_ = false;
        simVars_.clear();
        simCursor_ = 0;
        conditions_.clear();
        conditionKeys_.clear();
        skipped_.clear();
        enumValuesByType_.clear();
    }

    // Remove the live model nodes (in chunks on a running server) and reset
    // the model. PubSub references model variables, so it goes first.
    void clearModelLocked() {
        if (server_) {
            {
                LoopGuard guard(*this);
                disablePublisherLocked();
                disableSubscriberLocked();
                for (const auto& c : conditions_) {
                    UA_NodeId id = toUA(c.id);
                    UA_NodeId src = toUA(c.source);
                    UA_Server_deleteCondition(server_, id, src);
                    UA_NodeId_clear(&id);
                    UA_NodeId_clear(&src);
                }
            }
            std::vector<NodeId> doomed;
            doomed.reserve(customNodes_.size() + auxNodes_.size());
            doomed.insert(doomed.end(), auxNodes_.begin(), auxNodes_.end());
            doomed.insert(doomed.end(), customNodes_.rbegin(), customNodes_.rend());
            for (size_t start = 0; start < doomed.size(); start += kChunkOperations) {
                uint64_t seen = 0;
                {
                    LoopGuard guard(*this);
                    const size_t end = std::min(doomed.size(), start + kChunkOperations);
                    for (size_t i = start; i < end; ++i) {
                        UA_NodeId uaId = toUA(doomed[i]);
                        UA_Server_deleteNode(server_, uaId, true);
                        UA_NodeId_clear(&uaId);
                    }
                    seen = loopIterations_.load();
                }
                if (start + kChunkOperations < doomed.size()) yieldToWorker(seen);
            }
            LoopGuard guard(*this);
            resetSimulationStateLocked();
        } else {
            resetSimulationStateLocked();
        }
        pausedCount_ = 0;
        customNodes_.clear();
        auxNodes_.clear();
        modelNodes_.clear();
        modelRefs_.clear();
        failures_.clear();
        updateCounts();
    }

    // Apply modelNodes_/modelRefs_ to server_ the way the open62541 nodeset
    // loader does: begin every node (parents and types first), add all
    // references, then finish the instances in reverse order. Finishing last
    // lets the type instantiation find modeled children (e.g. a modeled
    // EURange of an AnalogItem) instead of creating duplicates. Returns false
    // when cancelled.
    bool applyModelLocked(const ServerLoadProgress& progress, const std::atomic<bool>* cancel) {
        const size_t n = modelNodes_.size();
        const size_t m = modelRefs_.size();
        const size_t total = std::max<size_t>(1, n * 3 + m);
        size_t done = 0;
        size_t sinceYield = 0;
        int64_t sliceStart = steadyMillis();
        std::optional<LoopGuard> guard;
        guard.emplace(*this);
        bool cancelled = false;

        // Release the EventLoop between chunks so clients stay served.
        auto step = [&](bool cancellable = true) -> bool {
            ++done;
            if (++sinceYield < kChunkOperations && steadyMillis() - sliceStart < kChunkBudgetMs) return true;
            const uint64_t seen = loopIterations_.load();
            guard.reset();
            if (progress) progress(done, total);
            if (cancellable && cancel && cancel->load()) { cancelled = true; return false; }
            yieldToWorker(seen);
            guard.emplace(*this);
            sinceYield = 0;
            sliceStart = steadyMillis();
            return true;
        };

        rebuildNamespaceMapLocked();
        std::vector<NodeState> states(n, NodeState::Pending);
        std::vector<NodeId> ids(n);
        size_t invalidItems = 0;

        // Phase 1: begin (types, methods, views and conditions complete here).
        for (size_t i = 0; i < n && !cancelled; ++i) {
            const auto& d = modelNodes_[i];
            ids[i] = mapped(d.nodeId);
            const NodeId parent = mapped(d.parentNodeId);
            const std::string parentKey = parent.isNull() ? std::string() : parent.toString();
            if (!parentKey.empty() && (skipped_.count(parentKey) || conditionKeys_.count(parentKey))) {
                // Children of a condition come from the condition type itself.
                states[i] = NodeState::Skipped;
                skipped_.insert(ids[i].toString());
            } else {
                std::string what;
                const UA_StatusCode rc = beginNodeLocked(d, ids[i], states[i], what, invalidItems);
                if (rc != UA_STATUSCODE_GOOD) {
                    states[i] = NodeState::Failed;
                    recordFailure(false, d.nodeId, NodeId(), NodeId(),
                                  Result<void>(StatusCode{rc}, what + " rejected"));
                }
            }
            if (!step()) break;
        }

        // Structured DataTypes: readable definitions, decodable values.
        if (!cancelled) registerStructTypesLocked();

        // Phase 2: references.
        for (size_t i = 0; i < m && !cancelled; ++i) {
            const auto& ref = modelRefs_[i];
            if (!skipped_.empty() && (skipped_.count(mapped(ref.source).toString()) ||
                                      skipped_.count(mapped(ref.target).toString()))) {
                if (!step()) break;
                continue;
            }
            auto r = addReferenceLocked(ref);
            if (!r) recordFailure(true, ref.source, ref.referenceType, ref.target, r);
            if (!step()) break;
        }

        // Phase 3: finish instances, children before parents.
        for (size_t k = n; k-- > 0 && !cancelled;) {
            if (states[k] == NodeState::Begun) {
                UA_NodeId uaId = toUA(ids[k]);
                const UA_StatusCode rc = UA_Server_addNode_finish(server_, uaId);
                UA_NodeId_clear(&uaId);
                if (rc != UA_STATUSCODE_GOOD) {
                    states[k] = NodeState::Failed;  // open62541 removed the node
                    recordFailure(false, modelNodes_[k].nodeId, NodeId(), NodeId(),
                                  Result<void>(StatusCode{rc}, "Instantiation failed"));
                }
            }
            if (!step()) break;
        }

        if (cancelled) {
            // Remove whatever was begun so the address space stays consistent.
            guard.emplace(*this);
            for (size_t k = n; k-- > 0;) {
                if (states[k] == NodeState::Begun || states[k] == NodeState::Done) {
                    UA_NodeId uaId = toUA(ids[k]);
                    UA_Server_deleteNode(server_, uaId, true);
                    UA_NodeId_clear(&uaId);
                }
            }
            customNodes_.clear();
            guard.reset();
            return false;
        }

        // Phase 4: bookkeeping and simulation for what actually exists.
        for (size_t i = 0; i < n; ++i) {
            if (states[i] == NodeState::Begun || states[i] == NodeState::Done) {
                UA_NodeId uaId = toUA(ids[i]);
                UA_NodeClass cls = UA_NODECLASS_UNSPECIFIED;
                const bool exists = UA_Server_readNodeClass(server_, uaId, &cls) == UA_STATUSCODE_GOOD;
                UA_NodeId_clear(&uaId);
                if (exists) {
                    customNodes_.push_back(ids[i]);
                    postProcessNodeLocked(modelNodes_[i], ids[i]);
                } else {
                    recordFailure(false, modelNodes_[i].nodeId, NodeId(), NodeId(),
                        Result<void>(StatusCode{UA_STATUSCODE_BADPARENTNODEIDINVALID},
                                     "Removed together with a rejected parent"));
                }
            }
            (void)step(false);  // the model is complete; only yield here
        }
        enableConditionsLocked();
        guard.reset();

        if (invalidItems > 0) {
            logModel(UA_LOGLEVEL_WARNING, std::to_string(invalidItems) +
                     " modeled value(s) are not valid for their DataType; the type's default was used");
        }
        updateCounts();
        if (progress) progress(total, total);
        return true;
    }

    // Single node (legacy addNode on a built server): begin, finish, post.
    Result<void> addSingleNodeLocked(const ServerNodeDescriptor& desc) {
        NodeState state = NodeState::Pending;
        const NodeId id = mapped(desc.nodeId);
        std::string what;
        size_t invalidItems = 0;
        UA_StatusCode rc = beginNodeLocked(desc, id, state, what, invalidItems);
        if (rc == UA_STATUSCODE_GOOD && state == NodeState::Begun) {
            UA_NodeId uaId = toUA(id);
            rc = UA_Server_addNode_finish(server_, uaId);
            UA_NodeId_clear(&uaId);
            if (rc != UA_STATUSCODE_GOOD) what = "Instantiation";
        }
        if (rc != UA_STATUSCODE_GOOD) return Result<void>(StatusCode{rc}, what + " rejected");
        customNodes_.push_back(id);
        postProcessNodeLocked(desc, id);
        enableConditionsLocked();
        return Result<void>();
    }

    // Placement of an instance below its parent.
    void instancePlacement(const ServerNodeDescriptor& d, UA_NodeId& parent, UA_NodeId& ref) const {
        if (d.noParent) {
            parent = UA_NODEID_NULL;
            ref = UA_NODEID_NULL;
            return;
        }
        if (d.parentNodeId.isNull()) {
            // Top level: the Objects folder organizes it. A Method needs
            // HasComponent, else Call rejects it with BadMethodInvalid.
            parent = UA_NODEID_NUMERIC(0, UA_NS0ID_OBJECTSFOLDER);
            const UA_UInt32 fallback = d.nodeClass == NodeClass::Method ? UA_NS0ID_HASCOMPONENT
                                                                        : UA_NS0ID_ORGANIZES;
            ref = d.referenceToParent.isNull() ? UA_NODEID_NUMERIC(0, fallback)
                                               : toUA(mapped(d.referenceToParent));
            return;
        }
        parent = toUA(mapped(d.parentNodeId));
        ref = d.referenceToParent.isNull() ? UA_NODEID_NUMERIC(0, UA_NS0ID_HASCOMPONENT)
                                           : toUA(mapped(d.referenceToParent));
    }

    // Phase 1 for one node. Instances (Object/Variable) end Begun and are
    // finished later; everything else is complete (Done) on success.
    UA_StatusCode beginNodeLocked(const ServerNodeDescriptor& d, const NodeId& id, NodeState& state,
                                  std::string& what, size_t& invalidItems) {
        UA_NodeId nodeId = toUA(id);
        UA_QualifiedName bn = UA_QUALIFIEDNAME_ALLOC(mapNamespace(d.browseNameNs, nsMap_), d.browseName.c_str());
        UA_LocalizedText displayName = UA_LOCALIZEDTEXT_ALLOC("", d.displayName.c_str());
        UA_LocalizedText description = UA_LOCALIZEDTEXT_ALLOC("", d.description.c_str());
        UA_NodeId parent = UA_NODEID_NULL;
        UA_NodeId parentRef = UA_NODEID_NULL;
        UA_NodeId typeDef = UA_NODEID_NULL;
        UA_StatusCode rc = UA_STATUSCODE_GOOD;
        const UA_NodeId hasSubtype = UA_NODEID_NUMERIC(0, UA_NS0ID_HASSUBTYPE);

        // Type nodes hang below their supertype via HasSubtype; fall back to
        // the abstract root of the class when no supertype was modeled.
        auto typeParent = [&](UA_UInt32 fallback) {
            parent = d.parentNodeId.isNull() ? UA_NODEID_NUMERIC(0, fallback) : toUA(mapped(d.parentNodeId));
        };
        // The attribute structs borrow displayName/description; they are
        // cleared once below, not via the *_clear of each struct.
        auto finishType = [&]() {
            if (rc == UA_STATUSCODE_GOOD) {
                rc = UA_Server_addNode_finish(server_, nodeId);
                if (rc == UA_STATUSCODE_GOOD) state = NodeState::Done;
            }
        };

        switch (d.nodeClass) {
            case NodeClass::Variable: {
                what = "Variable";
                instancePlacement(d, parent, parentRef);
                typeDef = d.typeDefinition.isNull() ? UA_NODEID_NUMERIC(0, UA_NS0ID_BASEDATAVARIABLETYPE)
                                                    : toUA(mapped(d.typeDefinition));
                UA_VariableAttributes attr = UA_VariableAttributes_default;
                attr.displayName = displayName;
                attr.description = description;
                attr.writeMask = d.writeMask;
                attr.accessLevel = d.accessLevel;
                if (d.historizing) attr.accessLevel |= UA_ACCESSLEVELMASK_HISTORYREAD;
                attr.userAccessLevel = attr.accessLevel;
                attr.valueRank = d.valueRank;
                attr.historizing = d.historizing;
                attr.minimumSamplingInterval = d.minimumSamplingInterval;
                UA_NodeId dataType = d.dataType.isNull() ? UA_NODEID_NULL : toUA(mapped(d.dataType));
                if (!d.dataType.isNull()) attr.dataType = dataType;
                buildInitialValue(server_, d, nsMap_, &attr.value, invalidItems);
                std::vector<UA_UInt32> dims = arrayDimensionsFor(d);
                if (!dims.empty()) {
                    attr.arrayDimensions = dims.data();
                    attr.arrayDimensionsSize = dims.size();
                }
                rc = UA_Server_addNode_begin(server_, UA_NODECLASS_VARIABLE, nodeId, parent, parentRef, bn,
                                             typeDef, &attr, &UA_TYPES[UA_TYPES_VARIABLEATTRIBUTES],
                                             nullptr, nullptr);
                UA_Variant_clear(&attr.value);
                UA_NodeId_clear(&dataType);
                if (rc == UA_STATUSCODE_GOOD) state = NodeState::Begun;
                break;
            }
            case NodeClass::Object: {
                what = "Object";
                instancePlacement(d, parent, parentRef);
                typeDef = d.typeDefinition.isNull() ? UA_NODEID_NUMERIC(0, UA_NS0ID_BASEOBJECTTYPE)
                                                    : toUA(mapped(d.typeDefinition));
                if (isSubtypeOf(server_, typeDef, UA_NS0ID_CONDITIONTYPE)) {
                    what = "Condition";
                    rc = createConditionLocked(d, id, nodeId, typeDef, bn, parent, parentRef);
                    if (rc == UA_STATUSCODE_GOOD) state = NodeState::Done;
                    break;
                }
                UA_ObjectAttributes attr = UA_ObjectAttributes_default;
                attr.displayName = displayName;
                attr.description = description;
                attr.writeMask = d.writeMask;
                attr.eventNotifier = d.eventNotifier;
                rc = UA_Server_addNode_begin(server_, UA_NODECLASS_OBJECT, nodeId, parent, parentRef, bn,
                                             typeDef, &attr, &UA_TYPES[UA_TYPES_OBJECTATTRIBUTES],
                                             nullptr, nullptr);
                if (rc == UA_STATUSCODE_GOOD) state = NodeState::Begun;
                break;
            }
            case NodeClass::ObjectType: {
                what = "ObjectType";
                typeParent(UA_NS0ID_BASEOBJECTTYPE);
                UA_ObjectTypeAttributes attr = UA_ObjectTypeAttributes_default;
                attr.displayName = displayName;
                attr.description = description;
                attr.writeMask = d.writeMask;
                attr.isAbstract = d.isAbstract;
                rc = UA_Server_addNode_begin(server_, UA_NODECLASS_OBJECTTYPE, nodeId, parent, hasSubtype, bn,
                                             UA_NODEID_NULL, &attr, &UA_TYPES[UA_TYPES_OBJECTTYPEATTRIBUTES],
                                             nullptr, nullptr);
                finishType();
                break;
            }
            case NodeClass::VariableType: {
                what = "VariableType";
                typeParent(UA_NS0ID_BASEDATAVARIABLETYPE);
                UA_VariableTypeAttributes attr = UA_VariableTypeAttributes_default;
                attr.displayName = displayName;
                attr.description = description;
                attr.writeMask = d.writeMask;
                attr.isAbstract = d.isAbstract;
                attr.valueRank = d.valueRank;
                UA_NodeId dataType = d.dataType.isNull() ? UA_NODEID_NULL : toUA(mapped(d.dataType));
                if (!d.dataType.isNull()) attr.dataType = dataType;
                buildInitialValue(server_, d, nsMap_, &attr.value, invalidItems);
                std::vector<UA_UInt32> dims = arrayDimensionsFor(d);
                if (!dims.empty()) {
                    attr.arrayDimensions = dims.data();
                    attr.arrayDimensionsSize = dims.size();
                }
                rc = UA_Server_addNode_begin(server_, UA_NODECLASS_VARIABLETYPE, nodeId, parent, hasSubtype, bn,
                                             UA_NODEID_NULL, &attr, &UA_TYPES[UA_TYPES_VARIABLETYPEATTRIBUTES],
                                             nullptr, nullptr);
                UA_Variant_clear(&attr.value);
                UA_NodeId_clear(&dataType);
                finishType();
                break;
            }
            case NodeClass::ReferenceType: {
                what = "ReferenceType";
                typeParent(UA_NS0ID_NONHIERARCHICALREFERENCES);
                UA_ReferenceTypeAttributes attr = UA_ReferenceTypeAttributes_default;
                attr.displayName = displayName;
                attr.description = description;
                attr.writeMask = d.writeMask;
                attr.isAbstract = d.isAbstract;
                attr.symmetric = d.symmetric;
                UA_LocalizedText inverse = UA_LOCALIZEDTEXT_ALLOC("", d.inverseName.c_str());
                if (!d.inverseName.empty()) attr.inverseName = inverse;
                rc = UA_Server_addNode_begin(server_, UA_NODECLASS_REFERENCETYPE, nodeId, parent, hasSubtype, bn,
                                             UA_NODEID_NULL, &attr, &UA_TYPES[UA_TYPES_REFERENCETYPEATTRIBUTES],
                                             nullptr, nullptr);
                UA_LocalizedText_clear(&inverse);
                // Finished right away: the subtype sets must exist before any
                // reference of this type is added.
                finishType();
                break;
            }
            case NodeClass::DataType: {
                // A real DataType node, so Variables referencing it pass the
                // server's DataType check.
                what = "DataType";
                typeParent(UA_NS0ID_BASEDATATYPE);
                UA_DataTypeAttributes attr = UA_DataTypeAttributes_default;
                attr.displayName = displayName;
                attr.description = description;
                attr.writeMask = d.writeMask;
                attr.isAbstract = d.isAbstract;
                rc = UA_Server_addNode_begin(server_, UA_NODECLASS_DATATYPE, nodeId, parent, hasSubtype, bn,
                                             UA_NODEID_NULL, &attr, &UA_TYPES[UA_TYPES_DATATYPEATTRIBUTES],
                                             nullptr, nullptr);
                finishType();
                if (rc == UA_STATUSCODE_GOOD && isSubtypeOf(server_, nodeId, UA_NS0ID_ENUMERATION))
                    registerEnumTypeLocked(nodeId);
                if (rc == UA_STATUSCODE_GOOD && !d.enumValues.empty()) addEnumPropertyLocked(d, id, nodeId);
                break;
            }
            case NodeClass::Method: {
                what = "Method";
                instancePlacement(d, parent, parentRef);
                if (d.noParent) {  // methods always need a parent
                    parent = UA_NODEID_NUMERIC(0, UA_NS0ID_OBJECTSFOLDER);
                    parentRef = UA_NODEID_NUMERIC(0, UA_NS0ID_HASCOMPONENT);
                }
                UA_MethodAttributes attr = UA_MethodAttributes_default;
                attr.displayName = displayName;
                attr.description = description;
                attr.writeMask = d.writeMask;
                attr.executable = true;
                attr.userExecutable = true;
                std::vector<UA_Argument> inArgs = buildArguments(d.inputArguments);
                std::vector<UA_Argument> outArgs = buildArguments(d.outputArguments);
                UA_NodeId inId = d.inputArgumentsNodeId.isNull() ? UA_NODEID_NULL : toUA(mapped(d.inputArgumentsNodeId));
                UA_NodeId outId = d.outputArgumentsNodeId.isNull() ? UA_NODEID_NULL : toUA(mapped(d.outputArgumentsNodeId));
                rc = UA_Server_addMethodNodeEx(server_, nodeId, parent, parentRef, bn, attr,
                    &ServerImpl::methodCallback,
                    inArgs.size(), inArgs.empty() ? nullptr : inArgs.data(), inId, nullptr,
                    outArgs.size(), outArgs.empty() ? nullptr : outArgs.data(), outId, nullptr,
                    nullptr, nullptr);
                if (rc != UA_STATUSCODE_GOOD && (!UA_NodeId_isNull(&inId) || !UA_NodeId_isNull(&outId))) {
                    // A modeled argument NodeId may already be taken: let the
                    // server generate them rather than lose the method.
                    rc = UA_Server_addMethodNodeEx(server_, nodeId, parent, parentRef, bn, attr,
                        &ServerImpl::methodCallback,
                        inArgs.size(), inArgs.empty() ? nullptr : inArgs.data(), UA_NODEID_NULL, nullptr,
                        outArgs.size(), outArgs.empty() ? nullptr : outArgs.data(), UA_NODEID_NULL, nullptr,
                        nullptr, nullptr);
                }
                for (auto& a : inArgs) UA_Argument_clear(&a);
                for (auto& a : outArgs) UA_Argument_clear(&a);
                UA_NodeId_clear(&inId);
                UA_NodeId_clear(&outId);
                if (rc == UA_STATUSCODE_GOOD) state = NodeState::Done;
                break;
            }
            case NodeClass::View: {
                what = "View";
                parent = d.parentNodeId.isNull() ? UA_NODEID_NUMERIC(0, UA_NS0ID_VIEWSFOLDER)
                                                 : toUA(mapped(d.parentNodeId));
                parentRef = d.referenceToParent.isNull() ? UA_NODEID_NUMERIC(0, UA_NS0ID_ORGANIZES)
                                                         : toUA(mapped(d.referenceToParent));
                UA_ViewAttributes attr = UA_ViewAttributes_default;
                attr.displayName = displayName;
                attr.description = description;
                attr.writeMask = d.writeMask;
                attr.eventNotifier = d.eventNotifier;
                rc = UA_Server_addNode_begin(server_, UA_NODECLASS_VIEW, nodeId, parent, parentRef, bn,
                                             UA_NODEID_NULL, &attr, &UA_TYPES[UA_TYPES_VIEWATTRIBUTES],
                                             nullptr, nullptr);
                finishType();
                break;
            }
            default:
                what = "Node";
                rc = UA_STATUSCODE_BADNODECLASSINVALID;
                break;
        }

        UA_NodeId_clear(&nodeId);
        UA_NodeId_clear(&parent);
        UA_NodeId_clear(&parentRef);
        UA_NodeId_clear(&typeDef);
        UA_QualifiedName_clear(&bn);
        UA_LocalizedText_clear(&displayName);
        UA_LocalizedText_clear(&description);
        return rc;
    }

    // ArrayDimensions must have exactly ValueRank entries for ValueRank >= 1
    // (0 = length unknown) and none otherwise.
    static std::vector<UA_UInt32> arrayDimensionsFor(const ServerNodeDescriptor& d) {
        if (d.valueRank <= 0) return {};
        if (d.arrayDimensions.size() == static_cast<size_t>(d.valueRank))
            return {d.arrayDimensions.begin(), d.arrayDimensions.end()};
        return std::vector<UA_UInt32>(static_cast<size_t>(d.valueRank), 0);
    }

    // open62541 only accepts Int32 values for an Enumeration DataType it knows
    // as a data type; register modeled enums as Int32-shaped custom types.
    void registerEnumTypeLocked(const UA_NodeId& dataTypeId) {
        UA_ServerConfig* cfg = UA_Server_getConfig(server_);
        if (UA_findDataTypeWithCustom(&dataTypeId, cfg->customDataTypes)) return;
        auto type = std::make_unique<UA_DataType>(UA_TYPES[UA_TYPES_INT32]);
        UA_NodeId_copy(&dataTypeId, &type->typeId);
        type->binaryEncodingId = UA_NODEID_NULL;
        type->typeKind = UA_DATATYPEKIND_ENUM;
#ifdef UA_ENABLE_TYPEDESCRIPTION
        type->typeName = "Enumeration";
#endif
        auto list = std::make_unique<UA_DataTypeArray>(UA_DataTypeArray{cfg->customDataTypes, 1, type.get(), false});
        cfg->customDataTypes = list.get();
        enumTypes_.push_back(std::move(type));
        enumTypeLists_.push_back(std::move(list));
    }

    // --- Structured DataTypes ---
    // open62541 serves the DataTypeDefinition attribute only for data types it
    // knows, so modeled structures are registered as runtime types. The memory
    // layout is our own (every member 8-byte aligned); open62541 only needs it
    // to be self-consistent. Fields that cannot be mapped exactly (a structure
    // that is not registered, unions, matrices) leave the type unregistered.

    struct RuntimeStructType {
        UA_DataType type{};
        std::vector<UA_DataTypeMember> members;
        std::vector<std::string> names;
        std::string typeName;
        std::unique_ptr<UA_DataTypeArray> list;   // const members: built in place
    };

    void registerStructTypesLocked() {
        std::vector<const ServerNodeDescriptor*> pending;
        std::unordered_map<std::string, NodeId> supertypeOf;
        for (const auto& d : modelNodes_) {
            if (d.nodeClass != NodeClass::DataType) continue;
            if (!d.parentNodeId.isNull()) supertypeOf[mapped(d.nodeId).toString()] = mapped(d.parentNodeId);
            if (!d.structureFields.empty()) pending.push_back(&d);
        }
        // Fields may use other modeled structures: repeat until nothing changes.
        bool progress = true;
        while (progress && !pending.empty()) {
            progress = false;
            for (auto it = pending.begin(); it != pending.end();) {
                if (registerStructLocked(**it, supertypeOf)) {
                    it = pending.erase(it);
                    progress = true;
                } else {
                    ++it;
                }
            }
        }
        for (const auto* d : pending) {
            logModel(UA_LOGLEVEL_WARNING, d->nodeId.toString() + " (" + d->browseName +
                     "): a field type cannot be mapped, so the DataTypeDefinition is not available");
        }
    }

    // True when done with the type (registered, known already, or not
    // mappable for good); false when a field type is not resolvable yet.
    bool registerStructLocked(const ServerNodeDescriptor& d,
                              const std::unordered_map<std::string, NodeId>& supertypeOf) {
        UA_ServerConfig* cfg = UA_Server_getConfig(server_);
        const NodeId typeId = mapped(d.nodeId);
        UA_NodeId uaId = toUA(typeId);
        const UA_DataType* known = UA_findDataTypeWithCustom(&uaId, cfg->customDataTypes);
        UA_NodeId_clear(&uaId);
        if (known) {
            if (known->membersSize != d.structureFields.size()) {
                logModel(UA_LOGLEVEL_WARNING, typeId.toString() + " (" + d.browseName +
                         "): the changed structure definition applies after the server restarts");
            }
            return true;
        }
        const auto skip = [&](const std::string& why) {
            logModel(UA_LOGLEVEL_INFO, typeId.toString() + " (" + d.browseName + "): " + why +
                     "; the DataTypeDefinition is not available");
            return true;
        };
        if (derivesFromLocked(typeId, UA_NS0ID_UNION, supertypeOf)) return skip("unions are not supported");
        if (d.structureFields.size() > 255) return skip("more than 255 fields");

        auto rt = std::make_unique<RuntimeStructType>();
        const size_t n = d.structureFields.size();
        rt->names.reserve(n);
        rt->members.resize(n);
        constexpr size_t kAlign = 8;
        size_t offset = 0;
        bool anyOptional = false;
        for (size_t i = 0; i < n; ++i) {
            const auto& f = d.structureFields[i];
            if (f.valueRank != -1 && f.valueRank != 0 && f.valueRank != 1)
                return skip("field '" + f.name + "' is not a scalar or one-dimensional array");
            const NodeId fieldType = f.dataType.isNull() ? NodeId(0, UA_NS0ID_BASEDATATYPE) : mapped(f.dataType);
            const UA_DataType* mt = memberTypeLocked(fieldType, supertypeOf);
            if (!mt) return false;
            const bool isArray = f.valueRank >= 0;
            const size_t size = isArray ? sizeof(size_t) + sizeof(void*)
                : f.isOptional ? sizeof(void*) : static_cast<size_t>(mt->memSize);
            const size_t padding = (kAlign - offset % kAlign) % kAlign;
            offset += padding + size;
            rt->names.push_back(f.name);
            UA_DataTypeMember& m = rt->members[i];
            m.memberType = mt;
            m.padding = static_cast<UA_Byte>(padding);
            m.isArray = isArray;
            m.isOptional = f.isOptional;
            anyOptional = anyOptional || f.isOptional;
        }
        const size_t memSize = (offset + kAlign - 1) / kAlign * kAlign;
        if (memSize > 0xFFFF) return skip("the structure is too large");
#ifdef UA_ENABLE_TYPEDESCRIPTION
        // names is complete, so the c_str() pointers stay valid.
        for (size_t i = 0; i < n; ++i) rt->members[i].memberName = rt->names[i].c_str();
        rt->typeName = d.browseName;
        rt->type.typeName = rt->typeName.c_str();
#endif
        UA_NodeId typeUA = toUA(typeId);
        rt->type.typeId = typeUA;   // owned by rt, cleared in destroyServerLocked
        rt->type.binaryEncodingId = d.binaryEncodingId.isNull() ? UA_NODEID_NULL : toUA(mapped(d.binaryEncodingId));
        rt->type.memSize = static_cast<UA_UInt32>(memSize);
        rt->type.typeKind = anyOptional ? UA_DATATYPEKIND_OPTSTRUCT : UA_DATATYPEKIND_STRUCTURE;
        rt->type.pointerFree = false;
        rt->type.overlayable = false;
        rt->type.membersSize = static_cast<UA_UInt32>(n);
        rt->type.members = rt->members.data();
        rt->list = std::make_unique<UA_DataTypeArray>(UA_DataTypeArray{cfg->customDataTypes, 1, &rt->type, false});
        cfg->customDataTypes = rt->list.get();
        structTypes_.push_back(std::move(rt));
        return true;
    }

    bool derivesFromLocked(NodeId current, uint32_t ns0Ancestor,
                           const std::unordered_map<std::string, NodeId>& supertypeOf) const {
        for (int depth = 0; depth < 32; ++depth) {
            if (current == NodeId(0, ns0Ancestor)) return true;
            const auto it = supertypeOf.find(current.toString());
            if (it == supertypeOf.end()) return false;
            current = it->second;
        }
        return false;
    }

    // The data type a field is encoded with. Abstract types travel as Variant
    // (BaseDataType, Number …) or ExtensionObject (Structure); subtypes of
    // builtins and enumerations get a copy of the builtin under their own id,
    // so the definition names the modeled type. nullptr: not mappable (yet).
    const UA_DataType* memberTypeLocked(const NodeId& fieldType,
                                        const std::unordered_map<std::string, NodeId>& supertypeOf) {
        const UA_ServerConfig* cfg = UA_Server_getConfig(server_);
        UA_NodeId uaField = toUA(fieldType);
        const UA_DataType* result = UA_findDataTypeWithCustom(&uaField, cfg->customDataTypes);
        NodeId current = fieldType;
        for (int depth = 0; !result && depth < 32; ++depth) {
            if (current.namespaceIndex == 0 && current.type == NodeIdType::Numeric) {
                const uint32_t id = std::get<uint32_t>(current.identifier);
                if (id == UA_NS0ID_BASEDATATYPE || id == UA_NS0ID_NUMBER ||
                    id == UA_NS0ID_INTEGER || id == UA_NS0ID_UINTEGER) {
                    result = proxyTypeLocked(fieldType, UA_TYPES[UA_TYPES_VARIANT]);
                    break;
                }
                if (id == UA_NS0ID_STRUCTURE || id == UA_NS0ID_UNION) {
                    // Only a field declared as the abstract type itself is an ExtensionObject.
                    if (depth == 0) result = proxyTypeLocked(fieldType, UA_TYPES[UA_TYPES_EXTENSIONOBJECT]);
                    break;
                }
                if (id == UA_NS0ID_ENUMERATION) {
                    result = proxyTypeLocked(fieldType, UA_TYPES[UA_TYPES_INT32]);
                    break;
                }
            }
            if (depth > 0) {
                UA_NodeId uaCurrent = toUA(current);
                const UA_DataType* ancestor = UA_findDataTypeWithCustom(&uaCurrent, cfg->customDataTypes);
                UA_NodeId_clear(&uaCurrent);
                if (ancestor) {
                    // A structure subtype has its own fields: wait until it is registered.
                    if (ancestor->typeKind == UA_DATATYPEKIND_STRUCTURE ||
                        ancestor->typeKind == UA_DATATYPEKIND_OPTSTRUCT ||
                        ancestor->typeKind == UA_DATATYPEKIND_UNION) break;
                    result = proxyTypeLocked(fieldType, ancestor->typeKind == UA_DATATYPEKIND_ENUM
                                                          ? UA_TYPES[UA_TYPES_INT32] : *ancestor);
                    break;
                }
            }
            const auto it = supertypeOf.find(current.toString());
            if (it == supertypeOf.end()) break;
            current = it->second;
        }
        UA_NodeId_clear(&uaField);
        return result;
    }

    // One proxy per field type, also across retries of pending structures.
    const UA_DataType* proxyTypeLocked(const NodeId& typeId, const UA_DataType& base) {
        std::string key = typeId.toString();
        if (const auto it = proxyByKey_.find(key); it != proxyByKey_.end()) return it->second;
        auto proxy = std::make_unique<UA_DataType>(base);
        proxy->typeId = toUA(typeId);   // owned; the base's ids are numeric ns0, nothing to free
        const UA_DataType* result = proxy.get();
        proxyTypes_.push_back(std::move(proxy));
        proxyByKey_.emplace(std::move(key), result);
        return result;
    }

    // EnumStrings (values 0…n-1) or EnumValues on a modeled Enumeration, so
    // clients can show the names and the simulation knows the valid values.
    void addEnumPropertyLocked(const ServerNodeDescriptor& d, const NodeId& id, const UA_NodeId& dataTypeId) {
        std::vector<int32_t> values;
        bool contiguous = true;
        for (size_t i = 0; i < d.enumValues.size(); ++i) {
            values.push_back(static_cast<int32_t>(d.enumValues[i].value));
            if (d.enumValues[i].value != static_cast<int64_t>(i)) contiguous = false;
        }
        enumValuesByType_[id.toString()] = values;
        if (!d.synthesizeEnumProperty) return;

        const size_t n = d.enumValues.size();
        UA_VariableAttributes attr = UA_VariableAttributes_default;
        attr.valueRank = UA_VALUERANK_ONE_DIMENSION;
        UA_UInt32 dim = static_cast<UA_UInt32>(n);
        attr.arrayDimensions = &dim;
        attr.arrayDimensionsSize = 1;
        attr.accessLevel = UA_ACCESSLEVELMASK_READ;
        const char* name = contiguous ? "EnumStrings" : "EnumValues";
        attr.displayName = UA_LOCALIZEDTEXT(const_cast<char*>(""), const_cast<char*>(name));
        if (contiguous) {
            attr.dataType = UA_TYPES[UA_TYPES_LOCALIZEDTEXT].typeId;
            auto* texts = static_cast<UA_LocalizedText*>(UA_Array_new(n, &UA_TYPES[UA_TYPES_LOCALIZEDTEXT]));
            if (!texts) return;
            for (size_t i = 0; i < n; ++i) texts[i] = UA_LOCALIZEDTEXT_ALLOC("", d.enumValues[i].name.c_str());
            UA_Variant_setArray(&attr.value, texts, n, &UA_TYPES[UA_TYPES_LOCALIZEDTEXT]);
        } else {
            attr.dataType = UA_TYPES[UA_TYPES_ENUMVALUETYPE].typeId;
            auto* ev = static_cast<UA_EnumValueType*>(UA_Array_new(n, &UA_TYPES[UA_TYPES_ENUMVALUETYPE]));
            if (!ev) return;
            for (size_t i = 0; i < n; ++i) {
                ev[i].value = d.enumValues[i].value;
                ev[i].displayName = UA_LOCALIZEDTEXT_ALLOC("", d.enumValues[i].name.c_str());
                ev[i].description = UA_LOCALIZEDTEXT_ALLOC("", d.enumValues[i].description.c_str());
            }
            UA_Variant_setArray(&attr.value, ev, n, &UA_TYPES[UA_TYPES_ENUMVALUETYPE]);
        }
        UA_NodeId outId;
        UA_NodeId_init(&outId);
        const UA_StatusCode rc = UA_Server_addVariableNode(server_, UA_NODEID_NUMERIC(dataTypeId.namespaceIndex, 0),
            dataTypeId, UA_NODEID_NUMERIC(0, UA_NS0ID_HASPROPERTY),
            UA_QUALIFIEDNAME(0, const_cast<char*>(name)), UA_NODEID_NUMERIC(0, UA_NS0ID_PROPERTYTYPE),
            attr, nullptr, &outId);
        UA_Variant_clear(&attr.value);
        if (rc == UA_STATUSCODE_GOOD) {
            if (outId.identifierType == UA_NODEIDTYPE_NUMERIC)
                auxNodes_.push_back(NodeId(outId.namespaceIndex, outId.identifier.numeric));
        } else {
            logModel(UA_LOGLEVEL_WARNING, std::string("Could not add ") + name + " to " + d.browseName);
        }
        UA_NodeId_clear(&outId);
    }

    // Instances of ConditionType subtypes go through the A&C API so they get
    // their condition logic (EventId, Acknowledge, …). The condition source is
    // the modeled parent object (else the Server object).
    UA_StatusCode createConditionLocked(const ServerNodeDescriptor& d, const NodeId& id, const UA_NodeId& nodeId,
                                        const UA_NodeId& typeDef, const UA_QualifiedName& bn,
                                        const UA_NodeId& parent, const UA_NodeId& parentRef) {
        UA_NodeId source = UA_NODEID_NUMERIC(0, UA_NS0ID_SERVER);
        UA_NodeId hierarchical = UA_NODEID_NULL;
        UA_NodeClass parentClass = UA_NODECLASS_UNSPECIFIED;
        const bool parentIsObject = !d.parentNodeId.isNull() &&
            UA_Server_readNodeClass(server_, parent, &parentClass) == UA_STATUSCODE_GOOD &&
            parentClass == UA_NODECLASS_OBJECT;
        if (parentIsObject) {
            source = parent;
            hierarchical = parentRef;
        }
        UA_NodeId outId;
        UA_NodeId_init(&outId);
        const UA_StatusCode rc = UA_Server_createCondition(server_, nodeId, typeDef, bn, source,
                                                           hierarchical, &outId);
        const bool isAlarm = rc == UA_STATUSCODE_GOOD && isSubtypeOf(server_, typeDef, UA_NS0ID_ALARMCONDITIONTYPE);
        if (isAlarm) {
            UA_Server_setConditionTwoStateVariableCallback(server_, outId, source, false,
                                                           &stampActivationTime, UA_ENTERING_ACTIVESTATE);
        }
        UA_NodeId_clear(&outId);
        if (rc != UA_STATUSCODE_GOOD) return rc;

        ConditionEntry c;
        c.id = id;
        c.source = parentIsObject ? mapped(d.parentNodeId) : NodeId(0, static_cast<uint32_t>(UA_NS0ID_SERVER));
        c.isAlarm = isAlarm;
        conditions_.push_back(c);
        conditionKeys_.insert(id.toString());
        return rc;
    }

    // Enable newly created conditions (disabled conditions fire no events).
    void enableConditionsLocked() {
        for (auto& c : conditions_) {
            if (c.nextToggleMs != 0) continue;
            UA_NodeId id = toUA(c.id);
            UA_Boolean enabled = true;
            UA_Variant v;
            UA_Variant_setScalar(&v, &enabled, &UA_TYPES[UA_TYPES_BOOLEAN]);
            UA_Server_setConditionVariableFieldProperty(server_, id, &v,
                UA_QUALIFIEDNAME(0, const_cast<char*>("EnabledState")), UA_QUALIFIEDNAME(0, const_cast<char*>("Id")));
            UA_UInt16 severity = 500;
            UA_Variant_setScalar(&v, &severity, &UA_TYPES[UA_TYPES_UINT16]);
            UA_Server_setConditionField(server_, id, &v, UA_QUALIFIEDNAME(0, const_cast<char*>("Severity")));
            UA_NodeId_clear(&id);
            // Stagger the alarms so they do not all toggle at once.
            c.nextToggleMs = steadyMillis() + kAlarmPhaseMs / 3 +
                static_cast<int64_t>(&c - conditions_.data()) * 2000;
        }
    }

    // Phase 4 for one existing node: simulation, history.
    void postProcessNodeLocked(const ServerNodeDescriptor& d, const NodeId& id) {
        if (d.nodeClass != NodeClass::Variable) return;
        UA_NodeId uaId = toUA(id);
        // Model variables carry meaningful source timestamps. open62541 decides
        // this from the hierarchy, which a condition's HasEventSource from the
        // Server object would otherwise turn off for the whole source object.
        UA_Server_setVariableNodeDynamic(server_, uaId, true);
        if (d.historizing) registerHistoryLocked(uaId, id, d.historySourceTimestampsOnly);
        if (d.simulate) registerSimVarLocked(d, id, uaId);
        UA_NodeId_clear(&uaId);
    }

    // The cap applies to the current model; slots of earlier models on this
    // instance are reused for the same NodeId with a fresh backend.
    void registerHistoryLocked(const UA_NodeId& uaId, const NodeId& id, bool sourceTimestampsOnly) {
        const std::string key = id.toString();
        if (modelHistorized_.count(key) || !gathering_.registerNodeId) return;
        if (modelHistorized_.size() >= kMaxHistorizedNodes) {
            warnHistoryCapOnce("History is kept for the first " +
                               std::to_string(kMaxHistorizedNodes) + " historizing variables only");
            return;
        }
        const auto existing = historyBackends_.find(key);
        if (existing == historyBackends_.end() && historyBackends_.size() >= kMaxGatheredNodes) {
            historyRebuildPending_ = true;
            warnHistoryCapOnce("History slots of this server instance are used up; "
                               "restart the server to record history for the new variables");
            return;
        }
        UA_HistorizingNodeIdSettings setting;
        std::memset(&setting, 0, sizeof(setting));
        setting.historizingBackend = makeHistoryBackend(sourceTimestampsOnly);
        setting.maxHistoryDataResponseSize = 1000;
        setting.historizingUpdateStrategy = UA_HISTORIZINGUPDATESTRATEGY_VALUESET;
        bool ok = false;
        if (existing != historyBackends_.end()) {
            // Values of the previous model's node must not show up again.
            ok = gathering_.updateNodeIdSetting &&
                 gathering_.updateNodeIdSetting(server_, gathering_.context, &uaId, setting);
            if (ok) {
                if (existing->second.deleteMembers) existing->second.deleteMembers(&existing->second);
                existing->second = setting.historizingBackend;
            }
        } else {
            ok = gathering_.registerNodeId(server_, gathering_.context, &uaId, setting) == UA_STATUSCODE_GOOD;
            if (ok) historyBackends_.emplace(key, setting.historizingBackend);
        }
        if (ok) {
            modelHistorized_.insert(key);
        } else if (setting.historizingBackend.deleteMembers) {
            setting.historizingBackend.deleteMembers(&setting.historizingBackend);
        }
    }

    void warnHistoryCapOnce(const std::string& text) {
        if (historyCapWarned_) return;
        logModel(UA_LOGLEVEL_WARNING, text);
        historyCapWarned_ = true;
    }

    // Drive scalar numeric/bool variables, except properties, instance
    // declarations below types and enums without known values.
    void registerSimVarLocked(const ServerNodeDescriptor& d, const NodeId& id, const UA_NodeId& uaId) {
        if (d.referenceToParent == NodeId(0, static_cast<uint32_t>(UA_NS0ID_HASPROPERTY))) return;
        if (!d.parentNodeId.isNull()) {
            UA_NodeId parent = toUA(mapped(d.parentNodeId));
            UA_NodeClass cls = UA_NODECLASS_UNSPECIFIED;
            const bool typeParent = UA_Server_readNodeClass(server_, parent, &cls) == UA_STATUSCODE_GOOD &&
                (cls == UA_NODECLASS_OBJECTTYPE || cls == UA_NODECLASS_VARIABLETYPE);
            UA_NodeId_clear(&parent);
            if (typeParent) return;
        }
        UA_Variant value;
        UA_Variant_init(&value);
        if (UA_Server_readValue(server_, uaId, &value) != UA_STATUSCODE_GOOD ||
            !UA_Variant_isScalar(&value) || !isSimulatable(value.type)) {
            UA_Variant_clear(&value);
            return;
        }
        auto sv = std::make_unique<SimVar>();
        sv->owner = this;
        UA_NodeId_copy(&uaId, &sv->id);
        sv->type = value.type;
        sv->name = d.browseName.empty() ? d.displayName : d.browseName;
        sv->base = scalarAsDouble(value);
        sv->baseInt = scalarAsInt64(value);
        UA_Variant_clear(&value);

        if (!d.dataType.isNull()) {
            UA_NodeId dt = toUA(mapped(d.dataType));
            const ValueType vt = resolveValueType(server_, dt);
            if (vt.isEnum) {
                const auto it = enumValuesByType_.find(mapped(d.dataType).toString());
                sv->enumValues = it != enumValuesByType_.end() ? it->second : enumValuesOfType(server_, dt);
            }
            UA_NodeId_clear(&dt);
            if (vt.isEnum && sv->enumValues.empty()) return;  // no valid values known: keep static
        }

        // Distinct but reproducible curves per variable.
        sv->hash = UA_NodeId_hash(&uaId);
        sv->phase = static_cast<double>(sv->hash % 628) / 100.0;
        sv->omega = 0.1 + static_cast<double>((sv->hash >> 10) % 20) / 100.0;
        sv->amplitude = std::max(std::fabs(sv->base) * 0.1, 1.0);

        if (d.accessLevel & UA_ACCESSLEVELMASK_WRITE) {
            // A client write pauses the variable so it keeps the written value.
            UA_Server_setNodeContext(server_, uaId, sv.get());
            UA_ValueCallback cb{nullptr, &ServerImpl::simVarWriteTrampoline};
            UA_Server_setVariableNode_valueCallback(server_, uaId, cb);
        }
        simVars_.push_back(std::move(sv));
    }

    static void simVarWriteTrampoline(UA_Server*, const UA_NodeId*, void*, const UA_NodeId*,
                                      void* nodeContext, const UA_NumericRange*, const UA_DataValue*) {
        auto* sv = static_cast<SimVar*>(nodeContext);
        if (!sv || !sv->owner || sv->owner->inSimTick_ || sv->paused) return;
        sv->paused = true;
        ++sv->owner->pausedCount_;
    }

    static void subscriberWriteTrampoline(UA_Server*, const UA_NodeId*, void*, const UA_NodeId*,
                                          void* nodeContext, const UA_NumericRange*, const UA_DataValue*) {
        if (auto* self = static_cast<ServerImpl*>(nodeContext)) ++self->subscriberReceived_;
    }

    Result<void> addReferenceLocked(const ServerReference& ref) {
        UA_NodeId uaSource = toUA(mapped(ref.source));
        UA_NodeId uaRef = toUA(mapped(ref.referenceType));
        UA_ExpandedNodeId uaTarget;
        UA_ExpandedNodeId_init(&uaTarget);
        uaTarget.nodeId = toUA(mapped(ref.target));
        UA_StatusCode rc = UA_Server_addReference(server_, uaSource, uaRef,
                                                  uaTarget, ref.isForward);
        UA_NodeId_clear(&uaSource);
        UA_NodeId_clear(&uaRef);
        UA_NodeId_clear(&uaTarget.nodeId);
        // Idempotent: a NodeSet lists references on both endpoints and addNode
        // already created the parent-placement + HasTypeDefinition references,
        // so replaying the model's full reference set inevitably re-adds some.
        // A duplicate is a no-op, not an error.
        if (rc != UA_STATUSCODE_GOOD &&
            rc != UA_STATUSCODE_BADDUPLICATEREFERENCENOTALLOWED) {
            return Result<void>(StatusCode{rc}, "Reference rejected");
        }
        return Result<void>();
    }

    // Method callback for simulation. The method is registered with the
    // modeled signature, so the server validates the inputs. open62541 hands
    // in empty output variants; fill them with typed defaults (0, "", empty
    // arrays) so clients can test decoding against the declared types.
    static UA_StatusCode methodCallback(UA_Server* server, const UA_NodeId*, void*,
                                        const UA_NodeId* methodId, void*, const UA_NodeId*,
                                        void*, size_t, const UA_Variant*,
                                        size_t outputSize, UA_Variant* output) {
        if (outputSize == 0 || !methodId) return UA_STATUSCODE_GOOD;
        UA_Variant args;
        UA_Variant_init(&args);
        if (UA_Server_readObjectProperty(server, *methodId,
                UA_QUALIFIEDNAME(0, const_cast<char*>("OutputArguments")), &args) == UA_STATUSCODE_GOOD &&
            args.type == &UA_TYPES[UA_TYPES_ARGUMENT]) {
            const auto* list = static_cast<const UA_Argument*>(args.data);
            const size_t n = std::min(args.arrayLength, outputSize);
            for (size_t i = 0; i < n; ++i) {
                const ValueType vt = resolveValueType(server, list[i].dataType);
                if (vt.kind != ValueType::Kind::Builtin || !vt.type) continue;
                UA_Variant_clear(&output[i]);
                const int32_t rank = list[i].valueRank;
                if (rank >= 1 || rank == UA_VALUERANK_ONE_OR_MORE_DIMENSIONS) {
                    output[i].type = vt.type;
                    output[i].data = UA_EMPTY_ARRAY_SENTINEL;
                    output[i].arrayLength = 0;
                } else if (void* p = defaultScalar(vt.type)) {
                    UA_Variant_setScalar(&output[i], p, vt.type);
                }
            }
        }
        UA_Variant_clear(&args);
        return UA_STATUSCODE_GOOD;
    }

    // Build a heap-owned UA_Argument array from the descriptor's argument list.
    // Caller must UA_Argument_clear each entry after addMethodNode copies them.
    std::vector<UA_Argument> buildArguments(const std::vector<MethodArgument>& src) const {
        std::vector<UA_Argument> out;
        out.reserve(src.size());
        for (const auto& a : src) {
            UA_Argument arg;
            UA_Argument_init(&arg);
            arg.name = UA_STRING_ALLOC(a.name.c_str());
            arg.description = UA_LOCALIZEDTEXT_ALLOC("en-US", a.description.c_str());
            arg.dataType = a.dataType.isNull()
                ? UA_NODEID_NUMERIC(0, UA_NS0ID_STRING)
                : toUA(mapped(a.dataType));
            arg.valueRank = a.valueRank;
            out.push_back(arg);
        }
        return out;
    }

    // --- Simulation tick ---
    // Runs inside the EventLoop on the worker thread (loopMutex_ held), under
    // open62541's timer lock; the UA_Server_* calls take the service lock.
    static void simulationTickTrampoline(UA_Server* server, void* data) {
        static_cast<ServerImpl*>(data)->onSimulationTick(server);
    }

    void onSimulationTick(UA_Server* server) {
        const int64_t t0 = steadyMicros();
        const int64_t nowMs = steadyMillis();
        ++simTick_;
        if (simulateValues_.load() && !simVars_.empty()) {
            // Bounded work per tick; large models continue round-robin so the
            // EventLoop keeps serving clients.
            const double t = static_cast<double>(nowMs - simEpochMs_) / 1000.0;
            const size_t n = simVars_.size();
            const size_t budget = std::min(n, kTickWriteBudget);
            inSimTick_ = true;
            for (size_t k = 0; k < budget; ++k) {
                if (simCursor_ >= n) simCursor_ = 0;
                SimVar& sv = *simVars_[simCursor_++];
                if (!sv.paused) writeSimValue(server, sv, t);
                if ((k & 63) == 63 && steadyMicros() - t0 > kTickTimeBudgetUs) break;
            }
            inSimTick_ = false;
        }
        lastTickMicros_ = static_cast<uint64_t>(std::max<int64_t>(0, steadyMicros() - t0));

        // Events are paced by time, independent of the tick interval.
        if (simulateEvents_.load()) {
            if (nowMs - lastEventMs_ >= kEventIntervalMs) {
                lastEventMs_ = nowMs;
                triggerDemoEvent(server);
            }
            cycleConditions(server, nowMs);
        }
    }

    void writeSimValue(UA_Server* server, SimVar& sv, double t) {
        const uint64_t step = ++sv.steps;
        // Counters run from the initial value; the unsigned sum folds into the
        // type's range modulo 2^n (well-defined conversion since C++20).
        const uint64_t counter = static_cast<uint64_t>(sv.baseInt) + step;
        const double wave = sv.base + sv.amplitude * std::sin(sv.omega * t + sv.phase);
        union {
            UA_Boolean b; UA_SByte sb; UA_Byte by; UA_Int16 i16; UA_UInt16 u16;
            UA_Int32 i32; UA_UInt32 u32; UA_Int64 i64; UA_UInt64 u64; UA_Float f; UA_Double d;
        } v{};
        if (!sv.enumValues.empty()) {
            v.i32 = sv.enumValues[(step + sv.hash) % sv.enumValues.size()];
        } else {
            switch (sv.type->typeKind) {
                case UA_DATATYPEKIND_BOOLEAN: v.b = ((step & 1u) == 1u) != (sv.base != 0); break;
                case UA_DATATYPEKIND_SBYTE:   v.sb = static_cast<UA_SByte>(counter); break;
                case UA_DATATYPEKIND_BYTE:    v.by = static_cast<UA_Byte>(counter); break;
                case UA_DATATYPEKIND_INT16:   v.i16 = static_cast<UA_Int16>(counter); break;
                case UA_DATATYPEKIND_UINT16:  v.u16 = static_cast<UA_UInt16>(counter); break;
                case UA_DATATYPEKIND_INT32:   v.i32 = static_cast<UA_Int32>(counter); break;
                case UA_DATATYPEKIND_UINT32:  v.u32 = static_cast<UA_UInt32>(counter); break;
                case UA_DATATYPEKIND_INT64:   v.i64 = static_cast<UA_Int64>(counter); break;
                case UA_DATATYPEKIND_UINT64:  v.u64 = counter; break;
                case UA_DATATYPEKIND_FLOAT:   v.f = static_cast<UA_Float>(wave); break;
                case UA_DATATYPEKIND_DOUBLE:  v.d = wave; break;
                default: return;
            }
        }
        // With timestamps: subscriptions see a source time and the history
        // backend (which needs both timestamps) can serve HistoryRead.
        UA_DataValue dv;
        UA_DataValue_init(&dv);
        UA_Variant_setScalar(&dv.value, &v, sv.type);  // borrowed stack value
        dv.hasValue = true;
        dv.sourceTimestamp = UA_DateTime_now();
        dv.serverTimestamp = dv.sourceTimestamp;
        dv.hasSourceTimestamp = true;
        dv.hasServerTimestamp = true;
        UA_Server_writeDataValue(server, sv.id, dv);
    }

    void triggerDemoEvent(UA_Server* server) {
        const NodeId type = eventType_.isNull() ? NodeId() : mapped(eventType_);
        const NodeId source = eventSource_.isNull() ? NodeId() : mapped(eventSource_);
        if (type.isNull() && source.isNull()) {
            fireEvent(server, UA_NODEID_NUMERIC(0, UA_NS0ID_BASEEVENTTYPE),
                      UA_NODEID_NUMERIC(0, UA_NS0ID_SERVER));
            return;
        }
        UA_NodeId uaType = type.isNull() ? UA_NODEID_NUMERIC(0, UA_NS0ID_BASEEVENTTYPE) : toUA(type);
        UA_NodeId uaSource = source.isNull() ? UA_NODEID_NUMERIC(0, UA_NS0ID_SERVER) : toUA(source);
        const UA_StatusCode rc = fireEvent(server, uaType, uaSource);
        if (rc != UA_STATUSCODE_GOOD) {
            // Not an event type, or a source outside the Objects folder: keep
            // the stream going with the defaults and say why once.
            if (!eventFallbackWarned_) {
                eventFallbackWarned_ = true;
                logModel(UA_LOGLEVEL_WARNING, std::string("Simulated event with the chosen type/source failed (") +
                         UA_StatusCode_name(rc) + "); using BaseEventType on the Server object");
            }
            fireEvent(server, UA_NODEID_NUMERIC(0, UA_NS0ID_BASEEVENTTYPE),
                      UA_NODEID_NUMERIC(0, UA_NS0ID_SERVER));
        }
        UA_NodeId_clear(&uaType);
        UA_NodeId_clear(&uaSource);
    }

    UA_StatusCode fireEvent(UA_Server* server, const UA_NodeId& type, const UA_NodeId& origin) {
        UA_NodeId eventNodeId;
        UA_StatusCode rc = UA_Server_createEvent(server, type, &eventNodeId);
        if (rc != UA_STATUSCODE_GOOD) return rc;

        // Time is mandatory; open62541 only fills EventId, ReceiveTime and SourceNode.
        UA_DateTime now = UA_DateTime_now();
        rc |= UA_Server_writeObjectProperty_scalar(server, eventNodeId,
            UA_QUALIFIEDNAME(0, const_cast<char*>("Time")), &now, &UA_TYPES[UA_TYPES_DATETIME]);

        UA_UInt16 severity = static_cast<UA_UInt16>(100 + (simTick_ * 37) % 900);
        rc |= UA_Server_writeObjectProperty_scalar(server, eventNodeId,
            UA_QUALIFIEDNAME(0, const_cast<char*>("Severity")),
            &severity, &UA_TYPES[UA_TYPES_UINT16]);

        UA_LocalizedText message = UA_LOCALIZEDTEXT(const_cast<char*>("en-US"),
            const_cast<char*>("Simulated event from iOPCPlayer"));
        rc |= UA_Server_writeObjectProperty_scalar(server, eventNodeId,
            UA_QUALIFIEDNAME(0, const_cast<char*>("Message")),
            &message, &UA_TYPES[UA_TYPES_LOCALIZEDTEXT]);

        // SourceName: the origin's BrowseName, "Server" for the Server object.
        UA_QualifiedName originName;
        UA_QualifiedName_init(&originName);
        if (UA_Server_readBrowseName(server, origin, &originName) != UA_STATUSCODE_GOOD)
            originName.name = UA_STRING_ALLOC("Server");
        rc |= UA_Server_writeObjectProperty_scalar(server, eventNodeId,
            UA_QUALIFIEDNAME(0, const_cast<char*>("SourceName")),
            &originName.name, &UA_TYPES[UA_TYPES_STRING]);
        UA_QualifiedName_clear(&originName);

        if (rc == UA_STATUSCODE_GOOD) {
            rc = UA_Server_triggerEvent(server, eventNodeId, origin, nullptr, UA_TRUE);
        }
        // triggerEvent deletes the event node only on success; never leave
        // orphans behind on a long run.
        if (rc != UA_STATUSCODE_GOOD) UA_Server_deleteNode(server, eventNodeId, true);
        return rc;
    }

    // open62541 sets a condition's Time to the source timestamp of the
    // ActiveState write, which a server-side write leaves empty (1601). It
    // calls this after that and before the event fires, so the event carries
    // the moment of the transition.
    static UA_StatusCode stampActivationTime(UA_Server* server, const UA_NodeId* condition) {
        UA_DateTime now = UA_DateTime_now();
        UA_Server_writeObjectProperty_scalar(server, *condition, UA_QUALIFIEDNAME(0, const_cast<char*>("Time")),
                                             &now, &UA_TYPES[UA_TYPES_DATETIME]);
        // A failure here must not suppress the event.
        return UA_STATUSCODE_GOOD;
    }

    // Alternate each modeled alarm between active and inactive so clients can
    // test acknowledge / confirm and the condition event flow.
    void cycleConditions(UA_Server* server, int64_t nowMs) {
        for (auto& c : conditions_) {
            if (!c.isAlarm || c.nextToggleMs == 0 || nowMs < c.nextToggleMs) continue;
            c.nextToggleMs = nowMs + kAlarmPhaseMs;
            c.active = !c.active;
            UA_NodeId id = toUA(c.id);
            UA_NodeId src = toUA(c.source);
            UA_Variant v;
            UA_Boolean flag = c.active;
            if (c.active) {
                // Severity first, while the alarm is not retained yet: open62541
                // answers a severity change of a retained condition with an
                // event of its own, and always with its own Message ("The
                // alarm severity has increased") and Time, which the alarm's
                // message and time below replace.
                UA_UInt16 severity = 700;
                UA_Variant_setScalar(&v, &severity, &UA_TYPES[UA_TYPES_UINT16]);
                UA_Server_setConditionField(server, id, &v, UA_QUALIFIEDNAME(0, const_cast<char*>("Severity")));
            }
            UA_Variant_setScalar(&v, &flag, &UA_TYPES[UA_TYPES_BOOLEAN]);
            UA_Server_setConditionField(server, id, &v, UA_QUALIFIEDNAME(0, const_cast<char*>("Retain")));
            if (c.active) {
                UA_Boolean no = false;
                UA_Variant_setScalar(&v, &no, &UA_TYPES[UA_TYPES_BOOLEAN]);
                UA_Server_setConditionVariableFieldProperty(server, id, &v,
                    UA_QUALIFIEDNAME(0, const_cast<char*>("AckedState")), UA_QUALIFIEDNAME(0, const_cast<char*>("Id")));
            }
            UA_LocalizedText message = UA_LOCALIZEDTEXT(const_cast<char*>("en-US"), const_cast<char*>(
                c.active ? "Simulated alarm is active" : "Simulated alarm returned to normal"));
            UA_Variant_setScalar(&v, &message, &UA_TYPES[UA_TYPES_LOCALIZEDTEXT]);
            UA_Server_setConditionField(server, id, &v, UA_QUALIFIEDNAME(0, const_cast<char*>("Message")));
            UA_DateTime now = UA_DateTime_now();
            UA_Server_writeObjectProperty_scalar(server, id, UA_QUALIFIEDNAME(0, const_cast<char*>("Time")),
                                                 &now, &UA_TYPES[UA_TYPES_DATETIME]);
            UA_Variant_setScalar(&v, &flag, &UA_TYPES[UA_TYPES_BOOLEAN]);
            if (c.active) {
                // Activating sets the related fields and fires the event
                // (stampActivationTime sets its Time).
                UA_Server_setConditionVariableFieldProperty(server, id, &v,
                    UA_QUALIFIEDNAME(0, const_cast<char*>("ActiveState")), UA_QUALIFIEDNAME(0, const_cast<char*>("Id")));
            } else {
                UA_Server_setConditionVariableFieldProperty(server, id, &v,
                    UA_QUALIFIEDNAME(0, const_cast<char*>("ActiveState")), UA_QUALIFIEDNAME(0, const_cast<char*>("Id")));
                // Deactivating stamps an empty Time as well: set it again.
                now = UA_DateTime_now();
                UA_Server_writeObjectProperty_scalar(server, id, UA_QUALIFIEDNAME(0, const_cast<char*>("Time")),
                                                     &now, &UA_TYPES[UA_TYPES_DATETIME]);
                UA_Server_triggerConditionEvent(server, id, src, nullptr);
            }
            UA_NodeId_clear(&id);
            UA_NodeId_clear(&src);
        }
    }

    static void setPublisherId(const PubSubIdentifiers& ids, UA_PubSubConnectionConfig& cc) {
        switch (ids.kind) {
            case PubSubIdentifiers::PublisherIdKind::Byte:
                cc.publisherIdType = UA_PUBLISHERIDTYPE_BYTE;
                cc.publisherId.byte = static_cast<UA_Byte>(ids.numericId);
                break;
            case PubSubIdentifiers::PublisherIdKind::UInt16:
                cc.publisherIdType = UA_PUBLISHERIDTYPE_UINT16;
                cc.publisherId.uint16 = static_cast<UA_UInt16>(ids.numericId);
                break;
            case PubSubIdentifiers::PublisherIdKind::UInt32:
                cc.publisherIdType = UA_PUBLISHERIDTYPE_UINT32;
                cc.publisherId.uint32 = static_cast<UA_UInt32>(ids.numericId);
                break;
            case PubSubIdentifiers::PublisherIdKind::UInt64:
                cc.publisherIdType = UA_PUBLISHERIDTYPE_UINT64;
                cc.publisherId.uint64 = ids.numericId;
                break;
            case PubSubIdentifiers::PublisherIdKind::String:
                cc.publisherIdType = UA_PUBLISHERIDTYPE_STRING;
                cc.publisherId.string = UA_STRING(const_cast<char*>(ids.stringId.c_str()));  // copied
                break;
        }
    }

    // Tear down the PubSub publisher. Requires mutex_ and loopMutex_ (or no worker).
    void disablePublisherLocked() {
        if (server_) {
            if (!UA_NodeId_isNull(&pubConnId_)) {
                UA_Server_removePubSubConnection(server_, pubConnId_);  // also removes writer groups
            }
            if (!UA_NodeId_isNull(&pubDataSetId_)) {
                UA_Server_removePublishedDataSet(server_, pubDataSetId_);
            }
        }
        UA_NodeId_init(&pubConnId_);
        UA_NodeId_init(&pubDataSetId_);
        UA_NodeId_init(&pubWriterGroupId_);
        publisherEnabled_ = false;
    }

    // Tear down the PubSub subscriber + mirror folder. Same locking as above.
    void disableSubscriberLocked() {
        if (server_) {
            if (!UA_NodeId_isNull(&subConnId_)) {
                UA_Server_removePubSubConnection(server_, subConnId_);  // also removes reader groups
            }
            if (!UA_NodeId_isNull(&subFolderId_)) {
                UA_Server_deleteNode(server_, subFolderId_, true);  // removes mirror variables
            }
        }
        UA_NodeId_init(&subConnId_);
        UA_NodeId_init(&subReaderGroupId_);
        UA_NodeId_clear(&subFolderId_);
        for (auto& id : subTargetVars_) UA_NodeId_clear(&id);
        subTargetVars_.clear();
        subscriberEnabled_ = false;
    }

    UA_Server* server_ = nullptr;
    uint16_t builtPort_ = 0;
    ServerSecurityOptions builtSecurity_;
    std::string builtApplicationUri_;
    std::vector<ServerEndpointInfo> endpointInfos_;
    std::vector<std::string> remoteUrls_;
    std::vector<uint16_t> nsMap_;   // model namespace index -> server index
    UA_Logger logger_{};

    // Modeled enumerations registered as custom data types (linked into the
    // config; freed after the server instance).
    std::vector<std::unique_ptr<UA_DataType>> enumTypes_;
    std::vector<std::unique_ptr<UA_DataTypeArray>> enumTypeLists_;
    std::vector<std::unique_ptr<RuntimeStructType>> structTypes_;
    std::vector<std::unique_ptr<UA_DataType>> proxyTypes_;   // member types under modeled ids
    std::unordered_map<std::string, const UA_DataType*> proxyByKey_;

    // History: the gathering keeps settings, we own the per-node backends.
    UA_HistoryDataGathering gathering_{};
    // Every NodeId registered on this instance -> its backend.
    std::unordered_map<std::string, UA_HistoryDataBackend> historyBackends_;
    std::unordered_set<std::string> modelHistorized_;  // current model only
    bool historyCapWarned_ = false;
    bool historyRebuildPending_ = false;

    // Worker / EventLoop coordination (see the lock-order comment above).
    std::mutex loopMutex_;
    std::condition_variable loopCv_;
    std::atomic<int> pendingMutations_{0};
    std::atomic<int64_t> lastMutationMs_{0};
    std::atomic<bool> runFlag_{false};
    // Completed worker iterations; lets chunked loads hand the loop over.
    std::mutex iterMutex_;
    std::condition_variable iterCv_;
    std::atomic<uint64_t> loopIterations_{0};

    // --- Simulation dynamics (loopMutex_) ---
    std::vector<std::unique_ptr<SimVar>> simVars_;
    size_t simCursor_ = 0;
    std::vector<ConditionEntry> conditions_;
    std::unordered_set<std::string> conditionKeys_;
    std::unordered_set<std::string> skipped_;     // model children merged into conditions
    std::unordered_map<std::string, std::vector<int32_t>> enumValuesByType_;
    bool inSimTick_ = false;
    UA_UInt64 simCallbackId_ = 0;          // repeated-callback handle
    bool simCallbackRegistered_ = false;
    uint64_t simTick_ = 0;                 // worker thread only
    int64_t simEpochMs_ = 0;
    int64_t lastEventMs_ = 0;
    NodeId eventType_;                     // model NodeIds (loopMutex_)
    NodeId eventSource_;
    bool eventFallbackWarned_ = false;

    // --- PubSub publisher ---
    UA_NodeId pubConnId_{};
    UA_NodeId pubWriterGroupId_{};
    UA_NodeId pubDataSetId_{};

    // --- PubSub subscriber ---
    UA_NodeId subConnId_{};
    UA_NodeId subReaderGroupId_{};
    UA_NodeId subFolderId_{};
    std::vector<UA_NodeId> subTargetVars_;
#endif

    std::atomic<bool> running_{false};
    std::atomic<bool> publisherEnabled_{false};
    std::atomic<bool> subscriberEnabled_{false};
    std::atomic<uint64_t> subscriberReceived_{0};
    std::atomic<ServerStartFailure> lastStartFailure_{ServerStartFailure::None};
    // Atomics so the SwiftUI/bridge thread can toggle while the server-thread
    // callback reads them. Defaults: values change, events off (less noisy).
    std::atomic<bool> simulateValues_{true};
    std::atomic<bool> simulateEvents_{false};
    std::atomic<uint32_t> simIntervalMs_{1000};
    std::atomic<uint64_t> lastTickMicros_{0};
    std::atomic<size_t> pausedCount_{0};
    std::atomic<uint16_t> port_{4840};
    std::atomic<size_t> customNodeCount_{0};
    std::atomic<size_t> pendingNodeCount_{0};
    std::string applicationName_ = "iOPCPlayer Simulation Server";
    uint32_t maxSubscriptionsPerSession_ = 0;
    ServerSecurityOptions security_;
    std::thread worker_;
    mutable std::mutex mutex_;
    std::vector<NodeId> customNodes_;              // model nodes in the live server (server namespaces)
    std::vector<NodeId> auxNodes_;                 // synthesized helper nodes (enum properties)
    std::vector<ServerNodeDescriptor> modelNodes_; // the loaded model (queue + rebuild source)
    std::vector<ServerReference> modelRefs_;
    std::vector<std::string> modelNamespaces_;
    std::vector<ServerLoadFailure> failures_;

    mutable std::mutex logMutex_;
    std::deque<std::string> logRing_;
    std::atomic<uint64_t> logGeneration_{0};

    std::vector<uint64_t> reverseHandles_;         // reverse connects of the running instance

public:
    size_t pausedSimulationCount() const noexcept { return pausedCount_.load(); }

    Result<uint64_t> addReverseConnect(const std::string& url) {
#ifdef USE_OPEN62541
        std::lock_guard<std::mutex> lock(mutex_);
        if (!running_ || !server_) {
            return Result<uint64_t>(StatusCode{UA_STATUSCODE_BADINVALIDSTATE}, "Start the server first");
        }
        UA_String u = UA_String_fromChars(url.c_str());
        UA_String host = UA_STRING_NULL;
        UA_UInt16 targetPort = 0;
        UA_StatusCode rc = UA_parseEndpointUrl(&u, &host, &targetPort, nullptr);
        const std::string hostText(reinterpret_cast<const char*>(host.data), host.length);
        if (rc != UA_STATUSCODE_GOOD || targetPort == 0) {
            UA_String_clear(&u);
            return Result<uint64_t>(StatusCode{UA_STATUSCODE_BADTCPENDPOINTURLINVALID}, "Invalid client URL: " + url);
        }
        // Dialing out reaches other machines too; like listening, that needs
        // the explicit LAN opt-in.
        const bool loopback = hostText == "localhost" || hostText == "127.0.0.1" || hostText == "::1";
        if (!loopback && !security_.allowRemote) {
            UA_String_clear(&u);
            return Result<uint64_t>(StatusCode{UA_STATUSCODE_BADSECURITYMODEINSUFFICIENT},
                "Reverse connect to another machine needs network access to be allowed");
        }
        LoopGuard guard(*this);
        UA_UInt64 handle = 0;
        rc = UA_Server_addReverseConnect(server_, u, nullptr, nullptr, &handle);
        UA_String_clear(&u);
        if (rc != UA_STATUSCODE_GOOD) {
            // A registered entry would keep retrying without an owner.
            if (handle != 0) UA_Server_removeReverseConnect(server_, handle);
            return Result<uint64_t>(StatusCode{rc}, "Reverse connect to " + url + " failed");
        }
        reverseHandles_.push_back(handle);
        UA_LOG_INFO(&logger_, UA_LOGCATEGORY_SERVER, "Reverse connect to %s", url.c_str());
        return Result<uint64_t>(static_cast<uint64_t>(handle));
#else
        (void)url;
        return Result<uint64_t>(StatusCode{StatusCode::BadServiceUnsupported}, "Reverse connect not available");
#endif
    }

    void removeReverseConnect(uint64_t handle) {
#ifdef USE_OPEN62541
        std::lock_guard<std::mutex> lock(mutex_);
        const auto it = std::ranges::find(reverseHandles_, handle);
        if (it == reverseHandles_.end() || !server_) return;
        reverseHandles_.erase(it);
        LoopGuard guard(*this);
        UA_Server_removeReverseConnect(server_, handle);
#else
        (void)handle;
#endif
    }

#ifdef USE_OPEN62541
    // Caller holds mutex_ and a LoopGuard.
    void removeReverseConnectsLocked() {
        if (server_) {
            for (const uint64_t handle : reverseHandles_) UA_Server_removeReverseConnect(server_, handle);
        }
        reverseHandles_.clear();
    }
#endif

    void resumeSimulation() {
#ifdef USE_OPEN62541
        std::lock_guard<std::mutex> lock(mutex_);
        if (!server_) return;
        LoopGuard guard(*this);
        for (auto& sv : simVars_) sv->paused = false;
        pausedCount_ = 0;
#endif
    }
};

// Server (public PIMPL forwarding)

Server::Server() : impl_(std::make_unique<ServerImpl>()) {}
Server::~Server() = default;
Server::Server(Server&&) noexcept = default;
Server& Server::operator=(Server&&) noexcept = default;

void Server::setApplicationName(const std::string& name) { impl_->setApplicationName(name); }
void Server::setSecurityOptions(const ServerSecurityOptions& options) { impl_->setSecurityOptions(options); }
void Server::setMaxSubscriptionsPerSession(uint32_t count) { impl_->setMaxSubscriptionsPerSession(count); }
void Server::setSimulateValues(bool on) noexcept { impl_->setSimulateValues(on); }
void Server::setSimulateEvents(bool on) noexcept { impl_->setSimulateEvents(on); }
void Server::setEventSimulation(const NodeId& eventType, const NodeId& source) {
    impl_->setEventSimulation(eventType, source);
}
bool Server::simulatingValues() const noexcept { return impl_->simulatingValues(); }
bool Server::simulatingEvents() const noexcept { return impl_->simulatingEvents(); }
void Server::setSimulationInterval(uint32_t ms) { impl_->setSimulationInterval(ms); }
uint32_t Server::simulationInterval() const noexcept { return impl_->simulationInterval(); }
uint64_t Server::lastTickMicros() const noexcept { return impl_->lastTickMicros(); }
Result<void> Server::enablePublisher(double intervalMs, const std::string& url, const PubSubIdentifiers& ids) {
    return impl_->enablePublisher(intervalMs, url, ids);
}
void Server::disablePublisher() { impl_->disablePublisher(); }
bool Server::publisherEnabled() const noexcept { return impl_->publisherEnabled(); }
Result<void> Server::enableSubscriber(const std::string& url, const PubSubIdentifiers& ids,
                                      const std::vector<PubSubFieldDefinition>& fields) {
    return impl_->enableSubscriber(url, ids, fields);
}
void Server::disableSubscriber() { impl_->disableSubscriber(); }
bool Server::subscriberEnabled() const noexcept { return impl_->subscriberEnabled(); }
uint64_t Server::subscriberReceivedCount() const noexcept { return impl_->subscriberReceivedCount(); }
Result<void> Server::start(uint16_t port) { return impl_->start(port); }
ServerStartFailure Server::lastStartFailure() const noexcept { return impl_->lastStartFailure(); }
void Server::stop() { impl_->stop(); }
bool Server::isRunning() const noexcept { return impl_->isRunning(); }
uint16_t Server::port() const noexcept { return impl_->port(); }
std::string Server::endpointUrl() const { return impl_->endpointUrl(); }
std::vector<std::string> Server::remoteEndpointUrls() const { return impl_->remoteEndpointUrls(); }
std::vector<ServerEndpointInfo> Server::endpoints() const { return impl_->endpoints(); }
std::vector<std::string> Server::namespaceArray() const { return impl_->namespaceArray(); }
bool Server::isPortInUse(uint16_t port) { return portAcceptsConnections(port); }
void Server::clearCustomNodes() { impl_->clearCustomNodes(); }
Result<void> Server::loadModel(std::vector<ServerNodeDescriptor> nodes, std::vector<ServerReference> references,
                               std::vector<std::string> namespaces, const ServerLoadProgress& progress,
                               const std::atomic<bool>* cancel) {
    return impl_->loadModel(std::move(nodes), std::move(references), std::move(namespaces), progress, cancel);
}
Result<void> Server::addNode(const ServerNodeDescriptor& desc) { return impl_->addNode(desc); }
Result<void> Server::addReference(const NodeId& s, const NodeId& r, const NodeId& t, bool fwd) {
    return impl_->addReference(s, r, t, fwd);
}
size_t Server::customNodeCount() const noexcept { return impl_->customNodeCount(); }
size_t Server::pendingNodeCount() const noexcept { return impl_->pendingNodeCount(); }
std::vector<ServerLoadFailure> Server::loadFailures() const { return impl_->loadFailures(); }
std::vector<std::string> Server::logLines() const { return impl_->logLines(); }
uint64_t Server::logGeneration() const noexcept { return impl_->logGeneration(); }
size_t Server::pausedSimulationCount() const noexcept { return impl_->pausedSimulationCount(); }
void Server::resumeSimulation() { impl_->resumeSimulation(); }
Result<uint64_t> Server::addReverseConnect(const std::string& url) { return impl_->addReverseConnect(url); }
void Server::removeReverseConnect(uint64_t handle) { impl_->removeReverseConnect(handle); }

} // namespace opcua
