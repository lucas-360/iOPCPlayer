//
//  OPCUATypes.hpp
//  OPC_player
//
//  Core OPC UA type definitions and enumerations
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//
//  Built with C++20 features:
//  - std::variant for type-safe unions
//  - std::optional for nullable values
//  - Concepts (where applicable)
//  - Designated initializers
//  - Three-way comparison (spaceship operator)
//  - constexpr where possible
//

#ifndef OPCUATypes_hpp
#define OPCUATypes_hpp

#include <string>
#include <vector>
#include <variant>
#include <optional>
#include <chrono>
#include <functional>
#include <memory>
#include <map>
#include <cstdint>
#include <span>
#include <string_view>
#include <concepts>
#include <compare>
#include <ranges>
#include <limits>

namespace opcua {

// C++20 Concepts

/// Concept for types that can be stored in a Variant
template<typename T>
concept VariantStorable = std::is_arithmetic_v<T> ||
                          std::is_same_v<T, std::string> ||
                          std::is_same_v<T, std::vector<uint8_t>>;

/// Concept for types that have a toString method
template<typename T>
concept Stringable = requires(T t) {
    { t.toString() } -> std::convertible_to<std::string>;
};

// Forward declarations
class Client;
class Subscription;

// Node ID Types

enum class NodeIdType : uint8_t {
    Numeric = 0,
    String = 1,
    Guid = 2,
    ByteString = 3
};

struct Guid {
    uint32_t data1{0};
    uint16_t data2{0};
    uint16_t data3{0};
    uint8_t data4[8]{0};

    // C++20 defaulted default constructor
    constexpr Guid() noexcept = default;

    // Designated initializer-friendly constructor
    constexpr Guid(uint32_t d1, uint16_t d2, uint16_t d3,
                   const uint8_t (&d4)[8]) noexcept
        : data1(d1), data2(d2), data3(d3) {
        for (int i = 0; i < 8; ++i) data4[i] = d4[i];
    }

    [[nodiscard]] std::string toString() const;
    [[nodiscard]] static Guid fromString(const std::string& str);

    // C++20 spaceship operator for automatic comparison generation
    [[nodiscard]] constexpr auto operator<=>(const Guid& other) const noexcept {
        if (auto cmp = data1 <=> other.data1; cmp != 0) return cmp;
        if (auto cmp = data2 <=> other.data2; cmp != 0) return cmp;
        if (auto cmp = data3 <=> other.data3; cmp != 0) return cmp;
        for (int i = 0; i < 8; ++i) {
            if (auto cmp = data4[i] <=> other.data4[i]; cmp != 0) return cmp;
        }
        return std::strong_ordering::equal;
    }

    [[nodiscard]] constexpr bool operator==(const Guid& other) const noexcept = default;
};

struct NodeId {
    uint16_t namespaceIndex{0};
    NodeIdType type{NodeIdType::Numeric};
    std::variant<uint32_t, std::string, Guid, std::vector<uint8_t>> identifier{uint32_t(0)};

    // C++20 aggregate-style constructors
    constexpr NodeId() noexcept = default;

    constexpr NodeId(uint16_t ns, uint32_t numeric) noexcept
        : namespaceIndex(ns), type(NodeIdType::Numeric), identifier(numeric) {}

    NodeId(uint16_t ns, const std::string& str)
        : namespaceIndex(ns), type(NodeIdType::String), identifier(str) {}

    NodeId(uint16_t ns, std::string&& str) noexcept
        : namespaceIndex(ns), type(NodeIdType::String), identifier(std::move(str)) {}

    NodeId(uint16_t ns, const Guid& guid) noexcept
        : namespaceIndex(ns), type(NodeIdType::Guid), identifier(guid) {}

    NodeId(uint16_t ns, std::vector<uint8_t> bytes)
        : namespaceIndex(ns), type(NodeIdType::ByteString), identifier(std::move(bytes)) {}

    // C++20 comparison operators
    [[nodiscard]] bool operator==(const NodeId& other) const;
    [[nodiscard]] std::strong_ordering operator<=>(const NodeId& other) const;

    // String conversions
    [[nodiscard]] std::string toString() const;
    [[nodiscard]] static NodeId fromString(std::string_view str);
    [[nodiscard]] bool isNull() const noexcept;

    // C++20 concepts-based type checking
    template<typename T>
    [[nodiscard]] bool holdsType() const noexcept {
        return std::holds_alternative<T>(identifier);
    }

    template<typename T>
    [[nodiscard]] const T* tryGet() const noexcept {
        return std::get_if<T>(&identifier);
    }
};

struct ExpandedNodeId {
    NodeId nodeId;
    std::string namespaceUri;
    uint32_t serverIndex = 0;

    std::string toString() const;
};

struct QualifiedName {
    uint16_t namespaceIndex = 0;
    std::string name;

    std::string toString() const;
};

struct LocalizedText {
    std::string locale;
    std::string text;
};

// Node Classes

enum class NodeClass : uint32_t {
    Unspecified = 0,
    Object = 1,
    Variable = 2,
    Method = 4,
    ObjectType = 8,
    VariableType = 16,
    ReferenceType = 32,
    DataType = 64,
    View = 128
};

inline NodeClass operator|(NodeClass a, NodeClass b) {
    return static_cast<NodeClass>(static_cast<uint32_t>(a) | static_cast<uint32_t>(b));
}

inline NodeClass operator&(NodeClass a, NodeClass b) {
    return static_cast<NodeClass>(static_cast<uint32_t>(a) & static_cast<uint32_t>(b));
}

// Reference Types

enum class ReferenceTypeId : uint32_t {
    References = 31,
    NonHierarchicalReferences = 32,
    HierarchicalReferences = 33,
    HasChild = 34,
    Organizes = 35,
    HasEventSource = 36,
    HasModellingRule = 37,
    HasEncoding = 38,
    HasDescription = 39,
    HasTypeDefinition = 40,
    GeneratesEvent = 41,
    Aggregates = 44,
    HasSubtype = 45,
    HasProperty = 46,
    HasComponent = 47,
    HasNotifier = 48,
    HasOrderedComponent = 49,
    FromState = 51,
    ToState = 52,
    HasCause = 53,
    HasEffect = 54,
    HasHistoricalConfiguration = 56,
    HasInterface = 17603,
    HasAddIn = 17604
};

// Attribute IDs

enum class AttributeId : uint32_t {
    NodeId = 1,
    NodeClass = 2,
    BrowseName = 3,
    DisplayName = 4,
    Description = 5,
    WriteMask = 6,
    UserWriteMask = 7,
    IsAbstract = 8,
    Symmetric = 9,
    InverseName = 10,
    ContainsNoLoops = 11,
    EventNotifier = 12,
    Value = 13,
    DataType = 14,
    ValueRank = 15,
    ArrayDimensions = 16,
    AccessLevel = 17,
    UserAccessLevel = 18,
    MinimumSamplingInterval = 19,
    Historizing = 20,
    Executable = 21,
    UserExecutable = 22,
    DataTypeDefinition = 23,
    RolePermissions = 24,
    UserRolePermissions = 25,
    AccessRestrictions = 26,
    AccessLevelEx = 27
};

// Data Types

enum class BuiltinTypeId : uint8_t {
    Boolean = 1,
    SByte = 2,
    Byte = 3,
    Int16 = 4,
    UInt16 = 5,
    Int32 = 6,
    UInt32 = 7,
    Int64 = 8,
    UInt64 = 9,
    Float = 10,
    Double = 11,
    String = 12,
    DateTime = 13,
    Guid = 14,
    ByteString = 15,
    XmlElement = 16,
    NodeId = 17,
    ExpandedNodeId = 18,
    StatusCode = 19,
    QualifiedName = 20,
    LocalizedText = 21,
    ExtensionObject = 22,
    DataValue = 23,
    Variant = 24,
    DiagnosticInfo = 25
};

// Access Levels

enum class AccessLevel : uint8_t {
    None = 0,
    CurrentRead = 1,
    CurrentWrite = 2,
    HistoryRead = 4,
    HistoryWrite = 8,
    SemanticChange = 16,
    StatusWrite = 32,
    TimestampWrite = 64
};

inline AccessLevel operator|(AccessLevel a, AccessLevel b) {
    return static_cast<AccessLevel>(static_cast<uint8_t>(a) | static_cast<uint8_t>(b));
}

// Status Codes

struct StatusCode {
    uint32_t code{0};

    // C++20 defaulted constructors
    constexpr StatusCode() noexcept = default;
    constexpr explicit StatusCode(uint32_t c) noexcept : code(c) {}

    // Status queries - all constexpr and nodiscard
    [[nodiscard]] constexpr bool isGood() const noexcept { return (code & 0xC0000000) == 0; }
    [[nodiscard]] constexpr bool isUncertain() const noexcept { return (code & 0x40000000) != 0; }
    [[nodiscard]] constexpr bool isBad() const noexcept { return (code & 0x80000000) != 0; }

    // Explicit bool conversion for use in if statements
    [[nodiscard]] constexpr explicit operator bool() const noexcept { return isGood(); }

    [[nodiscard]] std::string toString() const;

    // C++20 spaceship operator
    [[nodiscard]] constexpr auto operator<=>(const StatusCode&) const noexcept = default;

    // C++20 constexpr static constants
    static constexpr uint32_t Good = 0x00000000;
    static constexpr uint32_t BadUnexpectedError = 0x80010000;
    static constexpr uint32_t BadInternalError = 0x80020000;
    static constexpr uint32_t BadOutOfMemory = 0x80030000;
    static constexpr uint32_t BadResourceUnavailable = 0x80040000;
    static constexpr uint32_t BadCommunicationError = 0x80050000;
    static constexpr uint32_t BadEncodingError = 0x80060000;
    static constexpr uint32_t BadDecodingError = 0x80070000;
    static constexpr uint32_t BadEncodingLimitsExceeded = 0x80080000;
    static constexpr uint32_t BadTimeout = 0x800A0000;
    static constexpr uint32_t BadServiceUnsupported = 0x800B0000;
    static constexpr uint32_t BadShutdown = 0x800C0000;
    static constexpr uint32_t BadServerNotConnected = 0x800D0000;
    static constexpr uint32_t BadServerHalted = 0x800E0000;
    static constexpr uint32_t BadNothingToDo = 0x800F0000;
    static constexpr uint32_t BadTooManyOperations = 0x80100000;
    static constexpr uint32_t BadNodeIdInvalid = 0x80330000;
    static constexpr uint32_t BadNodeIdUnknown = 0x80340000;
    static constexpr uint32_t BadAttributeIdInvalid = 0x80350000;
    // Values per StatusCode.csv; OPCUATypes.cpp static_asserts them against
    // open62541 so a wrong constant can never name a different error again.
    static constexpr uint32_t BadIndexRangeInvalid = 0x80360000;
    static constexpr uint32_t BadIndexRangeNoData = 0x80370000;
    static constexpr uint32_t BadDataEncodingInvalid = 0x80380000;
    static constexpr uint32_t BadDataEncodingUnsupported = 0x80390000;
    static constexpr uint32_t BadNotReadable = 0x803A0000;
    static constexpr uint32_t BadNotWritable = 0x803B0000;
    static constexpr uint32_t BadOutOfRange = 0x803C0000;
    static constexpr uint32_t BadNotSupported = 0x803D0000;
    static constexpr uint32_t BadNotFound = 0x803E0000;
    static constexpr uint32_t BadTypeMismatch = 0x80740000;
    static constexpr uint32_t BadSessionIdInvalid = 0x80250000;
    static constexpr uint32_t BadSessionClosed = 0x80260000;
    static constexpr uint32_t BadSessionNotActivated = 0x80270000;
    static constexpr uint32_t BadSubscriptionIdInvalid = 0x80280000;
    static constexpr uint32_t BadMonitoredItemIdInvalid = 0x80420000;
    // Correct OPC UA spec values (verified against open62541.h):
    // 0x80700000 = BadMaxAgeInvalid (do not confuse).
    static constexpr uint32_t BadHistoryOperationInvalid = 0x80710000;
    static constexpr uint32_t BadHistoryOperationUnsupported = 0x80720000;
    static constexpr uint32_t BadFilterNotAllowed = 0x80450000;
    static constexpr uint32_t BadContinuationPointInvalid = 0x804A0000;
    static constexpr uint32_t BadInvalidArgument = 0x80AB0000;
    static constexpr uint32_t BadSecurityChecksFailed = 0x80130000;
    static constexpr uint32_t BadCertificateInvalid = 0x80120000;
    static constexpr uint32_t BadCertificateUntrusted = 0x801A0000;
};

// Variant (Universal Value Container)

using DateTime = std::chrono::system_clock::time_point;

/// OPC UA DateTime: 100 ns ticks since 1601-01-01 UTC.
using UaTicks = std::chrono::duration<int64_t, std::ratio<1, 10'000'000>>;
/// 1970-01-01 in OPC UA ticks (UA_DATETIME_UNIX_EPOCH).
inline constexpr int64_t kUaDateTimeUnixEpoch = 116'444'736'000'000'000LL;

/// Lossless (down to the system_clock resolution) OPC UA ticks → DateTime.
/// `floor` keeps instants before 1970 ordered; negative ticks are invalid on
/// the wire and clamp to MinDateTime (1601) instead of overflowing.
[[nodiscard]] inline DateTime dateTimeFromUaTicks(int64_t ticks) noexcept {
    if (ticks < 0) ticks = 0;
    return DateTime{std::chrono::floor<DateTime::duration>(UaTicks{ticks - kUaDateTimeUnixEpoch})};
}

/// DateTime → OPC UA ticks, saturating instead of overflowing for instants
/// beyond the 64-bit tick range.
[[nodiscard]] inline int64_t uaTicksFromDateTime(DateTime t) noexcept {
    using Sys = DateTime::duration;
    constexpr int64_t perSys = UaTicks::period::den / Sys::period::den * Sys::period::num
                               / UaTicks::period::num;
    static_assert(perSys >= 1, "system_clock finer than 100 ns is not supported");
    const int64_t sys = t.time_since_epoch().count();
    constexpr int64_t maxSys = (std::numeric_limits<int64_t>::max() - kUaDateTimeUnixEpoch) / perSys;
    constexpr int64_t minSys = -kUaDateTimeUnixEpoch / perSys;
    if (sys >= maxSys) return std::numeric_limits<int64_t>::max();
    if (sys <= minSys) return 0;
    return kUaDateTimeUnixEpoch + sys * perSys;
}

/// Structured value as sent on the wire. `typeId` is the encoding NodeId
/// (usually "Default Binary"); the Swift layer decodes `body`.
struct ExtensionObject {
    NodeId typeId;
    std::vector<uint8_t> body;
    bool isXml = false;
    bool operator==(const ExtensionObject& other) const {
        return typeId == other.typeId && body == other.body && isXml == other.isXml;
    }
};

class Variant {
public:
    // ByteString type for OPC UA binary data
    struct ByteString {
        std::vector<uint8_t> data;
        ByteString() = default;
        explicit ByteString(std::vector<uint8_t> d) : data(std::move(d)) {}
        bool operator==(const ByteString& other) const { return data == other.data; }
        bool operator<(const ByteString& other) const { return data < other.data; }
    };

    using ValueType = std::variant<
        std::monostate,
        bool,
        int8_t,
        uint8_t,
        int16_t,
        uint16_t,
        int32_t,
        uint32_t,
        int64_t,
        uint64_t,
        float,
        double,
        std::string,
        DateTime,
        Guid,
        ByteString,
        NodeId,
        ExpandedNodeId,
        StatusCode,
        QualifiedName,
        LocalizedText,
        ExtensionObject,
        std::vector<bool>,
        std::vector<int8_t>,
        std::vector<uint8_t>,
        std::vector<int16_t>,
        std::vector<uint16_t>,
        std::vector<int32_t>,
        std::vector<uint32_t>,
        std::vector<int64_t>,
        std::vector<uint64_t>,
        std::vector<float>,
        std::vector<double>,
        std::vector<std::string>,
        std::vector<DateTime>,
        std::vector<NodeId>,
        std::vector<Variant>
    >;

    Variant() = default;

    // Explicit constructors for supported types
    explicit Variant(bool value) : value_(value) {}
    explicit Variant(int8_t value) : value_(value) {}
    explicit Variant(uint8_t value) : value_(value) {}
    explicit Variant(int16_t value) : value_(value) {}
    explicit Variant(uint16_t value) : value_(value) {}
    explicit Variant(int32_t value) : value_(value) {}
    explicit Variant(uint32_t value) : value_(value) {}
    explicit Variant(int64_t value) : value_(value) {}
    explicit Variant(uint64_t value) : value_(value) {}
    explicit Variant(float value) : value_(value) {}
    explicit Variant(double value) : value_(value) {}
    explicit Variant(const std::string& value) : value_(value) {}
    explicit Variant(std::string&& value) : value_(std::move(value)) {}
    explicit Variant(const char* value) : value_(std::string(value)) {}
    explicit Variant(DateTime value) : value_(value) {}
    explicit Variant(const Guid& value) : value_(value) {}
    explicit Variant(const ByteString& value) : value_(value) {}
    explicit Variant(const NodeId& value) : value_(value) {}
    explicit Variant(const ExpandedNodeId& value) : value_(value) {}
    explicit Variant(const StatusCode& value) : value_(value) {}
    explicit Variant(const QualifiedName& value) : value_(value) {}
    explicit Variant(const LocalizedText& value) : value_(value) {}
    explicit Variant(const ExtensionObject& value) : value_(value) {}

    // Generic constructor for 1-D array alternatives (std::vector<T> that is one
    // of the ValueType alternatives). Enables Variant(std::vector<int32_t>{…}) etc.
    template<typename T>
    explicit Variant(std::vector<T> value) : value_(std::move(value)) {}

    void setValue(ValueType value) { value_ = std::move(value); }

    /// Matrix shape (UA ArrayDimensions, row-major, last index fastest).
    /// Empty for scalars and 1-D arrays; only kept when the product of the
    /// dimensions equals the array length.
    [[nodiscard]] const std::vector<uint32_t>& arrayDimensions() const noexcept { return arrayDimensions_; }
    void setArrayDimensions(std::vector<uint32_t> dimensions) { arrayDimensions_ = std::move(dimensions); }

    /// Wire element type of a std::vector<Variant> array. DateTime[], Guid[],
    /// LocalizedText[] … read from a server keep their type here so writing
    /// them back sends the same typed array instead of Variant[]. Unset:
    /// ExtensionObject[] when every element is one, else Variant[].
    [[nodiscard]] std::optional<BuiltinTypeId> arrayElementType() const noexcept { return arrayElementType_; }
    void setArrayElementType(std::optional<BuiltinTypeId> type) noexcept { arrayElementType_ = type; }

    bool isEmpty() const { return std::holds_alternative<std::monostate>(value_); }

    template<typename T>
    bool is() const { return std::holds_alternative<T>(value_); }

    template<typename T>
    T& get() { return std::get<T>(value_); }

    template<typename T>
    const T& get() const { return std::get<T>(value_); }

    template<typename T>
    std::optional<T> tryGet() const {
        if (auto* ptr = std::get_if<T>(&value_)) {
            return *ptr;
        }
        return std::nullopt;
    }

    BuiltinTypeId getTypeId() const;
    bool isArray() const;
    size_t arrayLength() const;
    std::string toString() const;
    std::string typeToString() const;

    const ValueType& rawValue() const { return value_; }
    ValueType& rawValue() { return value_; }

private:
    ValueType value_;
    std::vector<uint32_t> arrayDimensions_;
    std::optional<BuiltinTypeId> arrayElementType_;
};

// Data Value

struct DataValue {
    Variant value;
    StatusCode status;
    DateTime sourceTimestamp;
    DateTime serverTimestamp;
    uint16_t sourcePicoseconds = 0;
    uint16_t serverPicoseconds = 0;

    bool hasValue() const { return !value.isEmpty(); }
    bool hasStatus() const { return status.code != 0; }
    bool hasSourceTimestamp() const { return sourceTimestamp != DateTime{}; }
    bool hasServerTimestamp() const { return serverTimestamp != DateTime{}; }
};

// Browse Structures

enum class BrowseDirection : uint32_t {
    Forward = 0,
    Inverse = 1,
    Both = 2,
    Invalid = 3
};

struct BrowseDescription {
    NodeId nodeId;
    BrowseDirection browseDirection = BrowseDirection::Forward;
    NodeId referenceTypeId = NodeId(0, static_cast<uint32_t>(ReferenceTypeId::HierarchicalReferences));
    bool includeSubtypes = true;
    NodeClass nodeClassMask = NodeClass::Unspecified;
    uint32_t resultMask = 0x3F; // All fields
    /// Page size the server should use (Browse/BrowseNext); 0 = server decides.
    uint32_t requestedMaxReferencesPerNode = 0;
};

struct ReferenceDescription {
    NodeId referenceTypeId;
    bool isForward = true;
    ExpandedNodeId nodeId;
    QualifiedName browseName;
    LocalizedText displayName;
    NodeClass nodeClass = NodeClass::Unspecified;
    ExpandedNodeId typeDefinition;
};

struct BrowseResult {
    /// Per-operation status (Good/Uncertain). A Bad operation status makes the
    /// whole call fail instead of returning an empty, "good" result.
    StatusCode status;
    std::vector<uint8_t> continuationPoint;
    std::vector<ReferenceDescription> references;
    /// Set by the draining browse helpers when they stopped at their reference
    /// limit; the continuation point was released on the server.
    bool truncated = false;
};

/// Result of one BrowsePath of TranslateBrowsePathsToNodeIds: the operation
/// status (BadNoMatch …) and the local targets that were fully resolved.
struct BrowsePathResult {
    StatusCode status;
    std::vector<NodeId> targets;
};

// Node Information

struct NodeInfo {
    NodeId nodeId;
    NodeClass nodeClass = NodeClass::Unspecified;
    QualifiedName browseName;
    LocalizedText displayName;
    // nullopt = the server returned the attribute with a Bad status (or the
    // node class does not have it), so the UI can show "—" instead of 0.
    std::optional<LocalizedText> description;
    std::optional<uint32_t> writeMask;
    std::optional<uint32_t> userWriteMask;

    // Variable-specific
    std::optional<DataValue> value;
    std::optional<NodeId> dataType;
    std::optional<int32_t> valueRank;
    std::optional<std::vector<uint32_t>> arrayDimensions;
    std::optional<uint8_t> accessLevel;
    std::optional<uint8_t> userAccessLevel;
    std::optional<double> minimumSamplingInterval;
    std::optional<bool> historizing;

    // Method-specific
    std::optional<bool> executable;
    std::optional<bool> userExecutable;

    // ObjectType/VariableType-specific
    std::optional<bool> isAbstract;

    // ReferenceType-specific
    std::optional<bool> symmetric;
    std::optional<LocalizedText> inverseName;

    // Object/View-specific
    std::optional<uint8_t> eventNotifier;

    // View-specific
    std::optional<bool> containsNoLoops;
};

// Method Arguments

struct Argument {
    std::string name;
    NodeId dataType;
    int32_t valueRank = -1;
    std::vector<uint32_t> arrayDimensions;
    LocalizedText description;
};

struct MethodInfo {
    NodeId methodId;
    NodeId objectId;
    std::string displayName;
    std::vector<Argument> inputArguments;
    std::vector<Argument> outputArguments;
    bool executable = false;
    bool userExecutable = false;
};

struct CallMethodRequest {
    NodeId objectId;
    NodeId methodId;
    std::vector<Variant> inputArguments;
};

struct CallMethodResult {
    StatusCode status;
    std::vector<StatusCode> inputArgumentResults;
    std::vector<Variant> outputArguments;
};

// Subscription Types

struct SubscriptionParameters {
    double publishingInterval = 500.0; // ms
    uint32_t lifetimeCount = 10000;
    uint32_t maxKeepAliveCount = 10;
    uint32_t maxNotificationsPerPublish = 0; // 0 = no limit
    bool publishingEnabled = true;
    uint8_t priority = 0;
};

/// A subscription as the client tracks it: the parameters that were asked for
/// (re-used when the subscription has to be re-created, so the interval does
/// not drift) and the values the server actually granted.
struct SubscriptionInfo {
    uint32_t subscriptionId = 0;
    SubscriptionParameters requested;
    double revisedPublishingInterval = 0;
    uint32_t revisedLifetimeCount = 0;
    uint32_t revisedMaxKeepAliveCount = 0;
};

/// DataChangeTrigger (UA Part 4 §7.17.2). Controls which value changes the
/// server reports as a notification.
enum class DataChangeTrigger : uint32_t {
    Status = 0,
    StatusValue = 1,
    StatusValueTimestamp = 2
};

enum class DeadbandType : uint32_t {
    None = 0,
    Absolute = 1,
    Percent = 2
};

struct DataChangeFilter {
    DataChangeTrigger trigger = DataChangeTrigger::StatusValue;
    DeadbandType deadbandType = DeadbandType::None;
    double deadbandValue = 0.0;
};

struct MonitoringParameters {
    uint32_t clientHandle = 0;
    double samplingInterval = 250.0; // ms
    uint32_t queueSize = 1;
    bool discardOldest = true;
    std::optional<DataChangeFilter> dataChangeFilter; // empty = no filter
};

enum class MonitoringMode : uint32_t {
    Disabled = 0,
    Sampling = 1,
    Reporting = 2
};

enum class TimestampsToReturn : uint32_t {
    Source = 0,
    Server = 1,
    Both = 2,
    Neither = 3,
    Invalid = 4
};

struct MonitoredItemCreateRequest {
    NodeId nodeId;
    AttributeId attributeId = AttributeId::Value;
    MonitoringMode monitoringMode = MonitoringMode::Reporting;
    MonitoringParameters parameters;
};

/// One rejected part of a monitored item filter (EventFilterResult): the
/// select clause (by its field key) or where-clause element and the status.
struct FilterIssue {
    std::string operand;   // e.g. "Severity", "7:Foo", "Where #1"
    StatusCode status;
};

struct MonitoredItemCreateResult {
    StatusCode status;
    uint32_t monitoredItemId = 0;
    double revisedSamplingInterval = 0;
    uint32_t revisedQueueSize = 0;
    /// Only Bad clause results are listed; empty when the filter was accepted.
    std::vector<FilterIssue> filterIssues;
};

struct DataChangeNotification {
    uint32_t clientHandle;
    NodeId nodeId;
    DataValue value;
    DateTime timestamp;
};

struct EventFieldValue {
    std::string fieldName;
    Variant value;
};

struct EventNotification {
    uint32_t clientHandle;
    NodeId sourceNode;
    std::string eventType;
    std::string message;
    uint16_t severity = 0;
    DateTime timestamp;
    std::vector<EventFieldValue> eventFields;
    // A&C: identify the condition so the client can Acknowledge/Confirm it.
    NodeId conditionId;               // NodeId of the condition instance (if any)
    std::vector<uint8_t> eventId;     // EventId (ByteString) of this event
};

// Event Filter

struct SimpleAttributeOperand {
    NodeId typeDefinitionId;
    std::vector<QualifiedName> browsePath;
    AttributeId attributeId = AttributeId::Value;
    std::string indexRange;
};

/// Subset of `FilterOperator` (UA Part 4 §7.7). Only `OfType` is fully
/// modelled today — enough to filter events by EventType which is what most
/// SCADA workflows need. Operands for the operator live in the same struct
/// to keep the cross-language Bridge mapping flat.
enum class ContentFilterOperator : uint32_t {
    Equals = 0,
    IsNull = 1,
    GreaterThan = 2,
    LessThan = 3,
    GreaterThanOrEqual = 4,
    LessThanOrEqual = 5,
    Like = 6,
    Not = 7,
    Between = 8,
    InList = 9,
    And = 10,
    Or = 11,
    Cast = 12,
    InView = 13,
    OfType = 14,
    RelatedTo = 15,
    BitwiseAnd = 16,
    BitwiseOr = 17
};

struct ContentFilterElement {
    ContentFilterOperator op = ContentFilterOperator::OfType;
    /// For `OfType`: the EventType NodeId to filter against.
    NodeId operandNodeId;
    /// For comparison operators (Equals, GreaterThan(OrEqual), LessThan(OrEqual),
    /// Like …): `fieldName` selects the event field (SimpleAttributeOperand on
    /// BaseEventType, e.g. "Severity") and `literalValue` is the value to
    /// compare against (LiteralOperand). Empty `fieldName` => OfType-style.
    std::string fieldName;
    Variant literalValue;
};

struct EventFilter {
    std::vector<SimpleAttributeOperand> selectClauses;
    /// ContentFilter — when populated, the server only forwards events whose
    /// EventType matches `whereClause.front().operandNodeId` (OfType).
    std::vector<ContentFilterElement> whereClause;
};

/// Select clause for an event field key such as "Severity", "ActiveState/Id"
/// or "7:MyField". Keys with a namespace prefix resolve against
/// `customEventType` (BaseEventType when null); "ConditionId" selects the
/// condition's NodeId.
SimpleAttributeOperand eventFieldOperand(const std::string& key,
                                         const NodeId& customEventType = NodeId());
/// "ns:Name" or "Name"; an invalid namespace prefix stays part of the name.
QualifiedName parseQualifiedName(const std::string& text);
/// Inverse of `eventFieldOperand`: the key under which a field is reported.
std::string eventFieldKey(const SimpleAttributeOperand& operand);
/// Fields selected when the caller passes none (incl. condition states).
const std::vector<std::string>& defaultEventFieldKeys();

// Security Types

enum class MessageSecurityMode : uint32_t {
    Invalid = 0,
    None = 1,
    Sign = 2,
    SignAndEncrypt = 3
};

enum class UserTokenType : uint32_t {
    Anonymous = 0,
    UserName = 1,
    Certificate = 2,
    IssuedToken = 3
};

struct UserTokenPolicy {
    std::string policyId;
    UserTokenType tokenType = UserTokenType::Anonymous;
    std::string issuedTokenType;
    std::string issuerEndpointUrl;
    std::string securityPolicyUri;
};

struct EndpointDescription {
    std::string endpointUrl;
    std::string serverDescription;
    std::vector<uint8_t> serverCertificate;
    MessageSecurityMode securityMode = MessageSecurityMode::None;
    std::string securityPolicyUri;
    std::vector<UserTokenPolicy> userIdentityTokens;
    std::string transportProfileUri;
    uint8_t securityLevel = 0;
    /// ApplicationUri of the server offering the endpoint (its certificate
    /// must carry the same URI).
    std::string serverApplicationUri;
};

// Server Information

struct ApplicationDescription {
    std::string applicationUri;
    std::string productUri;
    LocalizedText applicationName;
    uint32_t applicationType = 0; // 0 = Server
    std::string gatewayServerUri;
    std::string discoveryProfileUri;
    std::vector<std::string> discoveryUrls;
};

/// One record of FindServersOnNetwork (a server registered with an LDS-ME).
struct ServerOnNetwork {
    uint32_t recordId = 0;
    std::string serverName;
    std::string discoveryUrl;
    std::vector<std::string> serverCapabilities;
};

/// Server_ServerStatus_BuildInfo (empty strings when the server omits them).
struct BuildInfo {
    std::string productUri;
    std::string manufacturerName;
    std::string productName;
    std::string softwareVersion;
    std::string buildNumber;
    DateTime buildDate;          // DateTime{} when not reported
};

struct ServerInfo {
    ApplicationDescription application;
    std::vector<EndpointDescription> endpoints;
    std::string serverUri;
    std::vector<std::string> namespaceArray;
    std::vector<std::string> serverArray;
    BuildInfo buildInfo;
    /// Security of the live SecureChannel (independent of the endpoint the UI
    /// selected before connecting).
    std::string activeSecurityPolicyUri;
    MessageSecurityMode activeSecurityMode = MessageSecurityMode::Invalid;
};

// History Types

struct HistoryReadValueId {
    NodeId nodeId;
    std::string indexRange;
    QualifiedName dataEncoding;
    std::vector<uint8_t> continuationPoint;
};

struct ReadRawModifiedDetails {
    bool isReadModified = false;
    DateTime startTime;
    DateTime endTime;
    uint32_t numValuesPerNode = 0;
    bool returnBounds = false;
};

struct HistoryReadResult {
    StatusCode status;
    std::vector<uint8_t> continuationPoint;
    std::vector<DataValue> dataValues;
    /// The read stopped at the value limit (or was cancelled) while the server
    /// still had data. Continue from the last SourceTimestamp to load more.
    bool moreDataAvailable = false;
};

// Write Types

struct WriteValue {
    NodeId nodeId;
    AttributeId attributeId = AttributeId::Value;
    std::string indexRange;
    DataValue value;
};

// Connection Configuration

/// The client always announces kClientApplicationUri/-Name (the URI has to
/// match the instance certificate), so there are no identity fields here.
struct ClientConfig {
    // Timeouts
    uint32_t connectTimeout = 5000; // ms
    uint32_t requestTimeout = 10000; // ms
    uint32_t secureChannelLifetime = 600000; // ms
    uint32_t sessionTimeout = 1200000; // ms

    // Security
    MessageSecurityMode securityMode = MessageSecurityMode::None;
    std::string securityPolicy;
    std::string certificatePath;
    std::string privateKeyPath;
    std::vector<std::string> trustListPaths;

    // Authentication
    UserTokenType authType = UserTokenType::Anonymous;
    std::string username;
    std::string password;
    /// X.509 user token (authType Certificate). Empty = present the instance
    /// certificate (certificatePath/privateKeyPath) as the user token.
    std::string userCertificatePath;
    std::string userPrivateKeyPath;
};

// Callback Types

using ConnectionStateCallback = std::function<void(bool connected, const std::string& message)>;
using DataChangeCallback = std::function<void(uint32_t subscriptionId, const std::vector<DataChangeNotification>& notifications)>;
using EventCallback = std::function<void(uint32_t subscriptionId, const std::vector<EventNotification>& events)>;
using ErrorCallback = std::function<void(const StatusCode& status, const std::string& message)>;

/// Typed session lifecycle, delivered from the worker thread outside all locks.
enum class SessionEventKind : uint32_t {
    Connected = 0,        // connect()/connectReverse() succeeded
    Lost = 1,             // channel or session dropped unexpectedly; reconnect follows
    Resumed = 2,          // reconnected into the SAME session: subscriptions kept, no restore
    NewSession = 3,       // reconnected with a NEW session: droppedSubscriptionIds are gone
    ReconnectFailed = 4,  // one attempt failed; willRetry/nextRetryMs tell what follows
    ReconnectStopped = 5, // permanent error (credentials, certificate …); retryReconnect() resumes
    Disconnected = 6      // explicit disconnect()
};

struct SessionEvent {
    SessionEventKind kind = SessionEventKind::Connected;
    StatusCode status;
    uint32_t attempt = 0;          // reconnect attempt number (1-based)
    uint32_t nextRetryMs = 0;      // backoff before the next attempt
    bool willRetry = false;
    std::vector<uint32_t> droppedSubscriptionIds;   // NewSession only
    std::string message;
};
using SessionEventCallback = std::function<void(const SessionEvent& event)>;

/// A subscription the server dropped (lifetime expired, BadSubscriptionIdInvalid,
/// StatusChangeNotification) or a status change on a live one.
struct SubscriptionStatusEvent {
    uint32_t subscriptionId = 0;
    StatusCode status;
    bool lost = false;      // true: the subscription no longer exists anywhere
    std::string reason;
};
using SubscriptionStatusCallback = std::function<void(const SubscriptionStatusEvent& event)>;

/// Communication log (open62541 log output). Levels/categories mirror
/// UA_LogLevel / UA_LogCategory.
enum class LogLevel : uint32_t { Trace = 100, Debug = 200, Info = 300, Warning = 400, Error = 500, Fatal = 600 };
enum class LogCategory : uint32_t {
    Network = 0, SecureChannel, Session, Server, Client, Userland,
    SecurityPolicy, EventLoop, PubSub, Discovery
};
struct LogEntry {
    uint64_t sequence = 0;     // strictly increasing per log
    DateTime timestamp;
    LogLevel level = LogLevel::Info;
    LogCategory category = LogCategory::Client;
    std::string message;
};

/// Connect errors that will not go away by retrying (credentials, trust,
/// security configuration). Auto-reconnect stops on them.
[[nodiscard]] bool isPermanentConnectError(StatusCode status) noexcept;

// Result Types

/// C++20 Result type with expected-like semantics
template<typename T>
class Result {
public:
    // Constructors for success values
    Result(const T& value) : value_(value), status_{StatusCode::Good} {}
    Result(T&& value) noexcept(std::is_nothrow_move_constructible_v<T>)
        : value_(std::move(value)), status_{StatusCode::Good} {}

    // Constructors for errors. A value-less Result must never report Good:
    // value() would throw bad_optional_access on a caller that trusted isGood().
    explicit Result(StatusCode status) : status_(normalizedError(status)) {}
    Result(StatusCode status, std::string message)
        : status_(normalizedError(status)), errorMessage_(std::move(message)) {}

    // C++20 concepts: enable implicit conversion from compatible types
    template<typename U>
        requires std::convertible_to<U, T>
    Result(const Result<U>& other)
        : status_(other.status()), errorMessage_(other.errorMessage()) {
        if (other.isGood()) {
            value_ = other.value();
        }
    }

    // Status queries
    [[nodiscard]] constexpr bool isGood() const noexcept { return status_.isGood(); }
    [[nodiscard]] constexpr bool isBad() const noexcept { return status_.isBad(); }
    [[nodiscard]] constexpr bool hasValue() const noexcept { return value_.has_value(); }

    // Value access with C++20 attributes
    [[nodiscard]] const T& value() const& { return value_.value(); }
    [[nodiscard]] T& value() & { return value_.value(); }
    [[nodiscard]] T&& value() && { return std::move(value_).value(); }
    [[nodiscard]] const T&& value() const&& { return std::move(value_).value(); }

    // Safe value access
    [[nodiscard]] T valueOr(T&& defaultValue) const& {
        return value_.value_or(std::forward<T>(defaultValue));
    }

    [[nodiscard]] const StatusCode& status() const noexcept { return status_; }
    [[nodiscard]] const std::string& errorMessage() const noexcept { return errorMessage_; }

    // Explicit bool conversion
    [[nodiscard]] explicit constexpr operator bool() const noexcept { return isGood(); }

    // Monadic operations (modern C++ style)
    template<typename F>
    auto andThen(F&& func) const -> Result<std::invoke_result_t<F, const T&>> {
        using RetType = std::invoke_result_t<F, const T&>;
        if (isGood()) {
            return Result<RetType>(std::invoke(std::forward<F>(func), value_.value()));
        }
        return Result<RetType>(status_, errorMessage_);
    }

    template<typename F>
    auto transform(F&& func) const -> Result<std::invoke_result_t<F, const T&>> {
        return andThen(std::forward<F>(func));
    }

private:
    static constexpr StatusCode normalizedError(StatusCode status) noexcept {
        return status.isGood() ? StatusCode{StatusCode::BadUnexpectedError} : status;
    }

    std::optional<T> value_;
    StatusCode status_;
    std::string errorMessage_;
};

/// Specialization for void results
template<>
class Result<void> {
public:
    Result() noexcept : status_{StatusCode::Good} {}
    explicit Result(StatusCode status) noexcept : status_(status) {}
    Result(StatusCode status, std::string message)
        : status_(status), errorMessage_(std::move(message)) {}

    [[nodiscard]] constexpr bool isGood() const noexcept { return status_.isGood(); }
    [[nodiscard]] constexpr bool isBad() const noexcept { return status_.isBad(); }

    [[nodiscard]] const StatusCode& status() const noexcept { return status_; }
    [[nodiscard]] const std::string& errorMessage() const noexcept { return errorMessage_; }

    [[nodiscard]] explicit constexpr operator bool() const noexcept { return isGood(); }

private:
    StatusCode status_;
    std::string errorMessage_;
};

} // namespace opcua

#endif /* OPCUATypes_hpp */
