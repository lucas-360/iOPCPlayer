import XCTest
import Darwin
@testable import OPC_player

/// Returns a TCP port on 127.0.0.1 without a listener: bind an ephemeral
/// port, read the assigned number back and close the socket again.
///
/// Lives at file scope and calls the socket API fully qualified: inside an
/// `XCTestCase` (an `NSObject`), an unqualified `bind` would resolve to
/// `NSObject.bind(_:to:withKeyPath:options:)` instead of the BSD function.
private func closedLoopbackPort() throws -> UInt16 {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    defer { _ = Darwin.close(fd) }

    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = 0
    address.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)

    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let succeeded = withUnsafeMutablePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { raw in
            Darwin.bind(fd, raw, length) == 0 && Darwin.getsockname(fd, raw, &length) == 0
        }
    }
    guard succeeded else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    return UInt16(bigEndian: address.sin_port)
}

/// Hermetic tests for the URL validation in `OPCUAService.discoverEndpoints(at:)`.
///
/// Only the validation layer is under test. Valid URLs point at the loopback
/// interface on a port that was just released, so nothing listens there and
/// the discovery attempt fails immediately with "connection refused". The
/// tests therefore never touch the LAN, never perform a DNS lookup and do not
/// depend on a locally running OPC UA server. Each attempt is timed on its
/// own with a generous bound: a hang shows, load on the Mac does not.
final class URLValidationTests: XCTestCase {

    /// The messages the validation layer throws. Compared against the
    /// localized strings so the result does not depend on the run locale.
    private static var validationMessages: Set<String> {
        [
            String(localized: "Discovery URL cannot be empty"),
            String(localized: "Invalid URL scheme for discovery"),
            String(localized: "URL contains invalid characters"),
        ]
    }

    /// Asserts that `url` is rejected by the validation layer with `expected`.
    private func assertValidationError(
        _ url: String,
        _ expected: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await OPCUAService.discoverEndpoints(at: url)
            XCTFail("'\(url)' should have been rejected by the validation", file: file, line: line)
        } catch OPCUAError.discoveryFailed(let message) {
            XCTAssertEqual(message, expected, file: file, line: line)
        } catch {
            XCTFail("Unexpected error for '\(url)': \(error)", file: file, line: line)
        }
    }

    // Valid URLs

    func testValidUrlsPassValidation() async throws {
        let validUrls: [(UInt16) -> String] = [
            { "opc.tcp://127.0.0.1:\($0)" },
            { "opc.tcp://127.0.0.1:\($0)/path" },
            { "OPC.TCP://127.0.0.1:\($0)" },
            { "opc.https://127.0.0.1:\($0)" },
            { "http://127.0.0.1:\($0)" },
            { "https://127.0.0.1:\($0)" },
        ]

        let clock = ContinuousClock()
        for makeURL in validUrls {
            // A fresh port per URL keeps the window in which another process
            // could start listening on it small.
            let url = makeURL(try closedLoopbackPort())
            let start = clock.now
            do {
                _ = try await OPCUAService.discoverEndpoints(at: url)
            } catch OPCUAError.discoveryFailed(let message) {
                // A transport error (connection refused, unsupported scheme in
                // the stack) is expected. Only a validation error is a failure.
                XCTAssertFalse(
                    Self.validationMessages.contains(message),
                    "URL '\(url)' should pass validation but got: \(message)"
                )
            } catch {
                // Any other error comes from the transport, after validation.
            }
            // Well below the 5 s connect timeout: a refused port must not wait for it.
            XCTAssertLessThan(start.duration(to: clock.now), .seconds(3),
                              "Discovery of '\(url)' against a closed loopback port must fail fast")
        }
    }

    // Invalid URLs

    func testEmptyUrl() async {
        await assertValidationError("", String(localized: "Discovery URL cannot be empty"))
    }

    func testInvalidScheme() async {
        await assertValidationError("ftp://127.0.0.1:4840", String(localized: "Invalid URL scheme for discovery"))
    }

    func testMissingScheme() async {
        await assertValidationError("127.0.0.1:4840", String(localized: "Invalid URL scheme for discovery"))
    }

    func testDangerousCharacters() async {
        await assertValidationError("opc.tcp://127.0.0.1;rm -rf /", String(localized: "URL contains invalid characters"))
    }
}
