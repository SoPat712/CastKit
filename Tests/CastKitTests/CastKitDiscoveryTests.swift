import Foundation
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
        let discovery = CastDiscovery(browse: browser.browse, timing: quickTiming)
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
        try await waitUntil { browser.running == 0 }
        await discovery.stop()
        try await Task.sleep(for: quickTiming.restartPause * 4)
        #expect(browser.started == 5)
    }

    @Test func refreshStartsASearchThatWaitsToStartAgain() async throws {
        let browser = ScriptedBrowser()
        let discovery = CastDiscovery(browse: browser.browse, timing: CastDiscoveryTiming(restartPause: .seconds(60)))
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
        let discovery = CastDiscovery(browse: browser.browse, timing: quickTiming)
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
        let discovery = CastDiscovery(browse: browser.browse, timing: quickTiming)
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

    private let quickTiming = CastDiscoveryTiming(restartPause: .milliseconds(20))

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

/// Stands in for Bonjour, so that no test browses the network.
private final class ScriptedBrowser: Sendable {
    private struct State {
        var started = 0
        var searches: [Int: AsyncStream<CastBrowserEvent>.Continuation] = [:]
    }

    private let state = Mutex(State())
    var started: Int { state.withLock { $0.started } }
    var running: Int { state.withLock { $0.searches.count } }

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
