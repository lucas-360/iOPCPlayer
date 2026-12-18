//
//  OPCUABridge.mm
//  OPC_player
//
//  Objective-C++ implementation bridging Swift to the C++ OPC UA client.
//  One converter per type (C++ → ObjC and back) is used by every call path,
//  so live values, reads, history and method results look the same.
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

#import "OPCUABridge.h"
#import <os/log.h>
#import <os/lock.h>
#include <atomic>
#include <cmath>
#include <expected>
#include <limits>
#include <memory>
#include <optional>
#include <utility>

// Thread-safe lazy-initialized os_log handle for the OPC UA bridge
static os_log_t getBridgeLog(void) {
    static os_log_t log;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        log = os_log_create("com.LucasAapps.iOPCPlayer", "Bridge");
    });
    return log;
}

// The C++ client is always linked (OPCUA_CLIENT_ENABLED in every
// configuration); a build without it must fail loudly instead of shipping
// a client that only returns errors.
#if __has_include("OPCUAClient.hpp") && defined(OPCUA_CLIENT_ENABLED)
#include "OPCUAClient.hpp"
#include "OPCUAServer.hpp"
#define OPCUA_BRIDGE_ENABLED 1
#else
#error "OPCUAClient.hpp not found or OPCUA_CLIENT_ENABLED not set"
#endif

NSString * const OPCUAErrorDomain = @"com.opcplayer.opcua";
NSString * const OPCUABridgeErrorDomain = @"com.opcplayer.opcua.bridge";
NSString * const OPCUAStatusCodeErrorKey = @"OPCUAStatusCode";
NSString * const OPCUAErrorDetailKey = @"OPCUAErrorDetail";
// Keep in sync with opcua::kClientApplicationUri / kClientApplicationName.
NSString * const OPCUAClientApplicationUri = @"urn:iopcplayer:client";
NSString * const OPCUAClientApplicationName = @"iOPCPlayer";
static_assert(std::string_view(opcua::kClientApplicationUri) == "urn:iopcplayer:client",
              "OPCUAClientApplicationUri must match opcua::kClientApplicationUri");
static_assert(std::string_view(opcua::kClientApplicationName) == "iOPCPlayer",
              "OPCUAClientApplicationName must match opcua::kClientApplicationName");

// Errors

/// Failure inside the bridge itself (no UA status involved).
static NSError* bridgeError(OPCUAErrorCode code, NSString *message) {
    return [NSError errorWithDomain:OPCUABridgeErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

static NSError* notInitializedError(void) {
    return bridgeError(OPCUAErrorCodeNotConnected,
                       NSLocalizedString(@"The OPC UA client could not be initialized.", @"Bridge error"));
}

static NSError* exceptionError(NSString * _Nullable reason) {
    NSString *detail = reason.length > 0 ? reason
        : NSLocalizedString(@"Unknown C++ exception", @"Bridge error detail");
    NSString *message = [NSString stringWithFormat:
        NSLocalizedString(@"Internal error in the OPC UA client (%@).", @"Bridge error"), detail];
    return [NSError errorWithDomain:OPCUABridgeErrorDomain
                               code:OPCUAErrorCodeUnexpected
                           userInfo:@{NSLocalizedDescriptionKey: message, OPCUAErrorDetailKey: detail}];
}

/// Safe NSString conversion. `+stringWithUTF8String:` returns nil for
/// invalid UTF-8, which can crash on nonnull-typed properties downstream.
/// We fall back to lossy Latin-1 when UTF-8 fails so the UI degrades
/// gracefully instead of throwing exceptions.
static inline NSString* safeNSString(const std::string& s) {
    if (s.empty()) return @"";
    if (NSString *utf8 = [[NSString alloc] initWithBytes:s.data() length:s.size() encoding:NSUTF8StringEncoding]) {
        return utf8;
    }
    if (NSString *fallback = [[NSString alloc] initWithBytes:s.data() length:s.size() encoding:NSISOLatin1StringEncoding]) {
        return fallback;
    }
    return @"";
}

static inline std::string stdString(NSString * _Nullable s) {
    const char *utf8 = s.UTF8String;
    return utf8 ? std::string(utf8) : std::string();
}

/// Error for a status code plus the optional C++ detail message. The status
/// travels in NSError.code and userInfo[OPCUAStatusCodeErrorKey] so Swift can
/// show the localized explanation; the text ("detail (StatusName)") is the
/// technical fallback. Callers add their own operation prefix.
static NSError* createErrorFromStatus(const opcua::StatusCode& status,
                                      const std::string& detail = std::string()) {
    NSString *name = safeNSString(status.toString());
    NSString *message = name;
    NSMutableDictionary *info = [NSMutableDictionary dictionaryWithCapacity:3];
    info[OPCUAStatusCodeErrorKey] = @(status.code);
    if (!detail.empty()) {
        NSString *text = safeNSString(detail);
        info[OPCUAErrorDetailKey] = text;
        message = [text containsString:name] ? text : [NSString stringWithFormat:@"%@ (%@)", text, name];
    }
    info[NSLocalizedDescriptionKey] = message;
    return [NSError errorWithDomain:OPCUAErrorDomain code:status.code userInfo:info];
}

template <typename T>
static NSError* createErrorFromResult(const opcua::Result<T>& result) {
    return createErrorFromStatus(result.status(), result.errorMessage());
}

/// YES (and *error set) when `result` failed.
template <typename T>
static BOOL failed(const opcua::Result<T>& result, NSError * _Nullable * _Nullable error) {
    if (result) return NO;
    if (error) *error = createErrorFromResult(result);
    return YES;
}

/// Runs `body`; an ObjC or C++ exception becomes an NSError and `failure`.
template <typename R, typename F>
static R bridgeCall(NSError * _Nullable * _Nullable error, R failure, F&& body) {
    @try {
        return body();
    } @catch (NSException *exception) {
        os_log_error(getBridgeLog(), "Exception in bridge call: %{public}@", exception.reason);
        if (error) *error = exceptionError(exception.reason);
    } @catch (...) {
        os_log_error(getBridgeLog(), "Unknown C++ exception in bridge call");
        if (error) *error = exceptionError(nil);
    }
    return failure;
}

// Time

/// nil for DateTime{} ("not set"), never 1970 or the local clock.
static NSDate * _Nullable objcDate(opcua::DateTime t) {
    if (t == opcua::DateTime{}) return nil;
    return [NSDate dateWithTimeIntervalSince1970:std::chrono::duration<double>(t.time_since_epoch()).count()];
}

/// A DateTime *value* (1970 is a valid value there).
static NSDate *objcDateValue(opcua::DateTime t) {
    return [NSDate dateWithTimeIntervalSince1970:std::chrono::duration<double>(t.time_since_epoch()).count()];
}

static opcua::DateTime nativeDate(NSDate *date) {
    using namespace std::chrono;
    return opcua::DateTime{round<opcua::DateTime::duration>(duration<double>(date.timeIntervalSince1970))};
}

// NodeIds

/// Canonical GUID text as the Swift layer stores it: upper case, no braces.
static NSString* canonicalGuidString(const opcua::Guid& g) {
    return [safeNSString(g.toString()) uppercaseString];
}

/// GUID text → canonical form, nil when it is no GUID.
static NSString * _Nullable validatedGuidString(NSString *text) {
    NSString *s = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if ([s hasPrefix:@"{"] && [s hasSuffix:@"}"] && s.length >= 2) {
        s = [s substringWithRange:NSMakeRange(1, s.length - 2)];
    }
    return [[NSUUID alloc] initWithUUIDString:s] ? s.uppercaseString : nil;
}

/// OPCNodeId → C++ NodeId for all four identifier types (nil → null NodeId).
static opcua::NodeId nativeNodeIdFromObjC(OPCNodeId * _Nullable nodeId) {
    if (!nodeId) return opcua::NodeId();
    switch (nodeId.type) {
        case OPCNodeIdTypeNumeric: {
            NSNumber *n = [nodeId.identifier isKindOfClass:[NSNumber class]] ? nodeId.identifier : @0;
            return opcua::NodeId(nodeId.namespaceIndex, static_cast<uint32_t>(n.unsignedIntValue));
        }
        case OPCNodeIdTypeString: {
            NSString *s = [nodeId.identifier isKindOfClass:[NSString class]]
                ? (NSString *)nodeId.identifier : [nodeId.identifier description];
            return opcua::NodeId(nodeId.namespaceIndex, stdString(s));
        }
        case OPCNodeIdTypeGuid: {
            NSString *s = [nodeId.identifier isKindOfClass:[NSString class]] ? (NSString *)nodeId.identifier : @"";
            return opcua::NodeId(nodeId.namespaceIndex, opcua::Guid::fromString(stdString(s)));
        }
        case OPCNodeIdTypeByteString: {
            NSData *bytes = [nodeId.identifier isKindOfClass:[NSData class]] ? (NSData *)nodeId.identifier : [NSData data];
            const auto *raw = static_cast<const uint8_t *>(bytes.bytes);
            return opcua::NodeId(nodeId.namespaceIndex, std::vector<uint8_t>(raw, raw + bytes.length));
        }
    }
    return opcua::NodeId();
}

/// C++ NodeId → OPCNodeId. Guid: canonical string; ByteString: NSData.
static OPCNodeId* objcNodeIdFromNative(const opcua::NodeId& nodeId) {
    switch (nodeId.type) {
        case opcua::NodeIdType::Numeric:
            if (const auto *n = nodeId.tryGet<uint32_t>())
                return [[OPCNodeId alloc] initWithNamespace:nodeId.namespaceIndex numericId:*n];
            break;
        case opcua::NodeIdType::String:
            if (const auto *s = nodeId.tryGet<std::string>())
                return [[OPCNodeId alloc] initWithNamespace:nodeId.namespaceIndex stringId:safeNSString(*s)];
            break;
        case opcua::NodeIdType::Guid:
            if (const auto *g = nodeId.tryGet<opcua::Guid>()) {
                OPCNodeId *guid = [[OPCNodeId alloc] initWithNamespace:nodeId.namespaceIndex
                                                            guidString:canonicalGuidString(*g)];
                if (guid) return guid;
            }
            break;
        case opcua::NodeIdType::ByteString:
            if (const auto *b = nodeId.tryGet<std::vector<uint8_t>>())
                return [[OPCNodeId alloc] initWithNamespace:nodeId.namespaceIndex
                                                 byteString:[NSData dataWithBytes:b->data() length:b->size()]];
            break;
    }
    return [[OPCNodeId alloc] init];
}

// Class extensions: result types are readonly for Swift and written only here.

@interface OPCExpandedNodeId ()
@property (nonatomic, readwrite, strong) OPCNodeId *nodeId;
@property (nonatomic, readwrite, copy, nullable) NSString *namespaceUri;
@property (nonatomic, readwrite) uint32_t serverIndex;
@end

@interface OPCVariant ()
@property (nonatomic, readwrite, strong, nullable) id value;
@property (nonatomic, readwrite) OPCBuiltinType builtinType;
@property (nonatomic, readwrite) BOOL isArray;
@property (nonatomic, readwrite, copy, nullable) NSArray<NSNumber *> *arrayDimensions;
@end

@interface OPCDataValue ()
@property (nonatomic, readwrite, strong, nullable) OPCVariant *value;
@property (nonatomic, readwrite, strong) OPCStatusCode *status;
@property (nonatomic, readwrite, strong, nullable) NSDate *sourceTimestamp;
@property (nonatomic, readwrite, strong, nullable) NSDate *serverTimestamp;
@property (nonatomic, readwrite) uint16_t sourcePicoseconds;
@property (nonatomic, readwrite) uint16_t serverPicoseconds;
@end

@interface OPCReferenceDescription ()
@property (nonatomic, readwrite, strong) OPCNodeId *referenceTypeId;
@property (nonatomic, readwrite) BOOL isForward;
@property (nonatomic, readwrite, strong) OPCNodeId *nodeId;
@property (nonatomic, readwrite, copy) NSString *namespaceUri;
@property (nonatomic, readwrite) uint32_t serverIndex;
@property (nonatomic, readwrite, strong) OPCQualifiedName *browseName;
@property (nonatomic, readwrite, strong) OPCLocalizedText *displayName;
@property (nonatomic, readwrite) OPCNodeClass nodeClass;
@property (nonatomic, readwrite, strong, nullable) OPCNodeId *typeDefinition;
@end

@interface OPCBrowseResult ()
@property (nonatomic, readwrite, strong) OPCStatusCode *status;
@property (nonatomic, readwrite, strong, nullable) NSData *continuationPoint;
@property (nonatomic, readwrite, strong) NSArray<OPCReferenceDescription *> *references;
@property (nonatomic, readwrite) BOOL truncated;
@end

@interface OPCBrowsePathResult ()
@property (nonatomic, readwrite, strong) OPCStatusCode *status;
@property (nonatomic, readwrite, strong) NSArray<OPCNodeId *> *targets;
@end

@interface OPCNodeInfo ()
@property (nonatomic, readwrite, strong) OPCNodeId *nodeId;
@property (nonatomic, readwrite) OPCNodeClass nodeClass;
@property (nonatomic, readwrite, strong) OPCQualifiedName *browseName;
@property (nonatomic, readwrite, strong) OPCLocalizedText *displayName;
@property (nonatomic, readwrite, strong, nullable) OPCLocalizedText *nodeDescription;
@property (nonatomic, readwrite, strong, nullable) NSNumber *writeMask;
@property (nonatomic, readwrite, strong, nullable) NSNumber *userWriteMask;
@property (nonatomic, readwrite, strong, nullable) OPCDataValue *value;
@property (nonatomic, readwrite, strong, nullable) OPCNodeId *dataType;
@property (nonatomic, readwrite, strong, nullable) NSNumber *valueRank;
@property (nonatomic, readwrite, strong, nullable) NSArray<NSNumber *> *arrayDimensions;
@property (nonatomic, readwrite, strong, nullable) NSNumber *accessLevel;
@property (nonatomic, readwrite, strong, nullable) NSNumber *userAccessLevel;
@property (nonatomic, readwrite, strong, nullable) NSNumber *minimumSamplingInterval;
@property (nonatomic, readwrite, strong, nullable) NSNumber *historizing;
@property (nonatomic, readwrite, strong, nullable) NSNumber *executable;
@property (nonatomic, readwrite, strong, nullable) NSNumber *userExecutable;
@property (nonatomic, readwrite, strong, nullable) NSNumber *isAbstract;
@property (nonatomic, readwrite, strong, nullable) NSNumber *symmetric;
@property (nonatomic, readwrite, strong, nullable) OPCLocalizedText *inverseName;
@property (nonatomic, readwrite, strong, nullable) NSNumber *eventNotifier;
@property (nonatomic, readwrite, strong, nullable) NSNumber *containsNoLoops;
@end

@interface OPCArgument ()
@property (nonatomic, readwrite, copy) NSString *name;
@property (nonatomic, readwrite, strong) OPCNodeId *dataType;
@property (nonatomic, readwrite) int32_t valueRank;
@property (nonatomic, readwrite, strong, nullable) NSArray<NSNumber *> *arrayDimensions;
@property (nonatomic, readwrite, strong, nullable) OPCLocalizedText *argumentDescription;
@end

@interface OPCMethodInfo ()
@property (nonatomic, readwrite, strong) OPCNodeId *methodId;
@property (nonatomic, readwrite, strong) OPCNodeId *objectId;
@property (nonatomic, readwrite, copy) NSString *displayName;
@property (nonatomic, readwrite, strong) NSArray<OPCArgument *> *inputArguments;
@property (nonatomic, readwrite, strong) NSArray<OPCArgument *> *outputArguments;
@property (nonatomic, readwrite) BOOL executable;
@property (nonatomic, readwrite) BOOL userExecutable;
@end

@interface OPCCallMethodResult ()
@property (nonatomic, readwrite, strong) OPCStatusCode *status;
@property (nonatomic, readwrite, strong) NSArray<OPCStatusCode *> *inputArgumentResults;
@property (nonatomic, readwrite, strong) NSArray<OPCVariant *> *outputArguments;
@end

@interface OPCSubscriptionResult ()
@property (nonatomic, readwrite) uint32_t subscriptionId;
@property (nonatomic, readwrite) double requestedPublishingInterval;
@property (nonatomic, readwrite) uint32_t requestedLifetimeCount;
@property (nonatomic, readwrite) uint32_t requestedMaxKeepAliveCount;
@property (nonatomic, readwrite) uint32_t maxNotificationsPerPublish;
@property (nonatomic, readwrite) BOOL publishingEnabled;
@property (nonatomic, readwrite) uint8_t priority;
@property (nonatomic, readwrite) double revisedPublishingInterval;
@property (nonatomic, readwrite) uint32_t revisedLifetimeCount;
@property (nonatomic, readwrite) uint32_t revisedMaxKeepAliveCount;
@end

@interface OPCFilterIssue ()
@property (nonatomic, readwrite, copy) NSString *operand;
@property (nonatomic, readwrite, strong) OPCStatusCode *status;
@end

@interface OPCMonitoredItemResult ()
@property (nonatomic, readwrite, strong) OPCStatusCode *status;
@property (nonatomic, readwrite) uint32_t monitoredItemId;
@property (nonatomic, readwrite) uint32_t clientHandle;
@property (nonatomic, readwrite) double revisedSamplingInterval;
@property (nonatomic, readwrite) uint32_t revisedQueueSize;
@property (nonatomic, readwrite, strong) NSArray<OPCFilterIssue *> *filterIssues;
@end

@interface OPCDataChangeNotification ()
@property (nonatomic, readwrite) uint32_t clientHandle;
@property (nonatomic, readwrite, strong) OPCNodeId *nodeId;
@property (nonatomic, readwrite, strong) OPCDataValue *value;
@property (nonatomic, readwrite, strong) NSDate *timestamp;
@end

@interface OPCEventNotification ()
@property (nonatomic, readwrite) uint32_t clientHandle;
@property (nonatomic, readwrite, strong) OPCNodeId *sourceNode;
@property (nonatomic, readwrite, copy) NSString *eventType;
@property (nonatomic, readwrite, copy) NSString *message;
@property (nonatomic, readwrite) uint16_t severity;
@property (nonatomic, readwrite, strong) NSDate *timestamp;
@property (nonatomic, readwrite) BOOL hasTimestamp;
@property (nonatomic, readwrite, strong) NSDictionary<NSString *, OPCVariant *> *eventFields;
@property (nonatomic, readwrite, strong, nullable) OPCNodeId *conditionId;
@property (nonatomic, readwrite, strong, nullable) NSData *eventId;
@end

@interface OPCHistoryReadResult ()
@property (nonatomic, readwrite, strong) NSArray<OPCDataValue *> *values;
@property (nonatomic, readwrite) BOOL moreDataAvailable;
@end

@interface OPCHistoryEventsResult ()
@property (nonatomic, readwrite, strong) NSArray<OPCEventNotification *> *events;
@property (nonatomic, readwrite) BOOL moreDataAvailable;
@end

@interface OPCHistoryCancelToken ()
- (opcua::HistoryCancelToken)nativeToken;
@end

@interface OPCSessionEvent ()
@property (nonatomic, readwrite) OPCSessionEventKind kind;
@property (nonatomic, readwrite, strong) OPCStatusCode *status;
@property (nonatomic, readwrite) uint32_t attempt;
@property (nonatomic, readwrite) uint32_t nextRetryMs;
@property (nonatomic, readwrite) BOOL willRetry;
@property (nonatomic, readwrite, strong) NSArray<NSNumber *> *droppedSubscriptionIds;
@property (nonatomic, readwrite, copy) NSString *message;
@end

@interface OPCSubscriptionStatusEvent ()
@property (nonatomic, readwrite) uint32_t subscriptionId;
@property (nonatomic, readwrite, strong) OPCStatusCode *status;
@property (nonatomic, readwrite) BOOL lost;
@property (nonatomic, readwrite, copy) NSString *reason;
@end

@interface OPCLogEntry ()
@property (nonatomic, readwrite) uint64_t sequence;
@property (nonatomic, readwrite, strong) NSDate *timestamp;
@property (nonatomic, readwrite) OPCLogLevel level;
@property (nonatomic, readwrite) OPCLogCategory category;
@property (nonatomic, readwrite, copy) NSString *message;
@end

@interface OPCUserTokenPolicy ()
@property (nonatomic, readwrite, copy) NSString *policyId;
@property (nonatomic, readwrite) OPCUserTokenType tokenType;
@property (nonatomic, readwrite, copy, nullable) NSString *issuedTokenType;
@property (nonatomic, readwrite, copy, nullable) NSString *issuerEndpointUrl;
@property (nonatomic, readwrite, copy, nullable) NSString *securityPolicyUri;
@end

@interface OPCEndpointDescription ()
@property (nonatomic, readwrite, copy) NSString *endpointUrl;
@property (nonatomic, readwrite, copy, nullable) NSString *serverDescription;
@property (nonatomic, readwrite, strong, nullable) NSData *serverCertificate;
@property (nonatomic, readwrite) OPCMessageSecurityMode securityMode;
@property (nonatomic, readwrite, copy, nullable) NSString *securityPolicyUri;
@property (nonatomic, readwrite, strong) NSArray<OPCUserTokenPolicy *> *userIdentityTokens;
@property (nonatomic, readwrite, copy, nullable) NSString *transportProfileUri;
@property (nonatomic, readwrite) uint8_t securityLevel;
@property (nonatomic, readwrite, copy, nullable) NSString *serverApplicationUri;
@end

@interface OPCApplicationDescription ()
@property (nonatomic, readwrite, copy) NSString *applicationUri;
@property (nonatomic, readwrite, copy, nullable) NSString *productUri;
@property (nonatomic, readwrite, strong) OPCLocalizedText *applicationName;
@property (nonatomic, readwrite) uint32_t applicationType;
@property (nonatomic, readwrite, copy, nullable) NSString *gatewayServerUri;
@property (nonatomic, readwrite, copy, nullable) NSString *discoveryProfileUri;
@property (nonatomic, readwrite, strong) NSArray<NSString *> *discoveryUrls;
@end

@interface OPCServerOnNetwork ()
@property (nonatomic, readwrite) uint32_t recordId;
@property (nonatomic, readwrite, copy) NSString *serverName;
@property (nonatomic, readwrite, copy) NSString *discoveryUrl;
@property (nonatomic, readwrite, strong) NSArray<NSString *> *serverCapabilities;
@end

@interface OPCBuildInfo ()
@property (nonatomic, readwrite, copy) NSString *productUri;
@property (nonatomic, readwrite, copy) NSString *manufacturerName;
@property (nonatomic, readwrite, copy) NSString *productName;
@property (nonatomic, readwrite, copy) NSString *softwareVersion;
@property (nonatomic, readwrite, copy) NSString *buildNumber;
@property (nonatomic, readwrite, strong, nullable) NSDate *buildDate;
@end

@interface OPCServerInfo ()
@property (nonatomic, readwrite, strong) OPCApplicationDescription *application;
@property (nonatomic, readwrite, strong) NSArray<OPCEndpointDescription *> *endpoints;
@property (nonatomic, readwrite, copy, nullable) NSString *serverUri;
@property (nonatomic, readwrite, strong) NSArray<NSString *> *namespaceArray;
@property (nonatomic, readwrite, strong) NSArray<NSString *> *serverArray;
@property (nonatomic, readwrite, strong) OPCBuildInfo *buildInfo;
@property (nonatomic, readwrite, copy) NSString *activeSecurityPolicyUri;
@property (nonatomic, readwrite) OPCMessageSecurityMode activeSecurityMode;
@end

@interface OPCClientStatistics ()
@property (nonatomic, readwrite) uint64_t messagesSent;
@property (nonatomic, readwrite) uint64_t messagesReceived;
@property (nonatomic, readwrite) uint64_t requestsTimedOut;
@property (nonatomic, readwrite) uint64_t subscriptionNotifications;
@property (nonatomic, readwrite) uint64_t connectAttempts;
@property (nonatomic, readwrite) uint64_t reconnects;
@property (nonatomic, readwrite, strong, nullable) NSDate *connectedSince;
@end

// OPCNodeId Implementation

@implementation OPCNodeId

- (instancetype)init {
    return [self initWithNamespace:0 numericId:0];
}

- (instancetype)initWithNamespace:(uint16_t)ns numericId:(uint32_t)numericId {
    self = [super init];
    if (self) {
        _namespaceIndex = ns;
        _type = OPCNodeIdTypeNumeric;
        _identifier = @(numericId);
    }
    return self;
}

- (instancetype)initWithNamespace:(uint16_t)ns stringId:(NSString *)stringId {
    self = [super init];
    if (self) {
        _namespaceIndex = ns;
        _type = OPCNodeIdTypeString;
        _identifier = [stringId copy] ?: @"";
    }
    return self;
}

- (instancetype)initWithNamespace:(uint16_t)ns guidString:(NSString *)guid {
    NSString *canonical = validatedGuidString(guid ?: @"");
    if (!canonical) return nil;
    self = [super init];
    if (self) {
        _namespaceIndex = ns;
        _type = OPCNodeIdTypeGuid;
        _identifier = canonical;
    }
    return self;
}

- (instancetype)initWithNamespace:(uint16_t)ns byteString:(NSData *)bytes {
    self = [super init];
    if (self) {
        _namespaceIndex = ns;
        _type = OPCNodeIdTypeByteString;
        _identifier = [bytes copy] ?: [NSData data];
    }
    return self;
}

- (instancetype)initWithString:(NSString *)nodeIdString {
    OPCNodeId *parsed = [OPCNodeId parseString:nodeIdString error:nil];
    if (!parsed) return [self init];
    switch (parsed.type) {
        case OPCNodeIdTypeNumeric:
            return [self initWithNamespace:parsed.namespaceIndex numericId:[parsed.identifier unsignedIntValue]];
        case OPCNodeIdTypeString:
            return [self initWithNamespace:parsed.namespaceIndex stringId:parsed.identifier];
        case OPCNodeIdTypeGuid:
            // Already validated by parseString:.
            return [self initWithNamespace:parsed.namespaceIndex guidString:parsed.identifier];
        case OPCNodeIdTypeByteString:
            return [self initWithNamespace:parsed.namespaceIndex byteString:parsed.identifier];
    }
    return [self init];
}

static NSError *invalidNodeIdError(NSString * _Nullable text) {
    return bridgeError(OPCUAErrorCodeBadNodeId, [NSString stringWithFormat:
        NSLocalizedString(@"“%@” is not a valid NodeId (expected e.g. ns=2;s=Name or i=85).", @"Bridge error"),
        text ?: @""]);
}

+ (instancetype)parseString:(NSString *)text error:(NSError **)error {
    auto invalid = [&]() -> OPCNodeId * {
        if (error) *error = invalidNodeIdError(text);
        return nil;
    };
    NSString *rest = [text ?: @"" stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    uint16_t ns = 0;
    if ([rest hasPrefix:@"nsu="]) {
        if (error) {
            *error = bridgeError(OPCUAErrorCodeBadNodeId,
                NSLocalizedString(@"A NodeId with a namespace URI (nsu=) needs a connected server to resolve it.", @"Bridge error"));
        }
        return nil;
    }
    if ([rest hasPrefix:@"ns="]) {
        NSRange semi = [rest rangeOfString:@";"];
        if (semi.location == NSNotFound) return invalid();
        NSString *nsText = [rest substringWithRange:NSMakeRange(3, semi.location - 3)];
        NSCharacterSet *nonDigits = NSCharacterSet.decimalDigitCharacterSet.invertedSet;
        if (nsText.length == 0 || nsText.length > 5 || [nsText rangeOfCharacterFromSet:nonDigits].location != NSNotFound) {
            return invalid();
        }
        const NSInteger value = nsText.integerValue;
        if (value > UINT16_MAX) return invalid();
        ns = static_cast<uint16_t>(value);
        rest = [rest substringFromIndex:semi.location + 1];
    }
    // Exactly one "X=" prefix; the identifier itself is taken verbatim.
    if (rest.length < 2 || [rest characterAtIndex:1] != '=') return invalid();
    NSString *identifier = [rest substringFromIndex:2];
    switch ([rest characterAtIndex:0]) {
        case 'i': {
            NSCharacterSet *nonDigits = NSCharacterSet.decimalDigitCharacterSet.invertedSet;
            if (identifier.length == 0 || identifier.length > 10 ||
                [identifier rangeOfCharacterFromSet:nonDigits].location != NSNotFound) return invalid();
            const unsigned long long value = strtoull(identifier.UTF8String, nullptr, 10);
            if (value > UINT32_MAX) return invalid();
            return [[OPCNodeId alloc] initWithNamespace:ns numericId:static_cast<uint32_t>(value)];
        }
        case 's':
            return [[OPCNodeId alloc] initWithNamespace:ns stringId:identifier];
        case 'g':
            return [[OPCNodeId alloc] initWithNamespace:ns guidString:identifier] ?: invalid();
        case 'b': {
            NSData *bytes = [[NSData alloc] initWithBase64EncodedString:identifier options:0];
            return bytes ? [[OPCNodeId alloc] initWithNamespace:ns byteString:bytes] : invalid();
        }
        default:
            return invalid();
    }
}

- (NSString *)toString {
    NSMutableString *result = [NSMutableString string];
    if (_namespaceIndex > 0) {
        [result appendFormat:@"ns=%u;", _namespaceIndex];
    }
    switch (_type) {
        case OPCNodeIdTypeNumeric:
            [result appendFormat:@"i=%@", _identifier];
            break;
        case OPCNodeIdTypeString:
            [result appendFormat:@"s=%@", _identifier];
            break;
        case OPCNodeIdTypeGuid:
            [result appendFormat:@"g=%@", _identifier];
            break;
        case OPCNodeIdTypeByteString: {
            // Base64, matching parseString: and the Swift model.
            NSString *b64 = [_identifier isKindOfClass:[NSData class]]
                ? [(NSData *)_identifier base64EncodedStringWithOptions:0]
                : [_identifier description];
            [result appendFormat:@"b=%@", b64 ?: @""];
            break;
        }
    }
    return result;
}

- (NSString *)description {
    return [self toString];
}

- (BOOL)isNull {
    if (_namespaceIndex != 0) return NO;
    switch (_type) {
        case OPCNodeIdTypeNumeric:
            return [_identifier integerValue] == 0;
        case OPCNodeIdTypeString:
            return [_identifier isKindOfClass:[NSString class]] && [(NSString *)_identifier length] == 0;
        case OPCNodeIdTypeGuid: {
            // Null GUID: only zeros (and separators/braces).
            NSString *s = [_identifier isKindOfClass:[NSString class]] ? (NSString *)_identifier : @"";
            NSCharacterSet *nonZero = [[NSCharacterSet characterSetWithCharactersInString:@"0-{} "] invertedSet];
            return [s rangeOfCharacterFromSet:nonZero].location == NSNotFound;
        }
        case OPCNodeIdTypeByteString:
            return ![_identifier isKindOfClass:[NSData class]] || [(NSData *)_identifier length] == 0;
    }
    return YES;
}

- (BOOL)isEqual:(id)object {
    if (![object isKindOfClass:[OPCNodeId class]]) return NO;
    OPCNodeId *other = (OPCNodeId *)object;
    return _namespaceIndex == other.namespaceIndex &&
           _type == other.type &&
           [_identifier isEqual:other.identifier];
}

- (NSUInteger)hash {
    return _namespaceIndex ^ (NSUInteger)_type ^ [_identifier hash];
}

- (id)copyWithZone:(NSZone *)zone {
    return self;   // immutable
}

+ (OPCNodeId *)rootFolder { return [[OPCNodeId alloc] initWithNamespace:0 numericId:84]; }
+ (OPCNodeId *)objectsFolder { return [[OPCNodeId alloc] initWithNamespace:0 numericId:85]; }
+ (OPCNodeId *)typesFolder { return [[OPCNodeId alloc] initWithNamespace:0 numericId:86]; }
+ (OPCNodeId *)viewsFolder { return [[OPCNodeId alloc] initWithNamespace:0 numericId:87]; }
+ (OPCNodeId *)serverNode { return [[OPCNodeId alloc] initWithNamespace:0 numericId:2253]; }

@end

@implementation OPCExpandedNodeId

- (instancetype)initWithNodeId:(OPCNodeId *)nodeId namespaceUri:(NSString *)namespaceUri serverIndex:(uint32_t)serverIndex {
    self = [super init];
    if (self) {
        _nodeId = nodeId;
        _namespaceUri = namespaceUri.length > 0 ? [namespaceUri copy] : nil;
        _serverIndex = serverIndex;
    }
    return self;
}

- (NSString *)toString {
    NSMutableString *result = [NSMutableString string];
    if (_serverIndex > 0) [result appendFormat:@"svr=%u;", _serverIndex];
    if (_namespaceUri.length > 0) {
        // With nsu= the namespace index of the NodeId is not used.
        [result appendFormat:@"nsu=%@;", _namespaceUri];
        NSString *inner = [_nodeId toString];
        if ([inner hasPrefix:@"ns="]) {
            NSRange semi = [inner rangeOfString:@";"];
            if (semi.location != NSNotFound) inner = [inner substringFromIndex:semi.location + 1];
        }
        [result appendString:inner];
    } else {
        [result appendString:[_nodeId toString]];
    }
    return result;
}

- (NSString *)description { return [self toString]; }

@end

// OPCQualifiedName Implementation

@implementation OPCQualifiedName

- (instancetype)initWithNamespace:(uint16_t)ns name:(NSString *)name {
    self = [super init];
    if (self) {
        _namespaceIndex = ns;
        _name = [name copy] ?: @"";
    }
    return self;
}

- (NSString *)toString {
    if (_namespaceIndex == 0) {
        return _name;
    }
    return [NSString stringWithFormat:@"%u:%@", _namespaceIndex, _name];
}

- (NSString *)description { return [self toString]; }

@end

// OPCLocalizedText Implementation

@implementation OPCLocalizedText

- (instancetype)initWithText:(NSString *)text {
    return [self initWithLocale:@"" text:text];
}

- (instancetype)initWithLocale:(NSString *)locale text:(NSString *)text {
    self = [super init];
    if (self) {
        _locale = [locale copy] ?: @"";
        _text = [text copy] ?: @"";
    }
    return self;
}

- (NSString *)description { return _text; }

@end

// OPCStatusCode Implementation

@implementation OPCStatusCode

- (instancetype)initWithCode:(uint32_t)code {
    self = [super init];
    if (self) {
        _code = code;
    }
    return self;
}

- (BOOL)isGood { return (_code & 0xC0000000) == 0; }
- (BOOL)isUncertain { return (_code & 0xC0000000) == 0x40000000; }
- (BOOL)isBad { return (_code & 0x80000000) != 0; }

- (NSString *)toString {
    return safeNSString(opcua::StatusCode{_code}.toString());
}

- (NSString *)description { return [self toString]; }

+ (OPCStatusCode *)good { return [[OPCStatusCode alloc] initWithCode:0]; }
+ (OPCStatusCode *)badServerNotConnected { return [[OPCStatusCode alloc] initWithCode:0x800D0000]; }
+ (OPCStatusCode *)badNodeIdUnknown { return [[OPCStatusCode alloc] initWithCode:0x80340000]; }
+ (OPCStatusCode *)badTimeout { return [[OPCStatusCode alloc] initWithCode:0x800A0000]; }

@end

// OPCExtensionObject Implementation

@implementation OPCExtensionObject

- (instancetype)initWithTypeId:(OPCNodeId *)typeId body:(NSData *)body {
    return [self initWithTypeId:typeId body:body isXml:NO];
}

- (instancetype)initWithTypeId:(OPCNodeId *)typeId body:(NSData *)body isXml:(BOOL)isXml {
    self = [super init];
    if (self) {
        _typeId = typeId;
        _body = [body copy] ?: [NSData data];
        _isXml = isXml;
    }
    return self;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"ExtensionObject(%@, %lu bytes)",
            [_typeId toString], (unsigned long)_body.length];
}

@end

// OPCVariant Implementation

@implementation OPCVariant

- (instancetype)init {
    return [self initWithValue:nil builtinType:OPCBuiltinTypeVariant isArray:NO];
}

- (instancetype)initWithValue:(id)value builtinType:(OPCBuiltinType)type isArray:(BOOL)isArray {
    self = [super init];
    if (self) {
        _value = [value conformsToProtocol:@protocol(NSCopying)] ? [value copy] : value;
        _builtinType = type;
        _isArray = isArray;
    }
    return self;
}

- (instancetype)initWithArray:(NSArray *)values type:(OPCBuiltinType)type arrayDimensions:(NSArray<NSNumber *> *)arrayDimensions {
    self = [self initWithValue:values ?: @[] builtinType:type isArray:YES];
    if (self) {
        _arrayDimensions = arrayDimensions.count > 1 ? [arrayDimensions copy] : nil;
    }
    return self;
}

- (instancetype)initWithArray:(NSArray *)values type:(OPCBuiltinType)type {
    return [self initWithArray:values type:type arrayDimensions:nil];
}

- (instancetype)initWithExtensionObject:(OPCExtensionObject *)value {
    return [self initWithValue:value builtinType:OPCBuiltinTypeExtensionObject isArray:NO];
}
- (instancetype)initWithBool:(BOOL)value { return [self initWithValue:@(value) builtinType:OPCBuiltinTypeBoolean isArray:NO]; }
- (instancetype)initWithInt32:(int32_t)value { return [self initWithValue:@(value) builtinType:OPCBuiltinTypeInt32 isArray:NO]; }
- (instancetype)initWithUInt32:(uint32_t)value { return [self initWithValue:@(value) builtinType:OPCBuiltinTypeUInt32 isArray:NO]; }
- (instancetype)initWithInt64:(int64_t)value { return [self initWithValue:@(value) builtinType:OPCBuiltinTypeInt64 isArray:NO]; }
- (instancetype)initWithUInt64:(uint64_t)value { return [self initWithValue:@(value) builtinType:OPCBuiltinTypeUInt64 isArray:NO]; }
- (instancetype)initWithFloat:(float)value { return [self initWithValue:@(value) builtinType:OPCBuiltinTypeFloat isArray:NO]; }
- (instancetype)initWithDouble:(double)value { return [self initWithValue:@(value) builtinType:OPCBuiltinTypeDouble isArray:NO]; }
- (instancetype)initWithString:(NSString *)value { return [self initWithValue:value builtinType:OPCBuiltinTypeString isArray:NO]; }
- (instancetype)initWithDate:(NSDate *)value { return [self initWithValue:value builtinType:OPCBuiltinTypeDateTime isArray:NO]; }
- (instancetype)initWithNodeId:(OPCNodeId *)value { return [self initWithValue:value builtinType:OPCBuiltinTypeNodeId isArray:NO]; }
- (instancetype)initWithData:(NSData *)value { return [self initWithValue:value builtinType:OPCBuiltinTypeByteString isArray:NO]; }

- (OPCExtensionObject *)extensionObjectValue {
    return [_value isKindOfClass:[OPCExtensionObject class]] ? _value : nil;
}
- (BOOL)boolValue { return [_value respondsToSelector:@selector(boolValue)] ? [_value boolValue] : NO; }
- (int32_t)int32Value { return [_value respondsToSelector:@selector(intValue)] ? [_value intValue] : 0; }
- (uint32_t)uint32Value { return [_value respondsToSelector:@selector(unsignedIntValue)] ? [_value unsignedIntValue] : 0; }
- (int64_t)int64Value { return [_value respondsToSelector:@selector(longLongValue)] ? [_value longLongValue] : 0; }
- (uint64_t)uint64Value { return [_value respondsToSelector:@selector(unsignedLongLongValue)] ? [_value unsignedLongLongValue] : 0; }
- (float)floatValue { return [_value respondsToSelector:@selector(floatValue)] ? [_value floatValue] : 0; }
- (double)doubleValue { return [_value respondsToSelector:@selector(doubleValue)] ? [_value doubleValue] : 0; }
- (NSString *)stringValue { return [_value isKindOfClass:[NSString class]] ? _value : [_value description]; }
- (NSDate *)dateValue { return [_value isKindOfClass:[NSDate class]] ? _value : nil; }
- (OPCNodeId *)nodeIdValue { return [_value isKindOfClass:[OPCNodeId class]] ? _value : nil; }
- (NSData *)dataValue { return [_value isKindOfClass:[NSData class]] ? _value : nil; }
- (NSArray *)arrayValue { return [_value isKindOfClass:[NSArray class]] ? _value : nil; }

- (NSString *)toString {
    if (_value == nil) return @"(null)";
    if ([_value isKindOfClass:[NSNumber class]]) {
        return [_value stringValue];
    }
    return [_value description];
}

- (NSString *)description { return [self toString]; }

- (BOOL)isEmpty { return _value == nil; }

@end

// OPCDataValue Implementation

@implementation OPCDataValue

- (BOOL)hasValue { return _value != nil && ![_value isEmpty]; }
- (BOOL)isGood { return _status == nil || [_status isGood]; }

@end

@implementation OPCReferenceDescription
@end

@implementation OPCBrowseDescription

- (instancetype)initWithNodeId:(OPCNodeId *)nodeId {
    self = [super init];
    if (self) {
        _nodeId = nodeId;
        _browseDirection = OPCBrowseDirectionForward;
        _includeSubtypes = YES;
        _nodeClassMask = OPCNodeClassUnspecified;
        _resultMask = 0x3F;
    }
    return self;
}

@end

@implementation OPCBrowseResult
@end

@implementation OPCBrowsePathResult
@end

// OPCNodeInfo Implementation

@implementation OPCNodeInfo

- (instancetype)initVariableWithNodeId:(OPCNodeId *)nodeId
                           accessLevel:(NSNumber *)accessLevel
                       userAccessLevel:(NSNumber *)userAccessLevel {
    self = [super init];
    if (self) {
        _nodeId = nodeId;
        _nodeClass = OPCNodeClassVariable;
        _browseName = [[OPCQualifiedName alloc] initWithNamespace:nodeId.namespaceIndex name:@""];
        _displayName = [[OPCLocalizedText alloc] initWithLocale:@"" text:@""];
        _accessLevel = accessLevel;
        _userAccessLevel = userAccessLevel;
    }
    return self;
}

- (BOOL)hasUserAccessLevel { return _userAccessLevel != nil; }

/// AccessLevel AND UserAccessLevel; AccessLevel alone without the latter
/// (a server that does not report it, or the old simulation path).
- (uint8_t)effectiveAccessLevel {
    const uint8_t access = _accessLevel.unsignedCharValue;
    return _userAccessLevel ? (access & _userAccessLevel.unsignedCharValue) : access;
}

- (BOOL)isReadable { return ([self effectiveAccessLevel] & 0x01) != 0; }
- (BOOL)isWritable { return ([self effectiveAccessLevel] & 0x02) != 0; }
- (BOOL)isWritableByAccessLevel { return (_accessLevel.unsignedCharValue & 0x02) != 0; }

- (NSString *)nodeClassString {
    switch (_nodeClass) {
        case OPCNodeClassObject: return @"Object";
        case OPCNodeClassVariable: return @"Variable";
        case OPCNodeClassMethod: return @"Method";
        case OPCNodeClassObjectType: return @"ObjectType";
        case OPCNodeClassVariableType: return @"VariableType";
        case OPCNodeClassReferenceType: return @"ReferenceType";
        case OPCNodeClassDataType: return @"DataType";
        case OPCNodeClassView: return @"View";
        default: return @"Unknown";
    }
}

@end

@implementation OPCArgument
@end

@implementation OPCMethodInfo
@end

@implementation OPCCallMethodResult

- (BOOL)isGood { return _status == nil || [_status isGood]; }

@end

@implementation OPCSubscriptionParameters

+ (OPCSubscriptionParameters *)defaultParameters {
    OPCSubscriptionParameters *params = [[OPCSubscriptionParameters alloc] init];
    params.publishingInterval = 500.0;
    params.lifetimeCount = 10000;
    params.maxKeepAliveCount = 10;
    params.maxNotificationsPerPublish = 0;
    params.publishingEnabled = YES;
    params.priority = 0;
    return params;
}

@end

@implementation OPCSubscriptionResult
@end

@implementation OPCDataChangeFilter

+ (OPCDataChangeFilter *)defaultFilter {
    OPCDataChangeFilter *f = [[OPCDataChangeFilter alloc] init];
    f.trigger = OPCDataChangeTriggerStatusValue;
    f.deadbandType = OPCDeadbandTypeNone;
    f.deadbandValue = 0;
    return f;
}

@end

@implementation OPCMonitoringParameters

+ (OPCMonitoringParameters *)defaultParameters {
    OPCMonitoringParameters *params = [[OPCMonitoringParameters alloc] init];
    params.clientHandle = 0;
    params.samplingInterval = 250.0;
    params.queueSize = 1;
    params.discardOldest = YES;
    params.filter = nil;
    params.monitoringMode = OPCMonitoringModeReporting;
    return params;
}

@end

@implementation OPCFilterIssue
@end

@implementation OPCMonitoredItemResult

- (BOOL)isGood { return _status == nil || [_status isGood]; }

@end

@implementation OPCDataChangeNotification
@end

@implementation OPCEventNotification
@end

@implementation OPCHistoryReadResult
@end

@implementation OPCHistoryEventsResult
@end

@implementation OPCHistoryCancelToken {
    opcua::HistoryCancelToken _flag;
}

- (instancetype)init {
    if ((self = [super init])) _flag = std::make_shared<std::atomic<bool>>(false);
    return self;
}

- (BOOL)isCancelled {
    return _flag->load(std::memory_order_relaxed);
}

- (void)cancel {
    _flag->store(true, std::memory_order_relaxed);
}

- (opcua::HistoryCancelToken)nativeToken {
    return _flag;
}
@end

@implementation OPCSessionEvent
@end

@implementation OPCSubscriptionStatusEvent
@end

@implementation OPCLogEntry
@end

@implementation OPCUserTokenPolicy
@end

@implementation OPCEndpointDescription

- (NSString *)securityModeString {
    switch (_securityMode) {
        case OPCMessageSecurityModeNone: return @"None";
        case OPCMessageSecurityModeSign: return @"Sign";
        case OPCMessageSecurityModeSignAndEncrypt: return @"SignAndEncrypt";
        default: return @"Invalid";
    }
}

- (BOOL)supportsTokenType:(OPCUserTokenType)type {
    for (OPCUserTokenPolicy *policy in _userIdentityTokens) {
        if (policy.tokenType == type) return YES;
    }
    return NO;
}

- (BOOL)supportsAnonymous { return [self supportsTokenType:OPCUserTokenTypeAnonymous]; }
- (BOOL)supportsUserPassword { return [self supportsTokenType:OPCUserTokenTypeUserName]; }
- (BOOL)supportsCertificate { return [self supportsTokenType:OPCUserTokenTypeCertificate]; }

@end

@implementation OPCApplicationDescription
@end

@implementation OPCServerOnNetwork
@end

@implementation OPCBuildInfo
@end

@implementation OPCServerInfo
@end

@implementation OPCClientConfig

+ (OPCClientConfig *)defaultConfig {
    OPCClientConfig *config = [[OPCClientConfig alloc] init];
    config.connectTimeout = 5000;
    config.requestTimeout = 10000;
    config.secureChannelLifetime = 600000;
    config.sessionTimeout = 1200000;
    config.securityMode = OPCMessageSecurityModeNone;
    config.authType = OPCUserTokenTypeAnonymous;
    return config;
}

@end

@implementation OPCClientStatistics
@end

// Converters C++ → ObjC (one per type, used by every call path)

static OPCLocalizedText *objcLocalizedText(const opcua::LocalizedText& lt) {
    return [[OPCLocalizedText alloc] initWithLocale:safeNSString(lt.locale) text:safeNSString(lt.text)];
}

static OPCQualifiedName *objcQualifiedName(const opcua::QualifiedName& qn) {
    return [[OPCQualifiedName alloc] initWithNamespace:qn.namespaceIndex name:safeNSString(qn.name)];
}

static OPCExpandedNodeId *objcExpandedNodeId(const opcua::ExpandedNodeId& e) {
    return [[OPCExpandedNodeId alloc] initWithNodeId:objcNodeIdFromNative(e.nodeId)
                                        namespaceUri:safeNSString(e.namespaceUri)
                                         serverIndex:e.serverIndex];
}

static NSArray<NSNumber *> * _Nullable objcDimensions(const std::vector<uint32_t>& dims) {
    if (dims.size() < 2) return nil;
    NSMutableArray<NSNumber *> *out = [NSMutableArray arrayWithCapacity:dims.size()];
    for (uint32_t d : dims) [out addObject:@(d)];
    return out;
}

/// Element types a typed array keeps (OPCBuiltinType has no XmlElement,
/// DataValue or DiagnosticInfo; those stay Variant[]).
static bool isBridgedElementType(opcua::BuiltinTypeId type) {
    const auto raw = static_cast<int>(type);
    return (raw >= 1 && raw <= 15) || (raw >= 17 && raw <= 22);
}

static OPCVariant *objcVariantFromNative(const opcua::Variant& variant);

/// The ObjC scalar of one element (see OPCVariant), NSNull when empty.
static id objcScalarValue(const opcua::Variant& element) {
    return objcVariantFromNative(element).value ?: [NSNull null];
}

static OPCVariant *objcVariantFromNative(const opcua::Variant& variant) {
    if (variant.isEmpty()) return [[OPCVariant alloc] init];
    NSArray<NSNumber *> *dims = objcDimensions(variant.arrayDimensions());

    auto array = [&](NSArray *elements, OPCBuiltinType type) {
        return [[OPCVariant alloc] initWithArray:elements type:type arrayDimensions:dims];
    };
    auto numbers = [&]<typename T>(const std::vector<T>& vec, OPCBuiltinType type) {
        NSMutableArray *a = [NSMutableArray arrayWithCapacity:vec.size()];
        for (const T& x : vec) [a addObject:@(x)];
        return array(a, type);
    };

    if (variant.isArray()) {
        if (variant.is<std::vector<bool>>()) {
            const auto& vec = variant.get<std::vector<bool>>();
            NSMutableArray *a = [NSMutableArray arrayWithCapacity:vec.size()];
            for (bool x : vec) [a addObject:@(x)];
            return array(a, OPCBuiltinTypeBoolean);
        }
        if (variant.is<std::vector<int8_t>>()) return numbers(variant.get<std::vector<int8_t>>(), OPCBuiltinTypeSByte);
        if (variant.is<std::vector<uint8_t>>()) return numbers(variant.get<std::vector<uint8_t>>(), OPCBuiltinTypeByte);
        if (variant.is<std::vector<int16_t>>()) return numbers(variant.get<std::vector<int16_t>>(), OPCBuiltinTypeInt16);
        if (variant.is<std::vector<uint16_t>>()) return numbers(variant.get<std::vector<uint16_t>>(), OPCBuiltinTypeUInt16);
        if (variant.is<std::vector<int32_t>>()) return numbers(variant.get<std::vector<int32_t>>(), OPCBuiltinTypeInt32);
        if (variant.is<std::vector<uint32_t>>()) return numbers(variant.get<std::vector<uint32_t>>(), OPCBuiltinTypeUInt32);
        if (variant.is<std::vector<int64_t>>()) return numbers(variant.get<std::vector<int64_t>>(), OPCBuiltinTypeInt64);
        if (variant.is<std::vector<uint64_t>>()) return numbers(variant.get<std::vector<uint64_t>>(), OPCBuiltinTypeUInt64);
        if (variant.is<std::vector<float>>()) return numbers(variant.get<std::vector<float>>(), OPCBuiltinTypeFloat);
        if (variant.is<std::vector<double>>()) return numbers(variant.get<std::vector<double>>(), OPCBuiltinTypeDouble);
        if (variant.is<std::vector<std::string>>()) {
            const auto& vec = variant.get<std::vector<std::string>>();
            NSMutableArray *a = [NSMutableArray arrayWithCapacity:vec.size()];
            for (const auto& s : vec) [a addObject:safeNSString(s)];
            return array(a, OPCBuiltinTypeString);
        }
        if (variant.is<std::vector<opcua::DateTime>>()) {
            const auto& vec = variant.get<std::vector<opcua::DateTime>>();
            NSMutableArray *a = [NSMutableArray arrayWithCapacity:vec.size()];
            for (const auto& t : vec) [a addObject:objcDateValue(t)];
            return array(a, OPCBuiltinTypeDateTime);
        }
        if (variant.is<std::vector<opcua::NodeId>>()) {
            const auto& vec = variant.get<std::vector<opcua::NodeId>>();
            NSMutableArray *a = [NSMutableArray arrayWithCapacity:vec.size()];
            for (const auto& n : vec) [a addObject:objcNodeIdFromNative(n)];
            return array(a, OPCBuiltinTypeNodeId);
        }
        if (variant.is<std::vector<opcua::Variant>>()) {
            const auto& vec = variant.get<std::vector<opcua::Variant>>();
            NSMutableArray *a = [NSMutableArray arrayWithCapacity:vec.size()];
            auto elementType = variant.arrayElementType();
            if (!elementType) {
                // Built in C++ without a type: ExtensionObject[] when every
                // element is one (as on the wire), else Variant[].
                bool allExt = !vec.empty();
                for (const auto& el : vec) allExt = allExt && el.is<opcua::ExtensionObject>();
                elementType = allExt ? opcua::BuiltinTypeId::ExtensionObject : opcua::BuiltinTypeId::Variant;
            }
            if (*elementType != opcua::BuiltinTypeId::Variant && isBridgedElementType(*elementType)) {
                // Typed array (DateTime[], Guid[], LocalizedText[], NodeId[] …):
                // plain element values, so writing it back keeps the type.
                for (const auto& el : vec) [a addObject:objcScalarValue(el)];
                return array(a, static_cast<OPCBuiltinType>(*elementType));
            }
            for (const auto& el : vec) [a addObject:objcVariantFromNative(el)];
            return array(a, OPCBuiltinTypeVariant);
        }
        // No other array alternative exists; keep it visible as text.
        return [[OPCVariant alloc] initWithValue:safeNSString(variant.toString())
                                     builtinType:OPCBuiltinTypeString isArray:NO];
    }

    auto scalar = [](id value, OPCBuiltinType type) {
        return [[OPCVariant alloc] initWithValue:value builtinType:type isArray:NO];
    };
    if (variant.is<bool>()) return scalar(@(variant.get<bool>()), OPCBuiltinTypeBoolean);
    if (variant.is<int8_t>()) return scalar(@(variant.get<int8_t>()), OPCBuiltinTypeSByte);
    if (variant.is<uint8_t>()) return scalar(@(variant.get<uint8_t>()), OPCBuiltinTypeByte);
    if (variant.is<int16_t>()) return scalar(@(variant.get<int16_t>()), OPCBuiltinTypeInt16);
    if (variant.is<uint16_t>()) return scalar(@(variant.get<uint16_t>()), OPCBuiltinTypeUInt16);
    if (variant.is<int32_t>()) return scalar(@(variant.get<int32_t>()), OPCBuiltinTypeInt32);
    if (variant.is<uint32_t>()) return scalar(@(variant.get<uint32_t>()), OPCBuiltinTypeUInt32);
    if (variant.is<int64_t>()) return scalar(@(variant.get<int64_t>()), OPCBuiltinTypeInt64);
    if (variant.is<uint64_t>()) return scalar(@(variant.get<uint64_t>()), OPCBuiltinTypeUInt64);
    if (variant.is<float>()) return scalar(@(variant.get<float>()), OPCBuiltinTypeFloat);
    if (variant.is<double>()) return scalar(@(variant.get<double>()), OPCBuiltinTypeDouble);
    if (variant.is<std::string>()) return scalar(safeNSString(variant.get<std::string>()), OPCBuiltinTypeString);
    if (variant.is<opcua::DateTime>()) return scalar(objcDateValue(variant.get<opcua::DateTime>()), OPCBuiltinTypeDateTime);
    if (variant.is<opcua::Guid>()) return scalar(canonicalGuidString(variant.get<opcua::Guid>()), OPCBuiltinTypeGuid);
    if (variant.is<opcua::Variant::ByteString>()) {
        const auto& bytes = variant.get<opcua::Variant::ByteString>().data;
        return scalar([NSData dataWithBytes:bytes.data() length:bytes.size()], OPCBuiltinTypeByteString);
    }
    if (variant.is<opcua::NodeId>()) return scalar(objcNodeIdFromNative(variant.get<opcua::NodeId>()), OPCBuiltinTypeNodeId);
    if (variant.is<opcua::ExpandedNodeId>()) {
        return scalar(objcExpandedNodeId(variant.get<opcua::ExpandedNodeId>()), OPCBuiltinTypeExpandedNodeId);
    }
    if (variant.is<opcua::StatusCode>()) return scalar(@(variant.get<opcua::StatusCode>().code), OPCBuiltinTypeStatusCode);
    if (variant.is<opcua::QualifiedName>()) {
        return scalar(objcQualifiedName(variant.get<opcua::QualifiedName>()), OPCBuiltinTypeQualifiedName);
    }
    if (variant.is<opcua::LocalizedText>()) {
        return scalar(objcLocalizedText(variant.get<opcua::LocalizedText>()), OPCBuiltinTypeLocalizedText);
    }
    if (variant.is<opcua::ExtensionObject>()) {
        const auto& eo = variant.get<opcua::ExtensionObject>();
        OPCExtensionObject *obj = [[OPCExtensionObject alloc]
            initWithTypeId:objcNodeIdFromNative(eo.typeId)
                      body:[NSData dataWithBytes:eo.body.data() length:eo.body.size()]
                     isXml:eo.isXml];
        return scalar(obj, OPCBuiltinTypeExtensionObject);
    }
    return scalar(safeNSString(variant.toString()), OPCBuiltinTypeString);
}

static OPCDataValue *objcDataValueFromNative(const opcua::DataValue& native) {
    OPCDataValue *dataValue = [[OPCDataValue alloc] init];
    dataValue.value = objcVariantFromNative(native.value);
    dataValue.status = [[OPCStatusCode alloc] initWithCode:native.status.code];
    dataValue.sourceTimestamp = objcDate(native.sourceTimestamp);
    dataValue.serverTimestamp = objcDate(native.serverTimestamp);
    dataValue.sourcePicoseconds = native.sourcePicoseconds;
    dataValue.serverPicoseconds = native.serverPicoseconds;
    return dataValue;
}

static OPCReferenceDescription *objcReferenceFromNative(const opcua::ReferenceDescription& ref) {
    OPCReferenceDescription *refDesc = [[OPCReferenceDescription alloc] init];
    refDesc.referenceTypeId = objcNodeIdFromNative(ref.referenceTypeId);
    refDesc.isForward = ref.isForward;
    refDesc.nodeId = objcNodeIdFromNative(ref.nodeId.nodeId);
    refDesc.namespaceUri = safeNSString(ref.nodeId.namespaceUri);
    refDesc.serverIndex = ref.nodeId.serverIndex;
    refDesc.browseName = objcQualifiedName(ref.browseName);
    refDesc.displayName = objcLocalizedText(ref.displayName);
    refDesc.nodeClass = static_cast<OPCNodeClass>(ref.nodeClass);
    if (!ref.typeDefinition.nodeId.isNull()) {
        refDesc.typeDefinition = objcNodeIdFromNative(ref.typeDefinition.nodeId);
    }
    return refDesc;
}

static OPCBrowseResult *objcBrowseResultFromNative(const opcua::BrowseResult& native) {
    OPCBrowseResult *result = [[OPCBrowseResult alloc] init];
    result.status = [[OPCStatusCode alloc] initWithCode:native.status.code];
    if (!native.continuationPoint.empty()) {
        result.continuationPoint = [NSData dataWithBytes:native.continuationPoint.data()
                                                  length:native.continuationPoint.size()];
    }
    NSMutableArray *references = [NSMutableArray arrayWithCapacity:native.references.size()];
    for (const auto& ref : native.references) [references addObject:objcReferenceFromNative(ref)];
    result.references = references;
    result.truncated = native.truncated;
    return result;
}

static OPCUserTokenPolicy *objcTokenPolicyFromNative(const opcua::UserTokenPolicy& token) {
    OPCUserTokenPolicy *policy = [[OPCUserTokenPolicy alloc] init];
    policy.policyId = safeNSString(token.policyId);
    policy.tokenType = static_cast<OPCUserTokenType>(token.tokenType);
    policy.issuedTokenType = token.issuedTokenType.empty() ? nil : safeNSString(token.issuedTokenType);
    policy.issuerEndpointUrl = token.issuerEndpointUrl.empty() ? nil : safeNSString(token.issuerEndpointUrl);
    policy.securityPolicyUri = token.securityPolicyUri.empty() ? nil : safeNSString(token.securityPolicyUri);
    return policy;
}

static OPCApplicationDescription *objcApplicationFromNative(const opcua::ApplicationDescription& app) {
    OPCApplicationDescription *desc = [[OPCApplicationDescription alloc] init];
    desc.applicationUri = safeNSString(app.applicationUri);
    desc.productUri = safeNSString(app.productUri);
    desc.applicationName = objcLocalizedText(app.applicationName);
    desc.applicationType = app.applicationType;
    desc.gatewayServerUri = app.gatewayServerUri.empty() ? nil : safeNSString(app.gatewayServerUri);
    desc.discoveryProfileUri = app.discoveryProfileUri.empty() ? nil : safeNSString(app.discoveryProfileUri);
    NSMutableArray *urls = [NSMutableArray arrayWithCapacity:app.discoveryUrls.size()];
    for (const auto& url : app.discoveryUrls) [urls addObject:safeNSString(url)];
    desc.discoveryUrls = urls;
    return desc;
}

static OPCEndpointDescription *objcEndpointFromNative(const opcua::EndpointDescription& ep) {
    OPCEndpointDescription *endpoint = [[OPCEndpointDescription alloc] init];
    endpoint.endpointUrl = safeNSString(ep.endpointUrl);
    endpoint.serverDescription = ep.serverDescription.empty() ? nil : safeNSString(ep.serverDescription);
    if (!ep.serverCertificate.empty()) {
        endpoint.serverCertificate = [NSData dataWithBytes:ep.serverCertificate.data()
                                                    length:ep.serverCertificate.size()];
    }
    endpoint.securityMode = static_cast<OPCMessageSecurityMode>(ep.securityMode);
    endpoint.securityPolicyUri = safeNSString(ep.securityPolicyUri);
    endpoint.transportProfileUri = ep.transportProfileUri.empty() ? nil : safeNSString(ep.transportProfileUri);
    endpoint.securityLevel = ep.securityLevel;
    endpoint.serverApplicationUri = ep.serverApplicationUri.empty() ? nil : safeNSString(ep.serverApplicationUri);
    NSMutableArray *tokens = [NSMutableArray arrayWithCapacity:ep.userIdentityTokens.size()];
    for (const auto& token : ep.userIdentityTokens) [tokens addObject:objcTokenPolicyFromNative(token)];
    endpoint.userIdentityTokens = tokens;
    return endpoint;
}

static NSArray<NSString *> *objcStrings(const std::vector<std::string>& strings) {
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:strings.size()];
    for (const auto& s : strings) [out addObject:safeNSString(s)];
    return out;
}

static NSArray<NSNumber *> * _Nullable objcUInt32Array(const std::optional<std::vector<uint32_t>>& values) {
    if (!values || values->empty()) return nil;
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:values->size()];
    for (uint32_t v : *values) [out addObject:@(v)];
    return out;
}

template <typename T>
static NSNumber * _Nullable objcNumber(const std::optional<T>& value) {
    return value ? @(*value) : nil;
}

static OPCNodeInfo *objcNodeInfoFromNative(const opcua::NodeInfo& info) {
    OPCNodeInfo *nodeInfo = [[OPCNodeInfo alloc] init];
    nodeInfo.nodeId = objcNodeIdFromNative(info.nodeId);
    nodeInfo.nodeClass = static_cast<OPCNodeClass>(info.nodeClass);
    nodeInfo.browseName = objcQualifiedName(info.browseName);
    nodeInfo.displayName = objcLocalizedText(info.displayName);
    if (info.description) nodeInfo.nodeDescription = objcLocalizedText(*info.description);
    nodeInfo.writeMask = objcNumber(info.writeMask);
    nodeInfo.userWriteMask = objcNumber(info.userWriteMask);
    if (info.value) nodeInfo.value = objcDataValueFromNative(*info.value);
    if (info.dataType) nodeInfo.dataType = objcNodeIdFromNative(*info.dataType);
    nodeInfo.valueRank = objcNumber(info.valueRank);
    nodeInfo.arrayDimensions = objcUInt32Array(info.arrayDimensions);
    nodeInfo.accessLevel = objcNumber(info.accessLevel);
    nodeInfo.userAccessLevel = objcNumber(info.userAccessLevel);
    nodeInfo.minimumSamplingInterval = objcNumber(info.minimumSamplingInterval);
    nodeInfo.historizing = objcNumber(info.historizing);
    nodeInfo.executable = objcNumber(info.executable);
    nodeInfo.userExecutable = objcNumber(info.userExecutable);
    nodeInfo.isAbstract = objcNumber(info.isAbstract);
    nodeInfo.symmetric = objcNumber(info.symmetric);
    if (info.inverseName) nodeInfo.inverseName = objcLocalizedText(*info.inverseName);
    nodeInfo.eventNotifier = objcNumber(info.eventNotifier);
    nodeInfo.containsNoLoops = objcNumber(info.containsNoLoops);
    return nodeInfo;
}

static OPCArgument *objcArgumentFromNative(const opcua::Argument& arg) {
    OPCArgument *argument = [[OPCArgument alloc] init];
    argument.name = safeNSString(arg.name);
    argument.dataType = objcNodeIdFromNative(arg.dataType);
    argument.valueRank = arg.valueRank;
    if (!arg.arrayDimensions.empty()) {
        argument.arrayDimensions = objcUInt32Array(arg.arrayDimensions);
    }
    if (!arg.description.text.empty()) argument.argumentDescription = objcLocalizedText(arg.description);
    return argument;
}

static OPCSubscriptionResult *objcSubscriptionFromNative(const opcua::SubscriptionInfo& info) {
    OPCSubscriptionResult *result = [[OPCSubscriptionResult alloc] init];
    result.subscriptionId = info.subscriptionId;
    result.requestedPublishingInterval = info.requested.publishingInterval;
    result.requestedLifetimeCount = info.requested.lifetimeCount;
    result.requestedMaxKeepAliveCount = info.requested.maxKeepAliveCount;
    result.maxNotificationsPerPublish = info.requested.maxNotificationsPerPublish;
    result.publishingEnabled = info.requested.publishingEnabled;
    result.priority = info.requested.priority;
    result.revisedPublishingInterval = info.revisedPublishingInterval;
    result.revisedLifetimeCount = info.revisedLifetimeCount;
    result.revisedMaxKeepAliveCount = info.revisedMaxKeepAliveCount;
    return result;
}

static OPCMonitoredItemResult *objcMonitoredItemFromNative(const opcua::MonitoredItemCreateResult& native,
                                                           uint32_t clientHandle) {
    OPCMonitoredItemResult *result = [[OPCMonitoredItemResult alloc] init];
    result.status = [[OPCStatusCode alloc] initWithCode:native.status.code];
    result.monitoredItemId = native.monitoredItemId;
    result.clientHandle = clientHandle;
    result.revisedSamplingInterval = native.revisedSamplingInterval;
    result.revisedQueueSize = native.revisedQueueSize;
    NSMutableArray *issues = [NSMutableArray arrayWithCapacity:native.filterIssues.size()];
    for (const auto& issue : native.filterIssues) {
        OPCFilterIssue *objc = [[OPCFilterIssue alloc] init];
        objc.operand = safeNSString(issue.operand);
        objc.status = [[OPCStatusCode alloc] initWithCode:issue.status.code];
        [issues addObject:objc];
    }
    result.filterIssues = issues;
    return result;
}

static OPCDataChangeNotification *objcDataChangeFromNative(const opcua::DataChangeNotification& native) {
    OPCDataChangeNotification *notification = [[OPCDataChangeNotification alloc] init];
    notification.clientHandle = native.clientHandle;
    notification.nodeId = objcNodeIdFromNative(native.nodeId);
    notification.value = objcDataValueFromNative(native.value);
    notification.timestamp = objcDate(native.timestamp)
        ?: notification.value.sourceTimestamp ?: notification.value.serverTimestamp ?: [NSDate date];
    return notification;
}

static OPCEventNotification *objcEventFromNative(const opcua::EventNotification& native) {
    OPCEventNotification *event = [[OPCEventNotification alloc] init];
    event.clientHandle = native.clientHandle;
    event.sourceNode = objcNodeIdFromNative(native.sourceNode);
    event.eventType = safeNSString(native.eventType);
    event.message = safeNSString(native.message);
    event.severity = native.severity;
    NSDate *time = objcDate(native.timestamp);
    event.hasTimestamp = time != nil;
    event.timestamp = time ?: [NSDate date];
    NSMutableDictionary<NSString *, OPCVariant *> *fields =
        [NSMutableDictionary dictionaryWithCapacity:native.eventFields.size()];
    for (const auto& field : native.eventFields) {
        fields[safeNSString(field.fieldName)] = objcVariantFromNative(field.value);
    }
    event.eventFields = fields;
    // A&C: surface the condition + event identity for Ack/Confirm.
    if (!native.conditionId.isNull()) event.conditionId = objcNodeIdFromNative(native.conditionId);
    if (!native.eventId.empty()) {
        event.eventId = [NSData dataWithBytes:native.eventId.data() length:native.eventId.size()];
    }
    return event;
}

static OPCSessionEvent *objcSessionEventFromNative(const opcua::SessionEvent& native) {
    OPCSessionEvent *event = [[OPCSessionEvent alloc] init];
    event.kind = static_cast<OPCSessionEventKind>(native.kind);
    event.status = [[OPCStatusCode alloc] initWithCode:native.status.code];
    event.attempt = native.attempt;
    event.nextRetryMs = native.nextRetryMs;
    event.willRetry = native.willRetry;
    NSMutableArray *dropped = [NSMutableArray arrayWithCapacity:native.droppedSubscriptionIds.size()];
    for (uint32_t id : native.droppedSubscriptionIds) [dropped addObject:@(id)];
    event.droppedSubscriptionIds = dropped;
    event.message = safeNSString(native.message);
    return event;
}

static OPCSubscriptionStatusEvent *objcSubscriptionStatusFromNative(const opcua::SubscriptionStatusEvent& native) {
    OPCSubscriptionStatusEvent *event = [[OPCSubscriptionStatusEvent alloc] init];
    event.subscriptionId = native.subscriptionId;
    event.status = [[OPCStatusCode alloc] initWithCode:native.status.code];
    event.lost = native.lost;
    event.reason = safeNSString(native.reason);
    return event;
}

static NSArray<OPCLogEntry *> *objcLogEntries(const std::vector<opcua::LogEntry>& entries) {
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:entries.size()];
    for (const auto& entry : entries) {
        OPCLogEntry *objc = [[OPCLogEntry alloc] init];
        objc.sequence = entry.sequence;
        objc.timestamp = objcDateValue(entry.timestamp);
        objc.level = static_cast<OPCLogLevel>(entry.level);
        objc.category = static_cast<OPCLogCategory>(entry.category);
        objc.message = safeNSString(entry.message);
        [out addObject:objc];
    }
    return out;
}

// Converters ObjC → C++ (writes, method arguments, history updates, filters)

using NativeVariant = std::expected<opcua::Variant, NSString *>;

static NSString *builtinTypeName(OPCBuiltinType type) {
    switch (type) {
        case OPCBuiltinTypeBoolean: return @"Boolean";
        case OPCBuiltinTypeSByte: return @"SByte";
        case OPCBuiltinTypeByte: return @"Byte";
        case OPCBuiltinTypeInt16: return @"Int16";
        case OPCBuiltinTypeUInt16: return @"UInt16";
        case OPCBuiltinTypeInt32: return @"Int32";
        case OPCBuiltinTypeUInt32: return @"UInt32";
        case OPCBuiltinTypeInt64: return @"Int64";
        case OPCBuiltinTypeUInt64: return @"UInt64";
        case OPCBuiltinTypeFloat: return @"Float";
        case OPCBuiltinTypeDouble: return @"Double";
        case OPCBuiltinTypeString: return @"String";
        case OPCBuiltinTypeDateTime: return @"DateTime";
        case OPCBuiltinTypeGuid: return @"Guid";
        case OPCBuiltinTypeByteString: return @"ByteString";
        case OPCBuiltinTypeNodeId: return @"NodeId";
        case OPCBuiltinTypeExpandedNodeId: return @"ExpandedNodeId";
        case OPCBuiltinTypeStatusCode: return @"StatusCode";
        case OPCBuiltinTypeQualifiedName: return @"QualifiedName";
        case OPCBuiltinTypeLocalizedText: return @"LocalizedText";
        case OPCBuiltinTypeExtensionObject: return @"ExtensionObject";
        case OPCBuiltinTypeVariant: return @"Variant";
    }
    return [NSString stringWithFormat:@"%ld", (long)type];
}

static NSString *mismatch(id value, OPCBuiltinType type) {
    return [NSString stringWithFormat:
        NSLocalizedString(@"“%@” cannot be written as %@.", @"Bridge error: value, data type"),
        value ?: @"", builtinTypeName(type)];
}

/// Integer in [min, max] from an NSNumber (no silent wrap-around, no
/// truncation). The range check runs on integers: double(INT64_MAX) rounds up
/// to 2^63, so a double comparison would let 2^63 through and wrap it.
template <typename T>
static std::expected<T, NSString *> integerValue(id value, OPCBuiltinType type) {
    if (![value isKindOfClass:[NSNumber class]]) return std::unexpected(mismatch(value, type));
    NSNumber *n = value;
    auto outOfRange = [&] {
        return std::unexpected([NSString stringWithFormat:
            NSLocalizedString(@"%@ is out of range for %@.", @"Bridge error: value, data type"),
            n, builtinTypeName(type)]);
    };
    const char *objcType = n.objCType;
    const char kind = objcType ? objcType[0] : 0;
    if (kind == 'd' || kind == 'f') {
        // Floating input: only exact integers. 2^digits is exactly
        // representable, so [-2^digits, 2^digits) is the exact signed range.
        const double d = n.doubleValue;
        if (!std::isfinite(d) || d != std::trunc(d)) return std::unexpected(mismatch(value, type));
        const double limit = std::ldexp(1.0, std::numeric_limits<T>::digits);
        const double lower = std::is_signed_v<T> ? -limit : 0.0;
        if (d < lower || d >= limit) return outOfRange();
        return static_cast<T>(d);
    }
    if (kind == 'Q' || kind == 'L' || kind == 'I' || kind == 'S' || kind == 'C') {
        const unsigned long long u = n.unsignedLongLongValue;
        if (!std::in_range<T>(u)) return outOfRange();
        return static_cast<T>(u);
    }
    const long long s = n.longLongValue;
    if (!std::in_range<T>(s)) return outOfRange();
    return static_cast<T>(s);
}

/// "svr=N;nsu=URI;<NodeId>" (svr= and nsu= optional).
static std::optional<opcua::ExpandedNodeId> parseExpandedNodeId(NSString *text) {
    opcua::ExpandedNodeId result;
    NSString *rest = text;
    if ([rest hasPrefix:@"svr="]) {
        NSRange semi = [rest rangeOfString:@";"];
        if (semi.location == NSNotFound) return std::nullopt;
        result.serverIndex = static_cast<uint32_t>([[rest substringWithRange:NSMakeRange(4, semi.location - 4)] longLongValue]);
        rest = [rest substringFromIndex:semi.location + 1];
    }
    if ([rest hasPrefix:@"nsu="]) {
        NSRange semi = [rest rangeOfString:@";"];
        if (semi.location == NSNotFound) return std::nullopt;
        result.namespaceUri = stdString([rest substringWithRange:NSMakeRange(4, semi.location - 4)]);
        rest = [rest substringFromIndex:semi.location + 1];
    }
    OPCNodeId *nodeId = [OPCNodeId parseString:rest error:nil];
    if (!nodeId) return std::nullopt;
    result.nodeId = nativeNodeIdFromObjC(nodeId);
    return result;
}

static opcua::ExtensionObject nativeExtensionObject(OPCExtensionObject *eo) {
    opcua::ExtensionObject native;
    native.typeId = nativeNodeIdFromObjC(eo.typeId);
    native.isXml = eo.isXml;
    if (eo.body.length > 0) {
        const auto *p = static_cast<const uint8_t *>(eo.body.bytes);
        native.body.assign(p, p + eo.body.length);
    }
    return native;
}

static NativeVariant nativeVariantFromObjC(OPCVariant * _Nullable variant);

/// One scalar of `type` from its ObjC value (see OPCVariant for the accepted forms).
static NativeVariant nativeScalar(id value, OPCBuiltinType type) {
    if (!value || value == [NSNull null]) return std::unexpected(mismatch(@"", type));
    auto number = [&]<typename T>() -> NativeVariant {
        auto n = integerValue<T>(value, type);
        if (!n) return std::unexpected(n.error());
        return opcua::Variant(*n);
    };
    switch (type) {
        case OPCBuiltinTypeBoolean:
            if (![value isKindOfClass:[NSNumber class]]) return std::unexpected(mismatch(value, type));
            return opcua::Variant(static_cast<bool>([value boolValue]));
        case OPCBuiltinTypeSByte: return number.template operator()<int8_t>();
        case OPCBuiltinTypeByte: return number.template operator()<uint8_t>();
        case OPCBuiltinTypeInt16: return number.template operator()<int16_t>();
        case OPCBuiltinTypeUInt16: return number.template operator()<uint16_t>();
        case OPCBuiltinTypeInt32: return number.template operator()<int32_t>();
        case OPCBuiltinTypeUInt32: return number.template operator()<uint32_t>();
        case OPCBuiltinTypeInt64: return number.template operator()<int64_t>();
        case OPCBuiltinTypeUInt64: return number.template operator()<uint64_t>();
        case OPCBuiltinTypeStatusCode: {
            auto n = integerValue<uint32_t>(value, type);
            if (!n) return std::unexpected(n.error());
            return opcua::Variant(opcua::StatusCode{*n});
        }
        case OPCBuiltinTypeFloat:
            if (![value isKindOfClass:[NSNumber class]]) return std::unexpected(mismatch(value, type));
            return opcua::Variant([value floatValue]);
        case OPCBuiltinTypeDouble:
            if (![value isKindOfClass:[NSNumber class]]) return std::unexpected(mismatch(value, type));
            return opcua::Variant([value doubleValue]);
        case OPCBuiltinTypeString:
            return opcua::Variant(stdString([value isKindOfClass:[NSString class]] ? value : [value description]));
        case OPCBuiltinTypeDateTime:
            if (![value isKindOfClass:[NSDate class]]) return std::unexpected(mismatch(value, type));
            return opcua::Variant(nativeDate(value));
        case OPCBuiltinTypeGuid: {
            NSString *guid = [value isKindOfClass:[NSString class]] ? validatedGuidString(value) : nil;
            if (!guid) return std::unexpected(mismatch(value, type));
            return opcua::Variant(opcua::Guid::fromString(stdString(guid)));
        }
        case OPCBuiltinTypeByteString: {
            if (![value isKindOfClass:[NSData class]]) return std::unexpected(mismatch(value, type));
            NSData *data = value;
            const auto *p = static_cast<const uint8_t *>(data.bytes);
            return opcua::Variant(opcua::Variant::ByteString{std::vector<uint8_t>(p, p + data.length)});
        }
        case OPCBuiltinTypeNodeId: {
            OPCNodeId *nodeId = [value isKindOfClass:[OPCNodeId class]] ? value
                : [value isKindOfClass:[NSString class]] ? [OPCNodeId parseString:value error:nil] : nil;
            if (!nodeId) return std::unexpected(mismatch(value, type));
            return opcua::Variant(nativeNodeIdFromObjC(nodeId));
        }
        case OPCBuiltinTypeExpandedNodeId: {
            std::optional<opcua::ExpandedNodeId> expanded;
            if ([value isKindOfClass:[OPCExpandedNodeId class]]) {
                OPCExpandedNodeId *e = value;
                expanded = opcua::ExpandedNodeId{nativeNodeIdFromObjC(e.nodeId), stdString(e.namespaceUri), e.serverIndex};
            } else if ([value isKindOfClass:[OPCNodeId class]]) {
                expanded = opcua::ExpandedNodeId{nativeNodeIdFromObjC(value), std::string(), 0};
            } else if ([value isKindOfClass:[NSString class]]) {
                expanded = parseExpandedNodeId(value);
            }
            if (!expanded) return std::unexpected(mismatch(value, type));
            return opcua::Variant(*expanded);
        }
        case OPCBuiltinTypeQualifiedName:
            if ([value isKindOfClass:[OPCQualifiedName class]]) {
                OPCQualifiedName *qn = value;
                return opcua::Variant(opcua::QualifiedName{qn.namespaceIndex, stdString(qn.name)});
            }
            if (![value isKindOfClass:[NSString class]]) return std::unexpected(mismatch(value, type));
            return opcua::Variant(opcua::parseQualifiedName(stdString(value)));
        case OPCBuiltinTypeLocalizedText:
            // An OPCLocalizedText keeps its locale; plain text has none.
            if ([value isKindOfClass:[OPCLocalizedText class]]) {
                OPCLocalizedText *lt = value;
                return opcua::Variant(opcua::LocalizedText{stdString(lt.locale), stdString(lt.text)});
            }
            if (![value isKindOfClass:[NSString class]]) return std::unexpected(mismatch(value, type));
            return opcua::Variant(opcua::LocalizedText{std::string(), stdString(value)});
        case OPCBuiltinTypeExtensionObject:
            if ([value isKindOfClass:[OPCVariant class]]) return nativeVariantFromObjC(value);
            if (![value isKindOfClass:[OPCExtensionObject class]]) return std::unexpected(mismatch(value, type));
            return opcua::Variant(nativeExtensionObject(value));
        case OPCBuiltinTypeVariant:
            if ([value isKindOfClass:[OPCVariant class]]) return nativeVariantFromObjC(value);
            return std::unexpected(mismatch(value, type));
    }
    return std::unexpected([NSString stringWithFormat:
        NSLocalizedString(@"The data type %@ cannot be written.", @"Bridge error: data type"), builtinTypeName(type)]);
}

/// OPCVariant → C++ Variant. Never silently empty: an unsupported type or
/// element is an error. A nil value is the empty Variant (rejected by writes).
static NativeVariant nativeVariantFromObjC(OPCVariant * _Nullable variant) {
    if (!variant || (variant.value == nil && !variant.isArray)) return opcua::Variant();
    if (!variant.isArray) return nativeScalar(variant.value, variant.builtinType);

    NSArray *elements = [variant arrayValue];
    if (!elements) return std::unexpected(mismatch(variant.value, variant.builtinType));
    const OPCBuiltinType type = variant.builtinType;
    opcua::Variant result;

    // Fixed-size element types map to the typed std::vector alternatives.
    auto typedVector = [&]<typename T>(auto convert) -> std::optional<NSString *> {
        std::vector<T> out;
        out.reserve(elements.count);
        for (id element in elements) {
            NativeVariant scalar = nativeScalar(element, type);
            if (!scalar) return scalar.error();
            auto value = convert(*scalar);
            if (!value) return mismatch(element, type);
            out.push_back(*value);
        }
        result = opcua::Variant(std::move(out));
        return std::nullopt;
    };
    auto plain = [](const opcua::Variant& v) -> auto { return v; };
    std::optional<NSString *> failure;
    switch (type) {
        case OPCBuiltinTypeBoolean: failure = typedVector.template operator()<bool>([](auto& v) { return v.template tryGet<bool>(); }); break;
        case OPCBuiltinTypeSByte: failure = typedVector.template operator()<int8_t>([](auto& v) { return v.template tryGet<int8_t>(); }); break;
        case OPCBuiltinTypeByte: failure = typedVector.template operator()<uint8_t>([](auto& v) { return v.template tryGet<uint8_t>(); }); break;
        case OPCBuiltinTypeInt16: failure = typedVector.template operator()<int16_t>([](auto& v) { return v.template tryGet<int16_t>(); }); break;
        case OPCBuiltinTypeUInt16: failure = typedVector.template operator()<uint16_t>([](auto& v) { return v.template tryGet<uint16_t>(); }); break;
        case OPCBuiltinTypeInt32: failure = typedVector.template operator()<int32_t>([](auto& v) { return v.template tryGet<int32_t>(); }); break;
        case OPCBuiltinTypeUInt32: failure = typedVector.template operator()<uint32_t>([](auto& v) { return v.template tryGet<uint32_t>(); }); break;
        case OPCBuiltinTypeInt64: failure = typedVector.template operator()<int64_t>([](auto& v) { return v.template tryGet<int64_t>(); }); break;
        case OPCBuiltinTypeUInt64: failure = typedVector.template operator()<uint64_t>([](auto& v) { return v.template tryGet<uint64_t>(); }); break;
        case OPCBuiltinTypeFloat: failure = typedVector.template operator()<float>([](auto& v) { return v.template tryGet<float>(); }); break;
        case OPCBuiltinTypeDouble: failure = typedVector.template operator()<double>([](auto& v) { return v.template tryGet<double>(); }); break;
        case OPCBuiltinTypeString: failure = typedVector.template operator()<std::string>([](auto& v) { return v.template tryGet<std::string>(); }); break;
        case OPCBuiltinTypeDateTime: failure = typedVector.template operator()<opcua::DateTime>([](auto& v) { return v.template tryGet<opcua::DateTime>(); }); break;
        case OPCBuiltinTypeNodeId: failure = typedVector.template operator()<opcua::NodeId>([](auto& v) { return v.template tryGet<opcua::NodeId>(); }); break;
        case OPCBuiltinTypeGuid:
        case OPCBuiltinTypeByteString:
        case OPCBuiltinTypeExpandedNodeId:
        case OPCBuiltinTypeStatusCode:
        case OPCBuiltinTypeQualifiedName:
        case OPCBuiltinTypeLocalizedText:
        case OPCBuiltinTypeExtensionObject:
        case OPCBuiltinTypeVariant: {
            // Variable-size element types travel as std::vector<Variant> with
            // the element type, so the server gets e.g. Guid[] and not Variant[].
            failure = typedVector.template operator()<opcua::Variant>([&](auto& v) { return std::optional(plain(v)); });
            if (!failure) result.setArrayElementType(static_cast<opcua::BuiltinTypeId>(type));
            break;
        }
        default:
            failure = [NSString stringWithFormat:
                NSLocalizedString(@"The data type %@ cannot be written.", @"Bridge error: data type"), builtinTypeName(type)];
    }
    if (failure) return std::unexpected(*failure);

    // Matrix shape: only a shape that matches the element count is sent.
    NSArray<NSNumber *> *dims = variant.arrayDimensions;
    if (dims.count > 1) {
        std::vector<uint32_t> shape;
        uint64_t product = 1;
        for (NSNumber *d in dims) {
            shape.push_back(d.unsignedIntValue);
            product *= d.unsignedIntValue;
        }
        if (product != elements.count) {
            return std::unexpected([NSString stringWithFormat:
                NSLocalizedString(@"The array has %lu elements, but its dimensions need %llu.", @"Bridge error"),
                (unsigned long)elements.count, (unsigned long long)product]);
        }
        result.setArrayDimensions(std::move(shape));
    }
    return result;
}

/// Converts `variant` or sets *error (bridge domain, InvalidArgument).
static std::optional<opcua::Variant> nativeVariantOrError(OPCVariant * _Nullable variant,
                                                          NSError * _Nullable * _Nullable error) {
    NativeVariant converted = nativeVariantFromObjC(variant);
    if (converted) return std::move(*converted);
    if (error) *error = bridgeError(OPCUAErrorCodeInvalidArgument, converted.error());
    return std::nullopt;
}

static opcua::SubscriptionParameters nativeSubscriptionParameters(OPCSubscriptionParameters * _Nullable params) {
    opcua::SubscriptionParameters native;
    if (params) {
        native.publishingInterval = params.publishingInterval;
        native.lifetimeCount = params.lifetimeCount;
        native.maxKeepAliveCount = params.maxKeepAliveCount;
        native.maxNotificationsPerPublish = params.maxNotificationsPerPublish;
        native.publishingEnabled = params.publishingEnabled;
        native.priority = params.priority;
    }
    return native;
}

static opcua::BrowseDescription nativeBrowseDescription(OPCBrowseDescription *description) {
    opcua::BrowseDescription desc;
    desc.nodeId = nativeNodeIdFromObjC(description.nodeId);
    desc.browseDirection = static_cast<opcua::BrowseDirection>(description.browseDirection);
    desc.includeSubtypes = description.includeSubtypes;
    desc.nodeClassMask = static_cast<opcua::NodeClass>(description.nodeClassMask);
    desc.resultMask = description.resultMask;
    desc.requestedMaxReferencesPerNode = description.requestedMaxReferencesPerNode;
    if (description.referenceTypeId) desc.referenceTypeId = nativeNodeIdFromObjC(description.referenceTypeId);
    return desc;
}

static std::vector<uint8_t> nativeBytes(NSData * _Nullable data) {
    if (data.length == 0) return {};
    const auto *p = static_cast<const uint8_t *>(data.bytes);
    return std::vector<uint8_t>(p, p + data.length);
}

// OPCUAClient

@interface OPCUAClient () {
    std::unique_ptr<opcua::Client> _client;
    std::atomic<uint32_t> _nextClientHandle;
    // Main-queue mailbox: every C++ delivery is queued here and drained by a
    // single main-queue block, so a burst of callbacks (one per subscription
    // per worker iteration) costs one main-queue hop, in order.
    os_unfair_lock _mailboxLock;
    NSMutableArray<dispatch_block_t> *_mailbox;
    BOOL _drainScheduled;
}
@property (atomic, readwrite, copy, nullable) NSString *endpointUrl;
@end

@implementation OPCUAClient

- (instancetype)init {
    return [self initWithConfig:[OPCClientConfig defaultConfig]];
}

- (instancetype)initWithConfig:(OPCClientConfig *)config {
    self = [super init];
    if (!self) return nil;
    _nextClientHandle = 1;
    _mailboxLock = OS_UNFAIR_LOCK_INIT;
    _mailbox = [NSMutableArray array];
    @try {
        opcua::ClientConfig cppConfig;
        cppConfig.connectTimeout = config.connectTimeout;
        cppConfig.requestTimeout = config.requestTimeout;
        cppConfig.secureChannelLifetime = config.secureChannelLifetime;
        cppConfig.sessionTimeout = config.sessionTimeout;
        cppConfig.securityMode = static_cast<opcua::MessageSecurityMode>(config.securityMode);
        cppConfig.authType = static_cast<opcua::UserTokenType>(config.authType);
        cppConfig.securityPolicy = stdString(config.securityPolicy);
        cppConfig.username = stdString(config.username);
        cppConfig.password = stdString(config.password);
        cppConfig.certificatePath = stdString(config.certificatePath);
        cppConfig.privateKeyPath = stdString(config.privateKeyPath);
        cppConfig.userCertificatePath = stdString(config.userCertificatePath);
        cppConfig.userPrivateKeyPath = stdString(config.userPrivateKeyPath);
        for (NSString *path in config.trustListPaths) {
            cppConfig.trustListPaths.push_back(stdString(path));
        }
        _client = std::make_unique<opcua::Client>(cppConfig);
        [self setupCallbacks];
    } @catch (NSException *exception) {
        // Keep a valid object: every call reports "not initialized".
        os_log_error(getBridgeLog(), "Failed to initialize OPCUAClient: %{public}@", exception.reason);
        _client.reset();
    } @catch (...) {
        os_log_error(getBridgeLog(), "Failed to initialize OPCUAClient: Unknown C++ exception");
        _client.reset();
    }
    return self;
}

- (void)dealloc {
    if (!_client) return;
    opcua::Client *raw = _client.release();
    if (raw->isWorkerThread()) {
        // The last reference went away inside a callback on the worker:
        // destroying the client here would tear it down under its own
        // thread. Let this frame unwind; the destructor then joins normally.
        // The callbacks hold only weak references, so nothing reaches ObjC.
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ delete raw; });
    } else {
        delete raw;
    }
}

- (BOOL)ensureClient:(NSError **)error {
    if (_client) return YES;
    if (error) *error = notInitializedError();
    return NO;
}

// Callback delivery

- (void)enqueueMainDelivery:(dispatch_block_t)block {
    BOOL schedule = NO;
    os_unfair_lock_lock(&_mailboxLock);
    [_mailbox addObject:block];
    if (!_drainScheduled) {
        _drainScheduled = YES;
        schedule = YES;
    }
    os_unfair_lock_unlock(&_mailboxLock);
    if (schedule) {
        __weak OPCUAClient *weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf drainMainDeliveries];
        });
    }
}

- (void)drainMainDeliveries {
    NSArray<dispatch_block_t> *blocks;
    os_unfair_lock_lock(&_mailboxLock);
    blocks = _mailbox;
    _mailbox = [NSMutableArray array];
    _drainScheduled = NO;
    os_unfair_lock_unlock(&_mailboxLock);
    for (dispatch_block_t block in blocks) {
        @autoreleasepool { block(); }
    }
}

- (void)setupCallbacks {
    __weak OPCUAClient *weakSelf = self;

    // The lambdas run on the C++ worker, a plain thread without an
    // autorelease pool: each body gets its own pool (outside @try, which
    // does not pop a pool on unwind). Every delivery reads the atomic
    // callback property ONCE, converts on the worker (outside every C++
    // lock), and queues a block that drops the payload if the callback was
    // detached or replaced meanwhile, so no late notification reaches a
    // torn-down session.
    _client->setConnectionStateCallback([weakSelf](bool connected, const std::string& message) {
        @autoreleasepool {
            @try {
                OPCUAClient *strongSelf = weakSelf;
                OPCConnectionStateCallback callback = strongSelf.connectionStateCallback;
                if (!callback) return;
                NSString *text = safeNSString(message);
                __weak OPCUAClient *weakClient = strongSelf;
                [strongSelf enqueueMainDelivery:^{
                    OPCUAClient *client = weakClient;
                    if (!client || client.connectionStateCallback != callback) return;
                    callback(connected, text);
                }];
            } @catch (...) {
                os_log_error(getBridgeLog(), "Exception in connection state callback");
            }
        }
    });

    _client->setErrorCallback([weakSelf](const opcua::StatusCode& status, const std::string& message) {
        @autoreleasepool {
            @try {
                OPCUAClient *strongSelf = weakSelf;
                OPCErrorCallback callback = strongSelf.errorCallback;
                if (!callback) return;
                OPCStatusCode *statusCode = [[OPCStatusCode alloc] initWithCode:status.code];
                NSString *text = safeNSString(message);
                __weak OPCUAClient *weakClient = strongSelf;
                [strongSelf enqueueMainDelivery:^{
                    OPCUAClient *client = weakClient;
                    if (!client || client.errorCallback != callback) return;
                    callback(statusCode, text);
                }];
            } @catch (...) {
                os_log_error(getBridgeLog(), "Exception in error callback");
            }
        }
    });

    _client->setSessionEventCallback([weakSelf](const opcua::SessionEvent& event) {
        @autoreleasepool {
            @try {
                OPCUAClient *strongSelf = weakSelf;
                OPCSessionEventCallback callback = strongSelf.sessionEventCallback;
                if (!callback) return;
                OPCSessionEvent *objcEvent = objcSessionEventFromNative(event);
                __weak OPCUAClient *weakClient = strongSelf;
                [strongSelf enqueueMainDelivery:^{
                    OPCUAClient *client = weakClient;
                    if (!client || client.sessionEventCallback != callback) return;
                    callback(objcEvent);
                }];
            } @catch (...) {
                os_log_error(getBridgeLog(), "Exception in session event callback");
            }
        }
    });

    _client->setSubscriptionStatusCallback([weakSelf](const opcua::SubscriptionStatusEvent& event) {
        @autoreleasepool {
            @try {
                OPCUAClient *strongSelf = weakSelf;
                OPCSubscriptionStatusCallback callback = strongSelf.subscriptionStatusCallback;
                if (!callback) return;
                OPCSubscriptionStatusEvent *objcEvent = objcSubscriptionStatusFromNative(event);
                __weak OPCUAClient *weakClient = strongSelf;
                [strongSelf enqueueMainDelivery:^{
                    OPCUAClient *client = weakClient;
                    if (!client || client.subscriptionStatusCallback != callback) return;
                    callback(objcEvent);
                }];
            } @catch (...) {
                os_log_error(getBridgeLog(), "Exception in subscription status callback");
            }
        }
    });

    _client->setDataChangeCallback([weakSelf](uint32_t subscriptionId,
                                              const std::vector<opcua::DataChangeNotification>& notifications) {
        @autoreleasepool {
            @try {
                OPCUAClient *strongSelf = weakSelf;
                if (notifications.empty()) return;
                // Counting first, on this thread: a stress session counts
                // thousands of notifications per second without a single
                // ObjC conversion or main-queue hop.
                OPCNotificationCountHandler counter = strongSelf.notificationCountHandler;
                if (counter) counter(subscriptionId, notifications.size());
                OPCDataChangeCallback callback = strongSelf.dataChangeCallback;
                if (!callback) return;
                NSMutableArray<OPCDataChangeNotification *> *batch =
                    [NSMutableArray arrayWithCapacity:notifications.size()];
                for (const auto& notification : notifications) {
                    [batch addObject:objcDataChangeFromNative(notification)];
                }
                __weak OPCUAClient *weakClient = strongSelf;
                [strongSelf enqueueMainDelivery:^{
                    OPCUAClient *client = weakClient;
                    if (!client || client.dataChangeCallback != callback) return;
                    callback(subscriptionId, batch);
                }];
            } @catch (...) {
                os_log_error(getBridgeLog(), "Exception in data change callback");
            }
        }
    });

    _client->setEventCallback([weakSelf](uint32_t subscriptionId, const std::vector<opcua::EventNotification>& events) {
        @autoreleasepool {
            @try {
                OPCUAClient *strongSelf = weakSelf;
                OPCEventCallback callback = strongSelf.eventCallback;
                if (!callback || events.empty()) return;
                NSMutableArray<OPCEventNotification *> *batch = [NSMutableArray arrayWithCapacity:events.size()];
                for (const auto& event : events) [batch addObject:objcEventFromNative(event)];
                __weak OPCUAClient *weakClient = strongSelf;
                [strongSelf enqueueMainDelivery:^{
                    OPCUAClient *client = weakClient;
                    if (!client || client.eventCallback != callback) return;
                    callback(subscriptionId, batch);
                }];
            } @catch (...) {
                os_log_error(getBridgeLog(), "Exception in event callback");
            }
        }
    });
}

// Connection Management

- (BOOL)connectToEndpoint:(NSString *)endpointUrl error:(NSError **)error {
    if (![self ensureClient:error]) return NO;
    return bridgeCall<BOOL>(error, NO, [&]() -> BOOL {
        auto result = _client->connect(stdString(endpointUrl));
        if (failed(result, error)) return NO;
        self.endpointUrl = endpointUrl;
        return YES;
    });
}

- (BOOL)connectReverseOnPort:(uint16_t)port
                 listenHosts:(NSArray<NSString *> *)listenHosts
                     timeout:(uint32_t)timeoutMs
           expectedServerUri:(NSString *)expectedServerUri
                       error:(NSError **)error {
    if (![self ensureClient:error]) return NO;
    return bridgeCall<BOOL>(error, NO, [&]() -> BOOL {
        std::vector<std::string> hosts;
        for (NSString *host in listenHosts) hosts.push_back(stdString(host));
        auto result = _client->connectReverse(port, hosts, timeoutMs, stdString(expectedServerUri));
        if (failed(result, error)) return NO;
        self.endpointUrl = safeNSString(_client->getEndpointUrl());
        return YES;
    });
}

- (void)cancelReverseConnect {
    if (_client) _client->cancelReverseConnect();
}

- (void)disconnect {
    if (!_client) return;
    bridgeCall<int>(nil, 0, [&]() -> int {
        // Stop the worker first: without a session it would only wait, and
        // the session must not be re-established behind this disconnect.
        _client->stopAsync();
        (void)_client->disconnect();
        return 0;
    });
    self.endpointUrl = nil;
}

- (void)retryReconnect {
    if (!_client) return;
    bridgeCall<int>(nil, 0, [&]() -> int {
        _client->retryReconnect();
        return 0;
    });
}

- (BOOL)isConnected {
    return _client && _client->isConnected();
}

- (OPCServerInfo *)getServerInfoWithError:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    return bridgeCall<OPCServerInfo *>(error, nil, [&]() -> OPCServerInfo * {
        auto result = _client->getServerInfo();
        if (failed(result, error)) return nil;
        const auto& cppInfo = result.value();
        OPCServerInfo *info = [[OPCServerInfo alloc] init];
        info.application = objcApplicationFromNative(cppInfo.application);
        NSMutableArray *endpoints = [NSMutableArray arrayWithCapacity:cppInfo.endpoints.size()];
        for (const auto& ep : cppInfo.endpoints) [endpoints addObject:objcEndpointFromNative(ep)];
        info.endpoints = endpoints;
        info.serverUri = cppInfo.serverUri.empty() ? nil : safeNSString(cppInfo.serverUri);
        info.namespaceArray = objcStrings(cppInfo.namespaceArray);
        info.serverArray = objcStrings(cppInfo.serverArray);
        OPCBuildInfo *build = [[OPCBuildInfo alloc] init];
        build.productUri = safeNSString(cppInfo.buildInfo.productUri);
        build.manufacturerName = safeNSString(cppInfo.buildInfo.manufacturerName);
        build.productName = safeNSString(cppInfo.buildInfo.productName);
        build.softwareVersion = safeNSString(cppInfo.buildInfo.softwareVersion);
        build.buildNumber = safeNSString(cppInfo.buildInfo.buildNumber);
        build.buildDate = objcDate(cppInfo.buildInfo.buildDate);
        info.buildInfo = build;
        info.activeSecurityPolicyUri = safeNSString(cppInfo.activeSecurityPolicyUri);
        info.activeSecurityMode = static_cast<OPCMessageSecurityMode>(cppInfo.activeSecurityMode);
        return info;
    });
}

// Communication log

- (NSString *)lastConnectDiagnostics {
    return _client ? safeNSString(_client->lastConnectDiagnostics()) : @"";
}

- (NSArray<OPCLogEntry *> *)communicationLogAfterSequence:(uint64_t)afterSequence maxEntries:(NSUInteger)maxEntries {
    if (!_client) return @[];
    return objcLogEntries(_client->communicationLog(afterSequence, maxEntries));
}

- (void)setCommunicationLogLevel:(OPCLogLevel)level {
    if (_client) _client->setCommunicationLogLevel(static_cast<opcua::LogLevel>(level));
}

+ (NSArray<OPCLogEntry *> *)discoveryLogAfterSequence:(uint64_t)afterSequence {
    return objcLogEntries(opcua::Client::discoveryLog(afterSequence));
}

// Discovery

+ (NSArray<OPCApplicationDescription *> *)findServersAtUrl:(NSString *)discoveryUrl error:(NSError **)error {
    return bridgeCall<NSArray *>(error, nil, [&]() -> NSArray * {
        auto result = opcua::Client::findServers(stdString(discoveryUrl));
        if (failed(result, error)) return nil;
        NSMutableArray *servers = [NSMutableArray arrayWithCapacity:result.value().size()];
        for (const auto& app : result.value()) [servers addObject:objcApplicationFromNative(app)];
        return servers;
    });
}

+ (NSArray<OPCServerOnNetwork *> *)findServersOnNetworkAtUrl:(NSString *)discoveryUrl error:(NSError **)error {
    return bridgeCall<NSArray *>(error, nil, [&]() -> NSArray * {
        auto result = opcua::Client::findServersOnNetwork(stdString(discoveryUrl));
        if (failed(result, error)) return nil;
        NSMutableArray *servers = [NSMutableArray arrayWithCapacity:result.value().size()];
        for (const auto& record : result.value()) {
            OPCServerOnNetwork *server = [[OPCServerOnNetwork alloc] init];
            server.recordId = record.recordId;
            server.serverName = safeNSString(record.serverName);
            server.discoveryUrl = safeNSString(record.discoveryUrl);
            NSMutableArray *capabilities = [NSMutableArray arrayWithCapacity:record.serverCapabilities.size()];
            for (const auto& capability : record.serverCapabilities) [capabilities addObject:safeNSString(capability)];
            server.serverCapabilities = capabilities;
            [servers addObject:server];
        }
        return servers;
    });
}

+ (NSArray<OPCEndpointDescription *> *)getEndpointsForUrl:(NSString *)endpointUrl error:(NSError **)error {
    return bridgeCall<NSArray *>(error, nil, [&]() -> NSArray * {
        auto result = opcua::Client::getEndpoints(stdString(endpointUrl));
        if (failed(result, error)) return nil;
        NSMutableArray *endpoints = [NSMutableArray arrayWithCapacity:result.value().size()];
        for (const auto& ep : result.value()) [endpoints addObject:objcEndpointFromNative(ep)];
        return endpoints;
    });
}

+ (BOOL)generateInstanceCertificateToCertPath:(NSString *)certPath
                                      keyPath:(NSString *)keyPath
                               applicationUri:(NSString *)applicationUri
                                  commonName:(NSString *)commonName
                                        error:(NSError **)error {
    return bridgeCall<BOOL>(error, NO, [&]() -> BOOL {
        const bool ok = opcua::utils::generateSelfSignedCertificate(
            stdString(certPath), stdString(keyPath), stdString(applicationUri), stdString(commonName));
        if (!ok && error) {
            *error = bridgeError(OPCUAErrorCodeSecurityError,
                NSLocalizedString(@"The client certificate could not be created.", @"Bridge error"));
        }
        return ok ? YES : NO;
    });
}

// NodeIds

- (OPCNodeId *)resolveNodeIdString:(NSString *)text error:(NSError **)error {
    NSString *trimmed = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (![trimmed hasPrefix:@"nsu="]) return [OPCNodeId parseString:trimmed error:error];
    if (![self ensureClient:error]) return nil;
    NSRange semi = [trimmed rangeOfString:@";"];
    NSString *rest = semi.location == NSNotFound ? @"" : [trimmed substringFromIndex:semi.location + 1];
    if (semi.location == NSNotFound || [rest hasPrefix:@"ns="]) {
        if (error) *error = invalidNodeIdError(text);
        return nil;
    }
    NSString *uri = [trimmed substringWithRange:NSMakeRange(4, semi.location - 4)];
    NSNumber *index = [self namespaceIndexForUri:uri error:error];
    if (!index) return nil;
    return [OPCNodeId parseString:[NSString stringWithFormat:@"ns=%u;%@", index.unsignedShortValue, rest] error:error];
}

// Browse Operations

- (OPCBrowseResult *)browse:(OPCBrowseDescription *)description error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    return bridgeCall<OPCBrowseResult *>(error, nil, [&]() -> OPCBrowseResult * {
        auto result = _client->browse(nativeBrowseDescription(description));
        if (failed(result, error)) return nil;
        return objcBrowseResultFromNative(result.value());
    });
}

- (OPCBrowseResult *)browseNext:(NSData *)continuationPoint error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    return bridgeCall<OPCBrowseResult *>(error, nil, [&]() -> OPCBrowseResult * {
        auto result = _client->browseNext(nativeBytes(continuationPoint));
        if (failed(result, error)) return nil;
        return objcBrowseResultFromNative(result.value());
    });
}

- (OPCBrowseResult *)browseAll:(OPCBrowseDescription *)description
                 maxReferences:(NSUInteger)maxReferences
                         error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    return bridgeCall<OPCBrowseResult *>(error, nil, [&]() -> OPCBrowseResult * {
        auto result = _client->browseAll(nativeBrowseDescription(description), maxReferences);
        if (failed(result, error)) return nil;
        return objcBrowseResultFromNative(result.value());
    });
}

- (void)releaseContinuationPoint:(NSData *)continuationPoint {
    if (!_client || continuationPoint.length == 0) return;
    bridgeCall<int>(nil, 0, [&]() -> int {
        _client->releaseContinuationPoint(nativeBytes(continuationPoint));
        return 0;
    });
}

- (NSArray<OPCBrowseResult *> *)browseMultiple:(NSArray<OPCBrowseDescription *> *)descriptions
                          maxReferencesPerNode:(uint32_t)maxPerNode
                               maxTotalPerNode:(uint32_t)maxTotal
                             maxNodesPerBrowse:(uint32_t)maxNodesPerBrowse
                                         error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    return bridgeCall<NSArray<OPCBrowseResult *> *>(error, nil, [&]() -> NSArray<OPCBrowseResult *> * {
        std::vector<opcua::BrowseDescription> native;
        native.reserve(descriptions.count);
        for (OPCBrowseDescription *description in descriptions) native.push_back(nativeBrowseDescription(description));
        auto result = _client->browseMultiple(native, maxPerNode, maxTotal, maxNodesPerBrowse);
        if (failed(result, error)) return nil;
        NSMutableArray *out = [NSMutableArray arrayWithCapacity:result.value().size()];
        for (const auto& one : result.value()) [out addObject:objcBrowseResultFromNative(one)];
        return out;
    });
}

- (NSArray<OPCBrowsePathResult *> *)translateBrowsePathsFrom:(OPCNodeId *)startNode
                                                       paths:(NSArray<NSArray<OPCQualifiedName *> *> *)paths
                                                  maxPerCall:(uint32_t)maxPerCall
                                                       error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    return bridgeCall<NSArray<OPCBrowsePathResult *> *>(error, nil, [&]() -> NSArray<OPCBrowsePathResult *> * {
        std::vector<std::vector<opcua::QualifiedName>> native;
        native.reserve(paths.count);
        for (NSArray<OPCQualifiedName *> *path in paths) {
            std::vector<opcua::QualifiedName> names;
            names.reserve(path.count);
            for (OPCQualifiedName *name in path) names.push_back({name.namespaceIndex, stdString(name.name)});
            native.push_back(std::move(names));
        }
        auto result = _client->translateBrowsePaths(nativeNodeIdFromObjC(startNode), native, maxPerCall);
        if (failed(result, error)) return nil;
        NSMutableArray *out = [NSMutableArray arrayWithCapacity:result.value().size()];
        for (const auto& one : result.value()) {
            OPCBrowsePathResult *path = [[OPCBrowsePathResult alloc] init];
            path.status = [[OPCStatusCode alloc] initWithCode:one.status.code];
            NSMutableArray *targets = [NSMutableArray arrayWithCapacity:one.targets.size()];
            for (const auto& target : one.targets) [targets addObject:objcNodeIdFromNative(target)];
            path.targets = targets;
            [out addObject:path];
        }
        return out;
    });
}

- (NSArray<OPCReferenceDescription *> *)browseChildrenOf:(OPCNodeId *)nodeId error:(NSError **)error {
    // Hierarchical only: HasTypeDefinition / HasModellingRule targets are no
    // children in the tree.
    OPCBrowseDescription *desc = [[OPCBrowseDescription alloc] initWithNodeId:nodeId];
    desc.referenceTypeId = [[OPCNodeId alloc] initWithNamespace:0 numericId:33];
    desc.browseDirection = OPCBrowseDirectionForward;
    return [self browseAll:desc maxReferences:0 error:error].references;
}

- (NSArray<OPCReferenceDescription *> *)browseReferencesOf:(OPCNodeId *)nodeId
                                                direction:(OPCBrowseDirection)direction
                                                    error:(NSError **)error {
    OPCBrowseDescription *desc = [[OPCBrowseDescription alloc] initWithNodeId:nodeId];
    desc.referenceTypeId = [[OPCNodeId alloc] initWithNamespace:0 numericId:31];
    desc.browseDirection = direction;
    return [self browseAll:desc maxReferences:0 error:error].references;
}

// Read Operations

- (OPCDataValue *)readValueOfNode:(OPCNodeId *)nodeId error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    return bridgeCall<OPCDataValue *>(error, nil, [&]() -> OPCDataValue * {
        auto result = _client->readValue(nativeNodeIdFromObjC(nodeId));
        if (failed(result, error)) return nil;
        return objcDataValueFromNative(result.value());
    });
}

- (OPCDataValue *)readValueOfNode:(OPCNodeId *)nodeId indexRange:(NSString *)indexRange error:(NSError **)error {
    return [self readAttribute:13 ofNode:nodeId indexRange:indexRange error:error];
}

- (OPCDataValue *)readAttribute:(uint32_t)attributeId
                         ofNode:(OPCNodeId *)nodeId
                     indexRange:(NSString *)indexRange
                          error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    return bridgeCall<OPCDataValue *>(error, nil, [&]() -> OPCDataValue * {
        auto result = _client->readAttribute(nativeNodeIdFromObjC(nodeId), static_cast<opcua::AttributeId>(attributeId),
                                             stdString(indexRange));
        if (failed(result, error)) return nil;
        return objcDataValueFromNative(result.value());
    });
}

- (NSArray<OPCDataValue *> *)readValuesOfNodes:(NSArray<OPCNodeId *> *)nodeIds error:(NSError **)error {
    return [self readAttributes:@[@13] ofNodes:nodeIds error:error];
}

- (OPCDataValue *)readAttribute:(uint32_t)attributeId ofNode:(OPCNodeId *)nodeId error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    return bridgeCall<OPCDataValue *>(error, nil, [&]() -> OPCDataValue * {
        auto result = _client->readAttribute(nativeNodeIdFromObjC(nodeId), static_cast<opcua::AttributeId>(attributeId));
        if (failed(result, error)) return nil;
        return objcDataValueFromNative(result.value());
    });
}

- (NSArray<OPCDataValue *> *)readAttributes:(NSArray<NSNumber *> *)attributeIds
                                    ofNodes:(NSArray<OPCNodeId *> *)nodeIds
                                      error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    return bridgeCall<NSArray *>(error, nil, [&]() -> NSArray * {
        // Chunked so a request stays below common MaxNodesPerRead limits.
        const size_t chunk = 500;
        NSMutableArray *results = [NSMutableArray arrayWithCapacity:nodeIds.count * attributeIds.count];
        std::vector<std::pair<opcua::NodeId, opcua::AttributeId>> items;
        auto flush = [&]() -> bool {
            if (items.empty()) return true;
            auto result = _client->readAttributeBatch(items);
            if (failed(result, error)) return false;
            for (const auto& dv : result.value()) [results addObject:objcDataValueFromNative(dv)];
            items.clear();
            return true;
        };
        for (OPCNodeId *nodeId in nodeIds) {
            const opcua::NodeId native = nativeNodeIdFromObjC(nodeId);
            for (NSNumber *attr in attributeIds) {
                items.emplace_back(native, static_cast<opcua::AttributeId>(attr.unsignedIntValue));
            }
            if (items.size() >= chunk && !flush()) return nil;
        }
        if (!flush()) return nil;
        return results;
    });
}

- (OPCNodeInfo *)readNodeInfo:(OPCNodeId *)nodeId error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    return bridgeCall<OPCNodeInfo *>(error, nil, [&]() -> OPCNodeInfo * {
        auto result = _client->readNodeInfo(nativeNodeIdFromObjC(nodeId));
        if (failed(result, error)) return nil;
        return objcNodeInfoFromNative(result.value());
    });
}

// Write Operations

- (BOOL)writeValue:(OPCVariant *)value toNode:(OPCNodeId *)nodeId error:(NSError **)error {
    if (![self ensureClient:error]) return NO;
    return bridgeCall<BOOL>(error, NO, [&]() -> BOOL {
        auto native = nativeVariantOrError(value, error);
        if (!native) return NO;
        if (native->isEmpty()) {
            if (error) *error = bridgeError(OPCUAErrorCodeInvalidArgument,
                NSLocalizedString(@"There is no value to write.", @"Bridge error"));
            return NO;
        }
        auto result = _client->writeValue(nativeNodeIdFromObjC(nodeId), *native);
        return failed(result, error) ? NO : YES;
    });
}

- (NSArray<OPCStatusCode *> *)writeValues:(NSArray<OPCVariant *> *)values
                                  toNodes:(NSArray<OPCNodeId *> *)nodeIds
                                    error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    if (values.count != nodeIds.count) {
        if (error) *error = bridgeError(OPCUAErrorCodeInvalidArgument,
            NSLocalizedString(@"Every node needs exactly one value.", @"Bridge error"));
        return nil;
    }
    return bridgeCall<NSArray *>(error, nil, [&]() -> NSArray * {
        std::vector<std::pair<opcua::NodeId, opcua::Variant>> items;
        items.reserve(values.count);
        for (NSUInteger i = 0; i < values.count; ++i) {
            auto native = nativeVariantOrError(values[i], error);
            if (!native) return nil;
            if (native->isEmpty()) {
                if (error) *error = bridgeError(OPCUAErrorCodeInvalidArgument,
                    NSLocalizedString(@"There is no value to write.", @"Bridge error"));
                return nil;
            }
            items.emplace_back(nativeNodeIdFromObjC(nodeIds[i]), std::move(*native));
        }
        auto result = _client->writeValues(items);
        if (failed(result, error)) return nil;
        NSMutableArray *statuses = [NSMutableArray arrayWithCapacity:result.value().size()];
        for (const auto& status : result.value()) {
            [statuses addObject:[[OPCStatusCode alloc] initWithCode:status.code]];
        }
        return statuses;
    });
}

// Method Calls

- (OPCMethodInfo *)getMethodInfo:(OPCNodeId *)methodId onObject:(OPCNodeId *)objectId error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    return bridgeCall<OPCMethodInfo *>(error, nil, [&]() -> OPCMethodInfo * {
        auto result = _client->getMethodInfo(nativeNodeIdFromObjC(objectId), nativeNodeIdFromObjC(methodId));
        if (failed(result, error)) return nil;
        const auto& native = result.value();
        OPCMethodInfo *info = [[OPCMethodInfo alloc] init];
        info.methodId = methodId;
        info.objectId = objectId;
        info.displayName = native.displayName.empty() ? @"Method" : safeNSString(native.displayName);
        NSMutableArray *inputs = [NSMutableArray arrayWithCapacity:native.inputArguments.size()];
        for (const auto& arg : native.inputArguments) [inputs addObject:objcArgumentFromNative(arg)];
        info.inputArguments = inputs;
        NSMutableArray *outputs = [NSMutableArray arrayWithCapacity:native.outputArguments.size()];
        for (const auto& arg : native.outputArguments) [outputs addObject:objcArgumentFromNative(arg)];
        info.outputArguments = outputs;
        info.executable = native.executable;
        info.userExecutable = native.userExecutable;
        return info;
    });
}

- (OPCCallMethodResult *)callMethod:(OPCNodeId *)methodId
                           onObject:(OPCNodeId *)objectId
                     withArguments:(NSArray<OPCVariant *> *)arguments
                             error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    return bridgeCall<OPCCallMethodResult *>(error, nil, [&]() -> OPCCallMethodResult * {
        std::vector<opcua::Variant> inputs;
        inputs.reserve(arguments.count);
        for (OPCVariant *arg in arguments) {
            // An empty argument stays an empty Variant (optional arguments).
            auto native = nativeVariantOrError(arg, error);
            if (!native) return nil;
            inputs.push_back(std::move(*native));
        }
        auto result = _client->callMethod(nativeNodeIdFromObjC(objectId), nativeNodeIdFromObjC(methodId), inputs);
        if (failed(result, error)) return nil;
        OPCCallMethodResult *methodResult = [[OPCCallMethodResult alloc] init];
        methodResult.status = [[OPCStatusCode alloc] initWithCode:result.value().status.code];
        NSMutableArray *inputResults = [NSMutableArray arrayWithCapacity:result.value().inputArgumentResults.size()];
        for (const auto& status : result.value().inputArgumentResults) {
            [inputResults addObject:[[OPCStatusCode alloc] initWithCode:status.code]];
        }
        methodResult.inputArgumentResults = inputResults;
        NSMutableArray *outputs = [NSMutableArray arrayWithCapacity:result.value().outputArguments.size()];
        for (const auto& output : result.value().outputArguments) [outputs addObject:objcVariantFromNative(output)];
        methodResult.outputArguments = outputs;
        return methodResult;
    });
}

/// A&C methods: Good when the call and the method succeeded.
- (BOOL)conditionCall:(NSError **)error body:(opcua::Result<opcua::CallMethodResult> (^)(void))body {
    if (![self ensureClient:error]) return NO;
    return bridgeCall<BOOL>(error, NO, [&]() -> BOOL {
        auto result = body();
        if (failed(result, error)) return NO;
        if (!result.value().status.isGood()) {
            if (error) *error = createErrorFromStatus(result.value().status);
            return NO;
        }
        return YES;
    });
}

- (BOOL)acknowledgeCondition:(OPCNodeId *)conditionId
                     eventId:(NSData *)eventId
                     comment:(NSString *)comment
                     confirm:(BOOL)confirm
                       error:(NSError **)error {
    return [self conditionCall:error body:^{
        return self->_client->acknowledgeCondition(nativeNodeIdFromObjC(conditionId), nativeBytes(eventId),
                                                   stdString(comment), confirm);
    }];
}

- (BOOL)addConditionComment:(OPCNodeId *)conditionId
                    eventId:(NSData *)eventId
                    comment:(NSString *)comment
                      error:(NSError **)error {
    return [self conditionCall:error body:^{
        return self->_client->addConditionComment(nativeNodeIdFromObjC(conditionId), nativeBytes(eventId),
                                                  stdString(comment));
    }];
}

- (BOOL)setConditionEnabled:(OPCNodeId *)conditionId enable:(BOOL)enable error:(NSError **)error {
    return [self conditionCall:error body:^{
        return self->_client->setConditionEnabled(nativeNodeIdFromObjC(conditionId), enable);
    }];
}

- (BOOL)shelveCondition:(OPCNodeId *)conditionId action:(int32_t)action duration:(double)duration error:(NSError **)error {
    return [self conditionCall:error body:^{
        return self->_client->shelveCondition(nativeNodeIdFromObjC(conditionId), static_cast<int>(action), duration);
    }];
}

// Subscriptions

- (OPCSubscriptionResult *)createSubscription:(OPCSubscriptionParameters *)params error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    return bridgeCall<OPCSubscriptionResult *>(error, nil, [&]() -> OPCSubscriptionResult * {
        auto result = _client->createSubscriptionDetailed(nativeSubscriptionParameters(params));
        if (failed(result, error)) return nil;
        return objcSubscriptionFromNative(result.value());
    });
}

- (OPCSubscriptionResult *)modifySubscription:(uint32_t)subscriptionId
                                   parameters:(OPCSubscriptionParameters *)params
                                        error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    return bridgeCall<OPCSubscriptionResult *>(error, nil, [&]() -> OPCSubscriptionResult * {
        auto result = _client->modifySubscription(subscriptionId, nativeSubscriptionParameters(params));
        if (failed(result, error)) return nil;
        return objcSubscriptionFromNative(result.value());
    });
}

- (BOOL)deleteSubscription:(uint32_t)subscriptionId error:(NSError **)error {
    if (![self ensureClient:error]) return NO;
    return bridgeCall<BOOL>(error, NO, [&]() -> BOOL {
        return failed(_client->deleteSubscription(subscriptionId), error) ? NO : YES;
    });
}

- (BOOL)setPublishingMode:(BOOL)enabled forSubscription:(uint32_t)subscriptionId error:(NSError **)error {
    if (![self ensureClient:error]) return NO;
    return bridgeCall<BOOL>(error, NO, [&]() -> BOOL {
        return failed(_client->setPublishingMode(subscriptionId, enabled), error) ? NO : YES;
    });
}

- (NSArray<NSNumber *> *)subscriptionIds {
    if (!_client) return @[];
    return bridgeCall<NSArray *>(nil, @[], [&]() -> NSArray * {
        NSMutableArray *result = [NSMutableArray array];
        for (uint32_t id : _client->getSubscriptionIds()) [result addObject:@(id)];
        return result;
    });
}

- (NSArray<OPCSubscriptionResult *> *)subscriptions {
    if (!_client) return @[];
    return bridgeCall<NSArray *>(nil, @[], [&]() -> NSArray * {
        NSMutableArray *result = [NSMutableArray array];
        for (const auto& info : _client->getSubscriptions()) [result addObject:objcSubscriptionFromNative(info)];
        return result;
    });
}

// Monitored Items

/// Creation mode of an item; nil parameters (and unknown values) report.
static opcua::MonitoringMode nativeMonitoringMode(OPCMonitoringParameters * _Nullable params) {
    if (!params) return opcua::MonitoringMode::Reporting;
    switch (params.monitoringMode) {
        case OPCMonitoringModeDisabled: return opcua::MonitoringMode::Disabled;
        case OPCMonitoringModeSampling: return opcua::MonitoringMode::Sampling;
        case OPCMonitoringModeReporting: return opcua::MonitoringMode::Reporting;
    }
    return opcua::MonitoringMode::Reporting;
}

- (opcua::MonitoringParameters)nativeMonitoringParameters:(OPCMonitoringParameters *)params {
    opcua::MonitoringParameters native;
    native.clientHandle = params.clientHandle > 0 ? params.clientHandle : _nextClientHandle++;
    if (params) {
        native.samplingInterval = params.samplingInterval;
        native.queueSize = params.queueSize;
        native.discardOldest = params.discardOldest;
        if (params.filter) {
            opcua::DataChangeFilter f;
            f.trigger = static_cast<opcua::DataChangeTrigger>(params.filter.trigger);
            f.deadbandType = static_cast<opcua::DeadbandType>(params.filter.deadbandType);
            f.deadbandValue = params.filter.deadbandValue;
            native.dataChangeFilter = f;
        }
    }
    return native;
}

- (OPCMonitoredItemResult *)createMonitoredItemForNode:(OPCNodeId *)nodeId
                                        inSubscription:(uint32_t)subscriptionId
                                        withParameters:(OPCMonitoringParameters *)params
                                                 error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    return bridgeCall<OPCMonitoredItemResult *>(error, nil, [&]() -> OPCMonitoredItemResult * {
        opcua::MonitoredItemCreateRequest request;
        request.nodeId = nativeNodeIdFromObjC(nodeId);
        request.attributeId = opcua::AttributeId::Value;
        request.monitoringMode = nativeMonitoringMode(params);
        request.parameters = [self nativeMonitoringParameters:params];
        auto result = _client->createMonitoredItem(subscriptionId, request);
        if (failed(result, error)) return nil;
        return objcMonitoredItemFromNative(result.value(), request.parameters.clientHandle);
    });
}

- (NSArray<OPCMonitoredItemResult *> *)createMonitoredItemsForNodes:(NSArray<OPCNodeId *> *)nodeIds
                                                     inSubscription:(uint32_t)subscriptionId
                                                     withParameters:(NSArray<OPCMonitoringParameters *> *)parameters
                                                         maxPerCall:(uint32_t)maxPerCall
                                                              error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    if (parameters.count != 1 && parameters.count != nodeIds.count) {
        if (error) *error = bridgeError(OPCUAErrorCodeInvalidArgument,
            NSLocalizedString(@"Pass one set of monitoring parameters, or one per node.", @"Bridge error"));
        return nil;
    }
    return bridgeCall<NSArray *>(error, nil, [&]() -> NSArray * {
        std::vector<opcua::MonitoredItemCreateRequest> requests;
        requests.reserve(nodeIds.count);
        for (NSUInteger i = 0; i < nodeIds.count; ++i) {
            opcua::MonitoredItemCreateRequest request;
            request.nodeId = nativeNodeIdFromObjC(nodeIds[i]);
            request.attributeId = opcua::AttributeId::Value;
            OPCMonitoringParameters *params = parameters.count == 1 ? parameters[0] : parameters[i];
            request.monitoringMode = nativeMonitoringMode(params);
            request.parameters = [self nativeMonitoringParameters:params];
            // One shared parameter set must still give every item its own handle.
            if (parameters.count == 1 && params.clientHandle > 0 && i > 0) {
                request.parameters.clientHandle = _nextClientHandle++;
            }
            requests.push_back(std::move(request));
        }
        auto result = _client->createMonitoredItems(subscriptionId, requests, maxPerCall);
        if (failed(result, error)) return nil;
        NSMutableArray *out = [NSMutableArray arrayWithCapacity:result.value().size()];
        for (size_t i = 0; i < result.value().size() && i < requests.size(); ++i) {
            [out addObject:objcMonitoredItemFromNative(result.value()[i], requests[i].parameters.clientHandle)];
        }
        return out;
    });
}

- (BOOL)deleteMonitoredItem:(uint32_t)monitoredItemId fromSubscription:(uint32_t)subscriptionId error:(NSError **)error {
    if (![self ensureClient:error]) return NO;
    return bridgeCall<BOOL>(error, NO, [&]() -> BOOL {
        return failed(_client->deleteMonitoredItem(subscriptionId, monitoredItemId), error) ? NO : YES;
    });
}

- (NSArray<OPCStatusCode *> *)deleteMonitoredItems:(NSArray<NSNumber *> *)monitoredItemIds
                                  fromSubscription:(uint32_t)subscriptionId
                                        maxPerCall:(uint32_t)maxPerCall
                                             error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    return bridgeCall<NSArray *>(error, nil, [&]() -> NSArray * {
        std::vector<uint32_t> ids;
        ids.reserve(monitoredItemIds.count);
        for (NSNumber *n in monitoredItemIds) ids.push_back(n.unsignedIntValue);
        auto result = _client->deleteMonitoredItems(subscriptionId, ids, maxPerCall);
        if (failed(result, error)) return nil;
        NSMutableArray *out = [NSMutableArray arrayWithCapacity:result.value().size()];
        for (const auto& status : result.value()) [out addObject:[[OPCStatusCode alloc] initWithCode:status.code]];
        return out;
    });
}

- (BOOL)setMonitoringMode:(OPCMonitoringMode)mode
         forMonitoredItem:(uint32_t)monitoredItemId
           inSubscription:(uint32_t)subscriptionId
                    error:(NSError **)error {
    if (![self ensureClient:error]) return NO;
    return bridgeCall<BOOL>(error, NO, [&]() -> BOOL {
        auto result = _client->setMonitoringMode(subscriptionId, monitoredItemId, static_cast<opcua::MonitoringMode>(mode));
        return failed(result, error) ? NO : YES;
    });
}

- (OPCMonitoredItemResult *)modifyMonitoredItem:(uint32_t)monitoredItemId
                                 inSubscription:(uint32_t)subscriptionId
                                 withParameters:(OPCMonitoringParameters *)params
                                          error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    return bridgeCall<OPCMonitoredItemResult *>(error, nil, [&]() -> OPCMonitoredItemResult * {
        opcua::MonitoringParameters native = [self nativeMonitoringParameters:params];
        // Modify keeps the handle the item was created with when none is given.
        if (params.clientHandle == 0) native.clientHandle = 0;
        auto result = _client->modifyMonitoredItem(subscriptionId, monitoredItemId, native);
        if (failed(result, error)) return nil;
        return objcMonitoredItemFromNative(result.value(), native.clientHandle);
    });
}

- (OPCMonitoredItemResult *)createEventMonitorForNode:(OPCNodeId *)nodeId
                                       inSubscription:(uint32_t)subscriptionId
                                       withParameters:(OPCMonitoringParameters *)params
                                                error:(NSError **)error {
    return [self createEventMonitorForNode:nodeId
                            inSubscription:subscriptionId
                            withParameters:params
                          ofTypeEventTypeId:nil
                              selectFields:nil
                                whereField:nil
                                   whereOp:-1
                                whereValue:nil
                                     error:error];
}

- (OPCMonitoredItemResult *)createEventMonitorForNode:(OPCNodeId *)nodeId
                                       inSubscription:(uint32_t)subscriptionId
                                       withParameters:(OPCMonitoringParameters *)params
                                     ofTypeEventTypeId:(OPCNodeId *)eventTypeNodeId
                                         selectFields:(NSArray<NSString *> *)selectFields
                                           whereField:(NSString *)whereField
                                              whereOp:(int32_t)whereOp
                                           whereValue:(NSString *)whereValue
                                                error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    return bridgeCall<OPCMonitoredItemResult *>(error, nil, [&]() -> OPCMonitoredItemResult * {
        opcua::EventFilter filter;
        opcua::MonitoringParameters monParams = [self nativeMonitoringParameters:params];
        monParams.dataChangeFilter.reset();

        opcua::NodeId customType;
        if (eventTypeNodeId) {
            opcua::NodeId typeId = nativeNodeIdFromObjC(eventTypeNodeId);
            if (!typeId.isNull()) {
                opcua::ContentFilterElement element;
                element.op = opcua::ContentFilterOperator::OfType;
                element.operandNodeId = typeId;
                filter.whereClause.push_back(element);
                customType = typeId;
            }
        }
        // Field keys ("Severity", "ActiveState/Id", "7:Custom") become select
        // clauses; namespaced keys resolve against the filtered event type.
        // Empty -> the C++ layer uses its default field set.
        for (NSString *field in selectFields) {
            filter.selectClauses.push_back(opcua::eventFieldOperand(stdString(field), customType));
        }
        // WhereClause comparison (e.g. "Severity >= 500"): a second condition
        // ANDed with OfType. whereOp < 0 disables it. The literal is typed
        // UInt16 for Severity, otherwise String.
        if (whereField.length > 0 && whereOp >= 0) {
            opcua::ContentFilterElement cmp;
            cmp.op = static_cast<opcua::ContentFilterOperator>(whereOp);
            cmp.fieldName = stdString(whereField);
            NSString *val = whereValue ?: @"";
            if ([whereField isEqualToString:@"Severity"]) {
                // Clamp into UInt16 range so a large/typo'd threshold doesn't
                // silently wrap (e.g. 70000 → 4464) and build a wrong filter.
                NSInteger sev = [val integerValue];
                if (sev < 0) sev = 0; else if (sev > UINT16_MAX) sev = UINT16_MAX;
                cmp.literalValue = opcua::Variant(static_cast<uint16_t>(sev));
            } else {
                cmp.literalValue = opcua::Variant(stdString(val));
            }
            filter.whereClause.push_back(cmp);
        }
        auto result = _client->createEventMonitor(subscriptionId, nativeNodeIdFromObjC(nodeId), filter, monParams);
        if (failed(result, error)) return nil;
        return objcMonitoredItemFromNative(result.value(), monParams.clientHandle);
    });
}

// History

- (OPCHistoryReadResult *)readHistoryRawForNode:(OPCNodeId *)nodeId
                                      startTime:(NSDate *)startTime
                                        endTime:(NSDate *)endTime
                                      maxValues:(uint32_t)maxValues
                                          error:(NSError **)error {
    return [self readHistoryRawForNode:nodeId startTime:startTime endTime:endTime maxValues:maxValues
                           cancelToken:nil error:error];
}

- (OPCHistoryReadResult *)readHistoryRawForNode:(OPCNodeId *)nodeId
                                      startTime:(NSDate *)startTime
                                        endTime:(NSDate *)endTime
                                      maxValues:(uint32_t)maxValues
                                    cancelToken:(OPCHistoryCancelToken *)cancelToken
                                          error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    opcua::HistoryCancelToken token = cancelToken ? [cancelToken nativeToken] : nullptr;
    return bridgeCall<OPCHistoryReadResult *>(error, nil, [&]() -> OPCHistoryReadResult * {
        auto result = _client->readHistoryRaw(nativeNodeIdFromObjC(nodeId), nativeDate(startTime),
                                              nativeDate(endTime), maxValues, token);
        if (failed(result, error)) return nil;
        NSMutableArray *values = [NSMutableArray arrayWithCapacity:result.value().dataValues.size()];
        for (const auto& dv : result.value().dataValues) [values addObject:objcDataValueFromNative(dv)];
        OPCHistoryReadResult *out = [[OPCHistoryReadResult alloc] init];
        out.values = values;
        out.moreDataAvailable = result.value().moreDataAvailable;
        return out;
    });
}

- (OPCHistoryEventsResult *)readHistoryEventsForNode:(OPCNodeId *)nodeId
                                           startTime:(NSDate *)startTime
                                             endTime:(NSDate *)endTime
                                           maxEvents:(uint32_t)maxEvents
                                               error:(NSError **)error {
    return [self readHistoryEventsForNode:nodeId startTime:startTime endTime:endTime maxEvents:maxEvents
                              cancelToken:nil error:error];
}

- (OPCHistoryEventsResult *)readHistoryEventsForNode:(OPCNodeId *)nodeId
                                           startTime:(NSDate *)startTime
                                             endTime:(NSDate *)endTime
                                           maxEvents:(uint32_t)maxEvents
                                         cancelToken:(OPCHistoryCancelToken *)cancelToken
                                               error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    opcua::HistoryCancelToken token = cancelToken ? [cancelToken nativeToken] : nullptr;
    return bridgeCall<OPCHistoryEventsResult *>(error, nil, [&]() -> OPCHistoryEventsResult * {
        bool more = false;
        auto result = _client->readHistoryEvents(nativeNodeIdFromObjC(nodeId), nativeDate(startTime),
                                                 nativeDate(endTime), maxEvents, &more, token);
        if (failed(result, error)) return nil;
        NSMutableArray *events = [NSMutableArray arrayWithCapacity:result.value().size()];
        for (const auto& ev : result.value()) [events addObject:objcEventFromNative(ev)];
        OPCHistoryEventsResult *out = [[OPCHistoryEventsResult alloc] init];
        out.events = events;
        out.moreDataAvailable = more;
        return out;
    });
}

- (void)cancelHistoryRead {
    if (_client) _client->cancelHistoryRead();
}

- (BOOL)historyUpdateInsertForNode:(OPCNodeId *)nodeId
                             value:(OPCVariant *)value
                        sourceTime:(NSDate *)sourceTime
                             error:(NSError **)error {
    if (![self ensureClient:error]) return NO;
    return bridgeCall<BOOL>(error, NO, [&]() -> BOOL {
        auto native = nativeVariantOrError(value, error);
        if (!native) return NO;
        auto result = _client->historyUpdateInsert(nativeNodeIdFromObjC(nodeId), *native, nativeDate(sourceTime));
        return failed(result, error) ? NO : YES;
    });
}

- (BOOL)historyUpdateReplaceForNode:(OPCNodeId *)nodeId
                              value:(OPCVariant *)value
                         sourceTime:(NSDate *)sourceTime
                              error:(NSError **)error {
    if (![self ensureClient:error]) return NO;
    return bridgeCall<BOOL>(error, NO, [&]() -> BOOL {
        auto native = nativeVariantOrError(value, error);
        if (!native) return NO;
        auto result = _client->historyUpdateReplace(nativeNodeIdFromObjC(nodeId), *native, nativeDate(sourceTime));
        return failed(result, error) ? NO : YES;
    });
}

- (BOOL)historyDeleteRawForNode:(OPCNodeId *)nodeId
                      startTime:(NSDate *)startTime
                        endTime:(NSDate *)endTime
                          error:(NSError **)error {
    if (![self ensureClient:error]) return NO;
    return bridgeCall<BOOL>(error, NO, [&]() -> BOOL {
        auto result = _client->historyDeleteRaw(nativeNodeIdFromObjC(nodeId), nativeDate(startTime), nativeDate(endTime));
        return failed(result, error) ? NO : YES;
    });
}

- (NSArray<OPCStatusCode *> *)historyDeleteAtTimeForNode:(OPCNodeId *)nodeId
                                                   times:(NSArray<NSDate *> *)times
                                                   error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    return bridgeCall<NSArray<OPCStatusCode *> *>(error, nil, [&]() -> NSArray<OPCStatusCode *> * {
        std::vector<opcua::DateTime> native;
        native.reserve(times.count);
        for (NSDate *time in times) native.push_back(nativeDate(time));
        auto result = _client->historyDeleteAtTime(nativeNodeIdFromObjC(nodeId), native);
        if (failed(result, error)) return nil;
        NSMutableArray *out = [NSMutableArray arrayWithCapacity:result.value().size()];
        for (const auto& status : result.value()) [out addObject:[[OPCStatusCode alloc] initWithCode:status.code]];
        return out;
    });
}

- (OPCHistoryReadResult *)readHistoryProcessedForNode:(OPCNodeId *)nodeId
                                            startTime:(NSDate *)startTime
                                              endTime:(NSDate *)endTime
                                   processingInterval:(double)processingInterval
                                        aggregateType:(OPCNodeId *)aggregateType
                                            maxValues:(uint32_t)maxValues
                                          cancelToken:(OPCHistoryCancelToken *)cancelToken
                                                error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    opcua::HistoryCancelToken token = cancelToken ? [cancelToken nativeToken] : nullptr;
    return bridgeCall<OPCHistoryReadResult *>(error, nil, [&]() -> OPCHistoryReadResult * {
        auto result = _client->readHistoryProcessed(nativeNodeIdFromObjC(nodeId), nativeDate(startTime),
                                                    nativeDate(endTime), processingInterval,
                                                    nativeNodeIdFromObjC(aggregateType), maxValues, token);
        if (failed(result, error)) return nil;
        NSMutableArray *values = [NSMutableArray arrayWithCapacity:result.value().dataValues.size()];
        for (const auto& dv : result.value().dataValues) [values addObject:objcDataValueFromNative(dv)];
        OPCHistoryReadResult *out = [[OPCHistoryReadResult alloc] init];
        out.values = values;
        out.moreDataAvailable = result.value().moreDataAvailable;
        return out;
    });
}

// Remote NodeManagement

- (OPCNodeId *)addObjectNodeOnServerWithParent:(OPCNodeId *)parent
                                   requestedId:(OPCNodeId *)requested
                                    browseName:(NSString *)browseName
                           browseNameNamespace:(uint16_t)bnNs
                                   displayName:(NSString *)displayName
                                         error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    return bridgeCall<OPCNodeId *>(error, nil, [&]() -> OPCNodeId * {
        auto result = _client->addObjectNode(nativeNodeIdFromObjC(parent), nativeNodeIdFromObjC(requested), bnNs,
                                             stdString(browseName), stdString(displayName ?: browseName),
                                             opcua::NodeId());
        if (failed(result, error)) return nil;
        return objcNodeIdFromNative(result.value());
    });
}

- (OPCNodeId *)addVariableNodeOnServerWithParent:(OPCNodeId *)parent
                                     requestedId:(OPCNodeId *)requested
                                      browseName:(NSString *)browseName
                             browseNameNamespace:(uint16_t)bnNs
                                     displayName:(NSString *)displayName
                                        dataType:(OPCNodeId *)dataType
                                           value:(OPCVariant *)value
                                           error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    return bridgeCall<OPCNodeId *>(error, nil, [&]() -> OPCNodeId * {
        auto native = nativeVariantOrError(value, error);
        if (!native) return nil;
        auto result = _client->addVariableNode(nativeNodeIdFromObjC(parent), nativeNodeIdFromObjC(requested), bnNs,
                                               stdString(browseName), stdString(displayName ?: browseName),
                                               nativeNodeIdFromObjC(dataType), *native);
        if (failed(result, error)) return nil;
        return objcNodeIdFromNative(result.value());
    });
}

- (BOOL)deleteNodeOnServer:(OPCNodeId *)nodeId deleteTargetReferences:(BOOL)deleteTargetReferences error:(NSError **)error {
    if (![self ensureClient:error]) return NO;
    return bridgeCall<BOOL>(error, NO, [&]() -> BOOL {
        return failed(_client->deleteNode(nativeNodeIdFromObjC(nodeId), deleteTargetReferences), error) ? NO : YES;
    });
}

- (BOOL)addReferenceOnServerFrom:(OPCNodeId *)source
                            type:(OPCNodeId *)referenceType
                              to:(OPCNodeId *)target
                       isForward:(BOOL)isForward
                           error:(NSError **)error {
    if (![self ensureClient:error]) return NO;
    return bridgeCall<BOOL>(error, NO, [&]() -> BOOL {
        auto result = _client->addReference(nativeNodeIdFromObjC(source), nativeNodeIdFromObjC(referenceType),
                                            nativeNodeIdFromObjC(target), isForward);
        return failed(result, error) ? NO : YES;
    });
}

- (NSArray<OPCNodeId *> *)queryInstancesOfType:(OPCNodeId *)typeId
                               includeSubtypes:(BOOL)includeSubtypes
                                    maxResults:(uint32_t)maxResults
                                         error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    return bridgeCall<NSArray *>(error, nil, [&]() -> NSArray * {
        auto result = _client->queryInstancesOfType(nativeNodeIdFromObjC(typeId), includeSubtypes, maxResults);
        if (failed(result, error)) return nil;
        NSMutableArray<OPCNodeId *> *out = [NSMutableArray arrayWithCapacity:result.value().size()];
        for (const auto& nid : result.value()) [out addObject:objcNodeIdFromNative(nid)];
        return out;
    });
}

// Namespace Operations

- (NSArray<NSString *> *)getNamespaceArrayWithError:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    return bridgeCall<NSArray *>(error, nil, [&]() -> NSArray * {
        auto result = _client->getNamespaceArray();
        if (failed(result, error)) return nil;
        return objcStrings(result.value());
    });
}

- (NSNumber *)namespaceIndexForUri:(NSString *)namespaceUri error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    return bridgeCall<NSNumber *>(error, nil, [&]() -> NSNumber * {
        auto result = _client->getNamespaceIndex(stdString(namespaceUri));
        if (failed(result, error)) return nil;
        return @(result.value());
    });
}

- (NSString *)getNamespaceUriForIndex:(uint16_t)index error:(NSError **)error {
    if (![self ensureClient:error]) return nil;
    return bridgeCall<NSString *>(error, nil, [&]() -> NSString * {
        auto result = _client->getNamespaceUri(index);
        if (failed(result, error)) return nil;
        return safeNSString(result.value());
    });
}

// Processing

- (void)startAsyncProcessing {
    if (!_client) return;
    bridgeCall<int>(nil, 0, [&]() -> int {
        _client->runAsync();
        return 0;
    });
}

- (void)stopAsyncProcessing {
    if (!_client) return;
    bridgeCall<int>(nil, 0, [&]() -> int {
        _client->stopAsync();
        return 0;
    });
}

- (void)runIterateWithTimeout:(uint16_t)timeoutMs {
    if (!_client) return;
    bridgeCall<int>(nil, 0, [&]() -> int {
        _client->runIterate(timeoutMs);
        return 0;
    });
}

- (BOOL)isProcessing {
    return _client && _client->isRunning();
}

// Statistics

- (OPCClientStatistics *)statistics {
    OPCClientStatistics *result = [[OPCClientStatistics alloc] init];
    if (!_client) return result;
    const auto stats = _client->getStatistics();
    result.messagesSent = stats.messagesSent;
    result.messagesReceived = stats.messagesReceived;
    result.requestsTimedOut = stats.requestsTimedOut;
    result.subscriptionNotifications = stats.subscriptionNotifications;
    result.connectAttempts = stats.connectAttempts;
    result.reconnects = stats.reconnects;
    result.connectedSince = objcDate(stats.connectedSince);
    return result;
}

@end

// Simulation Server Bridge

@implementation OPCServerMethodArgument
- (instancetype)init {
    if (self = [super init]) {
        _name = @"";
        _valueRank = -1;
    }
    return self;
}
@end

@implementation OPCServerEnumValue
- (instancetype)init {
    if (self = [super init]) { _name = @""; }
    return self;
}
@end

@implementation OPCServerStructureField
- (instancetype)init {
    if (self = [super init]) {
        _name = @"";
        _valueRank = -1;
    }
    return self;
}
@end

@implementation OPCServerNodeDescriptor
- (instancetype)init {
    if (self = [super init]) {
        _nodeId = [[OPCNodeId alloc] initWithNamespace:0 numericId:0];
        _browseName = @"";
        _displayName = @"";
        _browseNameNamespace = 0;
        _valueRank = -1;
        _accessLevel = 3;
        _isAbstract = NO;
        _simulate = YES;
        _nodeClass = OPCNodeClassObject;
    }
    return self;
}
@end

@implementation OPCServerReferenceDescriptor
- (instancetype)init {
    if (self = [super init]) {
        _source = [[OPCNodeId alloc] initWithNamespace:0 numericId:0];
        _referenceType = [[OPCNodeId alloc] initWithNamespace:0 numericId:0];
        _target = [[OPCNodeId alloc] initWithNamespace:0 numericId:0];
        _isForward = YES;
    }
    return self;
}
@end

@implementation OPCServerLoadFailure
- (instancetype)init {
    if (self = [super init]) {
        _nodeId = [[OPCNodeId alloc] initWithNamespace:0 numericId:0];
        _message = @"";
    }
    return self;
}
@end

@implementation OPCServerEndpoint
- (instancetype)init {
    if (self = [super init]) {
        _securityPolicyUri = @"";
        _securityMode = 1;
        _userTokenTypes = @[];
    }
    return self;
}
@end

@implementation OPCServerSecurityConfiguration
- (instancetype)init {
    if (self = [super init]) {
        _allowNoneEndpoint = YES;
        _allowAnonymous = YES;
        _users = @{};
        _certificateDirectory = @"";
        _trustedCertificatePaths = @[];
    }
    return self;
}
@end

@implementation OPCServerPubSubIdentifiers
- (instancetype)init {
    if (self = [super init]) {
        // Defaults of the app's own publisher, so loopback works unchanged.
        _publisherIdKind = OPCServerPublisherIdKindUInt16;
        _numericPublisherId = 2234;
        _stringPublisherId = @"";
        _writerGroupId = 100;
        _dataSetWriterId = 62541;
    }
    return self;
}
@end

@implementation OPCServerPubSubField
- (instancetype)init {
    if (self = [super init]) {
        _name = @"";
        _builtinType = 11;
    }
    return self;
}
@end

@implementation OPCUASimulationServer {
    std::unique_ptr<opcua::Server> _server;
    std::atomic<bool> _cancelLoad;
}

- (instancetype)init {
    if (self = [super init]) {
        _server = std::make_unique<opcua::Server>();
        _cancelLoad = false;
    }
    return self;
}

/// The C++ server could not be created (allocation failed in -init).
static NSError *serverNotInitializedError(void) {
    return bridgeError(OPCUAErrorCodeNotConnected,
                       NSLocalizedString(@"The simulation server could not be initialized.", @"Bridge error"));
}

static os_log_t simBridgeLog(void) {
    static os_log_t log = os_log_create("com.LucasAapps.iOPCPlayer", "simserver");
    return log;
}

// Run a C++ call; an exception (bad_alloc, system_error from thread joins, …)
// becomes an NSError instead of terminating the app.
template <typename F>
static BOOL simGuarded(NSError **error, NSString *what, F&& body) {
    try {
        return body();
    } catch (const std::exception& e) {
        if (error) *error = bridgeError(OPCUAErrorCodeServiceFailed,
            [NSString stringWithFormat:@"%@ failed: %@", what, safeNSString(e.what())]);
    } catch (...) {
        if (error) *error = bridgeError(OPCUAErrorCodeServiceFailed,
            [NSString stringWithFormat:@"%@ failed: unknown C++ exception", what]);
    }
    return NO;
}

template <typename F>
static void simGuardedVoid(const char *what, F&& body) {
    try {
        body();
    } catch (const std::exception& e) {
        os_log_error(simBridgeLog(), "%{public}s failed: %{public}s", what, e.what());
    } catch (...) {
        os_log_error(simBridgeLog(), "%{public}s failed: unknown C++ exception", what);
    }
}

// Translate an ObjC OPCNodeId into the C++ NodeId (all identifier types).
static opcua::NodeId serverNativeNodeId(OPCNodeId *nodeId) {
    return nativeNodeIdFromObjC(nodeId);
}

static std::string serverString(NSString *text) {
    return std::string([(text ?: @"") UTF8String] ?: "");
}

// Literal text of one array element / scalar for the server-side parser.
static NSString *serverLiteral(id element) {
    if ([element isKindOfClass:[NSString class]]) return element;
    if ([element isKindOfClass:[NSNumber class]]) {
        NSNumber *n = element;
        if (CFGetTypeID((__bridge CFTypeRef)n) == CFBooleanGetTypeID()) return n.boolValue ? @"true" : @"false";
        return n.stringValue;
    }
    if ([element isKindOfClass:[NSUUID class]]) return [(NSUUID *)element UUIDString];
    if ([element isKindOfClass:[OPCNodeId class]]) return [(OPCNodeId *)element toString];
    if ([element isKindOfClass:[NSDate class]]) {
        NSISO8601DateFormatter *f = [[NSISO8601DateFormatter alloc] init];
        return [f stringFromDate:element];
    }
    if ([element isKindOfClass:[NSData class]]) return [(NSData *)element base64EncodedStringWithOptions:0];
    if ([element isKindOfClass:[OPCVariant class]]) return [(OPCVariant *)element toString];
    return [element description] ?: @"";
}

// Translate an ObjC OPCVariant into the C++ Variant. Scalars keep their exact
// type; arrays travel as element literals that the server parses for the
// node's DataType. A nil value becomes an empty Variant; the server then
// derives a typed default from the node's DataType.
static opcua::Variant serverNativeVariant(OPCVariant *value) {
    if (!value || value.value == nil) return opcua::Variant();
    if (value.isArray) {
        // Typed arrays (and matrix shapes) like a client write; text
        // literals for another DataType fall back to per-element parsing.
        if (NativeVariant typed = nativeVariantFromObjC(value)) return std::move(*typed);
        NSArray *items = [value.value isKindOfClass:[NSArray class]] ? (NSArray *)value.value : @[];
        std::vector<std::string> texts;
        texts.reserve(items.count);
        for (id element in items) texts.push_back(serverString(serverLiteral(element)));
        return opcua::Variant(std::move(texts));
    }
    switch (value.builtinType) {
        case OPCBuiltinTypeBoolean: return opcua::Variant(static_cast<bool>([value boolValue]));
        case OPCBuiltinTypeSByte:   return opcua::Variant(static_cast<int8_t>([value int32Value]));
        case OPCBuiltinTypeByte:    return opcua::Variant(static_cast<uint8_t>([value uint32Value]));
        case OPCBuiltinTypeInt16:   return opcua::Variant(static_cast<int16_t>([value int32Value]));
        case OPCBuiltinTypeUInt16:  return opcua::Variant(static_cast<uint16_t>([value uint32Value]));
        case OPCBuiltinTypeInt32:   return opcua::Variant(static_cast<int32_t>([value int32Value]));
        case OPCBuiltinTypeUInt32:  return opcua::Variant(static_cast<uint32_t>([value uint32Value]));
        case OPCBuiltinTypeInt64:   return opcua::Variant(static_cast<int64_t>([value int64Value]));
        case OPCBuiltinTypeUInt64:  return opcua::Variant(static_cast<uint64_t>([value uint64Value]));
        case OPCBuiltinTypeFloat:   return opcua::Variant([value floatValue]);
        case OPCBuiltinTypeDouble:  return opcua::Variant([value doubleValue]);
        case OPCBuiltinTypeDateTime: {
            NSDate *d = [value dateValue];
            if (!d) break;
            auto tp = opcua::DateTime(std::chrono::duration_cast<opcua::DateTime::duration>(
                std::chrono::duration<double>([d timeIntervalSince1970])));
            return opcua::Variant(tp);
        }
        case OPCBuiltinTypeByteString: {
            NSData *data = [value dataValue];
            if (!data) break;
            const uint8_t *p = static_cast<const uint8_t *>(data.bytes);
            return opcua::Variant(opcua::Variant::ByteString{std::vector<uint8_t>(p, p + data.length)});
        }
        case OPCBuiltinTypeNodeId:
            if (OPCNodeId *nid = [value nodeIdValue]) return opcua::Variant(nativeNodeIdFromObjC(nid));
            break;
        case OPCBuiltinTypeStatusCode:
            if ([value.value isKindOfClass:[NSNumber class]])
                return opcua::Variant(opcua::StatusCode{static_cast<uint32_t>([value uint32Value])});
            break;
        case OPCBuiltinTypeLocalizedText:
            return opcua::Variant(opcua::LocalizedText{std::string(),
                std::string([([value stringValue] ?: @"") UTF8String] ?: "")});
        default:
            break;
    }
    // Guid, QualifiedName, String and anything else textual: the server
    // parses the literal for the node's DataType.
    return opcua::Variant(serverString(serverLiteral(value.value)));
}

static std::vector<opcua::MethodArgument> serverArguments(NSArray<OPCServerMethodArgument *> *src) {
    std::vector<opcua::MethodArgument> out;
    for (OPCServerMethodArgument *a in src) {
        opcua::MethodArgument m;
        m.name = serverString(a.name);
        if (a.dataType) m.dataType = serverNativeNodeId(a.dataType);
        m.valueRank = a.valueRank;
        if (a.argDescription) m.description = serverString(a.argDescription);
        out.push_back(std::move(m));
    }
    return out;
}

static opcua::ServerNodeDescriptor serverDescriptor(OPCServerNodeDescriptor *d) {
    opcua::ServerNodeDescriptor desc;
    desc.nodeId = serverNativeNodeId(d.nodeId);
    desc.browseName = serverString(d.browseName);
    desc.browseNameNs = d.browseNameNamespace;
    desc.displayName = serverString(d.displayName.length ? d.displayName : d.browseName);
    if (d.nodeDescription) desc.description = serverString(d.nodeDescription);
    desc.nodeClass = static_cast<opcua::NodeClass>(d.nodeClass);
    if (d.parentNodeId) desc.parentNodeId = serverNativeNodeId(d.parentNodeId);
    if (d.referenceToParent) desc.referenceToParent = serverNativeNodeId(d.referenceToParent);
    desc.noParent = d.noParent;
    if (d.typeDefinition) desc.typeDefinition = serverNativeNodeId(d.typeDefinition);
    if (d.dataType) desc.dataType = serverNativeNodeId(d.dataType);
    if (d.value) desc.value = serverNativeVariant(d.value);
    desc.valueRank = d.valueRank;
    for (NSNumber *dim in d.arrayDimensions) desc.arrayDimensions.push_back(dim.unsignedIntValue);
    // A matrix value brings its shape when the descriptor has none.
    if (desc.arrayDimensions.empty()) {
        for (NSNumber *dim in d.value.arrayDimensions) desc.arrayDimensions.push_back(dim.unsignedIntValue);
    }
    desc.accessLevel = d.accessLevel;
    desc.writeMask = d.writeMask;
    desc.isAbstract = d.isAbstract;
    desc.symmetric = d.symmetric;
    if (d.inverseName) desc.inverseName = serverString(d.inverseName);
    desc.eventNotifier = d.eventNotifier;
    desc.historizing = d.historizing;
    desc.historySourceTimestampsOnly = d.historySourceTimestampsOnly;
    desc.minimumSamplingInterval = d.minimumSamplingInterval;
    desc.simulate = d.simulate;
    desc.inputArguments = serverArguments(d.inputArguments);
    desc.outputArguments = serverArguments(d.outputArguments);
    if (d.inputArgumentsNodeId) desc.inputArgumentsNodeId = serverNativeNodeId(d.inputArgumentsNodeId);
    if (d.outputArgumentsNodeId) desc.outputArgumentsNodeId = serverNativeNodeId(d.outputArgumentsNodeId);
    for (OPCServerEnumValue *e in d.enumValues) {
        desc.enumValues.push_back({e.value, serverString(e.name), serverString(e.valueDescription)});
    }
    desc.synthesizeEnumProperty = d.synthesizeEnumProperty;
    for (OPCServerStructureField *f in d.structureFields) {
        opcua::StructureFieldDefinition field;
        field.name = serverString(f.name);
        if (f.dataType) field.dataType = serverNativeNodeId(f.dataType);
        field.valueRank = f.valueRank;
        field.isOptional = f.isOptional;
        desc.structureFields.push_back(std::move(field));
    }
    if (d.binaryEncodingId) desc.binaryEncodingId = serverNativeNodeId(d.binaryEncodingId);
    return desc;
}

static opcua::PubSubIdentifiers serverPubSubIds(OPCServerPubSubIdentifiers *ids) {
    opcua::PubSubIdentifiers out;
    if (!ids) return out;
    switch (ids.publisherIdKind) {
        case OPCServerPublisherIdKindByte:   out.kind = opcua::PubSubIdentifiers::PublisherIdKind::Byte; break;
        case OPCServerPublisherIdKindUInt16: out.kind = opcua::PubSubIdentifiers::PublisherIdKind::UInt16; break;
        case OPCServerPublisherIdKindUInt32: out.kind = opcua::PubSubIdentifiers::PublisherIdKind::UInt32; break;
        case OPCServerPublisherIdKindUInt64: out.kind = opcua::PubSubIdentifiers::PublisherIdKind::UInt64; break;
        case OPCServerPublisherIdKindString: out.kind = opcua::PubSubIdentifiers::PublisherIdKind::String; break;
    }
    out.numericId = ids.numericPublisherId;
    out.stringId = serverString(ids.stringPublisherId);
    out.writerGroupId = ids.writerGroupId;
    out.dataSetWriterId = ids.dataSetWriterId;
    return out;
}

static NSString *describeLoadFailure(const opcua::ServerLoadFailure& f) {
    NSString *status = safeNSString(f.status.toString());
    NSString *detail = f.message.empty() ? status
        : [NSString stringWithFormat:@"%@ (%@)", safeNSString(f.message), status];
    if (!f.isReference) {
        return [NSString stringWithFormat:@"%@: %@", [objcNodeIdFromNative(f.nodeId) toString], detail];
    }
    return [NSString stringWithFormat:@"%@ -[%@]-> %@: %@",
            [objcNodeIdFromNative(f.nodeId) toString],
            [objcNodeIdFromNative(f.referenceType) toString],
            [objcNodeIdFromNative(f.target) toString], detail];
}

static NSArray<NSString *> *stringArray(const std::vector<std::string>& v) {
    NSMutableArray<NSString *> *out = [NSMutableArray arrayWithCapacity:v.size()];
    for (const auto& s : v) [out addObject:safeNSString(s)];
    return out;
}

- (BOOL)isRunning { return _server && _server->isRunning(); }
- (uint16_t)port { return _server ? _server->port() : 0; }
- (NSString *)endpointUrl {
    return _server ? safeNSString(_server->endpointUrl()) : @"";
}
- (NSUInteger)customNodeCount {
    return _server ? _server->customNodeCount() : 0;
}
- (NSUInteger)pendingNodeCount {
    return _server ? _server->pendingNodeCount() : 0;
}
- (BOOL)isPublisherEnabled { return _server && _server->publisherEnabled(); }
- (BOOL)isSubscriberEnabled { return _server && _server->subscriberEnabled(); }
- (uint64_t)subscriberReceivedCount { return _server ? _server->subscriberReceivedCount() : 0; }
- (uint32_t)simulationInterval { return _server ? _server->simulationInterval() : 1000; }
- (uint64_t)lastTickMicros { return _server ? _server->lastTickMicros() : 0; }
- (NSUInteger)pausedSimulationCount { return _server ? _server->pausedSimulationCount() : 0; }

- (NSUInteger)failedNodeCount {
    if (!_server) return 0;
    NSUInteger n = 0;
    for (const auto& f : _server->loadFailures()) if (!f.isReference) ++n;
    return n;
}
- (NSUInteger)failedReferenceCount {
    if (!_server) return 0;
    NSUInteger n = 0;
    for (const auto& f : _server->loadFailures()) if (f.isReference) ++n;
    return n;
}
- (NSArray<NSString *> *)failedNodeIds {
    NSMutableArray<NSString *> *ids = [NSMutableArray array];
    if (_server) {
        for (const auto& f : _server->loadFailures()) {
            if (!f.isReference) [ids addObject:[objcNodeIdFromNative(f.nodeId) toString]];
        }
    }
    return ids;
}
- (NSArray<NSString *> *)loadFailureDescriptions {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    if (_server) {
        for (const auto& f : _server->loadFailures()) [lines addObject:describeLoadFailure(f)];
    }
    return lines;
}
- (NSArray<OPCServerLoadFailure *> *)loadFailures {
    NSMutableArray<OPCServerLoadFailure *> *out = [NSMutableArray array];
    if (!_server) return out;
    for (const auto& f : _server->loadFailures()) {
        OPCServerLoadFailure *o = [[OPCServerLoadFailure alloc] init];
        o.isReference = f.isReference;
        o.nodeId = objcNodeIdFromNative(f.nodeId);
        if (f.isReference) {
            o.referenceType = objcNodeIdFromNative(f.referenceType);
            o.target = objcNodeIdFromNative(f.target);
        }
        o.statusCode = f.status.code;
        o.message = safeNSString(f.message);
        [out addObject:o];
    }
    return out;
}

- (OPCServerStartFailure)lastStartFailure {
    if (!_server) return OPCServerStartFailureNone;
    switch (_server->lastStartFailure()) {
        case opcua::ServerStartFailure::None:             return OPCServerStartFailureNone;
        case opcua::ServerStartFailure::PortInUse:        return OPCServerStartFailurePortInUse;
        case opcua::ServerStartFailure::PermissionDenied: return OPCServerStartFailurePermissionDenied;
        case opcua::ServerStartFailure::Certificate:      return OPCServerStartFailureCertificate;
        case opcua::ServerStartFailure::Other:            return OPCServerStartFailureOther;
    }
    return OPCServerStartFailureOther;
}

- (NSArray<OPCServerEndpoint *> *)endpoints {
    NSMutableArray<OPCServerEndpoint *> *out = [NSMutableArray array];
    if (!_server) return out;
    for (const auto& e : _server->endpoints()) {
        OPCServerEndpoint *o = [[OPCServerEndpoint alloc] init];
        o.securityPolicyUri = safeNSString(e.securityPolicyUri);
        o.securityMode = e.securityMode;
        NSMutableArray<NSNumber *> *tokens = [NSMutableArray array];
        for (int32_t t : e.userTokenTypes) [tokens addObject:@(t)];
        o.userTokenTypes = tokens;
        [out addObject:o];
    }
    return out;
}

- (NSArray<NSString *> *)remoteEndpointUrls {
    return _server ? stringArray(_server->remoteEndpointUrls()) : @[];
}

- (NSArray<NSString *> *)namespaceArray {
    if (!_server) return @[];
    NSArray<NSString *> *result = @[];
    simGuarded(nil, @"Read namespaces", [&]() -> BOOL {
        result = stringArray(_server->namespaceArray());
        return YES;
    });
    return result;
}

- (NSArray<NSString *> *)serverLogLines {
    return _server ? stringArray(_server->logLines()) : @[];
}
- (uint64_t)serverLogGeneration { return _server ? _server->logGeneration() : 0; }

- (void)setApplicationName:(NSString *)name {
    if (_server) _server->setApplicationName(serverString(name));
}

- (void)setSecurityConfiguration:(OPCServerSecurityConfiguration *)c {
    if (!_server || !c) return;
    opcua::ServerSecurityOptions o;
    o.enableEncryption = c.enableEncryption;
    o.allowNoneEndpoint = c.allowNoneEndpoint;
    o.allowAnonymous = c.allowAnonymous;
    NSArray<NSString *> *names = [c.users.allKeys sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *user in names) o.users.emplace_back(serverString(user), serverString(c.users[user]));
    o.allowRemote = c.allowRemote;
    o.certificateDirectory = serverString(c.certificateDirectory);
    for (NSString *path in c.trustedCertificatePaths) o.trustedCertificatePaths.push_back(serverString(path));
    o.acceptAllClientCertificates = c.acceptAllClientCertificates;
    _server->setSecurityOptions(o);
}

- (void)setSimulateValues:(BOOL)on { if (_server) _server->setSimulateValues(on); }
- (void)setSimulateEvents:(BOOL)on { if (_server) _server->setSimulateEvents(on); }
- (void)setMaxSubscriptionsPerSession:(uint32_t)count {
    if (_server) _server->setMaxSubscriptionsPerSession(count);
}
- (void)setEventSimulationType:(OPCNodeId *)eventType source:(OPCNodeId *)source {
    if (!_server) return;
    const opcua::NodeId type = eventType ? serverNativeNodeId(eventType) : opcua::NodeId();
    const opcua::NodeId origin = source ? serverNativeNodeId(source) : opcua::NodeId();
    simGuardedVoid("Set event simulation", [&] { _server->setEventSimulation(type, origin); });
}
- (void)setSimulationInterval:(uint32_t)milliseconds {
    if (_server) simGuardedVoid("Set simulation interval", [&] { _server->setSimulationInterval(milliseconds); });
}
- (void)resumeSimulation {
    if (_server) simGuardedVoid("Resume simulation", [&] { _server->resumeSimulation(); });
}

- (uint64_t)addReverseConnectToUrl:(NSString *)url error:(NSError **)error {
    if (!_server) { if (error) *error = serverNotInitializedError(); return 0; }
    uint64_t handle = 0;
    simGuarded(error, @"Reverse connect", [&]() -> BOOL {
        auto result = _server->addReverseConnect(serverString(url));
        if (!result) { if (error) *error = createErrorFromResult(result); return NO; }
        handle = result.value();
        return YES;
    });
    return handle;
}

- (void)removeReverseConnect:(uint64_t)handle {
    if (_server) simGuardedVoid("Remove reverse connect", [&] { _server->removeReverseConnect(handle); });
}

- (BOOL)enablePublisherWithInterval:(double)intervalMs url:(NSString *)url error:(NSError **)error {
    return [self enablePublisherWithInterval:intervalMs url:url
                                 identifiers:[[OPCServerPubSubIdentifiers alloc] init] error:error];
}

- (BOOL)enablePublisherWithInterval:(double)intervalMs url:(NSString *)url
                        identifiers:(OPCServerPubSubIdentifiers *)identifiers error:(NSError **)error {
    if (!_server) { if (error) *error = serverNotInitializedError(); return NO; }
    return simGuarded(error, @"Enable publisher", [&]() -> BOOL {
        auto result = _server->enablePublisher(intervalMs, serverString(url), serverPubSubIds(identifiers));
        if (!result) { if (error) *error = createErrorFromResult(result); return NO; }
        return YES;
    });
}
- (void)disablePublisher {
    if (_server) simGuardedVoid("Disable publisher", [&] { _server->disablePublisher(); });
}

- (BOOL)enableSubscriberWithUrl:(NSString *)url error:(NSError **)error {
    return [self enableSubscriberWithUrl:url identifiers:[[OPCServerPubSubIdentifiers alloc] init]
                                  fields:@[] error:error];
}

- (BOOL)enableSubscriberWithUrl:(NSString *)url identifiers:(OPCServerPubSubIdentifiers *)identifiers
                         fields:(NSArray<OPCServerPubSubField *> *)fields error:(NSError **)error {
    if (!_server) { if (error) *error = serverNotInitializedError(); return NO; }
    std::vector<opcua::PubSubFieldDefinition> defs;
    for (OPCServerPubSubField *f in fields) defs.push_back({serverString(f.name), f.builtinType});
    return simGuarded(error, @"Enable subscriber", [&]() -> BOOL {
        auto result = _server->enableSubscriber(serverString(url), serverPubSubIds(identifiers), defs);
        if (!result) { if (error) *error = createErrorFromResult(result); return NO; }
        return YES;
    });
}
- (void)disableSubscriber {
    if (_server) simGuardedVoid("Disable subscriber", [&] { _server->disableSubscriber(); });
}

- (BOOL)startOnPort:(uint16_t)port error:(NSError **)error {
    if (!_server) { if (error) *error = serverNotInitializedError(); return NO; }
    return simGuarded(error, @"Start server", [&]() -> BOOL {
        auto result = _server->start(port);
        if (!result) { if (error) *error = createErrorFromResult(result); return NO; }
        return YES;
    });
}

- (void)stop {
    if (_server) simGuardedVoid("Stop server", [&] { _server->stop(); });
}
- (void)clearNodes {
    if (_server) simGuardedVoid("Clear model", [&] { _server->clearCustomNodes(); });
}

- (BOOL)loadModelWithNodes:(NSArray<OPCServerNodeDescriptor *> *)nodes
                references:(NSArray<OPCServerReferenceDescriptor *> *)references
                namespaces:(NSArray<NSString *> *)namespaces
                  progress:(void (^)(NSInteger, NSInteger))progress
                     error:(NSError **)error {
    if (!_server) { if (error) *error = serverNotInitializedError(); return NO; }
    _cancelLoad = false;
    return simGuarded(error, @"Load model", [&]() -> BOOL {
        std::vector<opcua::ServerNodeDescriptor> nativeNodes;
        nativeNodes.reserve(nodes.count);
        for (OPCServerNodeDescriptor *d in nodes) {
            @autoreleasepool { nativeNodes.push_back(serverDescriptor(d)); }
        }
        std::vector<opcua::ServerReference> nativeRefs;
        nativeRefs.reserve(references.count);
        for (OPCServerReferenceDescriptor *r in references) {
            @autoreleasepool {
                nativeRefs.push_back({serverNativeNodeId(r.source), serverNativeNodeId(r.referenceType),
                                      serverNativeNodeId(r.target), static_cast<bool>(r.isForward)});
            }
        }
        std::vector<std::string> nativeNamespaces;
        for (NSString *uri in namespaces) nativeNamespaces.push_back(serverString(uri));
        opcua::ServerLoadProgress report;
        if (progress) {
            void (^block)(NSInteger, NSInteger) = [progress copy];
            report = [block](size_t done, size_t total) {
                block(static_cast<NSInteger>(done), static_cast<NSInteger>(total));
            };
        }
        auto result = _server->loadModel(std::move(nativeNodes), std::move(nativeRefs),
                                         std::move(nativeNamespaces), report, &_cancelLoad);
        if (!result) { if (error) *error = createErrorFromResult(result); return NO; }
        return YES;
    });
}

- (void)cancelLoad { _cancelLoad = true; }

- (BOOL)addNode:(OPCServerNodeDescriptor *)d error:(NSError **)error {
    if (!_server) { if (error) *error = serverNotInitializedError(); return NO; }
    return simGuarded(error, @"Add node", [&]() -> BOOL {
        auto result = _server->addNode(serverDescriptor(d));
        if (!result) { if (error) *error = createErrorFromResult(result); return NO; }
        return YES;
    });
}

- (BOOL)addReferenceFrom:(OPCNodeId *)source
                    type:(OPCNodeId *)referenceType
                      to:(OPCNodeId *)target
               isForward:(BOOL)isForward
                   error:(NSError **)error {
    if (!_server) { if (error) *error = serverNotInitializedError(); return NO; }
    return simGuarded(error, @"Add reference", [&]() -> BOOL {
        auto result = _server->addReference(serverNativeNodeId(source), serverNativeNodeId(referenceType),
                                            serverNativeNodeId(target), isForward);
        if (!result) { if (error) *error = createErrorFromResult(result); return NO; }
        return YES;
    });
}

+ (BOOL)isPortInUse:(uint16_t)port {
    return opcua::Server::isPortInUse(port);
}

+ (uint16_t)firstFreePortFrom:(uint16_t)from to:(uint16_t)to {
    for (uint32_t p = from; p <= to && p <= 65535; ++p) {
        if (!opcua::Server::isPortInUse(static_cast<uint16_t>(p))) return static_cast<uint16_t>(p);
    }
    return 0;
}

@end
