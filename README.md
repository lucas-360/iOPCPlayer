# iOPCPlayer

An OPC UA test, diagnostics and NodeSet tool for macOS Tahoe: client,
information-model editor and built-in simulation server.

Built with **Swift 6 (strict concurrency) + SwiftUI Liquid Glass** on top of a
**C++ / Objective-C++ bridge** to **open62541** (statically linked with
**mbedTLS** for transport security).

**Download:** [iOPCPlayer on the Mac App Store](https://apps.apple.com/us/app/iopcplayer/id6778525965)
(macOS 26 Tahoe or later).

> **Not for safety-critical control.** iOPCPlayer is a test, diagnostics and
> benchmark tool and is not certified or approved for industrial use. Do not
> use it to operate, control or safeguard machines, plants or processes where
> a failure could harm people, damage equipment or stop production. When you
> connect to a live plant, use a profile with *Read only (live plant)*.

**Current version:** 2.0.1 (build 15).

**Repositories:** Primary development and history live on
[GitLab](https://gitlab.com/Lucas_360/iOPCPlayer) (since 2024); mirrored and
updated on [GitHub](https://github.com/lucas-360/iOPCPlayer).

> © 2024–2026 Lucas Abdulwahed. Released under the [MIT License](LICENSE).

---

## Highlights

### Client capabilities

Built on the OPC UA services of Part 4, with Alarms & Conditions (Part 9),
Historical Access (Part 11) and PubSub (Part 14) where listed below. Not every
optional service of every specification part is implemented; anything that
isn't returns an honest `Bad…Unsupported` status (see *Stub honesty*).

- **Discovery & Connect**: endpoint discovery, transport security
  (`None` / `Sign` / `Sign & Encrypt` via mbedTLS), anonymous +
  username/password authentication, **X.509 client certificate** picker
  with Keychain-backed path persistence, connection profiles (Recent
  Servers) with an optional Keychain password that is saved only after a
  successful login. **Find Servers** queries a discovery server
  (`FindServers` at an LDS or the server itself, `FindServersOnNetwork` at an
  LDS-ME) or browses Bonjour (`_opcua-tcp._tcp`).
- **Reconnect**: automatic reconnect with back-off (1 s doubling to 30 s);
  the session is resumed when the server still holds it, otherwise a new
  session restores every subscription, monitored item and the event monitor.
  *Retry Now* skips the wait, a manual reconnect keeps the subscriptions,
  and credential or trust errors stop the automatic retries.
- **Reverse connect** (Part 6 §7.1.3): the app listens (default port 4844)
  and the server opens the connection; only the expected server URI is
  accepted, and a secure channel needs a trusted server certificate.
- **Read-only connections**: a per-profile *Read only (live plant)* switch
  (also Connection ▸ Read-Only Mode) blocks Write, Call, alarm
  acknowledgement, NodeManagement and HistoryUpdate in the service layer;
  browsing, reads, subscriptions and history reads keep working.
- **Certificate pinning (TOFU)**: on the first secure connect the server
  certificate (subject, SHA-256 fingerprint, validity) is shown for
  confirmation and then pinned. If a known server later presents a different
  certificate, a warning shows the old and new fingerprints; replacing the
  pin needs a second confirmation. Certificates outside their validity
  period are never trusted. The app's own client certificate and the trusted
  server certificates are managed in Connection ▸ Certificates….
- **Address-space browsing**: hierarchical tree view with hover, address
  bar for NodeIds, `nsu=` ids and browse paths (`/Objects/2:Line1`, resolved
  with `TranslateBrowsePathsToNodeIds`), server-wide search, per-server
  favourites, a references tab, back/forward navigation, type-hierarchy
  walks (`HasTypeDefinition`, `HasSubtype`, `isSubtypeOf`).
- **Attributes**: read all 22 standard attributes; type-aware write
  editor (`Boolean → Toggle`, integers → Stepper, `DateTime → DatePicker`,
  ByteString, NodeId, GUID, LocalizedText). `Variant` round-trips for
  ByteString, NodeId, Guid, QualifiedName, StatusCode and **arrays** for
  twelve primitive types.
- **Methods**: typed input editor, output table, ExtensionObject
  support.
- **Subscriptions & MonitoredItems**: full Profi-Parameter sheet:
  `publishingInterval`, `lifetimeCount`, `maxKeepAliveCount`,
  `maxNotificationsPerPublish`, `priority`, `publishingEnabled`, per-item
  `monitoringMode` (Disabled/Sampling/Reporting) and
  **`DataChangeFilter`** (Trigger × Deadband None/Absolute/Percent).
- **Events**: server-side **`ContentFilter` OfType WhereClause**
  (BaseEvent / AuditEvent / Condition / Alarm / System /
  DeviceFailure) to keep notification volume manageable on busy plants.
- **Alarms & Conditions**: Acknowledge and Confirm (with optional
  comment), Add Comment, Enable / Disable, one-shot and timed shelving
  (15 min / 1 h / 8 h) and Unshelve straight from the event list, issued
  as real `UA_Client_call` invocations of the standard Condition methods.
- **HistoryRead**: real `UA_Client_HistoryRead_raw` with HistoryData
  ExtensionObject marshalling for the common scalar types, an *Events*
  mode for historical events, an *Aggregated* mode via `HistoryReadProcessed`
  (Average, Minimum, Maximum, Interpolative, Time Average, Total, Range,
  Count, Start, End, Delta per interval), *Load More*, chart and CSV/JSON
  export, plus server-vs-local toggle in the History view.
- **HistoryUpdate**: real `UA_Client_HistoryUpdate_insert` /
  `_replace` / `_deleteRaw` / `DeleteAtTime`: insert or replace values,
  delete raw time ranges or single values on the server, straight from the
  History view (replace and delete ask for confirmation first).
- **Workspaces**: subscriptions, monitored items (sampling, queue,
  filter, monitoring mode), the event monitor and logged nodes are saved per
  server (`Application Support/OPC_player/Workspaces`) and offered for
  restore on the next connect. File ▸ Save Workspace… / Open Workspace…
  write and read versioned `.iopcworkspace` files (JSON, NodeIds as `nsu=`,
  no passwords) for several servers; item lists import and export as CSV or
  JSON.
- **All Servers Monitor** (`⌥⇧⌘A`): the monitored items of every
  connection in one table with a shared trend (clock offsets corrected) and
  *Compare on Other Servers* via browse paths.
- **Server NodeManagement**: add objects and variables or delete nodes
  on the connected server (`AddNodes` / `DeleteNodes`) from the browser's
  context menu; deleting asks for confirmation.
- **Query (experimental)**: `QueryFirst`-based search for all
  instances of a type; servers without the optional Query service
  return `BadServiceUnsupported`, which is surfaced verbatim.
- **Performance test**: repeated-read benchmark (10–5000 reads
  against any node) with min / avg / max latency, throughput and a
  live latency chart.
- **Stub honesty**: every service that isn't fully wired returns the
  spec-correct `BadServiceUnsupported` / `BadHistoryOperationUnsupported`
  status instead of a fake `Good`, so the UI never lies about server
  behaviour.

### NodeSet editor (UA Part 6 §F)

- Spec-conformant **`NodeSet2.xml` Exporter**:
  - Method `InputArguments` / `OutputArguments` as separate
    `UAVariable` Property nodes (`HasProperty` back-ref,
    `HasTypeDefinition i=68`, `HasModellingRule i=78`, Argument
    ExtensionObject TypeId `i=297`).
  - StructuredDataTypes with `<Definition>` block, `IsUnion` /
    `IsOptional` fields, sibling **Default Binary** encoding object with
    `HasEncoding` reference and `HasTypeDefinition i=76`.
  - Enumerations with both legacy **`EnumStrings`** (LocalizedText[])
    and modern **`EnumValues`** (`EnumValueType i=7594`).
  - Automatic **`HasModellingRule`** references with corrected NodeIds
    (`i=78` / `i=80` / `i=11508` / `i=11509` / `i=83`).
  - All-Profi Modeling-Rule picker on Object / Variable / Method
    editors.
- **Generates a runnable open62541 server** out of the box: full
  `main.cpp` boilerplate, `UA_Server_addNamespace` for every custom URI,
  `UA_StructureDefinition` / `UA_EnumDefinition` on
  `UA_DataTypeAttributes.dataTypeDefinition`, and method-callback stubs
  ready for the user to fill.

### Built-in simulation server

- **One-click local server**: an embedded open62541 server on
  `opc.tcp://localhost:4840` hosts the currently modelled NodeSet, an
  imported file or the built-in demo model (loaded in chunks, cancellable,
  in any node order), animates values (sine, counter, boolean toggle), emits
  periodic events, switches modelled alarm conditions and keeps a bounded
  in-memory history for historizing variables. Optional encryption
  (Basic256Sha256, Aes128-Sha256-RsaOaep, Aes256-Sha256-RsaPss), user login
  and opt-in access from the local network (only with both turned on); a
  server log shows what the stack did.
  *Try Demo Now* plus *Connect Client to this Server* give a complete
  end-to-end loop with zero external infrastructure.
- **PubSub (UADP over UDP multicast)**: publishes the simulated
  variables through a `WriterGroup` / `DataSetWriter` and can
  simultaneously subscribe with a `DataSetReader`, mirroring received
  fields (also from external publishers) into a browsable
  `PubSubSubscribed` folder. Default endpoint
  `opc.udp://224.0.0.22:4840/`.

### Toolchain & platform

- **Xcode 27 (macOS 27 SDK), deployment target macOS 26.0 (Tahoe)**:
  runs on macOS 26 and later, including macOS 27; uses Liquid Glass
  materials semantically through a single
  `liquidGlassBackground(_:in:tint:)` helper.
- **Swift 6.0** with `SWIFT_STRICT_CONCURRENCY=complete`.
- **C++26** (`CLANG_CXX_LANGUAGE_STANDARD = gnu++26`) in the `OPCUAClient`
  core and the ObjC++ bridge; open62541 itself is a C library, built by
  `setup_open62541.sh`.
- **App Sandbox + Hardened Runtime**: Release entitlements strip
  `get-task-allow`; `network.server` is granted so the embedded
  simulation server can bind a local TCP port and PubSub can receive
  multicast. `files.bookmarks.app-scope` lets the app reopen recent
  files. The app declares `NSLocalNetworkUsageDescription` for the
  macOS Local Network permission, `NSBonjourServices` (`_opcua-tcp._tcp`)
  for Bonjour discovery, and exports the workspace file type
  `com.opcplayer.workspace` (`.iopcworkspace`) so Finder opens workspace
  files with the app.
- **macOS Keychain** for server passwords (`kSecClassInternetPassword`)
  and client certificate paths. Plaintext credentials never touch SQLite.
- **Trusted server certificates** are pinned as DER files named by their
  SHA-256 fingerprint inside the app's sandbox container
  (`Application Support/iOPCPlayer/pki/trusted/<sha256>.der`), not in the
  Keychain.
- **SQLite v2 schema** with `PRAGMA user_version` migration: the legacy
  plaintext `username` column was replaced by a one-way SHA-256
  `username_hash`.
- **PrivacyInfo.xcprivacy** manifest declares the required-reason APIs
  (UserDefaults, FileTimestamp, SystemBootTime, DiskSpace) for App Store
  submission.
- **Bilingual in-app help**: a built-in help window (⌘?) with
  searchable topics written in both English and German; follows the
  app's UI language and can be switched manually.
- **Localized (English + German)**: the UI ships from the
  `Localizable.xcstrings` string catalog (English source, German
  translation); Info.plist strings such as the Local Network prompt come
  from `InfoPlist.xcstrings`.

---

## Requirements

| Tool | Version |
|---|---|
| macOS | **26 (Tahoe)** or later, including macOS 27 |
| Xcode | **27** (macOS 27 SDK) |
| Deployment target | **macOS 26.0** |
| CMake | 3.20+ |
| Homebrew | with `mbedtls@3` (pinned) and `cmake` |

```bash
brew install mbedtls@3 cmake && brew pin mbedtls@3
```

mbedTLS 4 (Homebrew formula `mbedtls`) is incompatible with open62541
1.4.13; the setup script requires `mbedtls@3` and aborts otherwise.

---

## Build

1. **Clone and bootstrap** open62541 with mbedTLS and Historizing:
   ```bash
   git clone <repository-url>
   cd iOPCPlayer
   ./setup_open62541.sh
   ```
   The script downloads open62541 v1.4.13, configures CMake with
   `UA_ENABLE_ENCRYPTION=MBEDTLS`, `UA_ENABLE_ENCRYPTION_MBEDTLS=ON`,
   `UA_ENABLE_HISTORIZING=ON`, `-std=c++23`, `CMAKE_OSX_ARCHITECTURES=arm64`
   and `CMAKE_OSX_DEPLOYMENT_TARGET=26.0`, and links against your Homebrew
   `mbedtls@3`. Before building it applies the two fixes in `patches/`:
   macOS needs an `in_addr` for `IP_MULTICAST_IF`, otherwise PubSub cannot
   send multicast, and the reverse-connect error path must unlock the client
   when the security policy cannot be set up. After the build it checks with
   `vtool -show-build` that the library targets macOS 26.0 or older and aborts
   otherwise.

2. **Open in Xcode**:
   ```bash
   open OPC_player.xcodeproj
   ```

3. **Build & Run** (⌘R). Or via command line:
   ```bash
   xcodebuild -project OPC_player.xcodeproj \
       -scheme OPC_player \
       -configuration Debug \
       -destination 'platform=macOS' \
       ARCHS=arm64 build CODE_SIGNING_ALLOWED=NO
   ```

---

## Tests

The shared scheme `OPC_player` (`OPC_player.xcodeproj/xcshareddata/xcschemes`)
references two test plans in the repository root:

| Test plan | Configurations | Use |
|---|---|---|
| `OPC_player.xctestplan` (default) | `Default` | everyday runs, code coverage for the app target |
| `OPC_player-Sanitizers.xctestplan` | `Thread Sanitizer`, `Address Sanitizer` (ASan + UBSan) | concurrency and memory checks before a release |

```bash
# Default plan
xcodebuild test \
    -project OPC_player.xcodeproj \
    -scheme OPC_player \
    -destination 'platform=macOS' \
    ARCHS=arm64 CODE_SIGNING_ALLOWED=NO

# Thread Sanitizer
xcodebuild test \
    -project OPC_player.xcodeproj \
    -scheme OPC_player \
    -testPlan OPC_player-Sanitizers \
    -only-test-configuration "Thread Sanitizer" \
    -destination 'platform=macOS' \
    ARCHS=arm64 CODE_SIGNING_ALLOWED=NO

# Address + Undefined Behavior Sanitizer
xcodebuild test \
    -project OPC_player.xcodeproj \
    -scheme OPC_player \
    -testPlan OPC_player-Sanitizers \
    -only-test-configuration "Address Sanitizer" \
    -destination 'platform=macOS' \
    ARCHS=arm64 CODE_SIGNING_ALLOWED=NO
```

Without `-only-test-configuration`, the sanitizer plan runs both of its
configurations one after the other. In Xcode, pick the plan in the scheme's
test plan menu (Product ▸ Test Plan).

The suite has about 1,200 tests (XCTest and Swift Testing) and runs in
parallel. During tests the app starts an empty test host instead of the
normal app (no windows, connection pool or iCloud check), and tests use
their own `UserDefaults` suites, Keychain service prefix and scratch
databases, so a test run leaves your real settings alone.
Integration tests start their own in-process simulation server on a free
local port; no external server is needed. The two PubSub multicast tests
need the patched open62541 (see Build) and are skipped on Macs without a
multicast interface.

Coverage includes value types and codecs (NodeId / StatusCode / Variant,
structures, OptionSets, matrices), the C++ client and bridge (reconnect,
browse paging, history, error paths), the services (OPCUAService,
ConnectionPool, workspaces, DatabaseManager, KeychainService, certificate
trust), view models, the simulation server lifecycle, and
`NodeSetExporterSpecTests`, which asserts UA Part 6 conformance of the
produced XML.

---

## Project layout

```
OPC_player/
├── Core/
│   ├── CPP/                          # C++ OPC UA layer
│   │   ├── include/{OPCUATypes, OPCUAClient, OPCUAServer}.hpp
│   │   └── src/{OPCUATypes, OPCUAClient, OPCUAServer}.cpp
│   ├── Bridge/                       # Objective-C++ bridge
│   │   ├── OPCUABridge.h/.mm
│   │   └── OPC_player-Bridging-Header.h
│   ├── AppSettings.swift, CertificateTrustStore.swift,
│   ├── CloudNodeSetStore.swift, ConnectionPool.swift, KeychainService.swift,
│   ├── NavigationState.swift, OPCUABinaryCodec.swift, OPCUADataTypeRegistry.swift,
│   └── OPCUAValueParser.swift, PowerActivity.swift, URLUtilities.swift
├── Models/                           # OPCModels, EditableNodeSet, AdvancedOPCModels,
│                                     # DemoNodeSet
├── Services/                         # OPCUAService, SimulationServerService,
│                                     # NodeSetExporter, NodeSetParser,
│                                     # CppCodeGenerator, DatabaseManager
├── Views/
│   ├── ViewModels/                   # Main, Connection, Browse, Subscription, Method,
│   │                                 # Attribute, Favorites, NodeSetEditor,
│   │                                 # ProfessionalNodeSetEditor
│   ├── Attributes/  Browser/  Connection/  Methods/  Monitor/  Subscriptions/
│   ├── Explorer/  Settings/
│   ├── Workspace/                    # Workspace banner and commands, All Servers Monitor
│   ├── NodeSet/                      # NodeSet editor, import, wizard, ProfessionalEditor/
│   ├── Help/                         # In-app help (HelpView, HelpContent)
│   ├── History/                      # Local and server history
│   ├── Performance/                  # Read benchmark
│   ├── Server/                       # Simulation server
│   └── Common/                       # DesignSystem, About, Settings, …
├── Localizable.xcstrings, InfoPlist.xcstrings
└── PrivacyInfo.xcprivacy

Dependencies/open62541/                # Statically linked OPC UA stack
MockServer/                            # Local open62541 echo server for testing
OPC_playerTests/                       # XCTest and Swift Testing suites, Support/ helpers
OPC_player.xctestplan                  # Default test plan
OPC_player-Sanitizers.xctestplan       # Thread / Address Sanitizer test plan
```

---

## License & third-party notices

iOPCPlayer is © 2024–2026 Lucas Abdulwahed and licensed under the
**MIT License** (see `LICENSE`). The application links or otherwise
uses the following components (the **About ▸ Licenses** tab in the
running app has the full notice list):

| Component | License |
|---|---|
| open62541 1.4.13 | MPL-2.0 |
| Mbed TLS 3.x | Apache-2.0 |
| SQLite 3 | Public Domain |
| Apple SDK (SwiftUI, Foundation, Combine, Charts, Security, CommonCrypto, SQLite3) | Apple Developer Program |
| Swift Standard Library | Apache-2.0 with Runtime Library Exception |
| LLVM libc++ | Apache-2.0 with LLVM Exception |
| OPC UA Specification | OPC Foundation |

> **Trademarks:** OPC UA is a trademark of the OPC Foundation. iOPCPlayer is not
> affiliated with or endorsed by the OPC Foundation.

---

## Contributing

Issues and pull requests welcome. Please run the test suite locally and
keep `SWIFT_STRICT_CONCURRENCY=complete` clean before submitting.
