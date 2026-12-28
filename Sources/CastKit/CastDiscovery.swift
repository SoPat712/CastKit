import Foundation
import Network
import dnssd

/// A resolved Bonjour receiver. A group's identity is independent of its current leader.
public struct CastDevice: Sendable, Equatable, Identifiable {
    /// Stable mDNS identity; a group ID differs from its leader's certificate identity.
    public let id: String
    /// The UTF-8 friendly name advertised as fn.
    public let name: String
    /// The advertised model, or an empty string when absent.
    public let model: String
    /// The resolved host, including an IPv6 scope when required.
    public let host: String
    /// The resolved SRV port, which may differ from 8009 for groups.
    public let port: UInt16
    /// Whether the endpoint advertises multizone capability or a group port.
    public let isGroup: Bool
    /// Capability bit zero, also supplied to device authentication.
    public let advertisesVideoOutput: Bool
    /// The advertised capability mask, including unknown bits.
    public let capabilities: UInt64
    /// Running-app text advertised as rs.
    public let runningAppStatus: String?
    /// The discovery protocol version advertised as ve.
    public let protocolVersion: Int?
    /// The discovery activity status advertised as st (zero idle, one busy).
    public let status: Int?
    /// The device-relative icon path advertised as ic.
    public let iconPath: String?

    /// Creates a resolved device, preserving its advertised port.
    public init(
        id: String, name: String, model: String, host: String, port: UInt16,
        isGroup: Bool = false, advertisesVideoOutput: Bool = false,
        capabilities: UInt64 = 0, runningAppStatus: String? = nil,
        protocolVersion: Int? = nil, status: Int? = nil, iconPath: String? = nil
    ) {
        self.id = id
        self.name = name
        self.model = model
        self.host = host
        self.port = port
        self.isGroup = isGroup
        self.advertisesVideoOutput = advertisesVideoOutput
        self.capabilities = capabilities
        self.runningAppStatus = runningAppStatus
        self.protocolVersion = protocolVersion
        self.status = status
        self.iconPath = iconPath
    }

    init?(txt: [String: String], host: String, port: UInt16) {
        guard let id = txt["id"], !id.isEmpty, let name = txt["fn"], !name.isEmpty,
              port != 0 else { return nil }
        let capabilities = UInt64(txt["ca"] ?? "") ?? 0
        self.init(
            id: id, name: name, model: txt["md"] ?? "", host: host, port: port,
            isGroup: port != 8009 || capabilities & 32 != 0,
            advertisesVideoOutput: capabilities & 1 != 0, capabilities: capabilities,
            runningAppStatus: txt["rs"], protocolVersion: txt["ve"].flatMap(Int.init),
            status: txt["st"].flatMap(Int.init), iconPath: txt["ic"]
        )
    }
}

struct CastDiscoveryTiming: Sendable {
    var restartPause: Duration = .seconds(2)
    var lookupTimeout: Duration = .seconds(10)
    /// How long to wait before each further try when a lookup didn't answer.
    var lookupPauses: [Duration] = [.seconds(1), .seconds(3), .seconds(9)]
}

/// One advertised service. A change in any part of it calls for a new lookup.
struct CastService: Sendable, Equatable {
    let endpoint: NWEndpoint
    var txt: [String: String]
    var interfaces: Set<NWInterface> = []
}

extension CastService {
    init?(_ result: NWBrowser.Result) {
        guard case .service(_, let type, _, _) = result.endpoint,
              type == "_googlecast._tcp" || type == "_googlecast._tcp." else { return nil }
        var details: [String: String] = [:]
        if case .bonjour(let txt) = result.metadata { details = txt.dictionary }
        self.init(endpoint: result.endpoint, txt: details, interfaces: Set(result.interfaces))
    }
}

/// Where a service answers.
struct CastAddress: Sendable, Equatable {
    let host: String
    let port: UInt16
}

/// What a search for devices reports while it runs.
enum CastBrowserEvent: Sendable {
    case results([CastService])
    /// The search runs, so this app may look for devices.
    case allowed
    /// Local Network access is off for this app. The search goes on, and finds nothing until it is turned on.
    case denied
    case failed
}

/// Browses only between explicit start and stop calls.
public actor CastDiscovery {
    /// Starts a search that ends with its stream. Tests put their own here, as none of them may browse the network.
    typealias Browse = @Sendable () -> AsyncStream<CastBrowserEvent>
    /// Finds the address of a service, or nil if it doesn't answer.
    typealias Resolve = @Sendable (NWEndpoint) async -> CastAddress?

    private let browse: Browse
    private let resolve: Resolve
    private let timing: CastDiscoveryTiming
    private var browsing: Task<Void, Never>?
    /// Whether browsing failed and starts again in a moment.
    private var isRestarting = false
    private var accessObserver: (@Sendable (Bool) async -> Void)?
    private var isAllowed = true
    private var generation = UUID()
    private var services: [NWEndpoint: CastService] = [:]
    private var lookups: [NWEndpoint: Task<Void, Never>] = [:]
    private var records: [NWEndpoint: CastDevice] = [:]
    private var observers: [UUID: AsyncStream<[CastDevice]>.Continuation] = [:]

    /// Creates an idle browser; call start only while device discovery is requested.
    public init() {
        let timing = CastDiscoveryTiming()
        browse = Self.browseBonjour
        resolve = { await Self.address(of: $0, timeout: timing.lookupTimeout) }
        self.timing = timing
    }

    init(browse: @escaping Browse, resolve: @escaping Resolve, timing: CastDiscoveryTiming) {
        self.browse = browse
        self.resolve = resolve
        self.timing = timing
    }

    deinit {
        browsing?.cancel()
        for lookup in lookups.values { lookup.cancel() }
        for observer in observers.values { observer.finish() }
    }

    /// Each subscriber receives the current list, followed by discovery changes.
    public func devices() -> AsyncStream<[CastDevice]> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<[CastDevice]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        observers[id] = continuation
        continuation.yield(snapshot)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id) }
        }
        return stream
    }

    /// Tells of each change in whether this app may look for devices at all: iOS lets a person turn Local Network
    /// access off for one app, and browsing then finds nothing without ever failing. Says so at once if it is off.
    /// There is one observer; a new one replaces it.
    public func observeAccess(_ observer: @escaping @Sendable (Bool) async -> Void) async {
        accessObserver = observer
        if !isAllowed { await observer(false) }
    }

    /// Starts Bonjour browsing and resolves each service's actual host and port.
    public func start() {
        guard browsing == nil else { return }
        isRestarting = false
        let token = UUID()
        generation = token
        browsing = Task { [weak self, browse] in
            // Stopped before it began, it would still open a search, only to close it again.
            guard !Task.isCancelled else { return }
            for await event in browse() { await self?.received(event, generation: token) }
        }
    }

    /// Stops browsing and cancels outstanding lookups, without keeping LAN activity alive.
    public func stop() {
        isRestarting = false
        generation = UUID()
        browsing?.cancel()
        browsing = nil
        for lookup in lookups.values { lookup.cancel() }
        lookups.removeAll()
        services.removeAll()
        records.removeAll()
        publish()
    }

    /// Re-resolves current services after a failed connection instead of reusing an old group leader.
    public func refresh() {
        guard browsing != nil || isRestarting else { return }
        stop()
        start()
    }

    private var snapshot: [CastDevice] {
        var unique: [String: CastDevice] = [:]
        for device in records.values { unique[device.id] = device }
        return unique.values.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }

    private func removeObserver(_ id: UUID) { observers[id] = nil }
    private func publish() { for observer in observers.values { observer.yield(snapshot) } }

    private func received(_ event: CastBrowserEvent, generation token: UUID) async {
        switch event {
        case .results(let results): update(results, generation: token)
        case .allowed: await accessChanged(true, generation: token)
        case .denied: await accessChanged(false, generation: token)
        case .failed: failed(generation: token)
        }
    }

    private static func browseBonjour() -> AsyncStream<CastBrowserEvent> {
        AsyncStream { continuation in
            let browser = NWBrowser(
                for: .bonjourWithTXTRecord(type: "_googlecast._tcp", domain: "local."), using: .tcp
            )
            browser.browseResultsChangedHandler = { results, _ in
                continuation.yield(.results(results.compactMap(CastService.init)))
            }
            browser.stateUpdateHandler = { state in
                switch state {
                case .ready: continuation.yield(.allowed)
                case .waiting(let error) where isDenied(error): continuation.yield(.denied)
                case .failed: continuation.yield(.failed)
                default: break
                }
            }
            continuation.onTermination = { _ in browser.cancel() }
            browser.start(queue: DispatchQueue(label: "castkit.browser"))
        }
    }

    static func isDenied(_ error: NWError) -> Bool {
        guard case .dns(let code) = error else { return false }
        return code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied)
    }

    private func accessChanged(_ allowed: Bool, generation token: UUID) async {
        guard token == generation, allowed != isAllowed else { return }
        isAllowed = allowed
        guard let accessObserver else { return }
        // In a task of its own: an observer may stop the search, which cancels the task that this runs in.
        await Task { await accessObserver(allowed) }.value
    }

    /// iOS ends the search while the app is away. Whoever started it still waits for devices, so it starts again until
    /// `stop()` is called.
    private func failed(generation token: UUID) {
        guard token == generation else { return }
        stop()
        isRestarting = true
        let failure = generation
        Task { [weak self, timing] in
            do { try await Task.sleep(for: timing.restartPause) } catch { return }
            await self?.startAgain(after: failure)
        }
    }

    private func startAgain(after failure: UUID) {
        if failure == generation, isRestarting { start() }
    }

    private func update(_ found: [CastService], generation token: UUID) {
        guard token == generation else { return }
        let found = Dictionary(found.map { ($0.endpoint, $0) }, uniquingKeysWith: { $1 })
        for endpoint in services.keys where found[endpoint] == nil {
            lookups.removeValue(forKey: endpoint)?.cancel()
            records[endpoint] = nil
        }
        let changed = found.values.filter { services[$0.endpoint] != $0 }
        services = found
        for service in changed { lookUp(service) }
        publish()
    }

    /// What is known about a device stays in the list until this lookup answers. Devices change their details whenever
    /// an app starts or stops on them, and would otherwise be gone for a moment each time.
    private func lookUp(_ service: CastService) {
        lookups.removeValue(forKey: service.endpoint)?.cancel()
        lookups[service.endpoint] = Task { [weak self, resolve, timing] in
            for pause in [.zero] + timing.lookupPauses {
                do { try await Task.sleep(for: pause) } catch { return }
                guard let address = await resolve(service.endpoint) else { continue }
                await self?.resolved(service, address: address)
                return
            }
        }
    }

    private func resolved(_ service: CastService, address: CastAddress) {
        // The lookup's own task calls this. It is cancelled once the service has changed or gone, or browsing stopped.
        guard !Task.isCancelled else { return }
        lookups[service.endpoint] = nil
        guard let device = CastDevice(txt: service.txt, host: address.host, port: address.port) else { return }
        records[service.endpoint] = device
        publish()
    }

    /// Finds a service's address. A short TCP connection exposes the selected SRV endpoint, including group ports.
    static func address(of endpoint: NWEndpoint, timeout: Duration) async -> CastAddress? {
        let connection = NWConnection(to: endpoint, using: .tcp)
        let (states, continuation) = AsyncStream<NWConnection.State>.makeStream()
        connection.stateUpdateHandler = { continuation.yield($0) }
        let expiry = Task {
            try await Task.sleep(for: timeout)
            continuation.finish()
        }
        defer {
            expiry.cancel()
            connection.cancel()
        }
        connection.start(queue: DispatchQueue(label: "castkit.lookup"))
        for await state in states {
            switch state {
            case .ready:
                guard case .hostPort(let host, let port)? = connection.currentPath?.remoteEndpoint else { return nil }
                return CastAddress(host: "\(host)", port: port.rawValue)
            case .failed, .cancelled: return nil
            default: break
            }
        }
        return nil
    }
}
