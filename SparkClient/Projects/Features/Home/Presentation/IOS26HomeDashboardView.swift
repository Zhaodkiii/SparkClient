import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

enum IOS26HomeActionItem {
    enum Kind: Equatable {
        case checkupPlan
        case reportInterpretation
        case reportUpload
        case medication
        case familyMedicineCabinet
        case familyArchive
    }
}

struct IOS26HomeDashboardView: View {
    @ObservedObject var viewModel: HomeViewModel
    @ObservedObject var taskManager: TaskManager
    let session: UserSession
    let homeDependencies: HomeFeatureDependencies
    let actionHandler: IOS26HomeDashboardActionHandler
    @ObservedObject var chatListViewModel: ChatListViewModel

    var body: some View {
        MemberArchiveDashboard(
            model: viewModel,
            accountID: session.accountID,
            handler: actionHandler,
            creatingThread: chatListViewModel.isCreatingQuickStartThread,
            taskManager: taskManager,
            fitnessDependencies: homeDependencies.fitnessDependencies
        )
        .task(id: viewModel.selectedMemberID) {
            guard let id = viewModel.selectedMemberID else { return }
            await taskManager.loadInitial(memberID: id)
            guard !Task.isCancelled, id == viewModel.selectedMemberID else { return }
            await taskManager.syncIncremental(memberID: id)
        }
    }
}
