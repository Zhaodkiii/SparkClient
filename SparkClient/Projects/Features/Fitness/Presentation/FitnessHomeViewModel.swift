import Combine
import Foundation

/// 运动健康模块依赖包（四层装配入口）。
struct FitnessFeatureDependencies {
    let dashboardUseCase: FitnessDashboardUseCase
    let memberContextStore: MemberContextStore
    let logger: Logger
}

/// 运动健康看板加载状态。
enum FitnessHomeLoadState {
    case idle
    case loading
    case content(FitnessDashboard)
    case error(String)
}

@MainActor
final class FitnessHomeViewModel: ObservableObject {
    @Published private(set) var loadState: FitnessHomeLoadState = .idle
    @Published private(set) var authorizationPromptDismissed = false

    private let dashboardUseCase: FitnessDashboardUseCase
    private var displayedMemberID: Int?
    private var requestID = UUID()

    init(dashboardUseCase: FitnessDashboardUseCase) {
        self.dashboardUseCase = dashboardUseCase
    }

    func hideAuthorizationPrompt() {
        authorizationPromptDismissed = true
    }

    func state(for memberID: Int?) -> FitnessHomeLoadState {
        displayedMemberID == memberID ? loadState : .loading
    }

    func loadIfNeeded(memberID: Int?) async {
        if case .content = state(for: memberID) { return }
        await reload(memberID: memberID)
    }

    func reload(memberID: Int?) async {
        guard !Task.isCancelled else { return }
        let current = UUID()
        requestID = current
        // 同一成员刷新期间保留已展示的数据。
        if displayedMemberID != memberID { loadState = .loading }
        displayedMemberID = memberID
        let dashboard = await dashboardUseCase.loadDashboard(memberID: memberID, date: .now)
        guard !Task.isCancelled, requestID == current else { return }
        loadState = .content(dashboard)
    }
}