import Foundation
import Network
import Synchronization
import Testing
@testable import CastKit

struct CastKitDiscoveryTests {
    @Test func parsesUsefulTXTAndPreservesGroupPort() throws {
        let device = try #require(CastDevice(txt: [
            "id": "97F763F8-24B6-4865-AFA1-F6D29237F1B2", "fn": "Whole Home",
            "md": "Google Cast Group", "ca": "199204", "ve": "05", "st": "1",
            "rs": "Music", "ic": "/setup/icon.png", "cd": "unknown", "bs": "unknown"
        ], host: "192.168.1.20", port: 32041))
        #expect(device.id == "97F763F8-24B6-4865-AFA1-F6D29237F1B2")
        #expect(device.name == "Whole Home")
        #expect(device.model == "Google Cast Group")
        #expect(device.host == "192.168.1.20")
        #expect(device.port == 32041)
        #expect(device.isGroup)
        #expect(!device.advertisesVideoOutput)
        #expect(device.capabilities == 199204)
        #expect(device.protocolVersion == 5)
        #expect(device.status == 1)
        #expect(device.runningAppStatus == "Music")
        #expect(device.iconPath == "/setup/icon.png")
    }

    @Test func videoCapabilityIgnoresUnknownHighBits() throws {
        let device = try #require(CastDevice(
            txt: ["id": "tv", "fn": "Living Room", "ca": "268805"], host: "tv.local", port: 8009
        ))
        #expect(device.advertisesVideoOutput)
        #expect(!device.isGroup)
        #expect(device.capabilities == 268805)
        let group = try #require(CastDevice(
            txt: ["id": "group", "fn": "Rooms", "ca": "32"], host: "leader.local", port: 8009
        ))
        #expect(group.isGroup)
    }

    @Test func rejectsMissingIdentityOrFriendlyName() {
        for txt in [["fn": "Room"], ["id": "id"], ["id": "", "fn": "Room"], ["id": "id", "fn": ""]] {
            #expect(CastDevice(txt: txt, host: "host.local", port: 8009) == nil)
        }
        #expect(CastDevice(txt: ["id": "id", "fn": "Room"], host: "host.local", port: 0) == nil)
    }

    @Test func absentOptionalTXTDoesNotRejectDevice() throws {
        let device = try #require(CastDevice(txt: ["id": "id", "fn": "Room"], host: "host.local", port: 8009))
        #expect(device.model.isEmpty)
        #expect(device.capabilities == 0)
        #expect(device.runningAppStatus == nil)
        #expect(device.protocolVersion == nil)
        #expect(device.status == nil)
        #expect(device.iconPath == nil)
    }

    /// iOS ends a search while the app is in the background.
    @Test func aFailedSearchStartsAgainUntilItIsStopped() async throws {
        let browser = ScriptedBrowser()
        let discovery = CastDiscovery(browse: browser.browse, resolve: { _ in nil }, timing: quickTiming)
        await discovery.start()
        for searches in 1...3 {
            try await waitUntil { browser.running == 1 && browser.started == searches }
            browser.send(.failed)
        }
        try await waitUntil { browser.running == 1 && browser.started == 4 }
        await discovery.stop()
        try await waitUntil { browser.running == 0 }

        await discovery.start()
        try await waitUntil { browser.running == 1 }
        browser.send(.failed)
        try await waitUntil { browser.ended == 5 }
        await discovery.stop()
        // On a slow machine the pause may be over before the stop, and a search that began meanwhile shows up late.
        try await Task.sleep(for: quickTiming.restartPause * 4)
        try await waitUntil { browser.running == 0 }
        let started = browser.started
        try await Task.sleep(for: quickTiming.restartPause * 4)
        #expect(browser.started == started)
        #expect(browser.running == 0)
    }

    @Test func refreshStartsASearchThatWaitsToStartAgain() async throws {
        let browser = ScriptedBrowser()
        let discovery = CastDiscovery(browse: browser.browse, resolve: { _ in nil }, timing: CastDiscoveryTiming(restartPause: .seconds(60)))
        await discovery.refresh()
        #expect(browser.started == 0)
        await discovery.start()
        try await waitUntil { browser.running == 1 }
        browser.send(.failed)
        try await waitUntil { browser.running == 0 }
        await discovery.refresh()
        try await waitUntil { browser.running == 1 }
        #expect(browser.started == 2)
        await discovery.stop()
    }

    @Test func tellsWhenLocalNetworkAccessIsTurnedOffAndOnAgain() async throws {
        let browser = ScriptedBrowser()
        let discovery = CastDiscovery(browse: browser.browse, resolve: { _ in nil }, timing: quickTiming)
        let changes = AccessChanges()
        await discovery.observeAccess { await changes.append($0) }
        await discovery.start()
        try await waitUntil { browser.running == 1 }
        browser.send(.allowed)
        browser.send(.denied)
        browser.send(.denied)
        try await waitUntil { await changes.values == [false] }

        // Whoever asks later hears at once that access is off, also after a new search.
        await discovery.refresh()
        let laterChanges = AccessChanges()
        await discovery.observeAccess { await laterChanges.append($0) }
        #expect(await laterChanges.values == [false])
        try await waitUntil { browser.running == 1 && browser.started == 2 }
        browser.send(.allowed)
        try await waitUntil { await laterChanges.values == [false, true] }
        #expect(await changes.values == [false])
        await discovery.stop()
    }

    @Test func anObserverThatStopsTheSearchIsNotCancelledWithIt() async throws {
        let browser = ScriptedBrowser()
        let discovery = CastDiscovery(browse: browser.browse, resolve: { _ in nil }, timing: quickTiming)
        let wasCancelled = AccessChanges()
        await discovery.observeAccess { _ in
            await discovery.stop()
            await wasCancelled.append(Task.isCancelled)
        }
        await discovery.start()
        try await waitUntil { browser.running == 1 }
        browser.send(.denied)
        try await waitUntil { await wasCancelled.values == [false] }
    }

    @Test func onlyAPolicyErrorMeansThatAccessIsOff() {
        #expect(CastDiscovery.isDenied(.dns(-65_570)))
        #expect(!CastDiscovery.isDenied(.dns(-65_563)))
        #expect(!CastDiscovery.isDenied(.posix(.EPERM)))
    }

    @Test func aDeviceStaysListedWhileItsDetailsChange() async throws {
        let browser = ScriptedBrowser()
        let resolver = ScriptedResolver([
            CastAddress(host: "192.0.2.1", port: 8009), CastAddress(host: "192.0.2.2", port: 32_041),
            CastAddress(host: "192.0.2.3", port: 8009),
        ])
        let discovery = CastDiscovery(browse: browser.browse, resolve: resolver.resolve, timing: quickTiming)
        await discovery.start()
        try await waitUntil { browser.running == 1 }
        browser.send(.results([service(name: "Kitchen")]))
        try await waitUntil { await list(discovery).map(\.host) == ["192.0.2.1"] }

        await resolver.hold()
        browser.send(.results([service(name: "Kitchen speaker")]))
        try await waitUntil { await resolver.calls == 2 }
        #expect(await list(discovery).map(\.name) == ["Kitchen"])
        await resolver.release()
        try await waitUntil { await list(discovery).map(\.name) == ["Kitchen speaker"] }
        #expect(await list(discovery).map(\.port) == [32_041])

        // The same details again are no reason to ask again.
        browser.send(.results([service(name: "Kitchen speaker")]))
        browser.send(.results([service(name: "Kitchen speaker"), service("other", name: "Attic")]))
        try await waitUntil { await list(discovery).count == 2 }
        #expect(await resolver.calls == 3)
        await discovery.stop()
        #expect(await list(discovery).isEmpty)
    }

    @Test func aServiceThatGoesLeavesTheListAndItsLookupBehind() async throws {
        let browser = ScriptedBrowser()
        let resolver = ScriptedResolver([
            CastAddress(host: "192.0.2.1", port: 8009), CastAddress(host: "192.0.2.2", port: 8009),
        ])
        let discovery = CastDiscovery(browse: browser.browse, resolve: resolver.resolve, timing: quickTiming)
        await discovery.start()
        try await waitUntil { browser.running == 1 }
        browser.send(.results([service(name: "Kitchen")]))
        try await waitUntil { await list(discovery).count == 1 }
        await resolver.hold()
        browser.send(.results([service(name: "Kitchen speaker")]))
        try await waitUntil { await resolver.calls == 2 }
        browser.send(.results([]))
        try await waitUntil { await list(discovery).isEmpty }
        await resolver.release()
        try await Task.sleep(for: .milliseconds(50))
        #expect(await list(discovery).isEmpty)
        await discovery.stop()
    }

    @Test func aFailedLookupIsTriedAgain() async throws {
        let browser = ScriptedBrowser()
        let resolver = ScriptedResolver([nil, nil, CastAddress(host: "192.0.2.1", port: 8009)])
        let discovery = CastDiscovery(browse: browser.browse, resolve: resolver.resolve, timing: quickTiming)
        await discovery.start()
        try await waitUntil { browser.running == 1 }
        browser.send(.results([service(name: "Kitchen")]))
        try await waitUntil { await list(discovery).map(\.host) == ["192.0.2.1"] }
        #expect(await resolver.calls == 3)
        await discovery.stop()
    }

    @Test func aLookupGivesUpInTheEndAndWhenBrowsingStops() async throws {
        let browser = ScriptedBrowser()
        let resolver = ScriptedResolver([])
        let discovery = CastDiscovery(browse: browser.browse, resolve: resolver.resolve, timing: quickTiming)
        await discovery.start()
        try await waitUntil { browser.running == 1 }
        browser.send(.results([service(name: "Kitchen")]))
        try await waitUntil { await resolver.calls == quickTiming.lookupPauses.count + 1 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await resolver.calls == quickTiming.lookupPauses.count + 1)
        await discovery.stop()

        let slow = CastDiscoveryTiming(lookupPauses: [.milliseconds(100)])
        let stoppedResolver = ScriptedResolver([])
        let stopped = CastDiscovery(browse: browser.browse, resolve: stoppedResolver.resolve, timing: slow)
        await stopped.start()
        try await waitUntil { browser.running == 1 }
        browser.send(.results([service(name: "Kitchen")]))
        try await waitUntil { await stoppedResolver.calls == 1 }
        await stopped.stop()
        try await Task.sleep(for: .milliseconds(200))
        #expect(await stoppedResolver.calls == 1)
    }

    @Test func theLookupPausesGrow() {
        let pauses = CastDiscoveryTiming().lookupPauses
        #expect(!pauses.isEmpty)
        #expect(zip(pauses, pauses.dropFirst()).allSatisfy { $0 < $1 })
    }

    /// Runs against this computer's loopback interface.
    @Test func theAddressComesFromAnOpenConnection() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        defer { listener.cancel() }
        listener.newConnectionHandler = { $0.cancel() }
        listener.start(queue: DispatchQueue(label: "castkit.tests.lookup"))
        try await waitUntil { listener.state == .ready }
        let port = try #require(listener.port)
        let address = await CastDiscovery.address(of: .hostPort(host: "127.0.0.1", port: port), timeout: .seconds(5))
        #expect(address == CastAddress(host: "127.0.0.1", port: port.rawValue))

        // Port 1 on the loopback interface refuses the connection, which is then left waiting.
        let began = ContinuousClock.now
        #expect(await CastDiscovery.address(of: .hostPort(host: "127.0.0.1", port: 1), timeout: .milliseconds(100)) == nil)
        #expect(began.duration(to: .now) < .seconds(5))
    }

    private let quickTiming = CastDiscoveryTiming(
        restartPause: .milliseconds(20), lookupPauses: [.milliseconds(5), .milliseconds(10), .milliseconds(20)]
    )

    private func service(_ id: String = "speaker", name: String) -> CastService {
        CastService(
            endpoint: .service(name: id, type: "_googlecast._tcp", domain: "local.", interface: nil),
            txt: ["id": id, "fn": name]
        )
    }

    private func list(_ discovery: CastDiscovery) async -> [CastDevice] {
        for await devices in await discovery.devices() { return devices }
        return []
    }

    private func waitUntil(_ predicate: @Sendable () async -> Bool) async throws {
        // Counts its looks instead of the time, which passes without any of them on a busy machine.
        for _ in 0..<1000 {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw DiscoveryTestError.neverHappened
    }
}

private enum DiscoveryTestError: Error { case neverHappened }

private actor AccessChanges {
    private(set) var values: [Bool] = []
    func append(_ value: Bool) { values.append(value) }
}

/// Answers lookups in turn, and with nothing once its answers are used up.
private actor ScriptedResolver {
    private(set) var calls = 0
    private var answers: [CastAddress?]
    private var isHeld = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(_ answers: [CastAddress?]) { self.answers = answers }

    @Sendable func resolve(_ endpoint: NWEndpoint) async -> CastAddress? {
        calls += 1
        let answer = answers.isEmpty ? nil : answers.removeFirst()
        if isHeld { await withCheckedContinuation { waiting.append($0) } }
        return answer
    }

    func hold() { isHeld = true }

    func release() {
        isHeld = false
        for lookup in waiting { lookup.resume() }
        waiting.removeAll()
    }
}

/// Stands in for Bonjour, so that no test browses the network.
private final class ScriptedBrowser: Sendable {
    private struct State {
        var started = 0
        var searches: [Int: AsyncStream<CastBrowserEvent>.Continuation] = [:]
    }

    private let state = Mutex(State())
    var started: Int { state.withLock { $0.started } }
    var running: Int { state.withLock { $0.searches.count } }
    /// Only grows, where `running` may be back at one before a test looks.
    var ended: Int { state.withLock { $0.started - $0.searches.count } }

    @Sendable func browse() -> AsyncStream<CastBrowserEvent> {
        let (stream, continuation) = AsyncStream<CastBrowserEvent>.makeStream()
        let search = state.withLock { state in
            state.started += 1
            state.searches[state.started] = continuation
            return state.started
        }
        continuation.onTermination = { [weak self] _ in self?.end(search) }
        return stream
    }

    func send(_ event: CastBrowserEvent) {
        let searches = state.withLock { $0.searches.values.map { $0 } }
        for search in searches { search.yield(event) }
    }

    private func end(_ search: Int) { state.withLock { $0.searches[search] = nil } }
}
