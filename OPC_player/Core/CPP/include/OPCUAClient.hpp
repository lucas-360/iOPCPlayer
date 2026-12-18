//
//  OPCUAClient.hpp
//  OPC_player
//
//  Main OPC UA Client interface - provides all OPC UA operations
//  Uses PIMPL idiom for ABI stability and fast compilation
//  Author: Lucas Abdulwahed
//  Contact: lucasappsupport@gmail.com
//

#ifndef OPCUAClient_hpp
#define OPCUAClient_hpp

#include "OPCUATypes.hpp"
#include <memory>
#include <atomic>
#include <mutex>
#include <thread>
#include <condition_variable>
#include <span>

namespace opcua {

/// Cancels one history read (any thread): set it to true. Shared, so the
/// caller can drop its copy while the read still runs.
using HistoryCancelToken = std::shared_ptr<std::atomic<bool>>;

/// Identity this client announces in CreateSession. The URI must equal the
/// SubjectAltName URI of the instance certificate, which
/// utils::generateSelfSignedCertificate writes with this value by default.
inline constexpr const char* kClientApplicationUri = "urn:iopcplayer:client";
inline constexpr const char* kClientApplicationName = "iOPCPlayer";
/// Validity of a newly generated instance certificate. Re-trusting a new
/// certificate on every plant server each year is not workable.
inline constexpr uint16_t kClientCertificateValidityDays = 1825;

// Forward declaration - PIMPL pattern for ABI stability
class ClientImpl;

/// Main OPC UA client class using PIMPL idiom
/// Thread-safe and movable.
///
/// Threading: service calls block the calling thread but fail fast with
/// BadServerNotConnected while the session is down (also during a reconnect
/// attempt). All callbacks are delivered from the worker thread (or from the
/// thread calling connect/disconnect) with no internal lock held.
class Client {
public:
    /// Upper bound of one HistoryRead when the caller passes 0 values.
    static constexpr uint32_t kDefaultHistoryValueLimit = 100000;

    Client();
    explicit Client(const ClientConfig& config);
    ~Client();

    // Non-copyable (ownership semantics)
    Client(const Client&) = delete;
    Client& operator=(const Client&) = delete;

    // Movable with noexcept guarantee
    Client(Client&&) noexcept;
    Client& operator=(Client&&) noexcept;

    // Configuration

    void setConfig(const ClientConfig& config);
    ClientConfig getConfig() const;

    // Connection Management

    [[nodiscard]] Result<void> connect(const std::string& endpointUrl);
    /// Reverse connect (Part 6 §7.1.3): listen on `port` (all interfaces when
    /// `listenHosts` is empty) until a server connects and the session is
    /// active, `timeoutMs` passes (0 = 60 s) or cancelReverseConnect().
    /// A non-empty `expectedServerUri` rejects any other server before a
    /// session is created. Only with Sign or SignAndEncrypt does that check
    /// rest on the server's certificate; over SecurityMode None the URI is
    /// whatever the peer claims, so UserName login over None is always
    /// refused (anyone can connect to the listening port). Auto-reconnect
    /// then listens again instead of dialing out and applies the same check.
    [[nodiscard]] Result<void> connectReverse(uint16_t port,
                                              const std::vector<std::string>& listenHosts,
                                              uint32_t timeoutMs,
                                              const std::string& expectedServerUri = std::string());
    /// Also before connectReverse() started: the next wait ends at once.
    void cancelReverseConnect() noexcept;
    /// Tears channel and session down, also mid-reconnect. CloseSession is
    /// bounded to 2 s; subscriptions die with the session on the server.
    [[nodiscard]] Result<void> disconnect();
    [[nodiscard]] bool isConnected() const noexcept;
    /// Re-arm auto-reconnect after SessionEventKind::ReconnectStopped and skip
    /// the current backoff.
    void retryReconnect();

    [[nodiscard]] std::string getEndpointUrl() const;
    /// ApplicationDescription, active security, BuildInfo, NamespaceArray,
    /// ServerArray and endpoints of the connected server (best effort per part).
    [[nodiscard]] Result<ServerInfo> getServerInfo() const;

    // Communication log (open62541 log output, per connection, 5000 lines)

    /// Warning/Error lines open62541 logged during the last failed connect or
    /// reconnect attempt (e.g. the reason behind BadSecurityChecksFailed).
    [[nodiscard]] std::string lastConnectDiagnostics() const;
    /// Entries with sequence > afterSequence (the newest maxEntries; 0 = all).
    [[nodiscard]] std::vector<LogEntry> communicationLog(uint64_t afterSequence = 0,
                                                         size_t maxEntries = 0) const;
    /// Minimum level kept (default Info). Filtering happens before formatting.
    void setCommunicationLogLevel(LogLevel level) noexcept;
    /// Log of the temporary findServers/getEndpoints clients (process-wide).
    [[nodiscard]] static std::vector<LogEntry> discoveryLog(uint64_t afterSequence = 0);

    // Discovery

    [[nodiscard]] static Result<std::vector<ApplicationDescription>> findServers(const std::string& discoveryUrl);
    /// FindServersOnNetwork at an LDS-ME. BadServiceUnsupported: no LDS-ME there.
    [[nodiscard]] static Result<std::vector<ServerOnNetwork>> findServersOnNetwork(const std::string& discoveryUrl);
    [[nodiscard]] static Result<std::vector<EndpointDescription>> getEndpoints(const std::string& endpointUrl);

    // Browse Operations

    /// One Browse request. A Bad per-node status (BadNodeIdUnknown,
    /// BadNoContinuationPoints …) is an error result, never an empty list.
    Result<BrowseResult> browse(const BrowseDescription& description);
    Result<BrowseResult> browseNext(const std::vector<uint8_t>& continuationPoint);
    /// Browse and follow BrowseNext up to `maxReferences` (0 = unlimited,
    /// 1000 pages at most). An early stop releases the continuation point and
    /// sets `truncated`; the result never carries a continuation point.
    Result<BrowseResult> browseAll(const BrowseDescription& description, size_t maxReferences = 0);
    /// BrowseNext with releaseContinuationPoints=true (servers have only a few).
    void releaseContinuationPoint(const std::vector<uint8_t>& continuationPoint);
    /// 1:1 with the input; a failed browse keeps its slot with a Bad status.
    Result<std::vector<BrowseResult>> browseMultiple(const std::vector<BrowseDescription>& descriptions);
    /// Real multi-node Browse: one Browse request per chunk of
    /// `maxNodesPerBrowse` nodes (OperationLimits; 0 = 100), each sent with
    /// requestedMaxReferencesPerNode = `maxReferencesPerNode` (0 = server
    /// decides). The open continuation points of a chunk are drained with one
    /// BrowseNext per page for all of them. A node that reaches
    /// `maxTotalPerNode` references (0 = unlimited, 1000 pages at most) gets
    /// its point released and `truncated` set, so no point stays open on the
    /// server. Results are 1:1 with the input, each with its own status: a Bad
    /// operation status is that node's failure (no references). The call
    /// fails only when a whole Browse request fails (not connected, timeout,
    /// BadTooManyOperations …).
    Result<std::vector<BrowseResult>> browseMultiple(const std::vector<BrowseDescription>& descriptions,
                                                     uint32_t maxReferencesPerNode,
                                                     uint32_t maxTotalPerNode,
                                                     uint32_t maxNodesPerBrowse = 0);

    // Convenience methods (all references, drained via browseAll)
    Result<std::vector<ReferenceDescription>> browseChildren(const NodeId& nodeId);
    Result<std::vector<ReferenceDescription>> browseReferences(const NodeId& nodeId, BrowseDirection direction = BrowseDirection::Both);
    /// TranslateBrowsePathsToNodeIds for one path of BrowseNames, followed
    /// forward over HierarchicalReferences and their subtypes. The local
    /// targets (usually one); BadNoMatch and other Bad statuses are errors.
    Result<std::vector<NodeId>> translateBrowsePath(const NodeId& startNode, const std::vector<QualifiedName>& path);
    /// Several paths from one start node, one request per chunk of
    /// `maxPerCall` paths (MaxNodesPerTranslateBrowsePathsToNodeIds; 0 = all
    /// in one). Results 1:1 with `paths`; a path that does not resolve keeps
    /// its slot with a Bad status. Targets on other servers and partly
    /// resolved targets are left out.
    Result<std::vector<BrowsePathResult>> translateBrowsePaths(const NodeId& startNode,
                                                               const std::vector<std::vector<QualifiedName>>& paths,
                                                               uint32_t maxPerCall = 0);

    // Read Operations

    /// Read service with both timestamps: keeps SourceTimestamp, the server's
    /// ServerTimestamp and Uncertain values (status tells how far to trust them).
    Result<DataValue> readValue(const NodeId& nodeId);
    Result<std::vector<DataValue>> readValues(const std::vector<NodeId>& nodeIds);

    Result<DataValue> readAttribute(const NodeId& nodeId, AttributeId attributeId);
    /// Read with a NumericRange (Part 4 §7.27, e.g. "0:65535" for a slice of
    /// a ByteString or array). BadIndexRangeNoData once the range starts past
    /// the end; used to read values larger than MaxByteStringLength in chunks.
    Result<DataValue> readAttribute(const NodeId& nodeId, AttributeId attributeId, const std::string& indexRange);
    /// One Read request for many (node, attribute) pairs; results 1:1 in request order.
    Result<std::vector<DataValue>> readAttributeBatch(const std::vector<std::pair<NodeId, AttributeId>>& items);
    /// One Read request; results 1:1 with attributeIds.
    Result<std::vector<DataValue>> readAttributes(const NodeId& nodeId, const std::vector<AttributeId>& attributeIds);

    /// All displayed attributes in one Read (incl. WriteMask, UserWriteMask,
    /// IsAbstract, Symmetric, InverseName, EventNotifier, MinimumSamplingInterval,
    /// Historizing). Attributes the server reports Bad stay nullopt.
    Result<NodeInfo> readNodeInfo(const NodeId& nodeId);
    /// 1:1 with the input; a failed node carries only its NodeId.
    Result<std::vector<NodeInfo>> readNodeInfoMultiple(const std::vector<NodeId>& nodeIds);

    // Write Operations

    Result<void> writeValue(const NodeId& nodeId, const Variant& value);
    Result<std::vector<StatusCode>> writeValues(const std::vector<std::pair<NodeId, Variant>>& values);

    /// Any attribute (WriteValue.attributeId/indexRange honoured).
    Result<void> writeAttribute(const NodeId& nodeId, AttributeId attributeId, const DataValue& value);
    /// One Write request; results 1:1 with the input.
    Result<std::vector<StatusCode>> writeAttributes(const std::vector<WriteValue>& writeValues);

    // Method Calls

    Result<MethodInfo> getMethodInfo(const NodeId& objectId, const NodeId& methodId);
    /// Result is Good unless the service failed; `status` is the method's
    /// status. inputArgumentResults (per input, may be empty) are always
    /// filled; outputs are kept for every non-Bad status (Uncertain, GoodX).
    Result<CallMethodResult> callMethod(const NodeId& objectId, const NodeId& methodId, const std::vector<Variant>& inputs);
    /// 1:1 with the input; a failed call keeps its slot with a Bad status.
    Result<std::vector<CallMethodResult>> callMethods(const std::vector<CallMethodRequest>& requests);

    /// Alarms & Conditions: Acknowledge (confirm=false) or Confirm (confirm=true)
    /// a condition identified by its NodeId and the EventId of the event.
    Result<CallMethodResult> acknowledgeCondition(const NodeId& conditionId,
                                                  const std::vector<uint8_t>& eventId,
                                                  const std::string& comment,
                                                  bool confirm);

    /// A&C: AddComment on a condition (EventId + Comment).
    Result<CallMethodResult> addConditionComment(const NodeId& conditionId,
                                                 const std::vector<uint8_t>& eventId,
                                                 const std::string& comment);
    /// A&C: Enable (enable=true) / Disable (enable=false) a condition.
    Result<CallMethodResult> setConditionEnabled(const NodeId& conditionId, bool enable);
    /// A&C: Shelving — action 1=OneShotShelve, 2=TimedShelve(duration ms), else Unshelve.
    Result<CallMethodResult> shelveCondition(const NodeId& conditionId, int action, double duration);

    // Subscriptions

    Result<uint32_t> createSubscription(const SubscriptionParameters& params = SubscriptionParameters());
    /// Same, with the revised (granted) values.
    Result<SubscriptionInfo> createSubscriptionDetailed(const SubscriptionParameters& params = SubscriptionParameters());
    /// BadSubscriptionIdInvalid from the server counts as deleted.
    Result<void> deleteSubscription(uint32_t subscriptionId);
    /// ModifySubscription; publishingEnabled is not changed (setPublishingMode).
    Result<SubscriptionInfo> modifySubscription(uint32_t subscriptionId, const SubscriptionParameters& params);
    Result<void> setPublishingMode(uint32_t subscriptionId, bool enabled);

    std::vector<uint32_t> getSubscriptionIds() const;
    /// The parameters that were requested (use these to re-create).
    Result<SubscriptionParameters> getSubscriptionParameters(uint32_t subscriptionId) const;
    Result<SubscriptionInfo> getSubscriptionInfo(uint32_t subscriptionId) const;
    std::vector<SubscriptionInfo> getSubscriptions() const;

    // Monitored Items

    Result<MonitoredItemCreateResult> createMonitoredItem(
        uint32_t subscriptionId,
        const MonitoredItemCreateRequest& request
    );

    /// One CreateMonitoredItems request per chunk of `maxPerCall` items
    /// (0 = 500; pass OperationLimits.MaxMonitoredItemsPerCall). Results are
    /// 1:1 with `requests`; rejected items carry their status.
    Result<std::vector<MonitoredItemCreateResult>> createMonitoredItems(
        uint32_t subscriptionId,
        const std::vector<MonitoredItemCreateRequest>& requests,
        uint32_t maxPerCall = 0
    );

    Result<void> deleteMonitoredItem(uint32_t subscriptionId, uint32_t monitoredItemId);
    /// One DeleteMonitoredItems request per chunk; results 1:1 with the ids
    /// (Good and BadMonitoredItemIdInvalid both mean the item is gone).
    Result<std::vector<StatusCode>> deleteMonitoredItems(uint32_t subscriptionId,
                                                         const std::vector<uint32_t>& monitoredItemIds,
                                                         uint32_t maxPerCall = 0);

    Result<void> setMonitoringMode(uint32_t subscriptionId, uint32_t monitoredItemId, MonitoringMode mode);
    /// The result carries the revised sampling interval and queue size the
    /// server runs the item with now (monitoredItemId is the modified item).
    Result<MonitoredItemCreateResult> modifyMonitoredItem(uint32_t subscriptionId, uint32_t monitoredItemId,
                                                          const MonitoringParameters& params);

    // Event Monitoring

    /// Any number of where conditions (AND-combined). Rejected select/where
    /// clauses are listed in MonitoredItemCreateResult::filterIssues.
    Result<MonitoredItemCreateResult> createEventMonitor(
        uint32_t subscriptionId,
        const NodeId& nodeId,
        const EventFilter& filter,
        const MonitoringParameters& params = MonitoringParameters()
    );

    // History Operations

    Result<std::vector<HistoryReadResult>> readHistory(
        const std::vector<HistoryReadValueId>& nodesToRead,
        const ReadRawModifiedDetails& details
    );

    /// Raw history, following continuation points up to `maxValues` values in
    /// total (0 = kDefaultHistoryValueLimit). Stopping early releases the
    /// continuation point and sets moreDataAvailable. Every builtin type is
    /// converted; timestamps keep sub-second precision.
    /// `cancel`: setting it stops only this read after its current page
    /// (cancelHistoryRead() stops every read of the connection).
    Result<HistoryReadResult> readHistoryRaw(
        const NodeId& nodeId,
        DateTime startTime,
        DateTime endTime,
        uint32_t maxValues = 0,
        HistoryCancelToken cancel = {}
    );

    /// HistoryRead for events over a time range, at most `maxEvents`
    /// (0 = kDefaultHistoryValueLimit). `moreDataAvailable` reports a cut-off.
    Result<std::vector<EventNotification>> readHistoryEvents(
        const NodeId& nodeId,
        DateTime startTime,
        DateTime endTime,
        uint32_t maxEvents = 1000,
        bool* moreDataAvailable = nullptr,
        HistoryCancelToken cancel = {}
    );

    /// HistoryRead with ReadProcessedDetails (Part 11 §6.4.4): one aggregate
    /// (e.g. i=2342 Average, i=2346 Minimum, i=2347 Maximum, i=2341
    /// Interpolative) over [startTime, endTime] in intervals of
    /// `processingIntervalMs` (0 = one interval for the whole range), with
    /// the server's default AggregateConfiguration. Pages through continuation
    /// points like readHistoryRaw, up to `maxValues` (0 = default limit);
    /// `cancel` and cancelHistoryRead() stop it the same way.
    Result<HistoryReadResult> readHistoryProcessed(
        const NodeId& nodeId,
        DateTime startTime,
        DateTime endTime,
        double processingIntervalMs,
        const NodeId& aggregateType,
        uint32_t maxValues = 0,
        HistoryCancelToken cancel = {}
    );

    /// Stop every HistoryRead started before this call after its current
    /// page, including one still waiting for another service call (lock-free,
    /// any thread). The read returns Good with the values so far and
    /// moreDataAvailable = true. Reads started afterwards are not affected.
    void cancelHistoryRead() noexcept;

    /// HistoryUpdate: insert a single value at `sourceTime` into a node's history.
    Result<void> historyUpdateInsert(
        const NodeId& nodeId,
        const Variant& value,
        DateTime sourceTime
    );

    /// HistoryUpdate: replace an existing value at `sourceTime`.
    Result<void> historyUpdateReplace(
        const NodeId& nodeId,
        const Variant& value,
        DateTime sourceTime
    );

    /// HistoryUpdate: delete raw history values in [startTime, endTime].
    Result<void> historyDeleteRaw(
        const NodeId& nodeId,
        DateTime startTime,
        DateTime endTime
    );

    /// HistoryUpdate with DeleteAtTimeDetails: removes the values at exactly
    /// these source timestamps. Results 1:1 with `times` (Good,
    /// BadNoEntryExists …); a Bad service or node status fails the call.
    Result<std::vector<StatusCode>> historyDeleteAtTime(
        const NodeId& nodeId,
        const std::vector<DateTime>& times
    );

    // Remote NodeManagement

    /// Add an Object node on the connected server; returns the new NodeId.
    Result<NodeId> addObjectNode(const NodeId& parent, const NodeId& requested,
                                 uint16_t browseNameNs, const std::string& browseName,
                                 const std::string& displayName, const NodeId& typeDefinition);
    /// Add a Variable node on the connected server; returns the new NodeId.
    Result<NodeId> addVariableNode(const NodeId& parent, const NodeId& requested,
                                   uint16_t browseNameNs, const std::string& browseName,
                                   const std::string& displayName, const NodeId& dataType,
                                   const Variant& value);
    /// Delete a node on the connected server.
    Result<void> deleteNode(const NodeId& nodeId, bool deleteTargetReferences);
    /// Add a reference between two nodes on the connected server.
    Result<void> addReference(const NodeId& source, const NodeId& refType,
                              const NodeId& target, bool isForward);

    // Query Service (experimental)

    /// Query all instances of a type via the Query service. Most servers do not
    /// implement Query and return BadServiceUnsupported.
    Result<std::vector<NodeId>> queryInstancesOfType(const NodeId& typeId,
                                                     bool includeSubtypes,
                                                     uint32_t maxResults);

    // Namespace Operations

    Result<std::vector<std::string>> getNamespaceArray();
    Result<uint16_t> getNamespaceIndex(const std::string& namespaceUri);
    Result<std::string> getNamespaceUri(uint16_t index);

    // Node Type Information

    Result<NodeId> getTypeDefinition(const NodeId& nodeId);
    Result<std::vector<NodeId>> getSubtypes(const NodeId& typeNodeId);
    Result<bool> isSubtypeOf(const NodeId& typeNodeId, const NodeId& baseTypeNodeId);

    // Data type utilities
    Result<std::string> getDataTypeName(const NodeId& dataTypeId);
    Result<BuiltinTypeId> getBuiltinType(const NodeId& dataTypeId);

    // Callbacks

    void setConnectionStateCallback(ConnectionStateCallback callback);
    void setDataChangeCallback(DataChangeCallback callback);
    void setEventCallback(EventCallback callback);
    /// Also receives ReconnectStopped (a permanent reconnect error the user
    /// must act on). Single failed attempts go to the session callback only.
    void setErrorCallback(ErrorCallback callback);
    /// Typed session lifecycle (Connected, Lost, Resumed, NewSession,
    /// ReconnectFailed, ReconnectStopped, Disconnected). The connection state
    /// callback keeps working: Resumed → (true, "Session resumed"),
    /// NewSession → (true, "Session activated"), Lost → (false, "Session closed"),
    /// ReconnectStopped → (false, "Reconnect stopped after attempt N: <status>").
    /// ReconnectFailed reaches only this callback.
    void setSessionEventCallback(SessionEventCallback callback);
    /// Subscriptions the server dropped (or status changes of live ones).
    void setSubscriptionStatusCallback(SubscriptionStatusCallback callback);

    // Processing

    void runIterate(uint16_t timeoutMs = 100);
    /// Starts the worker (event loop, reconnect, callback delivery). Idempotent.
    void runAsync();
    /// Stops and joins the worker; returns within one slice even mid-reconnect.
    void stopAsync();
    bool isRunning() const;
    /// True on the worker thread itself (inside a callback). The owner must
    /// then not destroy the client synchronously: hand it to another thread.
    [[nodiscard]] bool isWorkerThread() const noexcept;

    // Diagnostics

    struct Statistics {
        uint64_t messagesSent = 0;              // service requests issued
        uint64_t messagesReceived = 0;          // notification batches delivered
        uint64_t requestsTimedOut = 0;          // services that ended in BadTimeout
        uint64_t subscriptionNotifications = 0; // data changes + events
        uint64_t connectAttempts = 0;           // successful connect() calls
        uint64_t reconnects = 0;                // successful automatic reconnects
        std::chrono::system_clock::time_point connectedSince;  // last (re)activation
    };

    Statistics getStatistics() const;
    void resetStatistics();

private:
    std::unique_ptr<ClientImpl> impl_;
};

// Utilities

namespace utils {

// Node ID utilities
NodeId parseNodeId(const std::string& str);
std::string nodeIdToString(const NodeId& nodeId);

// Variant conversion utilities
Variant variantFromString(const std::string& str, BuiltinTypeId typeHint = BuiltinTypeId::String);
std::string variantToString(const Variant& variant);
std::string variantToJson(const Variant& variant);

// Time utilities
DateTime now();
DateTime fromUnixTimestamp(int64_t timestamp);
int64_t toUnixTimestamp(DateTime dt);
std::string formatDateTime(DateTime dt, const std::string& format = "%Y-%m-%d %H:%M:%S");

// Security utilities
bool validateCertificate(const std::vector<uint8_t>& certificate);
std::string getCertificateInfo(const std::vector<uint8_t>& certificate);

// Generate a self-signed application instance certificate (DER) and write the
// certificate + private key to the given file paths. Returns false on failure.
// Used to provision the client's own certificate for Sign / Sign&Encrypt.
bool generateSelfSignedCertificate(const std::string& certPath,
                                    const std::string& keyPath,
                                    const std::string& applicationUri,
                                    const std::string& commonName);

} // namespace utils

} // namespace opcua

#endif /* OPCUAClient_hpp */
