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
}

/// What a search for devices reports while it runs.
enum CastBrowserEvent: Sendable {
    case results(Set<NWBrowser.Result>)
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

    private let queue = DispatchQueue(label: "castkit.discovery")
    private let browse: Browse
    private let timing: CastDiscoveryTiming
    private var browsing: Task<Void, Never>?
    /// Whether browsing failed and starts again in a moment.
    private var isRestarting = false
    private var accessObserver: (@Sendable (Bool) async -> Void)?
    private var isAllowed = true
    private var generation = UUID()
    private var resolutions: [NWEndpoint: NWConnection] = [:]
    private var expiryTasks: [NWEndpoint: Task<Void, Never>] = [:]
    private var records: [NWEndpoint: CastDevice] = [:]
    private var results: [NWEndpoint: NWBrowser.Result] = [:]
    private var observers: [UUID: AsyncStream<[CastDevice]>.Continuation] = [:]

    /// Creates an idle browser; call start only while device discovery is requested.
    public init() {
        browse = Self.browseBonjour
        timing = CastDiscoveryTiming()
    }

    init(browse: @escaping Browse, timing: CastDiscoveryTiming) {
        self.browse = browse
        self.timing = timing
    }

    deinit {
        browsing?.cancel()
        for connection in resolutions.values { connection.cancel() }
        for task in expiryTasks.values { task.cancel() }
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
            for await event in browse() { await self?.received(event, generation: token) }
        }
    }

    /// Stops browsing and cancels outstanding resolutions, without keeping LAN activity alive.
    public func stop() {
        isRestarting = false
        generation = UUID()
        browsing?.cancel()
        browsing = nil
        for connection in resolutions.values { connection.cancel() }
        for task in expiryTasks.values { task.cancel() }
        resolutions.removeAll()
        expiryTasks.removeAll()
        results.removeAll()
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
            browser.browseResultsChangedHandler = { results, _ in continuation.yield(.results(results)) }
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

    private func update(_ updated: Set<NWBrowser.Result>, generation token: UUID) {
        guard token == generation else { return }
        let endpoints = Set(updated.map(\.endpoint))
        for endpoint in Set(results.keys).subtracting(endpoints) {
            resolutions.removeValue(forKey: endpoint)?.cancel()
            expiryTasks.removeValue(forKey: endpoint)?.cancel()
            records[endpoint] = nil
            results[endpoint] = nil
        }
        for result in updated {
            guard case .service(_, let type, _, _) = result.endpoint,
                  type == "_googlecast._tcp" || type == "_googlecast._tcp." else { continue }
            guard results[result.endpoint] != result else { continue }
            results[result.endpoint] = result
            resolutions.removeValue(forKey: result.endpoint)?.cancel()
            expiryTasks.removeValue(forKey: result.endpoint)?.cancel()
            records[result.endpoint] = nil
            // A short TCP resolution exposes the selected SRV endpoint, including group ports.
            let connection = NWConnection(to: result.endpoint, using: .tcp)
            resolutions[result.endpoint] = connection
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready, .failed, .cancelled:
                    Task { await self?.resolved(result, state: state, generation: token) }
                default: break
                }
            }
            connection.start(queue: queue)
            expiryTasks[result.endpoint] = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                await self?.expire(result.endpoint, generation: token)
            }
        }
        publish()
    }

    private func expire(_ endpoint: NWEndpoint, generation token: UUID) {
        guard token == generation else { return }
        resolutions.removeValue(forKey: endpoint)?.cancel()
        expiryTasks[endpoint] = nil
    }

    private func resolved(_ result: NWBrowser.Result, state: NWConnection.State, generation token: UUID) {
        guard token == generation, results[result.endpoint] == result,
              let connection = resolutions[result.endpoint] else { return }
        if case .ready = state,
           case .hostPort(let host, let port)? = connection.currentPath?.remoteEndpoint,
           case .bonjour(let txt) = result.metadata {
            records[result.endpoint] = CastDevice(txt: txt.dictionary, host: "\(host)", port: port.rawValue)
            publish()
        }
        resolutions[result.endpoint] = nil
        expiryTasks.removeValue(forKey: result.endpoint)?.cancel()
        connection.cancel()
    }
}
