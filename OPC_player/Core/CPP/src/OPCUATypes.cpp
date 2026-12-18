//
//  OPCUATypes.cpp
//  OPC_player
//
//  Implementation of OPC UA types using C++20 features
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

#include "OPCUATypes.hpp"
#include <map>
#include <sstream>
#include <iomanip>
#include <ctime>
#include <algorithm>
#include <cctype>
#include <charconv>
#include <cstring>

#ifdef USE_OPEN62541
#include "open62541.h"
#endif

namespace opcua {

// Guid Implementation

std::string Guid::toString() const {
    std::ostringstream ss;
    ss << std::hex << std::setfill('0');
    ss << std::setw(8) << data1 << "-";
    ss << std::setw(4) << data2 << "-";
    ss << std::setw(4) << data3 << "-";
    ss << std::setw(2) << static_cast<int>(data4[0]) << std::setw(2) << static_cast<int>(data4[1]) << "-";
    for (int i = 2; i < 8; ++i) {
        ss << std::setw(2) << static_cast<int>(data4[i]);
    }
    return ss.str();
}

Guid Guid::fromString(const std::string& str) {
    Guid guid{};
    // Accept "{…}", surrounding whitespace and either letter case.
    std::string cleaned = str;
    cleaned.erase(std::remove_if(cleaned.begin(), cleaned.end(), [](char c) {
        return c == '-' || c == '{' || c == '}' || std::isspace(static_cast<unsigned char>(c));
    }), cleaned.end());

    if (cleaned.length() != 32) {
        return guid;
    }

    // std::stoul throws on non-hex content; a malformed g=… NodeId (from the UI
    // or an untrusted server) must not throw across the bridge boundary.
    try {
        guid.data1 = static_cast<uint32_t>(std::stoul(cleaned.substr(0, 8), nullptr, 16));
        guid.data2 = static_cast<uint16_t>(std::stoul(cleaned.substr(8, 4), nullptr, 16));
        guid.data3 = static_cast<uint16_t>(std::stoul(cleaned.substr(12, 4), nullptr, 16));

        for (int i = 0; i < 8; ++i) {
            guid.data4[i] = static_cast<uint8_t>(std::stoul(cleaned.substr(16 + i * 2, 2), nullptr, 16));
        }
    } catch (const std::exception&) {
        return Guid{};
    }

    return guid;
}

// NodeId Implementation

bool NodeId::operator==(const NodeId& other) const {
    if (namespaceIndex != other.namespaceIndex || type != other.type) {
        return false;
    }
    if (identifier.index() != other.identifier.index()) {
        return false;
    }
    return std::visit([&other](const auto& val) -> bool {
        using T = std::decay_t<decltype(val)>;
        return val == std::get<T>(other.identifier);
    }, identifier);
}

// C++20 spaceship operator implementation
std::strong_ordering NodeId::operator<=>(const NodeId& other) const {
    // Compare namespace index first
    if (auto cmp = namespaceIndex <=> other.namespaceIndex; cmp != 0) {
        return cmp;
    }

    // Compare type
    if (auto cmp = static_cast<uint8_t>(type) <=> static_cast<uint8_t>(other.type); cmp != 0) {
        return cmp;
    }

    // Compare variant index
    if (identifier.index() != other.identifier.index()) {
        return identifier.index() <=> other.identifier.index();
    }

    // Compare actual values using visit
    return std::visit([&other](const auto& val) -> std::strong_ordering {
        using T = std::decay_t<decltype(val)>;
        const auto& otherVal = std::get<T>(other.identifier);

        if constexpr (std::is_same_v<T, std::vector<uint8_t>>) {
            // Lexicographical comparison for vectors
            if (val < otherVal) return std::strong_ordering::less;
            if (val > otherVal) return std::strong_ordering::greater;
            return std::strong_ordering::equal;
        } else if constexpr (std::is_same_v<T, std::string>) {
            return val <=> otherVal;
        } else if constexpr (std::is_same_v<T, Guid>) {
            return val <=> otherVal;
        } else {
            // Numeric types
            return val <=> otherVal;
        }
    }, identifier);
}

std::string NodeId::toString() const {
    std::ostringstream ss;

    if (namespaceIndex > 0) {
        ss << "ns=" << namespaceIndex << ";";
    }

    switch (type) {
        case NodeIdType::Numeric:
            ss << "i=" << std::get<uint32_t>(identifier);
            break;
        case NodeIdType::String:
            ss << "s=" << std::get<std::string>(identifier);
            break;
        case NodeIdType::Guid:
            ss << "g=" << std::get<Guid>(identifier).toString();
            break;
        case NodeIdType::ByteString: {
            ss << "b=";
            const auto& bytes = std::get<std::vector<uint8_t>>(identifier);
            ss << std::hex << std::setfill('0');
            for (uint8_t byte : bytes) {
                ss << std::setw(2) << static_cast<int>(byte);
            }
            break;
        }
    }

    return ss.str();
}

// C++20 string_view version for better performance
NodeId NodeId::fromString(std::string_view str) {
    NodeId nodeId;
    std::string_view remaining = str;

    constexpr std::string_view nsPrefix = "ns=";
    if (remaining.starts_with(nsPrefix)) {
        remaining.remove_prefix(nsPrefix.size());
        auto semicolonPos = remaining.find(';');
        auto nsStr = remaining.substr(0, semicolonPos);

        uint16_t ns = 0;
        auto [ptr, ec] = std::from_chars(nsStr.data(), nsStr.data() + nsStr.size(), ns);
        if (ec == std::errc()) {
            nodeId.namespaceIndex = ns;
        }

        if (semicolonPos != std::string_view::npos) {
            remaining.remove_prefix(semicolonPos + 1);
        } else {
            remaining = {};
        }
    }

    if (remaining.starts_with("i=")) {
        remaining.remove_prefix(2);
        nodeId.type = NodeIdType::Numeric;
        uint32_t numeric = 0;
        std::from_chars(remaining.data(), remaining.data() + remaining.size(), numeric);
        nodeId.identifier = numeric;
    } else if (remaining.starts_with("s=")) {
        remaining.remove_prefix(2);
        nodeId.type = NodeIdType::String;
        nodeId.identifier = std::string(remaining);
    } else if (remaining.starts_with("g=")) {
        remaining.remove_prefix(2);
        nodeId.type = NodeIdType::Guid;
        nodeId.identifier = Guid::fromString(std::string(remaining));
    } else if (remaining.starts_with("b=")) {
        remaining.remove_prefix(2);
        nodeId.type = NodeIdType::ByteString;
        std::vector<uint8_t> bytes;
        bytes.reserve(remaining.size() / 2);
        for (size_t i = 0; i + 1 < remaining.size(); i += 2) {
            uint8_t byte = 0;
            std::from_chars(remaining.data() + i, remaining.data() + i + 2, byte, 16);
            bytes.push_back(byte);
        }
        nodeId.identifier = std::move(bytes);
    }

    return nodeId;
}

bool NodeId::isNull() const noexcept {
    if (namespaceIndex != 0) return false;

    return std::visit([](const auto& val) -> bool {
        using T = std::decay_t<decltype(val)>;
        if constexpr (std::is_same_v<T, uint32_t>) {
            return val == 0;
        } else if constexpr (std::is_same_v<T, std::string>) {
            return val.empty();
        } else if constexpr (std::is_same_v<T, Guid>) {
            return val == Guid{};
        } else if constexpr (std::is_same_v<T, std::vector<uint8_t>>) {
            return val.empty();
        }
        return true;
    }, identifier);
}

// ExpandedNodeId Implementation

std::string ExpandedNodeId::toString() const {
    std::ostringstream ss;

    if (serverIndex > 0) {
        ss << "svr=" << serverIndex << ";";
    }

    if (!namespaceUri.empty()) {
        ss << "nsu=" << namespaceUri << ";";
    }

    ss << nodeId.toString();
    return ss.str();
}

// QualifiedName Implementation

std::string QualifiedName::toString() const {
    if (namespaceIndex == 0) {
        return name;
    }
    return std::to_string(namespaceIndex) + ":" + name;
}

// StatusCode Implementation

#ifdef USE_OPEN62541
static_assert(StatusCode::BadUnexpectedError == UA_STATUSCODE_BADUNEXPECTEDERROR);
static_assert(StatusCode::BadInternalError == UA_STATUSCODE_BADINTERNALERROR);
static_assert(StatusCode::BadOutOfMemory == UA_STATUSCODE_BADOUTOFMEMORY);
static_assert(StatusCode::BadResourceUnavailable == UA_STATUSCODE_BADRESOURCEUNAVAILABLE);
static_assert(StatusCode::BadCommunicationError == UA_STATUSCODE_BADCOMMUNICATIONERROR);
static_assert(StatusCode::BadEncodingError == UA_STATUSCODE_BADENCODINGERROR);
static_assert(StatusCode::BadDecodingError == UA_STATUSCODE_BADDECODINGERROR);
static_assert(StatusCode::BadEncodingLimitsExceeded == UA_STATUSCODE_BADENCODINGLIMITSEXCEEDED);
static_assert(StatusCode::BadTimeout == UA_STATUSCODE_BADTIMEOUT);
static_assert(StatusCode::BadServiceUnsupported == UA_STATUSCODE_BADSERVICEUNSUPPORTED);
static_assert(StatusCode::BadShutdown == UA_STATUSCODE_BADSHUTDOWN);
static_assert(StatusCode::BadServerNotConnected == UA_STATUSCODE_BADSERVERNOTCONNECTED);
static_assert(StatusCode::BadServerHalted == UA_STATUSCODE_BADSERVERHALTED);
static_assert(StatusCode::BadNothingToDo == UA_STATUSCODE_BADNOTHINGTODO);
static_assert(StatusCode::BadTooManyOperations == UA_STATUSCODE_BADTOOMANYOPERATIONS);
static_assert(StatusCode::BadNodeIdInvalid == UA_STATUSCODE_BADNODEIDINVALID);
static_assert(StatusCode::BadNodeIdUnknown == UA_STATUSCODE_BADNODEIDUNKNOWN);
static_assert(StatusCode::BadAttributeIdInvalid == UA_STATUSCODE_BADATTRIBUTEIDINVALID);
static_assert(StatusCode::BadIndexRangeInvalid == UA_STATUSCODE_BADINDEXRANGEINVALID);
static_assert(StatusCode::BadIndexRangeNoData == UA_STATUSCODE_BADINDEXRANGENODATA);
static_assert(StatusCode::BadDataEncodingInvalid == UA_STATUSCODE_BADDATAENCODINGINVALID);
static_assert(StatusCode::BadDataEncodingUnsupported == UA_STATUSCODE_BADDATAENCODINGUNSUPPORTED);
static_assert(StatusCode::BadNotReadable == UA_STATUSCODE_BADNOTREADABLE);
static_assert(StatusCode::BadNotWritable == UA_STATUSCODE_BADNOTWRITABLE);
static_assert(StatusCode::BadOutOfRange == UA_STATUSCODE_BADOUTOFRANGE);
static_assert(StatusCode::BadNotSupported == UA_STATUSCODE_BADNOTSUPPORTED);
static_assert(StatusCode::BadNotFound == UA_STATUSCODE_BADNOTFOUND);
static_assert(StatusCode::BadTypeMismatch == UA_STATUSCODE_BADTYPEMISMATCH);
static_assert(StatusCode::BadSessionIdInvalid == UA_STATUSCODE_BADSESSIONIDINVALID);
static_assert(StatusCode::BadSessionClosed == UA_STATUSCODE_BADSESSIONCLOSED);
static_assert(StatusCode::BadSessionNotActivated == UA_STATUSCODE_BADSESSIONNOTACTIVATED);
static_assert(StatusCode::BadSubscriptionIdInvalid == UA_STATUSCODE_BADSUBSCRIPTIONIDINVALID);
static_assert(StatusCode::BadMonitoredItemIdInvalid == UA_STATUSCODE_BADMONITOREDITEMIDINVALID);
static_assert(StatusCode::BadHistoryOperationInvalid == UA_STATUSCODE_BADHISTORYOPERATIONINVALID);
static_assert(StatusCode::BadHistoryOperationUnsupported == UA_STATUSCODE_BADHISTORYOPERATIONUNSUPPORTED);
static_assert(StatusCode::BadFilterNotAllowed == UA_STATUSCODE_BADFILTERNOTALLOWED);
static_assert(StatusCode::BadContinuationPointInvalid == UA_STATUSCODE_BADCONTINUATIONPOINTINVALID);
static_assert(StatusCode::BadInvalidArgument == UA_STATUSCODE_BADINVALIDARGUMENT);
static_assert(StatusCode::BadSecurityChecksFailed == UA_STATUSCODE_BADSECURITYCHECKSFAILED);
static_assert(StatusCode::BadCertificateInvalid == UA_STATUSCODE_BADCERTIFICATEINVALID);
static_assert(StatusCode::BadCertificateUntrusted == UA_STATUSCODE_BADCERTIFICATEUNTRUSTED);
#endif

std::string StatusCode::toString() const {
    if (code == Good) return "Good";
#ifdef USE_OPEN62541
    // The stack's table is the single source of names. It matches on the top
    // 16 bits, so codes with info bits set still get their name. Without
    // UA_ENABLE_STATUSCODE_DESCRIPTIONS it returns "" for everything.
    const char* name = UA_StatusCode_name(code);
    if (name && *name && std::strcmp(name, "Unknown StatusCode") != 0) return name;
#endif
    std::ostringstream ss;
    ss << "0x" << std::hex << std::uppercase << std::setw(8) << std::setfill('0') << code;
    return ss.str();
}

// Variant Implementation

BuiltinTypeId Variant::getTypeId() const {
    return std::visit([](auto&& arg) -> BuiltinTypeId {
        using T = std::decay_t<decltype(arg)>;

        if constexpr (std::is_same_v<T, std::monostate>) return BuiltinTypeId::Variant;
        else if constexpr (std::is_same_v<T, bool>) return BuiltinTypeId::Boolean;
        else if constexpr (std::is_same_v<T, int8_t>) return BuiltinTypeId::SByte;
        else if constexpr (std::is_same_v<T, uint8_t>) return BuiltinTypeId::Byte;
        else if constexpr (std::is_same_v<T, int16_t>) return BuiltinTypeId::Int16;
        else if constexpr (std::is_same_v<T, uint16_t>) return BuiltinTypeId::UInt16;
        else if constexpr (std::is_same_v<T, int32_t>) return BuiltinTypeId::Int32;
        else if constexpr (std::is_same_v<T, uint32_t>) return BuiltinTypeId::UInt32;
        else if constexpr (std::is_same_v<T, int64_t>) return BuiltinTypeId::Int64;
        else if constexpr (std::is_same_v<T, uint64_t>) return BuiltinTypeId::UInt64;
        else if constexpr (std::is_same_v<T, float>) return BuiltinTypeId::Float;
        else if constexpr (std::is_same_v<T, double>) return BuiltinTypeId::Double;
        else if constexpr (std::is_same_v<T, std::string>) return BuiltinTypeId::String;
        else if constexpr (std::is_same_v<T, DateTime>) return BuiltinTypeId::DateTime;
        else if constexpr (std::is_same_v<T, Guid>) return BuiltinTypeId::Guid;
        else if constexpr (std::is_same_v<T, NodeId>) return BuiltinTypeId::NodeId;
        else if constexpr (std::is_same_v<T, ExpandedNodeId>) return BuiltinTypeId::ExpandedNodeId;
        else if constexpr (std::is_same_v<T, StatusCode>) return BuiltinTypeId::StatusCode;
        else if constexpr (std::is_same_v<T, QualifiedName>) return BuiltinTypeId::QualifiedName;
        else if constexpr (std::is_same_v<T, LocalizedText>) return BuiltinTypeId::LocalizedText;
        else if constexpr (std::is_same_v<T, ByteString>) return BuiltinTypeId::ByteString;
        else if constexpr (std::is_same_v<T, ExtensionObject>) return BuiltinTypeId::ExtensionObject;
        else return BuiltinTypeId::Variant;
    }, value_);
}

bool Variant::isArray() const {
    return std::visit([](auto&& arg) -> bool {
        using T = std::decay_t<decltype(arg)>;
        if constexpr (std::is_same_v<T, std::vector<bool>> ||
                      std::is_same_v<T, std::vector<int8_t>> ||
                      std::is_same_v<T, std::vector<uint8_t>> ||
                      std::is_same_v<T, std::vector<int16_t>> ||
                      std::is_same_v<T, std::vector<uint16_t>> ||
                      std::is_same_v<T, std::vector<int32_t>> ||
                      std::is_same_v<T, std::vector<uint32_t>> ||
                      std::is_same_v<T, std::vector<int64_t>> ||
                      std::is_same_v<T, std::vector<uint64_t>> ||
                      std::is_same_v<T, std::vector<float>> ||
                      std::is_same_v<T, std::vector<double>> ||
                      std::is_same_v<T, std::vector<std::string>> ||
                      std::is_same_v<T, std::vector<DateTime>> ||
                      std::is_same_v<T, std::vector<NodeId>> ||
                      std::is_same_v<T, std::vector<Variant>>) {
            return true;
        }
        return false;
    }, value_);
}

size_t Variant::arrayLength() const {
    return std::visit([](auto&& arg) -> size_t {
        using T = std::decay_t<decltype(arg)>;
        if constexpr (std::is_same_v<T, std::vector<bool>> ||
                      std::is_same_v<T, std::vector<int8_t>> ||
                      std::is_same_v<T, std::vector<uint8_t>> ||
                      std::is_same_v<T, std::vector<int16_t>> ||
                      std::is_same_v<T, std::vector<uint16_t>> ||
                      std::is_same_v<T, std::vector<int32_t>> ||
                      std::is_same_v<T, std::vector<uint32_t>> ||
                      std::is_same_v<T, std::vector<int64_t>> ||
                      std::is_same_v<T, std::vector<uint64_t>> ||
                      std::is_same_v<T, std::vector<float>> ||
                      std::is_same_v<T, std::vector<double>> ||
                      std::is_same_v<T, std::vector<std::string>> ||
                      std::is_same_v<T, std::vector<DateTime>> ||
                      std::is_same_v<T, std::vector<NodeId>> ||
                      std::is_same_v<T, std::vector<Variant>>) {
            return arg.size();
        }
        return 0;
    }, value_);
}

std::string Variant::typeToString() const {
    switch (getTypeId()) {
        case BuiltinTypeId::Boolean: return "Boolean";
        case BuiltinTypeId::SByte: return "SByte";
        case BuiltinTypeId::Byte: return "Byte";
        case BuiltinTypeId::Int16: return "Int16";
        case BuiltinTypeId::UInt16: return "UInt16";
        case BuiltinTypeId::Int32: return "Int32";
        case BuiltinTypeId::UInt32: return "UInt32";
        case BuiltinTypeId::Int64: return "Int64";
        case BuiltinTypeId::UInt64: return "UInt64";
        case BuiltinTypeId::Float: return "Float";
        case BuiltinTypeId::Double: return "Double";
        case BuiltinTypeId::String: return "String";
        case BuiltinTypeId::DateTime: return "DateTime";
        case BuiltinTypeId::Guid: return "Guid";
        case BuiltinTypeId::ByteString: return "ByteString";
        case BuiltinTypeId::XmlElement: return "XmlElement";
        case BuiltinTypeId::NodeId: return "NodeId";
        case BuiltinTypeId::ExpandedNodeId: return "ExpandedNodeId";
        case BuiltinTypeId::StatusCode: return "StatusCode";
        case BuiltinTypeId::QualifiedName: return "QualifiedName";
        case BuiltinTypeId::LocalizedText: return "LocalizedText";
        case BuiltinTypeId::ExtensionObject: return "ExtensionObject";
        case BuiltinTypeId::DataValue: return "DataValue";
        case BuiltinTypeId::Variant: return "Variant";
        case BuiltinTypeId::DiagnosticInfo: return "DiagnosticInfo";
        default: return "Unknown";
    }
}

std::string Variant::toString() const {
    return std::visit([](auto&& arg) -> std::string {
        using T = std::decay_t<decltype(arg)>;

        if constexpr (std::is_same_v<T, std::monostate>) {
            return "(null)";
        } else if constexpr (std::is_same_v<T, bool>) {
            return arg ? "true" : "false";
        } else if constexpr (std::is_same_v<T, int8_t> || std::is_same_v<T, int16_t> ||
                            std::is_same_v<T, int32_t> || std::is_same_v<T, int64_t>) {
            return std::to_string(arg);
        } else if constexpr (std::is_same_v<T, uint8_t> || std::is_same_v<T, uint16_t> ||
                            std::is_same_v<T, uint32_t> || std::is_same_v<T, uint64_t>) {
            return std::to_string(arg);
        } else if constexpr (std::is_same_v<T, float> || std::is_same_v<T, double>) {
            std::ostringstream ss;
            ss << std::setprecision(6) << arg;
            return ss.str();
        } else if constexpr (std::is_same_v<T, std::string>) {
            return arg;
        } else if constexpr (std::is_same_v<T, DateTime>) {
            auto time_t = std::chrono::system_clock::to_time_t(arg);
            struct tm tm_buf{};
            localtime_r(&time_t, &tm_buf);
            std::ostringstream ss;
            ss << std::put_time(&tm_buf, "%Y-%m-%d %H:%M:%S");
            return ss.str();
        } else if constexpr (std::is_same_v<T, Guid>) {
            return arg.toString();
        } else if constexpr (std::is_same_v<T, std::vector<uint8_t>>) {
            std::ostringstream ss;
            ss << "[" << arg.size() << " bytes]";
            return ss.str();
        } else if constexpr (std::is_same_v<T, NodeId>) {
            return arg.toString();
        } else if constexpr (std::is_same_v<T, ExpandedNodeId>) {
            return arg.toString();
        } else if constexpr (std::is_same_v<T, StatusCode>) {
            return arg.toString();
        } else if constexpr (std::is_same_v<T, QualifiedName>) {
            return arg.toString();
        } else if constexpr (std::is_same_v<T, LocalizedText>) {
            return arg.text;
        } else if constexpr (std::is_same_v<T, ByteString>) {
            return "[" + std::to_string(arg.data.size()) + " bytes]";
        } else if constexpr (std::is_same_v<T, ExtensionObject>) {
            return "ExtensionObject(" + arg.typeId.toString() + ", " +
                   std::to_string(arg.body.size()) + " bytes)";
        } else {
            return "(complex type)";
        }
    }, value_);
}

// Event field select clauses

QualifiedName parseQualifiedName(const std::string& text) {
    QualifiedName qn;
    size_t colon = text.find(':');
    unsigned ns = 0;
    // "ns:Name" only when the prefix is a valid UInt16 (no exceptions).
    if (colon != std::string::npos && colon > 0 && colon <= 5 &&
        text.find_first_not_of("0123456789") == colon) {
        std::from_chars(text.data(), text.data() + colon, ns);
    }
    if (ns > 0 && ns <= 0xFFFF) {
        qn.namespaceIndex = static_cast<uint16_t>(ns);
        qn.name = text.substr(colon + 1);
    } else if (colon != std::string::npos && colon > 0 && text.find_first_not_of("0") == colon) {
        qn.name = text.substr(colon + 1);   // "0:Name"
    } else {
        qn.name = text;
    }
    return qn;
}

namespace {
// Declaring type of the well-known condition fields (first path segment).
uint32_t eventFieldTypeDefinition(const std::string& first) {
    static const std::map<std::string, uint32_t> types = {
        {"ConditionName", 2782}, {"ConditionClassId", 2782}, {"ConditionClassName", 2782},
        {"BranchId", 2782}, {"Retain", 2782}, {"EnabledState", 2782}, {"Quality", 2782},
        {"LastSeverity", 2782}, {"Comment", 2782}, {"ClientUserId", 2782},
        {"AckedState", 2881}, {"ConfirmedState", 2881},
        {"ActiveState", 2915}, {"SuppressedState", 2915}, {"ShelvingState", 2915},
        {"InputNode", 2915}, {"SuppressedOrShelved", 2915}, {"MaxTimeShelved", 2915},
        {"HighHighLimit", 2955}, {"HighLimit", 2955}, {"LowLimit", 2955}, {"LowLowLimit", 2955},
    };
    auto it = types.find(first);
    return it != types.end() ? it->second : 2041;  // BaseEventType
}
} // namespace

SimpleAttributeOperand eventFieldOperand(const std::string& key, const NodeId& customEventType) {
    SimpleAttributeOperand op;
    if (key == "ConditionId") {
        op.typeDefinitionId = NodeId(0, static_cast<uint32_t>(2782));
        op.attributeId = AttributeId::NodeId;
        return op;
    }
    bool custom = false;
    size_t start = 0;
    while (start <= key.size()) {
        size_t end = key.find('/', start);
        if (end == std::string::npos) end = key.size();
        std::string seg = key.substr(start, end - start);
        QualifiedName qn = parseQualifiedName(seg);
        if (qn.namespaceIndex != 0) custom = true;
        if (!qn.name.empty()) op.browsePath.push_back(qn);
        start = end + 1;
    }
    if (custom && !customEventType.isNull()) {
        op.typeDefinitionId = customEventType;
    } else {
        const std::string first = op.browsePath.empty() ? std::string() : op.browsePath.front().name;
        op.typeDefinitionId = NodeId(0, eventFieldTypeDefinition(custom ? std::string() : first));
    }
    op.attributeId = AttributeId::Value;
    return op;
}

std::string eventFieldKey(const SimpleAttributeOperand& operand) {
    if (operand.browsePath.empty() && operand.attributeId == AttributeId::NodeId) {
        return "ConditionId";
    }
    std::string key;
    for (const auto& qn : operand.browsePath) {
        if (!key.empty()) key += "/";
        if (qn.namespaceIndex != 0) key += std::to_string(qn.namespaceIndex) + ":";
        key += qn.name;
    }
    return key;
}

const std::vector<std::string>& defaultEventFieldKeys() {
    static const std::vector<std::string> keys = {
        "EventId", "EventType", "SourceNode", "SourceName", "Time", "ReceiveTime",
        "Message", "Severity", "ConditionId", "ConditionName", "BranchId", "Retain",
        "EnabledState", "EnabledState/Id", "ActiveState", "ActiveState/Id",
        "AckedState", "AckedState/Id", "ConfirmedState", "ConfirmedState/Id",
        "SuppressedState/Id", "ShelvingState/CurrentState", "ShelvingState/CurrentState/Id",
        "Quality", "LastSeverity",
        "Comment", "ClientUserId",
    };
    return keys;
}

bool isPermanentConnectError(StatusCode status) noexcept {
    switch (status.code) {
        case 0x801F0000: // BadUserAccessDenied
        case 0x80200000: // BadIdentityTokenInvalid
        case 0x80210000: // BadIdentityTokenRejected
        case 0x801A0000: // BadCertificateUntrusted
        case 0x80120000: // BadCertificateInvalid
        case 0x80170000: // BadCertificateUriInvalid
        case 0x80180000: // BadCertificateUseNotAllowed
        case 0x801D0000: // BadCertificateRevoked
        case 0x801E0000: // BadCertificateIssuerRevoked
        case 0x80130000: // BadSecurityChecksFailed
        case 0x80550000: // BadSecurityPolicyRejected
        case 0x80540000: // BadSecurityModeRejected
            return true;
        default:
            // BadCertificateTimeInvalid is often only clock skew; the reconnect
            // loop gives up on it after a few attempts instead.
            return false;
    }
}

} // namespace opcua
