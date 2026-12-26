import Foundation
import Testing
@testable import CastKit

#if os(macOS)
struct CastKitTransportTests {
    /// A resumed TLS 1.2 session comes without the certificate that device authentication is signed over.
    @Test(.enabled(if: LocalTLSServer.isAvailable), .timeLimit(.minutes(1)))
    func everyConnectionToADeviceHandsOverItsCertificate() async throws {
        let server = try LocalTLSServer()
        defer { server.stop() }
        let device = CastDevice(id: "local", name: "Local", model: "", host: "127.0.0.1", port: server.port)
        for connection in 1...3 {
            let transport = CastNetworkTransport(device: device)
            do {
                let certificate = try await transport.open()
                #expect(certificate == server.certificate, "connection \(connection)")
                // An answer shows that the handshake is complete, with the session ticket that the next one could use.
                try await transport.write(Data("GET / HTTP/1.0\r\n\r\n".utf8))
                #expect(try await transport.read()?.isEmpty == false, "connection \(connection)")
            } catch {
                Issue.record("Connection \(connection) failed: \(error)")
            }
            await transport.close()
        }
    }
}

/// A TLS 1.2 server on this computer with a certificate made for the test. It is the system's openssl, as
/// Network.framework doesn't resume a session with a listener in the same process.
private final class LocalTLSServer {
    private static let tool = URL(filePath: "/usr/bin/openssl")
    static var isAvailable: Bool { FileManager.default.isExecutableFile(atPath: tool.path) }

    let port: UInt16
    let certificate: Data
    private let folder = FileManager.default.temporaryDirectory.appending(path: "castkit-tls-\(UUID().uuidString)")
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()

    init() throws {
        port = try Self.freePort()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let key = folder.appending(path: "key.pem"), leaf = folder.appending(path: "leaf.pem")
        let der = folder.appending(path: "leaf.der")
        try Self.run([
            "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=Local",
            "-keyout", key.path, "-out", leaf.path,
        ])
        try Self.run(["x509", "-in", leaf.path, "-outform", "der", "-out", der.path])
        certificate = try Data(contentsOf: der)
        process.executableURL = Self.tool
        process.arguments = ["s_server", "-accept", "\(port)", "-tls1_2", "-www", "-key", key.path, "-cert", leaf.path]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        // It says ACCEPT once it listens.
        var printed = Data()
        while !printed.contains(Data("ACCEPT".utf8)) {
            let more = output.fileHandleForReading.availableData
            guard !more.isEmpty else { throw CocoaError(.executableLoad) }
            printed += more
        }
    }

    func stop() {
        process.terminate()
        process.waitUntilExit()
        try? FileManager.default.removeItem(at: folder)
    }

    private static func run(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
    }

    private static func freePort() throws -> UInt16 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard bound else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EADDRNOTAVAIL) }
        return UInt16(bigEndian: address.sin_port)
    }
}
#endif
