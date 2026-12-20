"""Run the app's startup deduplication logic with offline Swift fixtures."""
from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory

root = Path(__file__).resolve().parents[1] / "SparkClient/Projects"
ai = (root / "Core/AI/AIRuntimeConfigStore.swift").read_text()
home = (root / "Features/Home/Presentation/HomeViewModel.swift").read_text()
guide = (root / "Features/Chat/Application/ChatGuideCardPayloadBuilder.swift").read_text()
bootstrap = (root / "App/Sources/App/AppBootstrapper.swift").read_text()
sync = (root / "Core/Sync/MedicalSyncService.swift").read_text()
subscription = (root / "Core/Subscriptions/Application/SubscriptionSyncCoordinator.swift").read_text()

assert "startupProAccountID: session.accountID" in bootstrap
assert "automatic && unchangedPro" in subscription
assert "medicalSyncService.bootstrapIfNeeded()" not in bootstrap
assert "listMembers(" not in sync.split("func recordInitialMemberSync()")[1].split("\n    }")[0]
initial = home.split("func loadInitialIfNeeded(", 1)[1].split("\n    }", 1)[0]
assert initial.index("await load(") < initial.index("if dashboard == nil") < initial.index("await fetchPendingInvitesIfNeeded()")
assert initial.count("fetchPendingInvitesIfNeeded()") == 1
assert home.split("func load(syncRemote:")[1].split("\n    }")[0].count("fetchPendingInvitesIfNeeded()") == 1

# Compile actual decision methods with a counter in place of the HTTP transport.
source = """
import Foundation
struct AIRemoteSettingsPatch: Sendable {
    var revision: String? = nil
    var scenarioRemoteBundles: Int? = nil
    var smallTasks: [Int] = []
}
protocol AIRemoteConfigProvider: Sendable {
    func fetchRemotePatch() async throws -> AIRemoteSettingsPatch
}
actor Provider: AIRemoteConfigProvider {
    var calls = 0
    var fail = false
    func failNext() { fail = true }
    func fetchRemotePatch() async throws -> AIRemoteSettingsPatch {
        calls += 1
        if fail { fail = false; throw URLError(.timedOut) }
        try await Task.sleep(for: .milliseconds(20))
        return AIRemoteSettingsPatch()
    }
}
actor Store {
    var writes = 0
    func setProOverlay(_ value: Int?, revision: String?, smallTasks: [Int]) { writes += 1 }
    func expire() { lastStartupLoad?.time = .now - .seconds(11) }
    func reset() { invalidateOverlayRequest() }
""" + ai[ai.index("    private var lastStartupLoad:"):ai.index("    func setProOverlay(")] + """
}
enum SparkMedicalSyncAPI { struct RemoteMemberCompleteData { let memberId: Int } }
struct Session { let accountID: Int }
enum State { case signedIn(Session), signedOut }
struct SessionStore { var state = State.signedIn(Session(accountID: 1)) }
struct Medical { var completeData: SparkMedicalSyncAPI.RemoteMemberCompleteData? = .init(memberId: 2) }
struct Dashboard {
    let session = Session(accountID: 1)
    let selectedMemberID = 2
    var medical = Medical()
}
class Home {
    var sessionStore = SessionStore()
    var dashboard: Dashboard? = Dashboard()
    var selectedMemberID = 2
    var isLoadingMedical = false
    var medicalLoadedAt: ContinuousClock.Instant? = .now
    var reads = 0
    func fetchCompleteData(memberID: Int?) async -> SparkMedicalSyncAPI.RemoteMemberCompleteData? {
        reads += 1
        return nil
    }

    func recentMedicalData(""" + home.split("    func recentMedicalData(", 1)[1].split("\n    }", 1)[0] + """
    }
    func render(_ memberID: Int) async {
        let recentMedicalData = recentMedicalData(memberID: memberID)
""" + guide[guide.index("        let completeData: SparkMedicalSyncAPI"):guide.index("        async let nutrition")] + """
        _ = completeData
    }
}
@main struct Checks {
    static func main() async throws {
        let store = Store()
        let provider = Provider()
        @Sendable func load(_ id: Int64?) async throws {
            _ = try await store.refreshOverlay(provider: provider, startupProAccountID: id)
        }
        async let first: Void = load(1)
        async let second: Void = load(1)
        _ = try await (first, second)
        try await load(1)
        let calls = await provider.calls
        let writes = await store.writes
        precondition(calls == 1 && writes == 1)
        await store.expire()
        try await load(1)
        try await load(2)
        try await load(nil)
        await store.reset()
        await provider.failNext()
        do { try await load(2); fatalError("Expected error") } catch is URLError {}
        try await load(2)
        let finalCalls = await provider.calls
        precondition(finalCalls == 6)
        let home = Home()
        await home.render(2)
        precondition(home.reads == 0)
        await home.render(3)
        home.sessionStore.state = .signedIn(Session(accountID: 3))
        await home.render(2)
        home.sessionStore.state = .signedIn(Session(accountID: 1))
        home.isLoadingMedical = true
        await home.render(2)
        home.isLoadingMedical = false
        home.medicalLoadedAt = .now - .seconds(11)
        await home.render(2)
        precondition(home.reads == 4)
        print("PASS: AI concurrency, retry, expiry, account switch, forced refresh and medical reuse")
    }
}
"""
with TemporaryDirectory() as directory:
    script = Path(directory) / "checks.swift"
    script.write_text(source)
    binary = script.with_suffix("")
    run(["swiftc", "-parse-as-library", str(script), "-o", str(binary)], check=True)
    run([str(binary)], check=True)

# Exercise the real pull/push scheduling with and without a local mutation.
memory = (root / "Features/Memory/Infrastructure/MemorySyncEngine.swift").read_text()
pipeline = (root / "Features/Memory/Infrastructure/MemoryOutboxPipeline.swift").read_text()
assert "MemoryOutboxPushSummary(didAttemptPush: true)" in pipeline
source = """import Foundation
struct MemoryOutboxPushSummary: Sendable { var didAttemptPush = false }
struct Outbox {
    func recoverSendingToPending() async {}
    func discardCovered() async {}
    var pending = false
    func pushPendingBatch() async -> MemoryOutboxPushSummary { .init(didAttemptPush: pending) }
}
actor MemorySyncEngine {
    let outboxStore = Outbox()
    var outboxPipeline: Outbox
    var pulls = 0
    let complete: Bool
    init(pending: Bool, complete: Bool) {
        outboxPipeline = Outbox(pending: pending)
        self.complete = complete
    }
    func pullAllPages() async -> MemorySyncPullSummary {
        pulls += 1
        return .init(reachedEnd: complete)
    }
    private var inflightTask: Task<MemorySyncRunResult, Never>?
""" + memory[memory.index("    @discardableResult"):memory.index("    private func pullAllPages")] + memory[memory.index("    private func runSingleFlight"):] + """
@main struct MemoryTests {
    static func main() async {
        for (pending, complete, expected) in [(false,true,1), (true,true,2), (false,false,2), (true,false,2)] {
            let engine = MemorySyncEngine(pending: pending, complete: complete)
            await engine.syncNowWithPull()
            let count = await engine.pulls
            precondition(count == expected)
        }
        print("PASS: memory pull count after empty outbox, pending writes and incomplete pulls")
    }
}
"""
with TemporaryDirectory() as directory:
    script = Path(directory) / "memory.swift"
    script.write_text(source)
    binary = script.with_suffix("")
    run(["swiftc", "-parse-as-library", str(script), "-o", str(binary)], check=True)
    run([str(binary)], check=True)
