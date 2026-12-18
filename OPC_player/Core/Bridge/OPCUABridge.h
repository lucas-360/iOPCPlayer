//
//  OPCUABridge.h
//  OPC_player
//
//  Objective-C bridge header for Swift to communicate with C++ OPC UA client
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//
//  Sendability: every result type is immutable (readonly here, written only
//  inside OPCUABridge.mm before it is returned) and therefore NS_SWIFT_SENDABLE.
//  Input builders (OPCBrowseDescription, OPCSubscriptionParameters,
//  OPCMonitoringParameters, OPCDataChangeFilter, OPCClientConfig) stay mutable
//  and are not Sendable: build them where they are used.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Enumerations

typedef NS_ENUM(NSInteger, OPCNodeIdType) {
    OPCNodeIdTypeNumeric = 0,
    OPCNodeIdTypeString = 1,
    OPCNodeIdTypeGuid = 2,
    OPCNodeIdTypeByteString = 3
};

typedef NS_ENUM(NSInteger, OPCNodeClass) {
    OPCNodeClassUnspecified = 0,
    OPCNodeClassObject = 1,
    OPCNodeClassVariable = 2,
    OPCNodeClassMethod = 4,
    OPCNodeClassObjectType = 8,
    OPCNodeClassVariableType = 16,
    OPCNodeClassReferenceType = 32,
    OPCNodeClassDataType = 64,
    OPCNodeClassView = 128
};

typedef NS_ENUM(NSInteger, OPCBrowseDirection) {
    OPCBrowseDirectionForward = 0,
    OPCBrowseDirectionInverse = 1,
    OPCBrowseDirectionBoth = 2
};

typedef NS_ENUM(NSInteger, OPCMessageSecurityMode) {
    OPCMessageSecurityModeInvalid = 0,
    OPCMessageSecurityModeNone = 1,
    OPCMessageSecurityModeSign = 2,
    OPCMessageSecurityModeSignAndEncrypt = 3
};

typedef NS_ENUM(NSInteger, OPCUserTokenType) {
    OPCUserTokenTypeAnonymous = 0,
    OPCUserTokenTypeUserName = 1,
    OPCUserTokenTypeCertificate = 2,
    OPCUserTokenTypeIssuedToken = 3
};

typedef NS_ENUM(NSInteger, OPCMonitoringMode) {
    OPCMonitoringModeDisabled = 0,
    OPCMonitoringModeSampling = 1,
    OPCMonitoringModeReporting = 2
};

typedef NS_ENUM(NSInteger, OPCBuiltinType) {
    OPCBuiltinTypeBoolean = 1,
    OPCBuiltinTypeSByte = 2,
    OPCBuiltinTypeByte = 3,
    OPCBuiltinTypeInt16 = 4,
    OPCBuiltinTypeUInt16 = 5,
    OPCBuiltinTypeInt32 = 6,
    OPCBuiltinTypeUInt32 = 7,
    OPCBuiltinTypeInt64 = 8,
    OPCBuiltinTypeUInt64 = 9,
    OPCBuiltinTypeFloat = 10,
    OPCBuiltinTypeDouble = 11,
    OPCBuiltinTypeString = 12,
    OPCBuiltinTypeDateTime = 13,
    OPCBuiltinTypeGuid = 14,
    OPCBuiltinTypeByteString = 15,
    OPCBuiltinTypeNodeId = 17,
    OPCBuiltinTypeExpandedNodeId = 18,
    OPCBuiltinTypeStatusCode = 19,
    OPCBuiltinTypeQualifiedName = 20,
    OPCBuiltinTypeLocalizedText = 21,
    OPCBuiltinTypeExtensionObject = 22,
    OPCBuiltinTypeVariant = 24
};

// Data Types

NS_SWIFT_SENDABLE
@interface OPCNodeId : NSObject <NSCopying>

@property (nonatomic, readonly) uint16_t namespaceIndex;
@property (nonatomic, readonly) OPCNodeIdType type;
/// NSNumber (numeric), NSString (string, Guid in canonical upper case form)
/// or NSData (ByteString).
@property (nonatomic, readonly) id identifier;

/// The null NodeId i=0.
- (instancetype)init;
- (instancetype)initWithNamespace:(uint16_t)ns numericId:(uint32_t)numericId;
- (instancetype)initWithNamespace:(uint16_t)ns stringId:(NSString *)stringId;
/// nil when `guid` is no GUID (braces and any case are accepted).
- (nullable instancetype)initWithNamespace:(uint16_t)ns guidString:(NSString *)guid;
- (instancetype)initWithNamespace:(uint16_t)ns byteString:(NSData *)bytes;
/// Lenient: like +parseString:error:, but invalid text yields the null NodeId.
/// Prefer +parseString:error: wherever the text comes from a user or server.
- (instancetype)initWithString:(NSString *)nodeIdString;
/// Strict "ns=N;i=…|s=…|g=…|b=…" parser: exactly one optional ns= prefix, the
/// identifier is taken verbatim (a String identifier may contain ';'), i= must
/// be a UInt32, g= a GUID and b= Base64. nsu= needs the server's namespace
/// table: use -[OPCUAClient resolveNodeIdString:error:].
+ (nullable instancetype)parseString:(NSString *)text
                               error:(NSError * _Nullable *)error NS_SWIFT_NAME(parse(_:));

- (NSString *)toString;
- (BOOL)isNull;
- (BOOL)isEqual:(nullable id)object;
- (NSUInteger)hash;

+ (OPCNodeId *)rootFolder;
+ (OPCNodeId *)objectsFolder;
+ (OPCNodeId *)typesFolder;
+ (OPCNodeId *)viewsFolder;
+ (OPCNodeId *)serverNode;

@end

/// NodeId plus namespace URI / server index (ExpandedNodeId).
NS_SWIFT_SENDABLE
@interface OPCExpandedNodeId : NSObject
@property (nonatomic, readonly) OPCNodeId *nodeId;
/// When set, it replaces the namespace index of `nodeId` (nsu=…).
@property (nonatomic, readonly, copy, nullable) NSString *namespaceUri;
@property (nonatomic, readonly) uint32_t serverIndex;
- (instancetype)initWithNodeId:(OPCNodeId *)nodeId
                  namespaceUri:(nullable NSString *)namespaceUri
                   serverIndex:(uint32_t)serverIndex;
/// "svr=1;nsu=urn:x;s=Tag" (svr= only when > 0, ns= omitted with nsu=).
- (NSString *)toString;
@end

NS_SWIFT_SENDABLE
@interface OPCQualifiedName : NSObject

@property (nonatomic, readonly) uint16_t namespaceIndex;
@property (nonatomic, readonly, copy) NSString *name;

- (instancetype)initWithNamespace:(uint16_t)ns name:(NSString *)name;
/// "ns:Name" (just "Name" in namespace 0); also the -description.
- (NSString *)toString;

@end

NS_SWIFT_SENDABLE
@interface OPCLocalizedText : NSObject

@property (nonatomic, readonly, copy) NSString *locale;
/// The text; also the -description.
@property (nonatomic, readonly, copy) NSString *text;

- (instancetype)initWithText:(NSString *)text;
- (instancetype)initWithLocale:(NSString *)locale text:(NSString *)text;

@end

NS_SWIFT_SENDABLE
@interface OPCStatusCode : NSObject

@property (nonatomic, readonly) uint32_t code;

- (instancetype)initWithCode:(uint32_t)code;
- (BOOL)isGood;
- (BOOL)isUncertain;
- (BOOL)isBad;
/// Symbolic name from the stack (UA_StatusCode_name), e.g. "BadNotReadable".
- (NSString *)toString;

+ (OPCStatusCode *)good;
+ (OPCStatusCode *)badServerNotConnected;
+ (OPCStatusCode *)badNodeIdUnknown;
+ (OPCStatusCode *)badTimeout;

@end

/// Structured value: encoding NodeId plus the undecoded body.
NS_SWIFT_SENDABLE
@interface OPCExtensionObject : NSObject
@property (nonatomic, readonly) OPCNodeId *typeId;
@property (nonatomic, readonly, copy) NSData *body;
/// Set through -initWithTypeId:body:isXml:.
@property (nonatomic, readonly) BOOL isXml;
- (instancetype)initWithTypeId:(OPCNodeId *)typeId body:(NSData *)body;
- (instancetype)initWithTypeId:(OPCNodeId *)typeId body:(NSData *)body isXml:(BOOL)isXml;
@end

/// A value as the bridge passes it. Scalars: NSNumber (numbers, Boolean,
/// StatusCode), NSString (String, Guid), NSDate, NSData (ByteString),
/// OPCNodeId, OPCExpandedNodeId, OPCQualifiedName, OPCLocalizedText,
/// OPCExtensionObject. Arrays: NSArray of those (ExtensionObject[] holds
/// OPCExtensionObject, Variant[] holds OPCVariant); `builtinType` is the
/// element type. For writing, NodeId/QualifiedName/LocalizedText/Guid may also
/// be given as text.
NS_SWIFT_SENDABLE
@interface OPCVariant : NSObject

@property (nonatomic, readonly, strong, nullable) id value;
/// Element type for arrays. Set through -initWithValue:builtinType:isArray:.
@property (nonatomic, readonly) OPCBuiltinType builtinType;
@property (nonatomic, readonly) BOOL isArray;
/// Matrix shape (ValueRank >= 2), row-major with the last index fastest.
/// nil for scalars and 1-D arrays.
@property (nonatomic, readonly, copy, nullable) NSArray<NSNumber *> *arrayDimensions;

/// Empty value (no type).
- (instancetype)init;
- (instancetype)initWithValue:(nullable id)value builtinType:(OPCBuiltinType)type isArray:(BOOL)isArray;
- (instancetype)initWithArray:(NSArray *)values
                         type:(OPCBuiltinType)type
              arrayDimensions:(nullable NSArray<NSNumber *> *)arrayDimensions;
- (instancetype)initWithBool:(BOOL)value;
- (instancetype)initWithInt32:(int32_t)value;
- (instancetype)initWithUInt32:(uint32_t)value;
- (instancetype)initWithInt64:(int64_t)value;
- (instancetype)initWithUInt64:(uint64_t)value;
- (instancetype)initWithFloat:(float)value;
- (instancetype)initWithDouble:(double)value;
- (instancetype)initWithString:(NSString *)value;
- (instancetype)initWithDate:(NSDate *)value;
- (instancetype)initWithNodeId:(OPCNodeId *)value;
- (instancetype)initWithData:(NSData *)value;
- (instancetype)initWithArray:(NSArray *)values type:(OPCBuiltinType)type;
- (instancetype)initWithExtensionObject:(OPCExtensionObject *)value;

- (BOOL)boolValue;
- (int32_t)int32Value;
- (uint32_t)uint32Value;
- (int64_t)int64Value;
- (uint64_t)uint64Value;
- (float)floatValue;
- (double)doubleValue;
- (nullable NSString *)stringValue;
- (nullable NSDate *)dateValue;
- (nullable OPCNodeId *)nodeIdValue;
- (nullable NSData *)dataValue;
- (nullable NSArray *)arrayValue;
- (nullable OPCExtensionObject *)extensionObjectValue;

- (NSString *)toString;
- (BOOL)isEmpty;

@end

NS_SWIFT_SENDABLE
@interface OPCDataValue : NSObject

@property (nonatomic, readonly, strong, nullable) OPCVariant *value;
@property (nonatomic, readonly) OPCStatusCode *status;
/// nil when the server sent no timestamp (never 1970 or the local clock).
@property (nonatomic, readonly, nullable) NSDate *sourceTimestamp;
@property (nonatomic, readonly, nullable) NSDate *serverTimestamp;
@property (nonatomic, readonly) uint16_t sourcePicoseconds;
@property (nonatomic, readonly) uint16_t serverPicoseconds;

- (BOOL)hasValue;
- (BOOL)isGood;

@end

// Browse Types

NS_SWIFT_SENDABLE
@interface OPCReferenceDescription : NSObject

@property (nonatomic, readonly) OPCNodeId *referenceTypeId;
@property (nonatomic, readonly) BOOL isForward;
@property (nonatomic, readonly) OPCNodeId *nodeId;
/// Namespace URI / server index of the target (ExpandedNodeId), usually empty.
@property (nonatomic, readonly, copy) NSString *namespaceUri;
@property (nonatomic, readonly) uint32_t serverIndex;
@property (nonatomic, readonly) OPCQualifiedName *browseName;
@property (nonatomic, readonly) OPCLocalizedText *displayName;
@property (nonatomic, readonly) OPCNodeClass nodeClass;
@property (nonatomic, readonly, nullable) OPCNodeId *typeDefinition;

@end

/// Input builder (mutable, not Sendable).
@interface OPCBrowseDescription : NSObject

@property (nonatomic, strong) OPCNodeId *nodeId;
@property (nonatomic, assign) OPCBrowseDirection browseDirection;
/// nil = HierarchicalReferences (i=33).
@property (nonatomic, strong, nullable) OPCNodeId *referenceTypeId;
@property (nonatomic, assign) BOOL includeSubtypes;
@property (nonatomic, assign) OPCNodeClass nodeClassMask;
@property (nonatomic, assign) uint32_t resultMask;
/// Page size the server should use; 0 (default) = server decides. A small
/// value makes the server hand out continuation points, which -browseAll:
/// follows (BrowseNext) and releases when it stops early.
@property (nonatomic, assign) uint32_t requestedMaxReferencesPerNode;

- (instancetype)initWithNodeId:(OPCNodeId *)nodeId;

@end

NS_SWIFT_SENDABLE
@interface OPCBrowseResult : NSObject

/// Operation status. Single-node calls report Bad as an error (so it is
/// Good or Uncertain there); in -browseMultiple:… it is the node's own
/// status and may be Bad (then `references` is empty).
@property (nonatomic, readonly) OPCStatusCode *status;
@property (nonatomic, readonly, nullable) NSData *continuationPoint;
@property (nonatomic, readonly) NSArray<OPCReferenceDescription *> *references;
/// The browse stopped at its reference limit; the continuation point was released.
@property (nonatomic, readonly) BOOL truncated;

@end

/// One path of TranslateBrowsePathsToNodeIds.
NS_SWIFT_SENDABLE
@interface OPCBrowsePathResult : NSObject
/// Operation status (BadNoMatch when the path does not exist).
@property (nonatomic, readonly) OPCStatusCode *status;
/// Local targets resolved to the end (usually one).
@property (nonatomic, readonly) NSArray<OPCNodeId *> *targets;
@end

// Node Information

/// Attribute values of one node. NSNumber properties are nil when the server
/// returned the attribute Bad or the node class does not have it, so the UI
/// can tell "unknown" from 0 / NO.
NS_SWIFT_SENDABLE
@interface OPCNodeInfo : NSObject

@property (nonatomic, readonly) OPCNodeId *nodeId;
@property (nonatomic, readonly) OPCNodeClass nodeClass;
@property (nonatomic, readonly) OPCQualifiedName *browseName;
@property (nonatomic, readonly) OPCLocalizedText *displayName;
@property (nonatomic, readonly, nullable) OPCLocalizedText *nodeDescription;
@property (nonatomic, readonly, nullable) NSNumber *writeMask;          // UInt32
@property (nonatomic, readonly, nullable) NSNumber *userWriteMask;      // UInt32

// Variable / VariableType
@property (nonatomic, readonly, nullable) OPCDataValue *value;
@property (nonatomic, readonly, nullable) OPCNodeId *dataType;
@property (nonatomic, readonly, nullable) NSNumber *valueRank;          // Int32
@property (nonatomic, readonly, nullable) NSArray<NSNumber *> *arrayDimensions;
@property (nonatomic, readonly, nullable) NSNumber *accessLevel;        // Byte
@property (nonatomic, readonly, nullable) NSNumber *userAccessLevel;    // Byte
@property (nonatomic, readonly, nullable) NSNumber *minimumSamplingInterval; // Double (ms)
@property (nonatomic, readonly, nullable) NSNumber *historizing;        // Boolean

// Method
@property (nonatomic, readonly, nullable) NSNumber *executable;         // Boolean
@property (nonatomic, readonly, nullable) NSNumber *userExecutable;     // Boolean

// ObjectType, VariableType, DataType, ReferenceType
@property (nonatomic, readonly, nullable) NSNumber *isAbstract;         // Boolean

// ReferenceType
@property (nonatomic, readonly, nullable) NSNumber *symmetric;          // Boolean
@property (nonatomic, readonly, nullable) OPCLocalizedText *inverseName;

// Object, View
@property (nonatomic, readonly, nullable) NSNumber *eventNotifier;      // Byte
// View
@property (nonatomic, readonly, nullable) NSNumber *containsNoLoops;    // Boolean

/// A Variable with only the access attributes set (previews, tests);
/// readNodeInfo: fills every attribute from the server.
- (instancetype)initVariableWithNodeId:(OPCNodeId *)nodeId
                           accessLevel:(nullable NSNumber *)accessLevel
                       userAccessLevel:(nullable NSNumber *)userAccessLevel
    NS_SWIFT_NAME(init(variableWith:accessLevel:userAccessLevel:));

/// The server reported UserAccessLevel.
- (BOOL)hasUserAccessLevel;
/// Readable/writable for the logged-in user: AccessLevel AND UserAccessLevel
/// (AccessLevel alone when the server does not report UserAccessLevel).
- (BOOL)isReadable;
- (BOOL)isWritable;
/// AccessLevel alone: the variable is writable at all (for some user).
- (BOOL)isWritableByAccessLevel;
- (NSString *)nodeClassString;

@end

// Method Types

NS_SWIFT_SENDABLE
@interface OPCArgument : NSObject

@property (nonatomic, readonly, copy) NSString *name;
@property (nonatomic, readonly) OPCNodeId *dataType;
@property (nonatomic, readonly) int32_t valueRank;
@property (nonatomic, readonly, nullable) NSArray<NSNumber *> *arrayDimensions;
@property (nonatomic, readonly, nullable) OPCLocalizedText *argumentDescription;

@end

NS_SWIFT_SENDABLE
@interface OPCMethodInfo : NSObject

@property (nonatomic, readonly) OPCNodeId *methodId;
@property (nonatomic, readonly) OPCNodeId *objectId;
@property (nonatomic, readonly, copy) NSString *displayName;
@property (nonatomic, readonly) NSArray<OPCArgument *> *inputArguments;
@property (nonatomic, readonly) NSArray<OPCArgument *> *outputArguments;
@property (nonatomic, readonly) BOOL executable;
@property (nonatomic, readonly) BOOL userExecutable;

@end

NS_SWIFT_SENDABLE
@interface OPCCallMethodResult : NSObject

@property (nonatomic, readonly) OPCStatusCode *status;
@property (nonatomic, readonly) NSArray<OPCStatusCode *> *inputArgumentResults;
@property (nonatomic, readonly) NSArray<OPCVariant *> *outputArguments;

- (BOOL)isGood;

@end

// Subscription Types

/// Input builder (mutable, not Sendable).
@interface OPCSubscriptionParameters : NSObject

@property (nonatomic, assign) double publishingInterval;
@property (nonatomic, assign) uint32_t lifetimeCount;
@property (nonatomic, assign) uint32_t maxKeepAliveCount;
@property (nonatomic, assign) uint32_t maxNotificationsPerPublish;
@property (nonatomic, assign) BOOL publishingEnabled;
@property (nonatomic, assign) uint8_t priority;

+ (OPCSubscriptionParameters *)defaultParameters;

@end

/// A subscription: what was requested (re-use these to re-create it) and what
/// the server granted.
NS_SWIFT_SENDABLE
@interface OPCSubscriptionResult : NSObject

@property (nonatomic, readonly) uint32_t subscriptionId;
@property (nonatomic, readonly) double requestedPublishingInterval;
@property (nonatomic, readonly) uint32_t requestedLifetimeCount;
@property (nonatomic, readonly) uint32_t requestedMaxKeepAliveCount;
@property (nonatomic, readonly) uint32_t maxNotificationsPerPublish;
@property (nonatomic, readonly) BOOL publishingEnabled;
@property (nonatomic, readonly) uint8_t priority;
@property (nonatomic, readonly) double revisedPublishingInterval;
@property (nonatomic, readonly) uint32_t revisedLifetimeCount;
@property (nonatomic, readonly) uint32_t revisedMaxKeepAliveCount;

@end

/// Trigger semantics for a DataChangeFilter (UA Part 4 §7.17.2).
typedef NS_ENUM(NSInteger, OPCDataChangeTrigger) {
    OPCDataChangeTriggerStatus = 0,
    OPCDataChangeTriggerStatusValue = 1,
    OPCDataChangeTriggerStatusValueTimestamp = 2
};

/// Deadband filter modes for DataChange notifications.
typedef NS_ENUM(NSInteger, OPCDeadbandType) {
    OPCDeadbandTypeNone = 0,
    OPCDeadbandTypeAbsolute = 1,
    OPCDeadbandTypePercent = 2
};

/// Server-side DataChange filter. When passed to `OPCMonitoringParameters.filter`,
/// the Bridge translates it into a `UA_DataChangeFilter` ExtensionObject and
/// attaches it to the MonitoredItem's `MonitoringParameters.filter` field.
@interface OPCDataChangeFilter : NSObject

@property (nonatomic, assign) OPCDataChangeTrigger trigger;
@property (nonatomic, assign) OPCDeadbandType deadbandType;
@property (nonatomic, assign) double deadbandValue;

+ (OPCDataChangeFilter *)defaultFilter;

@end

/// Input builder (mutable, not Sendable).
@interface OPCMonitoringParameters : NSObject

/// 0 = the bridge assigns a unique handle.
@property (nonatomic, assign) uint32_t clientHandle;
@property (nonatomic, assign) double samplingInterval;
@property (nonatomic, assign) uint32_t queueSize;
@property (nonatomic, assign) BOOL discardOldest;
@property (nonatomic, strong, nullable) OPCDataChangeFilter *filter;
/// Mode the item is created in (default Reporting); ignored by modify.
@property (nonatomic, assign) OPCMonitoringMode monitoringMode;

+ (OPCMonitoringParameters *)defaultParameters;

@end

/// A select or where clause of an event filter the server rejected.
NS_SWIFT_SENDABLE
@interface OPCFilterIssue : NSObject
/// Field key ("Severity", "7:Custom") or "Where #n".
@property (nonatomic, readonly, copy) NSString *operand;
@property (nonatomic, readonly) OPCStatusCode *status;
@end

NS_SWIFT_SENDABLE
@interface OPCMonitoredItemResult : NSObject

@property (nonatomic, readonly) OPCStatusCode *status;
@property (nonatomic, readonly) uint32_t monitoredItemId;
/// The handle the item reports its notifications with.
@property (nonatomic, readonly) uint32_t clientHandle;
@property (nonatomic, readonly) double revisedSamplingInterval;
@property (nonatomic, readonly) uint32_t revisedQueueSize;
/// Event monitors: rejected filter clauses (empty when the filter was accepted).
@property (nonatomic, readonly) NSArray<OPCFilterIssue *> *filterIssues;

- (BOOL)isGood;

@end

NS_SWIFT_SENDABLE
@interface OPCDataChangeNotification : NSObject

@property (nonatomic, readonly) uint32_t clientHandle;
@property (nonatomic, readonly) OPCNodeId *nodeId;
@property (nonatomic, readonly) OPCDataValue *value;
/// Source, else server timestamp, else the time of arrival.
@property (nonatomic, readonly) NSDate *timestamp;

@end

NS_SWIFT_SENDABLE
@interface OPCEventNotification : NSObject

@property (nonatomic, readonly) uint32_t clientHandle;
@property (nonatomic, readonly) OPCNodeId *sourceNode;
@property (nonatomic, readonly, copy) NSString *eventType;
@property (nonatomic, readonly, copy) NSString *message;
@property (nonatomic, readonly) uint16_t severity;
/// The event's Time; the time of arrival when the server sent none (see hasTimestamp).
@property (nonatomic, readonly) NSDate *timestamp;
/// NO when the event carried no Time field (common for history events);
/// `timestamp` is then only the time it was received.
@property (nonatomic, readonly) BOOL hasTimestamp;
@property (nonatomic, readonly) NSDictionary<NSString *, OPCVariant *> *eventFields;
// A&C: present for acknowledgeable conditions so the client can Ack/Confirm.
@property (nonatomic, readonly, nullable) OPCNodeId *conditionId;
@property (nonatomic, readonly, nullable) NSData *eventId;

@end

/// Raw history of one node. `moreDataAvailable`: stopped at the value limit
/// (or cancelled) while the server still had data.
NS_SWIFT_SENDABLE
@interface OPCHistoryReadResult : NSObject
@property (nonatomic, readonly) NSArray<OPCDataValue *> *values;
@property (nonatomic, readonly) BOOL moreDataAvailable;
@end

NS_SWIFT_SENDABLE
@interface OPCHistoryEventsResult : NSObject
@property (nonatomic, readonly) NSArray<OPCEventNotification *> *events;
@property (nonatomic, readonly) BOOL moreDataAvailable;
@end

/// Cancels one history read (any thread); other reads of the connection
/// go on. The read returns the values so far with moreDataAvailable = YES.
NS_SWIFT_SENDABLE
@interface OPCHistoryCancelToken : NSObject
@property (nonatomic, readonly, getter=isCancelled) BOOL cancelled;
- (void)cancel;
@end

// Session lifecycle and diagnostics

typedef NS_ENUM(NSInteger, OPCSessionEventKind) {
    OPCSessionEventKindConnected = 0,        // connect / reverse connect succeeded
    OPCSessionEventKindLost = 1,             // dropped unexpectedly; a reconnect follows
    OPCSessionEventKindResumed = 2,          // same session again: subscriptions kept
    OPCSessionEventKindNewSession = 3,       // new session: droppedSubscriptionIds are gone
    OPCSessionEventKindReconnectFailed = 4,  // one attempt failed (willRetry / nextRetryMs)
    OPCSessionEventKindReconnectStopped = 5, // permanent error; -retryReconnect resumes
    OPCSessionEventKindDisconnected = 6      // explicit disconnect
};

NS_SWIFT_SENDABLE
@interface OPCSessionEvent : NSObject
@property (nonatomic, readonly) OPCSessionEventKind kind;
@property (nonatomic, readonly) OPCStatusCode *status;
/// Reconnect attempt (1-based), 0 outside a reconnect.
@property (nonatomic, readonly) uint32_t attempt;
@property (nonatomic, readonly) uint32_t nextRetryMs;
@property (nonatomic, readonly) BOOL willRetry;
/// NewSession: the subscriptions that died with the old session.
@property (nonatomic, readonly) NSArray<NSNumber *> *droppedSubscriptionIds;
@property (nonatomic, readonly, copy) NSString *message;
@end

/// A subscription the server dropped (lifetime expired, transferred,
/// BadSubscriptionIdInvalid) or a status change of a live one.
NS_SWIFT_SENDABLE
@interface OPCSubscriptionStatusEvent : NSObject
@property (nonatomic, readonly) uint32_t subscriptionId;
@property (nonatomic, readonly) OPCStatusCode *status;
/// YES: the subscription no longer exists; its items deliver nothing more.
@property (nonatomic, readonly) BOOL lost;
@property (nonatomic, readonly, copy) NSString *reason;
@end

typedef NS_ENUM(NSInteger, OPCLogLevel) {
    OPCLogLevelTrace = 100,
    OPCLogLevelDebug = 200,
    OPCLogLevelInfo = 300,
    OPCLogLevelWarning = 400,
    OPCLogLevelError = 500,
    OPCLogLevelFatal = 600
};

typedef NS_ENUM(NSInteger, OPCLogCategory) {
    OPCLogCategoryNetwork = 0,
    OPCLogCategorySecureChannel,
    OPCLogCategorySession,
    OPCLogCategoryServer,
    OPCLogCategoryClient,
    OPCLogCategoryUserland,
    OPCLogCategorySecurityPolicy,
    OPCLogCategoryEventLoop,
    OPCLogCategoryPubSub,
    OPCLogCategoryDiscovery
};

/// One line of the open62541 communication log.
NS_SWIFT_SENDABLE
@interface OPCLogEntry : NSObject
/// Strictly increasing per log; pass the last one seen to fetch only newer lines.
@property (nonatomic, readonly) uint64_t sequence;
@property (nonatomic, readonly) NSDate *timestamp;
@property (nonatomic, readonly) OPCLogLevel level;
@property (nonatomic, readonly) OPCLogCategory category;
@property (nonatomic, readonly, copy) NSString *message;
@end

// Server/Endpoint Types

NS_SWIFT_SENDABLE
@interface OPCUserTokenPolicy : NSObject

@property (nonatomic, readonly, copy) NSString *policyId;
@property (nonatomic, readonly) OPCUserTokenType tokenType;
@property (nonatomic, readonly, copy, nullable) NSString *issuedTokenType;
@property (nonatomic, readonly, copy, nullable) NSString *issuerEndpointUrl;
/// Policy securing the token (empty = the endpoint's policy).
@property (nonatomic, readonly, copy, nullable) NSString *securityPolicyUri;

@end

NS_SWIFT_SENDABLE
@interface OPCEndpointDescription : NSObject

@property (nonatomic, readonly, copy) NSString *endpointUrl;
@property (nonatomic, readonly, copy, nullable) NSString *serverDescription;
@property (nonatomic, readonly, nullable) NSData *serverCertificate;
@property (nonatomic, readonly) OPCMessageSecurityMode securityMode;
@property (nonatomic, readonly, copy, nullable) NSString *securityPolicyUri;
@property (nonatomic, readonly) NSArray<OPCUserTokenPolicy *> *userIdentityTokens;
@property (nonatomic, readonly, copy, nullable) NSString *transportProfileUri;
@property (nonatomic, readonly) uint8_t securityLevel;
/// ApplicationUri of the server (EndpointDescription.server); nil when empty.
@property (nonatomic, readonly, copy, nullable) NSString *serverApplicationUri;

- (NSString *)securityModeString;
- (BOOL)supportsAnonymous;
- (BOOL)supportsUserPassword;
- (BOOL)supportsCertificate;

@end

NS_SWIFT_SENDABLE
@interface OPCApplicationDescription : NSObject

@property (nonatomic, readonly, copy) NSString *applicationUri;
@property (nonatomic, readonly, copy, nullable) NSString *productUri;
@property (nonatomic, readonly) OPCLocalizedText *applicationName;
@property (nonatomic, readonly) uint32_t applicationType;
@property (nonatomic, readonly, copy, nullable) NSString *gatewayServerUri;
@property (nonatomic, readonly, copy, nullable) NSString *discoveryProfileUri;
@property (nonatomic, readonly) NSArray<NSString *> *discoveryUrls;

@end

/// A server registered with an LDS-ME (FindServersOnNetwork record).
NS_SWIFT_SENDABLE
@interface OPCServerOnNetwork : NSObject
@property (nonatomic, readonly) uint32_t recordId;
@property (nonatomic, readonly, copy) NSString *serverName;
@property (nonatomic, readonly, copy) NSString *discoveryUrl;
@property (nonatomic, readonly) NSArray<NSString *> *serverCapabilities;
@end

/// Server_ServerStatus_BuildInfo (empty strings when the server omits them).
NS_SWIFT_SENDABLE
@interface OPCBuildInfo : NSObject
@property (nonatomic, readonly, copy) NSString *productUri;
@property (nonatomic, readonly, copy) NSString *manufacturerName;
@property (nonatomic, readonly, copy) NSString *productName;
@property (nonatomic, readonly, copy) NSString *softwareVersion;
@property (nonatomic, readonly, copy) NSString *buildNumber;
@property (nonatomic, readonly, nullable) NSDate *buildDate;
@end

NS_SWIFT_SENDABLE
@interface OPCServerInfo : NSObject

@property (nonatomic, readonly) OPCApplicationDescription *application;
@property (nonatomic, readonly) NSArray<OPCEndpointDescription *> *endpoints;
@property (nonatomic, readonly, copy, nullable) NSString *serverUri;
@property (nonatomic, readonly) NSArray<NSString *> *namespaceArray;
@property (nonatomic, readonly) NSArray<NSString *> *serverArray;
@property (nonatomic, readonly) OPCBuildInfo *buildInfo;
/// Security of the live SecureChannel.
@property (nonatomic, readonly, copy) NSString *activeSecurityPolicyUri;
@property (nonatomic, readonly) OPCMessageSecurityMode activeSecurityMode;

@end

// Configuration

/// Input builder (mutable, not Sendable). The client always announces
/// OPCUAClientApplicationUri / -Name (the URI must match the instance
/// certificate), so there are no identity fields.
@interface OPCClientConfig : NSObject

// Timeouts (milliseconds)
@property (nonatomic, assign) uint32_t connectTimeout;
@property (nonatomic, assign) uint32_t requestTimeout;
@property (nonatomic, assign) uint32_t secureChannelLifetime;
@property (nonatomic, assign) uint32_t sessionTimeout;

// Security
@property (nonatomic, assign) OPCMessageSecurityMode securityMode;
@property (nonatomic, copy, nullable) NSString *securityPolicy;
@property (nonatomic, copy, nullable) NSString *certificatePath;
@property (nonatomic, copy, nullable) NSString *privateKeyPath;
@property (nonatomic, strong, nullable) NSArray<NSString *> *trustListPaths;

// Authentication
@property (nonatomic, assign) OPCUserTokenType authType;
@property (nonatomic, copy, nullable) NSString *username;
@property (nonatomic, copy, nullable) NSString *password;
@property (nonatomic, copy, nullable) NSString *userCertificatePath;
@property (nonatomic, copy, nullable) NSString *userPrivateKeyPath;

+ (OPCClientConfig *)defaultConfig;

@end

// Statistics

NS_SWIFT_SENDABLE
@interface OPCClientStatistics : NSObject

@property (nonatomic, readonly) uint64_t messagesSent;
@property (nonatomic, readonly) uint64_t messagesReceived;
@property (nonatomic, readonly) uint64_t requestsTimedOut;
@property (nonatomic, readonly) uint64_t subscriptionNotifications;
@property (nonatomic, readonly) uint64_t connectAttempts;
@property (nonatomic, readonly) uint64_t reconnects;
@property (nonatomic, readonly, nullable) NSDate *connectedSince;

@end

// Callbacks: always invoked on the main queue, in the order the C++ layer
// produced them. One C++ delivery (all subscriptions of one worker
// iteration) reaches the main queue as a single block, and every data-change
// / event callback carries the whole batch of its subscription.

typedef void (NS_SWIFT_UI_ACTOR ^OPCConnectionStateCallback)(BOOL connected, NSString *message);
/// Not main-actor: runs on the delivering thread (see notificationCountHandler).
typedef void (NS_SWIFT_SENDABLE ^OPCNotificationCountHandler)(uint32_t subscriptionId, NSUInteger count);
typedef void (NS_SWIFT_UI_ACTOR ^OPCDataChangeCallback)(uint32_t subscriptionId, NSArray<OPCDataChangeNotification *> *notifications);
typedef void (NS_SWIFT_UI_ACTOR ^OPCEventCallback)(uint32_t subscriptionId, NSArray<OPCEventNotification *> *events);
/// A failure the user has to act on (reconnect stopped for good).
typedef void (NS_SWIFT_UI_ACTOR ^OPCErrorCallback)(OPCStatusCode *status, NSString *message);
typedef void (NS_SWIFT_UI_ACTOR ^OPCSessionEventCallback)(OPCSessionEvent *event);
typedef void (NS_SWIFT_UI_ACTOR ^OPCSubscriptionStatusCallback)(OPCSubscriptionStatusEvent *event);

// Main Client Interface

/// Thread-safe: the C++ layer serializes every call, the callback properties
/// are atomic, and there is no other mutable state.
NS_SWIFT_SENDABLE
@interface OPCUAClient : NSObject

// Initialization. Never nil: if the C++ client cannot be created, every call
// fails with OPCUAErrorCodeNotConnected ("Client not initialized").
- (instancetype)init;
- (instancetype)initWithConfig:(OPCClientConfig *)config;

// Connection Management
- (BOOL)connectToEndpoint:(NSString *)endpointUrl error:(NSError * _Nullable *)error;
/// Reverse connect: listen on `port` (all interfaces when `listenHosts` is
/// empty) until a server connects, `timeoutMs` passes (0 = 60 s) or
/// -cancelReverseConnect. A non-nil `expectedServerUri` rejects any other
/// server before a session is created. A user name login over SecurityMode
/// None is refused (the peer's URI is unverified there).
- (BOOL)connectReverseOnPort:(uint16_t)port
                 listenHosts:(NSArray<NSString *> *)listenHosts
                     timeout:(uint32_t)timeoutMs
           expectedServerUri:(nullable NSString *)expectedServerUri
                       error:(NSError * _Nullable *)error;
- (void)cancelReverseConnect;
/// Stops the worker, then closes session and channel (also mid-reconnect).
- (void)disconnect;
/// After a ReconnectStopped session event: try again now.
- (void)retryReconnect;
@property (nonatomic, readonly) BOOL isConnected;
@property (atomic, readonly, copy, nullable) NSString *endpointUrl;
- (nullable OPCServerInfo *)getServerInfoWithError:(NSError * _Nullable *)error;

// Communication log (open62541 log output of this connection, 5000 lines)
/// Warning/Error lines of the last failed connect or reconnect attempt.
@property (nonatomic, readonly, copy) NSString *lastConnectDiagnostics;
/// Entries newer than `afterSequence` (the newest `maxEntries`; 0 = all).
- (NSArray<OPCLogEntry *> *)communicationLogAfterSequence:(uint64_t)afterSequence
                                               maxEntries:(NSUInteger)maxEntries;
/// Minimum level kept (default Info).
- (void)setCommunicationLogLevel:(OPCLogLevel)level;
/// Log of the temporary discovery clients (findServers / getEndpoints).
+ (NSArray<OPCLogEntry *> *)discoveryLogAfterSequence:(uint64_t)afterSequence;

// Discovery (class methods)
+ (nullable NSArray<OPCApplicationDescription *> *)findServersAtUrl:(NSString *)discoveryUrl
                                                              error:(NSError * _Nullable *)error;
/// FindServersOnNetwork at an LDS-ME; BadServiceUnsupported when the
/// discovery server has no multicast extension.
+ (nullable NSArray<OPCServerOnNetwork *> *)findServersOnNetworkAtUrl:(NSString *)discoveryUrl
                                                                error:(NSError * _Nullable *)error;
+ (nullable NSArray<OPCEndpointDescription *> *)getEndpointsForUrl:(NSString *)endpointUrl
                                                             error:(NSError * _Nullable *)error;

// PKI: generate a self-signed application instance certificate (DER) and write
// the certificate + private key to the given paths. Used to give the client an
// own certificate for Sign / Sign&Encrypt connections without the user having
// to craft one by hand.
+ (BOOL)generateInstanceCertificateToCertPath:(NSString *)certPath
                                      keyPath:(NSString *)keyPath
                               applicationUri:(NSString *)applicationUri
                                  commonName:(NSString *)commonName
                                        error:(NSError * _Nullable *)error;

// NodeIds
/// Like +[OPCNodeId parseString:error:], plus "nsu=<uri>;…" resolved against
/// the server's NamespaceArray.
- (nullable OPCNodeId *)resolveNodeIdString:(NSString *)text error:(NSError * _Nullable *)error;

// Browse Operations
/// One Browse request; a Bad operation status (BadNodeIdUnknown,
/// BadNoContinuationPoints …) is an error.
- (nullable OPCBrowseResult *)browse:(OPCBrowseDescription *)description
                               error:(NSError * _Nullable *)error;
- (nullable OPCBrowseResult *)browseNext:(NSData *)continuationPoint
                                   error:(NSError * _Nullable *)error;
/// Browse and follow every continuation point up to `maxReferences`
/// (0 = unlimited). Stopping early releases the continuation point on the
/// server and sets `truncated`.
- (nullable OPCBrowseResult *)browseAll:(OPCBrowseDescription *)description
                          maxReferences:(NSUInteger)maxReferences
                                  error:(NSError * _Nullable *)error;
/// Free a continuation point the caller stops following (servers have few).
- (void)releaseContinuationPoint:(NSData *)continuationPoint;
/// Multi-node Browse: one Browse request per chunk of `maxNodesPerBrowse`
/// nodes (0 = 100) with requestedMaxReferencesPerNode = `maxPerNode`
/// (0 = server decides); open continuation points are drained with batched
/// BrowseNext. A node reaching `maxTotal` references (0 = unlimited) gets its
/// point released and `truncated`. Results 1:1 with `descriptions`, each with
/// its own status (Bad = that node failed). Nil with `error` only when a
/// whole request failed (not connected, timeout …).
- (nullable NSArray<OPCBrowseResult *> *)browseMultiple:(NSArray<OPCBrowseDescription *> *)descriptions
                                   maxReferencesPerNode:(uint32_t)maxPerNode
                                        maxTotalPerNode:(uint32_t)maxTotal
                                      maxNodesPerBrowse:(uint32_t)maxNodesPerBrowse
                                                  error:(NSError * _Nullable *)error;
/// TranslateBrowsePathsToNodeIds: every path (BrowseNames, followed forward
/// over HierarchicalReferences and subtypes) from `startNode`, one request per
/// chunk of `maxPerCall` paths (0 = one request). Results 1:1 with `paths`.
- (nullable NSArray<OPCBrowsePathResult *> *)translateBrowsePathsFrom:(OPCNodeId *)startNode
                                                                paths:(NSArray<NSArray<OPCQualifiedName *> *> *)paths
                                                           maxPerCall:(uint32_t)maxPerCall
                                                                error:(NSError * _Nullable *)error;
/// Tree children: HierarchicalReferences (and subtypes), forward, all pages.
- (nullable NSArray<OPCReferenceDescription *> *)browseChildrenOf:(OPCNodeId *)nodeId
                                                            error:(NSError * _Nullable *)error;
/// Every reference (References i=31 and subtypes, incl. HasTypeDefinition,
/// HasModellingRule, HasEncoding …) in `direction`, all pages.
- (nullable NSArray<OPCReferenceDescription *> *)browseReferencesOf:(OPCNodeId *)nodeId
                                                          direction:(OPCBrowseDirection)direction
                                                              error:(NSError * _Nullable *)error;

// Read Operations. Values keep their status (also Uncertain) and the
// server's source/server timestamps.
- (nullable OPCDataValue *)readValueOfNode:(OPCNodeId *)nodeId
                                     error:(NSError * _Nullable *)error;
- (nullable NSArray<OPCDataValue *> *)readValuesOfNodes:(NSArray<OPCNodeId *> *)nodeIds
                                                  error:(NSError * _Nullable *)error;
/// One Read request: every attribute of `attributeIds` for every node.
/// Results are node-major (node0 attr0, node0 attr1, …).
- (nullable NSArray<OPCDataValue *> *)readAttributes:(NSArray<NSNumber *> *)attributeIds
                                             ofNodes:(NSArray<OPCNodeId *> *)nodeIds
                                               error:(NSError * _Nullable *)error;
/// Read any attribute (e.g. 23 = DataTypeDefinition) as a data value.
- (nullable OPCDataValue *)readAttribute:(uint32_t)attributeId
                                  ofNode:(OPCNodeId *)nodeId
                                   error:(NSError * _Nullable *)error;
/// Read with a NumericRange (e.g. "0:65535": one slice of a ByteString or
/// array). An empty range reads the whole value. Past the end the data
/// value carries BadIndexRangeNoData.
- (nullable OPCDataValue *)readAttribute:(uint32_t)attributeId
                                  ofNode:(OPCNodeId *)nodeId
                              indexRange:(NSString *)indexRange
                                   error:(NSError * _Nullable *)error;
- (nullable OPCDataValue *)readValueOfNode:(OPCNodeId *)nodeId
                                indexRange:(NSString *)indexRange
                                     error:(NSError * _Nullable *)error;
/// All attributes in one Read; an unknown node is an error (BadNodeIdUnknown).
- (nullable OPCNodeInfo *)readNodeInfo:(OPCNodeId *)nodeId
                                 error:(NSError * _Nullable *)error;

// Write Operations. A value the bridge cannot encode for its type (or an
// empty one) fails with OPCUAErrorCodeInvalidArgument before anything is sent.
- (BOOL)writeValue:(OPCVariant *)value toNode:(OPCNodeId *)nodeId
             error:(NSError * _Nullable *)error;
/// One Write request; status per item, index-aligned with the input.
- (nullable NSArray<OPCStatusCode *> *)writeValues:(NSArray<OPCVariant *> *)values
                                           toNodes:(NSArray<OPCNodeId *> *)nodeIds
                                             error:(NSError * _Nullable *)error;

// Method Calls
- (nullable OPCMethodInfo *)getMethodInfo:(OPCNodeId *)methodId
                                 onObject:(OPCNodeId *)objectId
                                    error:(NSError * _Nullable *)error;
- (nullable OPCCallMethodResult *)callMethod:(OPCNodeId *)methodId
                                    onObject:(OPCNodeId *)objectId
                              withArguments:(NSArray<OPCVariant *> *)arguments
                                      error:(NSError * _Nullable *)error;

/// Alarms & Conditions: Acknowledge (confirm=NO) or Confirm (confirm=YES) the
/// condition identified by `conditionId` for the event `eventId`.
- (BOOL)acknowledgeCondition:(OPCNodeId *)conditionId
                     eventId:(NSData *)eventId
                     comment:(NSString *)comment
                     confirm:(BOOL)confirm
                       error:(NSError * _Nullable *)error;

/// A&C: AddComment on a condition.
- (BOOL)addConditionComment:(OPCNodeId *)conditionId
                    eventId:(NSData *)eventId
                    comment:(NSString *)comment
                      error:(NSError * _Nullable *)error;
/// A&C: Enable (YES) / Disable (NO) a condition.
- (BOOL)setConditionEnabled:(OPCNodeId *)conditionId
                     enable:(BOOL)enable
                      error:(NSError * _Nullable *)error;
/// A&C: Shelving — action 1=OneShotShelve, 2=TimedShelve(duration ms), else Unshelve.
- (BOOL)shelveCondition:(OPCNodeId *)conditionId
                 action:(int32_t)action
               duration:(double)duration
                  error:(NSError * _Nullable *)error;

// Subscriptions
/// CreateSubscription; the result carries the revised (granted) values.
- (nullable OPCSubscriptionResult *)createSubscription:(nullable OPCSubscriptionParameters *)params
                                                 error:(NSError * _Nullable *)error;
/// ModifySubscription (publishingEnabled is set with -setPublishingMode:…).
- (nullable OPCSubscriptionResult *)modifySubscription:(uint32_t)subscriptionId
                                            parameters:(OPCSubscriptionParameters *)params
                                                 error:(NSError * _Nullable *)error;
/// BadSubscriptionIdInvalid from the server counts as deleted.
- (BOOL)deleteSubscription:(uint32_t)subscriptionId
                     error:(NSError * _Nullable *)error;
- (BOOL)setPublishingMode:(BOOL)enabled
          forSubscription:(uint32_t)subscriptionId
                    error:(NSError * _Nullable *)error;
@property (nonatomic, readonly) NSArray<NSNumber *> *subscriptionIds;
@property (nonatomic, readonly) NSArray<OPCSubscriptionResult *> *subscriptions;

// Monitored Items
- (nullable OPCMonitoredItemResult *)createMonitoredItemForNode:(OPCNodeId *)nodeId
                                                 inSubscription:(uint32_t)subscriptionId
                                                 withParameters:(nullable OPCMonitoringParameters *)params
                                                          error:(NSError * _Nullable *)error;
/// One CreateMonitoredItems request per chunk of `maxPerCall` (0 = 500).
/// `parameters` has one entry per node, or a single one used for all.
/// Results are index-aligned; rejected items carry their status.
- (nullable NSArray<OPCMonitoredItemResult *> *)createMonitoredItemsForNodes:(NSArray<OPCNodeId *> *)nodeIds
                                                              inSubscription:(uint32_t)subscriptionId
                                                              withParameters:(NSArray<OPCMonitoringParameters *> *)parameters
                                                                  maxPerCall:(uint32_t)maxPerCall
                                                                       error:(NSError * _Nullable *)error;
- (BOOL)deleteMonitoredItem:(uint32_t)monitoredItemId
            fromSubscription:(uint32_t)subscriptionId
                       error:(NSError * _Nullable *)error;
/// One DeleteMonitoredItems request per chunk; index-aligned statuses (Good
/// and BadMonitoredItemIdInvalid both mean the item is gone).
- (nullable NSArray<OPCStatusCode *> *)deleteMonitoredItems:(NSArray<NSNumber *> *)monitoredItemIds
                                           fromSubscription:(uint32_t)subscriptionId
                                                 maxPerCall:(uint32_t)maxPerCall
                                                      error:(NSError * _Nullable *)error;
- (BOOL)setMonitoringMode:(OPCMonitoringMode)mode
         forMonitoredItem:(uint32_t)monitoredItemId
           inSubscription:(uint32_t)subscriptionId
                    error:(NSError * _Nullable *)error;

// Event Monitoring
- (nullable OPCMonitoredItemResult *)createEventMonitorForNode:(OPCNodeId *)nodeId
                                                inSubscription:(uint32_t)subscriptionId
                                                withParameters:(nullable OPCMonitoringParameters *)params
                                                         error:(NSError * _Nullable *)error;

/// Live-modify an existing MonitoredItem (sampling interval, queue size,
/// discardOldest, and especially the DataChangeFilter) via
/// UA_Client_MonitoredItems_modify. Saves the round-trip of delete + recreate.
/// The result carries the revised sampling interval and queue size.
- (nullable OPCMonitoredItemResult *)modifyMonitoredItem:(uint32_t)monitoredItemId
                                          inSubscription:(uint32_t)subscriptionId
                                          withParameters:(OPCMonitoringParameters *)params
                                                   error:(NSError * _Nullable *)error;

/// Variant of `createEventMonitorForNode:…` with a server-side ContentFilter
/// "OfType <eventTypeNodeId>". If `eventTypeNodeId` is nil or a null NodeId,
/// no filter is applied (semantically equivalent to BaseEventType).
- (nullable OPCMonitoredItemResult *)createEventMonitorForNode:(OPCNodeId *)nodeId
                                                inSubscription:(uint32_t)subscriptionId
                                                withParameters:(nullable OPCMonitoringParameters *)params
                                              ofTypeEventTypeId:(nullable OPCNodeId *)eventTypeNodeId
                                                  selectFields:(nullable NSArray<NSString *> *)selectFields
                                                    whereField:(nullable NSString *)whereField
                                                       whereOp:(int32_t)whereOp
                                                    whereValue:(nullable NSString *)whereValue
                                                         error:(NSError * _Nullable *)error;

// History Read. Requires the open62541 library to be built with
// UA_ENABLE_HISTORIZING — if not, the call yields
// BadHistoryOperationUnsupported with a remediation message in `error`.
/// Raw history, following continuation points up to `maxValues` values in
/// total (0 = 100000).
- (nullable OPCHistoryReadResult *)readHistoryRawForNode:(OPCNodeId *)nodeId
                                               startTime:(NSDate *)startTime
                                                 endTime:(NSDate *)endTime
                                               maxValues:(uint32_t)maxValues
                                                   error:(NSError * _Nullable *)error;

/// HistoryRead for events over a time range (at most `maxEvents`, 0 = 100000).
- (nullable OPCHistoryEventsResult *)readHistoryEventsForNode:(OPCNodeId *)nodeId
                                                    startTime:(NSDate *)startTime
                                                      endTime:(NSDate *)endTime
                                                    maxEvents:(uint32_t)maxEvents
                                                        error:(NSError * _Nullable *)error;
/// Same reads, stopped by `cancelToken` only (see OPCHistoryCancelToken).
- (nullable OPCHistoryReadResult *)readHistoryRawForNode:(OPCNodeId *)nodeId
                                               startTime:(NSDate *)startTime
                                                 endTime:(NSDate *)endTime
                                               maxValues:(uint32_t)maxValues
                                             cancelToken:(nullable OPCHistoryCancelToken *)cancelToken
                                                   error:(NSError * _Nullable *)error;
- (nullable OPCHistoryEventsResult *)readHistoryEventsForNode:(OPCNodeId *)nodeId
                                                    startTime:(NSDate *)startTime
                                                      endTime:(NSDate *)endTime
                                                    maxEvents:(uint32_t)maxEvents
                                                  cancelToken:(nullable OPCHistoryCancelToken *)cancelToken
                                                        error:(NSError * _Nullable *)error;
/// HistoryRead with ReadProcessedDetails: `aggregateType` (e.g. i=2342
/// Average) per `processingInterval` ms (0 = one interval) with the server's
/// default AggregateConfiguration, paged up to `maxValues` (0 = 100000).
- (nullable OPCHistoryReadResult *)readHistoryProcessedForNode:(OPCNodeId *)nodeId
                                                     startTime:(NSDate *)startTime
                                                       endTime:(NSDate *)endTime
                                            processingInterval:(double)processingInterval
                                                 aggregateType:(OPCNodeId *)aggregateType
                                                     maxValues:(uint32_t)maxValues
                                                   cancelToken:(nullable OPCHistoryCancelToken *)cancelToken
                                                         error:(NSError * _Nullable *)error;
/// Stops every running history read of this connection after its current
/// page (any thread); it returns the values so far with moreDataAvailable = YES.
- (void)cancelHistoryRead;

/// HistoryUpdate: insert one value at `sourceTime` into a node's history.
- (BOOL)historyUpdateInsertForNode:(OPCNodeId *)nodeId
                             value:(OPCVariant *)value
                        sourceTime:(NSDate *)sourceTime
                             error:(NSError * _Nullable *)error;
/// HistoryUpdate: replace an existing value at `sourceTime`.
- (BOOL)historyUpdateReplaceForNode:(OPCNodeId *)nodeId
                              value:(OPCVariant *)value
                         sourceTime:(NSDate *)sourceTime
                              error:(NSError * _Nullable *)error;
/// HistoryUpdate: delete raw history values in [startTime, endTime].
- (BOOL)historyDeleteRawForNode:(OPCNodeId *)nodeId
                      startTime:(NSDate *)startTime
                        endTime:(NSDate *)endTime
                          error:(NSError * _Nullable *)error;
/// HistoryUpdate DeleteAtTime: the values at exactly these source times.
/// Statuses 1:1 with `times` (BadNoEntryExists for a time without value).
- (nullable NSArray<OPCStatusCode *> *)historyDeleteAtTimeForNode:(OPCNodeId *)nodeId
                                                            times:(NSArray<NSDate *> *)times
                                                            error:(NSError * _Nullable *)error;

// Remote NodeManagement
- (nullable OPCNodeId *)addObjectNodeOnServerWithParent:(OPCNodeId *)parent
                                            requestedId:(nullable OPCNodeId *)requested
                                             browseName:(NSString *)browseName
                                    browseNameNamespace:(uint16_t)bnNs
                                            displayName:(NSString *)displayName
                                                  error:(NSError * _Nullable *)error;
- (nullable OPCNodeId *)addVariableNodeOnServerWithParent:(OPCNodeId *)parent
                                              requestedId:(nullable OPCNodeId *)requested
                                               browseName:(NSString *)browseName
                                      browseNameNamespace:(uint16_t)bnNs
                                              displayName:(NSString *)displayName
                                                 dataType:(nullable OPCNodeId *)dataType
                                                    value:(OPCVariant *)value
                                                    error:(NSError * _Nullable *)error;
- (BOOL)deleteNodeOnServer:(OPCNodeId *)nodeId
   deleteTargetReferences:(BOOL)deleteTargetReferences
                    error:(NSError * _Nullable *)error;
- (BOOL)addReferenceOnServerFrom:(OPCNodeId *)source
                            type:(OPCNodeId *)referenceType
                              to:(OPCNodeId *)target
                       isForward:(BOOL)isForward
                           error:(NSError * _Nullable *)error;

/// Query service (experimental): instances of a type. Many servers reject it.
- (nullable NSArray<OPCNodeId *> *)queryInstancesOfType:(OPCNodeId *)typeId
                                        includeSubtypes:(BOOL)includeSubtypes
                                             maxResults:(uint32_t)maxResults
                                                  error:(NSError * _Nullable *)error;

// Namespace Operations
- (nullable NSArray<NSString *> *)getNamespaceArrayWithError:(NSError * _Nullable *)error;
/// The index as UInt16 NSNumber; nil with `error` when the URI is unknown.
- (nullable NSNumber *)namespaceIndexForUri:(NSString *)namespaceUri error:(NSError * _Nullable *)error;
- (nullable NSString *)getNamespaceUriForIndex:(uint16_t)index error:(NSError * _Nullable *)error;

// Callbacks. Atomic: written on the main thread, read on the C++ worker thread.
// Blocks are always delivered on the main queue.
@property (atomic, copy, nullable) OPCConnectionStateCallback connectionStateCallback;
@property (atomic, copy, nullable) OPCDataChangeCallback dataChangeCallback;
@property (atomic, copy, nullable) OPCEventCallback eventCallback;
@property (atomic, copy, nullable) OPCErrorCallback errorCallback;
/// Typed session lifecycle incl. every failed reconnect attempt.
@property (atomic, copy, nullable) OPCSessionEventCallback sessionEventCallback;
/// Subscriptions the server dropped (or status changes of live ones).
@property (atomic, copy, nullable) OPCSubscriptionStatusCallback subscriptionStatusCallback;
/// Counting only (stress tests): called synchronously on the thread that
/// delivers the batch (the worker, or the caller of -runIterateWithTimeout:)
/// with the number of data change notifications, before any conversion.
/// Not main-actor isolated; it must be thread-safe and must not block. Set
/// without a dataChangeCallback, no notification is converted or queued.
@property (atomic, copy, nullable) OPCNotificationCountHandler notificationCountHandler;

// Processing
/// Starts the worker (event loop, reconnect, callback delivery). Idempotent.
- (void)startAsyncProcessing;
- (void)stopAsyncProcessing;
/// One event-loop pass on the caller's thread, for clients without a worker
/// (the stress test drives its subscription sessions this way).
- (void)runIterateWithTimeout:(uint16_t)timeoutMs;
@property (nonatomic, readonly) BOOL isProcessing;

// Statistics
@property (nonatomic, readonly) OPCClientStatistics *statistics;

@end

// Simulation Server

/// One in/out argument of a Method node, handed to the simulation server so it
/// registers the method with its full modeled signature.
@interface OPCServerMethodArgument : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, strong, nullable) OPCNodeId *dataType;   // nil → String
@property (nonatomic, assign) int32_t valueRank;              // -1 = scalar
@property (nonatomic, copy, nullable) NSString *argDescription;
@end

/// One value of a modeled Enumeration DataType.
@interface OPCServerEnumValue : NSObject
@property (nonatomic, assign) int64_t value;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy, nullable) NSString *valueDescription;
@end

/// One field of a modeled structured DataType.
@interface OPCServerStructureField : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, strong, nullable) OPCNodeId *dataType;   // nil → BaseDataType
@property (nonatomic, assign) int32_t valueRank;              // -1 = scalar
@property (nonatomic, assign) BOOL isOptional;
@end

/// Descriptor for one node to load into the simulation server. Mirrors the
/// C++ ServerNodeDescriptor. NodeIds use the model's namespace indices; the
/// server maps them to its namespace table (see loadModelWithNodes:…).
@interface OPCServerNodeDescriptor : NSObject
@property (nonatomic, strong) OPCNodeId *nodeId;
@property (nonatomic, copy) NSString *browseName;
@property (nonatomic, assign) uint16_t browseNameNamespace;
@property (nonatomic, copy) NSString *displayName;
@property (nonatomic, copy, nullable) NSString *nodeDescription;
@property (nonatomic, assign) OPCNodeClass nodeClass;
@property (nonatomic, strong, nullable) OPCNodeId *parentNodeId;
@property (nonatomic, strong, nullable) OPCNodeId *referenceToParent;
/// Object/Variable without hierarchical parent (e.g. DataType encodings).
@property (nonatomic, assign) BOOL noParent;
@property (nonatomic, strong, nullable) OPCNodeId *typeDefinition;
@property (nonatomic, strong, nullable) OPCNodeId *dataType;
/// Initial value; an array variant of strings carries array literals.
@property (nonatomic, strong, nullable) OPCVariant *value;
@property (nonatomic, assign) int32_t valueRank;
@property (nonatomic, copy, nullable) NSArray<NSNumber *> *arrayDimensions;
@property (nonatomic, assign) uint8_t accessLevel;
@property (nonatomic, assign) uint32_t writeMask;
@property (nonatomic, assign) BOOL isAbstract;
@property (nonatomic, assign) BOOL symmetric;
@property (nonatomic, copy, nullable) NSString *inverseName;
@property (nonatomic, assign) uint8_t eventNotifier;
@property (nonatomic, assign) BOOL historizing;
/// The history refuses every TimestampsToReturn but Source (as some archives
/// do); for tests of the client's fallback.
@property (nonatomic, assign) BOOL historySourceTimestampsOnly;
@property (nonatomic, assign) double minimumSamplingInterval;
/// NO keeps the value static (properties, instance declarations).
@property (nonatomic, assign) BOOL simulate;
@property (nonatomic, copy, nullable) NSArray<OPCServerMethodArgument *> *inputArguments;
@property (nonatomic, copy, nullable) NSArray<OPCServerMethodArgument *> *outputArguments;
/// Modeled NodeIds of the InputArguments / OutputArguments properties.
@property (nonatomic, strong, nullable) OPCNodeId *inputArgumentsNodeId;
@property (nonatomic, strong, nullable) OPCNodeId *outputArgumentsNodeId;
/// Enumeration values of a DataType; with synthesizeEnumProperty the server
/// adds EnumStrings / EnumValues.
@property (nonatomic, copy, nullable) NSArray<OPCServerEnumValue *> *enumValues;
@property (nonatomic, assign) BOOL synthesizeEnumProperty;
/// Fields of a structured DataType and its "Default Binary" encoding node.
@property (nonatomic, copy, nullable) NSArray<OPCServerStructureField *> *structureFields;
@property (nonatomic, strong, nullable) OPCNodeId *binaryEncodingId;
- (instancetype)init;
@end

/// One plain reference of the model.
@interface OPCServerReferenceDescriptor : NSObject
@property (nonatomic, strong) OPCNodeId *source;
@property (nonatomic, strong) OPCNodeId *referenceType;
@property (nonatomic, strong) OPCNodeId *target;
@property (nonatomic, assign) BOOL isForward;
@end

/// A node or reference the server rejected (model namespace indices).
@interface OPCServerLoadFailure : NSObject
@property (nonatomic, assign) BOOL isReference;
@property (nonatomic, strong) OPCNodeId *nodeId;
@property (nonatomic, strong, nullable) OPCNodeId *referenceType;
@property (nonatomic, strong, nullable) OPCNodeId *target;
@property (nonatomic, assign) uint32_t statusCode;
@property (nonatomic, copy) NSString *message;
@end

/// An endpoint the built server offers.
@interface OPCServerEndpoint : NSObject
@property (nonatomic, copy) NSString *securityPolicyUri;
/// 1 None, 2 Sign, 3 SignAndEncrypt.
@property (nonatomic, assign) uint8_t securityMode;
/// 0 Anonymous, 1 UserName, 2 Certificate.
@property (nonatomic, copy) NSArray<NSNumber *> *userTokenTypes;
@end

/// Security and network exposure, applied on the next start.
@interface OPCServerSecurityConfiguration : NSObject
@property (nonatomic, assign) BOOL enableEncryption;
@property (nonatomic, assign) BOOL allowNoneEndpoint;
@property (nonatomic, assign) BOOL allowAnonymous;
/// Username → password.
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *users;
@property (nonatomic, assign) BOOL allowRemote;
@property (nonatomic, copy) NSString *certificateDirectory;
@property (nonatomic, copy) NSArray<NSString *> *trustedCertificatePaths;
@property (nonatomic, assign) BOOL acceptAllClientCertificates;
@end

typedef NS_ENUM(NSInteger, OPCServerPublisherIdKind) {
    OPCServerPublisherIdKindByte = 0,
    OPCServerPublisherIdKindUInt16 = 1,
    OPCServerPublisherIdKindUInt32 = 2,
    OPCServerPublisherIdKindUInt64 = 3,
    OPCServerPublisherIdKindString = 4
};

/// PubSub identifiers of the publisher / the expected publisher.
@interface OPCServerPubSubIdentifiers : NSObject
@property (nonatomic, assign) OPCServerPublisherIdKind publisherIdKind;
@property (nonatomic, assign) uint64_t numericPublisherId;
@property (nonatomic, copy) NSString *stringPublisherId;
@property (nonatomic, assign) uint16_t writerGroupId;
@property (nonatomic, assign) uint16_t dataSetWriterId;
@end

/// One field of an external DataSet (name + builtin type id).
@interface OPCServerPubSubField : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, assign) uint8_t builtinType;
@end

typedef NS_ENUM(NSInteger, OPCServerStartFailure) {
    OPCServerStartFailureNone = 0,
    OPCServerStartFailurePortInUse = 1,
    OPCServerStartFailurePermissionDenied = 2,
    OPCServerStartFailureCertificate = 3,
    OPCServerStartFailureOther = 4
};

/// Embedded OPC UA server, fully in-app. Load a modeled NodeSet, start the
/// server on a port, then connect the app's own client against it to test.
/// Thread-safe (the C++ server serializes every call through its mutex);
/// every call may block and belongs off the main thread.
NS_SWIFT_SENDABLE
@interface OPCUASimulationServer : NSObject

@property (nonatomic, readonly) BOOL isRunning;
/// Port of the built server instance; while running this is the bound port.
@property (nonatomic, readonly) uint16_t port;
@property (nonatomic, readonly) NSString *endpointUrl;
/// Custom nodes present in the live address space.
@property (nonatomic, readonly) NSUInteger customNodeCount;
/// Nodes queued before the first start; applied (references after all nodes)
/// when the server instance is built. 0 once it exists.
@property (nonatomic, readonly) NSUInteger pendingNodeCount;

/// Actual PubSub state (false after stop/clearNodes, which tear PubSub down).
@property (nonatomic, readonly) BOOL isPublisherEnabled;
@property (nonatomic, readonly) BOOL isSubscriberEnabled;
/// DataSets received since the subscriber was enabled.
@property (nonatomic, readonly) uint64_t subscriberReceivedCount;

/// Nodes / references of the current model the server rejected — applied
/// immediately or while start() built the instance. Reset by clearNodes.
@property (nonatomic, readonly) NSUInteger failedNodeCount;
@property (nonatomic, readonly) NSUInteger failedReferenceCount;
/// NodeId strings (ns=…;i|s|g|b=…) of the rejected nodes.
@property (nonatomic, readonly) NSArray<NSString *> *failedNodeIds;
/// One line per rejected node/reference incl. status, for logging.
@property (nonatomic, readonly) NSArray<NSString *> *loadFailureDescriptions;
/// Structured rejected nodes/references.
@property (nonatomic, readonly) NSArray<OPCServerLoadFailure *> *loadFailures;

/// Why the last start failed.
@property (nonatomic, readonly) OPCServerStartFailure lastStartFailure;
/// Endpoints of the built instance (security policy, mode, token types).
@property (nonatomic, readonly) NSArray<OPCServerEndpoint *> *endpoints;
/// URLs other machines can use (LAN access only).
@property (nonatomic, readonly) NSArray<NSString *> *remoteEndpointUrls;
/// The server's NamespaceArray (empty before the first build).
@property (nonatomic, readonly) NSArray<NSString *> *namespaceArray;
/// Recent open62541 log lines and a counter that changes with every line.
@property (nonatomic, readonly) NSArray<NSString *> *serverLogLines;
@property (nonatomic, readonly) uint64_t serverLogGeneration;

/// Simulation tick interval in ms (100 … 10 000), applied live.
@property (nonatomic, readonly) uint32_t simulationInterval;
@property (nonatomic, readonly) uint64_t lastTickMicros;
/// Variables a client wrote; they keep their value until resumeSimulation.
@property (nonatomic, readonly) NSUInteger pausedSimulationCount;

- (instancetype)init;
- (void)setApplicationName:(NSString *)name;
- (void)setSecurityConfiguration:(OPCServerSecurityConfiguration *)configuration;
/// MaxSubscriptionsPerSession for the next start (0 = default); small values
/// imitate embedded servers.
- (void)setMaxSubscriptionsPerSession:(uint32_t)count;

/// Simulation dynamics: drive scalar numeric/bool variables on a tick and
/// optionally fire periodic events / cycle modeled alarms. Safe to toggle live.
- (void)setSimulateValues:(BOOL)on;
- (void)setSimulateEvents:(BOOL)on;
/// Type and source (model NodeIds) of the simulated event; nil = BaseEventType / Server.
- (void)setEventSimulationType:(nullable OPCNodeId *)eventType source:(nullable OPCNodeId *)source;
- (void)setSimulationInterval:(uint32_t)milliseconds;
- (void)resumeSimulation;

/// Reverse connect: the running server dials a client listening at `url`
/// (opc.tcp://host:port) and retries until removed or stopped. Hosts other
/// than loopback need allowRemote. Returns a handle (0 on error).
- (uint64_t)addReverseConnectToUrl:(NSString *)url error:(NSError * _Nullable *)error
    NS_SWIFT_NAME(addReverseConnect(to:)) __attribute__((swift_error(zero_result)));
- (void)removeReverseConnect:(uint64_t)handle;

/// PubSub: publish the simulated variables as a UADP DataSet over UDP multicast.
- (BOOL)enablePublisherWithInterval:(double)intervalMs url:(NSString *)url error:(NSError * _Nullable *)error;
- (BOOL)enablePublisherWithInterval:(double)intervalMs
                                url:(NSString *)url
                        identifiers:(OPCServerPubSubIdentifiers *)identifiers
                              error:(NSError * _Nullable *)error;
- (void)disablePublisher;

/// PubSub subscriber: mirror the received DataSet into a folder. Without
/// fields the own publisher's DataSet is expected (loopback).
- (BOOL)enableSubscriberWithUrl:(NSString *)url error:(NSError * _Nullable *)error;
- (BOOL)enableSubscriberWithUrl:(NSString *)url
                    identifiers:(OPCServerPubSubIdentifiers *)identifiers
                         fields:(NSArray<OPCServerPubSubField *> *)fields
                          error:(NSError * _Nullable *)error;
- (void)disableSubscriber;

/// Start the server loop on a background thread. A port, security or model
/// namespace change rebuilds the instance and re-applies the loaded model.
- (BOOL)startOnPort:(uint16_t)port error:(NSError * _Nullable *)error;
/// Tears PubSub down, then stops the server loop.
- (void)stop;

/// Reset the custom address space and the loaded model (standard ns=0 nodes
/// remain). Also tears PubSub down.
- (void)clearNodes;

/// Replace the model in one step (see opcua::Server::loadModel). `progress`
/// is called off the main thread between chunks; cancelLoad aborts and
/// leaves an empty model (the call then fails with BadRequestCancelledByClient).
- (BOOL)loadModelWithNodes:(NSArray<OPCServerNodeDescriptor *> *)nodes
                references:(NSArray<OPCServerReferenceDescriptor *> *)references
                namespaces:(NSArray<NSString *> *)namespaces
                  progress:(nullable void (^)(NSInteger done, NSInteger total))progress
                     error:(NSError * _Nullable *)error;
- (void)cancelLoad;

/// Add one node. Before the first start it is queued (returns YES); failures
/// then surface via failedNodeCount / loadFailureDescriptions after start.
- (BOOL)addNode:(OPCServerNodeDescriptor *)descriptor error:(NSError * _Nullable *)error;

/// Add a plain reference between two nodes. Queued like addNode.
- (BOOL)addReferenceFrom:(OPCNodeId *)source
                    type:(OPCNodeId *)referenceType
                      to:(OPCNodeId *)target
               isForward:(BOOL)isForward
                   error:(NSError * _Nullable *)error;

/// Something on this Mac already accepts connections on the port.
+ (BOOL)isPortInUse:(uint16_t)port;
/// First port in [from, to] nobody listens on, or 0.
+ (uint16_t)firstFreePortFrom:(uint16_t)from to:(uint16_t)to;

@end

// Errors

/// Errors carrying an OPC UA status: NSError.code is the status code, the
/// userInfo holds it under OPCUAStatusCodeErrorKey as well.
extern NSString * const OPCUAErrorDomain;
/// Errors of the bridge itself (not initialized, value not encodable …):
/// NSError.code is an OPCUAErrorCode.
extern NSString * const OPCUABridgeErrorDomain;
/// NSNumber (UInt32) with the OPC UA status code of the failure.
extern NSString * const OPCUAStatusCodeErrorKey;
/// NSString with the untranslated technical detail from the C++ layer.
extern NSString * const OPCUAErrorDetailKey;

/// ApplicationUri the client announces; the instance certificate must carry
/// the same URI (pass it to generateInstanceCertificateToCertPath:…).
extern NSString * const OPCUAClientApplicationUri;
/// ApplicationName the client announces.
extern NSString * const OPCUAClientApplicationName;

typedef NS_ENUM(NSInteger, OPCUAErrorCode) {
    OPCUAErrorCodeUnexpected = 1,
    OPCUAErrorCodeNotConnected = 2,
    OPCUAErrorCodeConnectionFailed = 3,
    OPCUAErrorCodeTimeout = 4,
    OPCUAErrorCodeBadNodeId = 5,
    OPCUAErrorCodeNotReadable = 6,
    OPCUAErrorCodeNotWritable = 7,
    OPCUAErrorCodeInvalidArgument = 8,
    OPCUAErrorCodeServiceFailed = 9,
    OPCUAErrorCodeSubscriptionFailed = 10,
    OPCUAErrorCodeSecurityError = 11
};

NS_ASSUME_NONNULL_END
