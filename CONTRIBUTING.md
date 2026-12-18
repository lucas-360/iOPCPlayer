# Contributing to iOPCPlayer

iOPCPlayer is open source under the [MIT License](LICENSE), and contributions
are genuinely welcome: bug fixes, new OPC UA services, NodeSet improvements,
localization, documentation. Found something missing or broken? Fork it, fix
it, and open a merge request. Every contribution is reviewed personally and
merged when it fits; credit stays with you.

## Support & questions

Development topics (bug reports, feature requests, code questions) run through
**[GitLab Issues](https://gitlab.com/Lucas_360/iOPCPlayer/-/issues)**:

- 🐞 **Bug?** Open a [bug report](https://gitlab.com/Lucas_360/iOPCPlayer/-/issues/new?issuable_template=Bug).
- ✨ **Idea?** Open a [feature request](https://gitlab.com/Lucas_360/iOPCPlayer/-/issues/new?issuable_template=Feature).
- ❓ **Question?** Search existing issues first, then open a new one.

For development topics, please prefer issues over email. They are public and
searchable, so the next person with the same question finds the answer. App Store
users are welcome to use the email support listed on the website instead.

## Development setup

**Requirements**

| Tool | Version |
|------|---------|
| macOS | 26 (Tahoe) or later, including macOS 27 |
| Xcode | 27 (macOS 27 SDK) |
| Deployment target | macOS 26.0 (do not raise it) |
| Homebrew | with `mbedtls@3` (pinned) and `cmake` |

```bash
brew install mbedtls@3 cmake && brew pin mbedtls@3
```

mbedTLS 4 (formula `mbedtls`) is incompatible with open62541 1.4.13, so the
setup script insists on `mbedtls@3`.

**Bootstrap the OPC UA stack** (downloads & builds open62541 with mbedTLS for
arm64 and macOS 26.0, then verifies the deployment target with `vtool`):

```bash
./setup_open62541.sh
```

**Signing:** the project reads `DEVELOPMENT_TEAM` from a local
`Signing.local.xcconfig` that must stay out of git. Create your own to build a
signed copy and exclude it locally (the repository ships no `.gitignore`):

```bash
echo "DEVELOPMENT_TEAM = YOURTEAMID" > Signing.local.xcconfig
echo "Signing.local.xcconfig" >> .git/info/exclude
```

You can also build unsigned with `CODE_SIGNING_ALLOWED=NO` (see below).

## Building & testing

> **arm64 only.** The Homebrew mbedTLS is arm64-only, so builds must target
> `arm64`. Xcode sometimes resets this to `ARCHS_STANDARD`. If the mbedTLS
> link step fails, force `ARCHS=arm64`.

```bash
# Build
xcodebuild -project OPC_player.xcodeproj -scheme OPC_player \
    -configuration Debug -destination 'platform=macOS' \
    ARCHS=arm64 build CODE_SIGNING_ALLOWED=NO

# Test (shared scheme, default test plan OPC_player.xctestplan)
xcodebuild test -project OPC_player.xcodeproj -scheme OPC_player \
    -destination 'platform=macOS' ARCHS=arm64 CODE_SIGNING_ALLOWED=NO

# Thread Sanitizer (test plan OPC_player-Sanitizers.xctestplan)
xcodebuild test -project OPC_player.xcodeproj -scheme OPC_player \
    -testPlan OPC_player-Sanitizers -only-test-configuration "Thread Sanitizer" \
    -destination 'platform=macOS' ARCHS=arm64 CODE_SIGNING_ALLOWED=NO

# Address Sanitizer + Undefined Behavior Sanitizer (same plan)
xcodebuild test -project OPC_player.xcodeproj -scheme OPC_player \
    -testPlan OPC_player-Sanitizers -only-test-configuration "Address Sanitizer" \
    -destination 'platform=macOS' ARCHS=arm64 CODE_SIGNING_ALLOWED=NO
```

The scheme `OPC_player` is shared (`OPC_player.xcodeproj/xcshareddata/xcschemes`)
and references both test plans in the repository root:

- `OPC_player.xctestplan` (default): configuration `Default`, code coverage
  for the app target.
- `OPC_player-Sanitizers.xctestplan`: configurations `Thread Sanitizer` and
  `Address Sanitizer` (with UBSan). Without `-only-test-configuration` both
  run one after the other.

Keep the test suite green and add tests for new behaviour where it makes sense.
New tests:

- Prefer Swift Testing for new suites; XCTest stays fine for existing ones.
- Never use `UserDefaults.standard`, the real Keychain service or the app's
  database. Use the helpers in `OPC_playerTests/Support` (`TestEnvironment`,
  `TestDefaults`, `TestDatabase`, `TestWait`) so tests stay isolated and can
  run in parallel.
- Integration tests start their own simulation server on a free local port
  (with retry); never depend on an external server or a fixed port.
- Run the Thread Sanitizer configuration before opening a merge request that
  touches concurrency, the C++ client or the bridge.

## Pull/merge request workflow

1. **Fork** the repository and create a topic branch.
2. **Make your change**, matching the surrounding code style. Keep diffs focused,
   with no unrelated reformatting.
3. **Localize** any new user-facing string in `Localizable.xcstrings`
   (English source + German translation); Info.plist strings belong in
   `InfoPlist.xcstrings`.
4. **Verify** it builds for `arm64` and tests pass (default plan, plus the
   Thread Sanitizer configuration for concurrency or C++ changes).
5. **Open a merge request.** The template lists what to include.

## Ground rules

- **No private data.** Never commit credentials, real server endpoints,
  personal file paths, or signing identifiers (`DEVELOPMENT_TEAM` lives in the
  locally excluded `Signing.local.xcconfig`). Keep build output, archives and
  Xcode user data out of commits via `.git/info/exclude`.
- **Be honest about spec conformance.** A service that isn't fully implemented
  should return the correct `Bad…Unsupported` status, never a fake `Good`.
- **Respect the license.** By contributing, you agree your work is released
  under the MIT License.

Thanks for helping make iOPCPlayer better.
