import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// 传统健康首页。
struct HealthHomeView: View {
    let dependencies: HomeFeatureDependencies
    @ObservedObject var viewModel: HomeViewModel
    @ObservedObject var medicalDocumentUploadViewModel: MedicalDocumentUploadViewModel
    @ObservedObject var externalMedicalDocumentImportCoordinator: ExternalMedicalDocumentImportCoordinator
    @ObservedObject var launchIntentCoordinator: LaunchIntentCoordinator
    let session: UserSession
    @ObservedObject var taskManager: TaskManager
    @ObservedObject var chatListViewModel: ChatListViewModel
    let autoSmallTaskRegistry: AutoSmallTaskRegistry
    let autoSmallTaskIntentStore: ChatAutoSmallTaskIntentStore

    init(
        dependencies: HomeFeatureDependencies,
        viewModel: HomeViewModel,
        medicalDocumentUploadViewModel: MedicalDocumentUploadViewModel,
        externalMedicalDocumentImportCoordinator: ExternalMedicalDocumentImportCoordinator,
        launchIntentCoordinator: LaunchIntentCoordinator,
        session: UserSession,
        taskManager: TaskManager,
        chatListViewModel: ChatListViewModel,
        autoSmallTaskRegistry: AutoSmallTaskRegistry,
        autoSmallTaskIntentStore: ChatAutoSmallTaskIntentStore,
        activeFullScreenCover: Binding<HomeFullScreenCover?> = .constant(nil)
    ) {
        self.dependencies = dependencies
        self.viewModel = viewModel
        self.medicalDocumentUploadViewModel = medicalDocumentUploadViewModel
        self.externalMedicalDocumentImportCoordinator = externalMedicalDocumentImportCoordinator
        self.launchIntentCoordinator = launchIntentCoordinator
        self.session = session
        self.taskManager = taskManager
        self.chatListViewModel = chatListViewModel
        self.autoSmallTaskRegistry = autoSmallTaskRegistry
        self.autoSmallTaskIntentStore = autoSmallTaskIntentStore
        self._activeFullScreenCover = activeFullScreenCover
    }

    private var launchIntentConsumer: HomeLaunchIntentConsumer {
        dependencies.homeLaunchIntentConsumer
    }

    private var actionHandler: IOS26HomeDashboardActionHandler {
        IOS26HomeDashboardActionHandler(
            routeStore: dependencies.routeStore,
            homeViewModel: viewModel,
            medicalDocumentUploadViewModel: medicalDocumentUploadViewModel,
            chatListViewModel: chatListViewModel,
            notificationClient: dependencies.notificationClient,
            autoSmallTaskRegistry: autoSmallTaskRegistry,
            autoSmallTaskIntentStore: autoSmallTaskIntentStore,
            ownerAccountID: session.accountID
        )
    }

    @State private var hasLoaded = false
    @Binding private var activeFullScreenCover: HomeFullScreenCover?
    @State private var showExternalImportErrorAlert = false

    var body: some View {
        homeContent
    }

    private var homeContentWithPresentation: some View {
        IOS26HomeDashboardView(
            viewModel: viewModel,
            taskManager: taskManager,
            session: session,
            homeDependencies: dependencies,
            actionHandler: actionHandler,
            chatListViewModel: chatListViewModel
        )
        .refreshable {
            await viewModel.refresh()
            await taskManager.syncIncremental(memberID: viewModel.selectedMemberID)
        }
    }

    /// 首页生命周期与启动意图（Launch Intent）消费入口。
    /// 负责：标记宿主就绪、首屏加载、队列/就绪态变化时 drain、sheet 变化同步宿主态、用药提醒偏好变更重建。
    private var homeContentWithLifecycle: some View {
        homeContentWithPresentation
            // 首页出现：标记宿主可消费启动意图，同步当前 sheet/cover/上传态，并尝试 drain 队列
            .onAppear {
                launchIntentConsumer.setHomeHostReady(true)
                syncLaunchIntentHostState()
                requestLaunchIntentDrain(reason: "home_appear")
            }
            // 首页消失：标记宿主不可消费，避免后台误弹启动意图
            .onDisappear {
                launchIntentConsumer.setHomeHostReady(false)
            }
            // 首屏一次性初始化：消费待处理分享票/邀请，拉取远程数据，再 drain 启动意图
            .task {
                guard !hasLoaded else { return }
                hasLoaded = true
                viewModel.consumePendingShareTicketIfNeeded()
                viewModel.consumePendingInviteIfNeeded()
                await viewModel.loadInitialIfNeeded(syncRemote: true)
                requestLaunchIntentDrain(reason: "home_initial_load")
            }
            // 启动意图队列 revision 变化（有新意图入队）时重新 drain
            .task(id: launchIntentCoordinator.queueRevision) {
                requestLaunchIntentDrain(reason: "queue_revision")
            }
            // 全局就绪态变为可消费时触发 drain（如登录完成、依赖就绪）
            .onChange(of: launchIntentCoordinator.readiness.canConsume) { canConsume in
                guard canConsume else { return }
                requestLaunchIntentDrain(reason: "readiness_ready")
            }
            // 首页 sheet 打开/关闭后同步宿主占用态，并尝试继续 drain 后续意图
            .onChange(of: viewModel.activeSheet?.id) { _ in
                syncLaunchIntentHostState()
                requestLaunchIntentDrain(reason: "home_sheet_changed")
            }
            .onChange(of: viewModel.pendingMemberDetailMemberID) { memberID in
                guard let memberID else { return }
                activeFullScreenCover = .memberDetail(memberID: memberID)
                viewModel.pendingMemberDetailMemberID = nil
            }
            // 用药提醒偏好变更通知：已登录则立即重建本地提醒
            .onReceive(NotificationCenter.default.publisher(for: .medicationReminderPreferencesChanged)) { _ in
                triggerMedicationReminderRebuildIfSignedIn(reason: "preferences_changed")
            }
    }

    /// 首页最终内容层：在生命周期之上叠加全屏 cover、外部导入错误、上传成功刷新与成员切换动画。
    private var homeContent: some View {
        homeContentWithLifecycle
            // 全屏 cover 变化：若离开上传页则关闭上传 VM；同步宿主态；cover 关闭后继续 drain
            .onChange(of: activeFullScreenCover) { cover in
                if cover != .medicalDocumentUpload, medicalDocumentUploadViewModel.isUploadPresented {
                    medicalDocumentUploadViewModel.dismissUploadPage()
                }
                syncLaunchIntentHostState()
                if cover == nil {
                    requestLaunchIntentDrain(reason: "cover_dismissed")
                }
            }
            // 上传页展示态 ↔ activeFullScreenCover 双向同步，并同步宿主态后 drain
            .onChange(of: medicalDocumentUploadViewModel.isUploadPresented) { isPresented in
                if isPresented {
                    activeFullScreenCover = .medicalDocumentUpload
                } else if activeFullScreenCover == .medicalDocumentUpload {
                    activeFullScreenCover = nil
                }
                syncLaunchIntentHostState()
                requestLaunchIntentDrain(reason: "upload_presented_changed")
            }
            // 上传流程 stage 变化（选文件/识别/保存中等）也会占用宿主，需同步后再 drain
            .onChange(of: medicalDocumentUploadViewModel.stage) { _ in
                syncLaunchIntentHostState()
                requestLaunchIntentDrain(reason: "upload_stage_changed")
            }
            // 外部医疗文档导入失败时弹出错误 alert
            .onChange(of: externalMedicalDocumentImportCoordinator.errorMessage) { message in
                showExternalImportErrorAlert = message != nil
            }
            .alert("无法导入文档", isPresented: $showExternalImportErrorAlert) {
                Button("好", role: .cancel) {
                    externalMedicalDocumentImportCoordinator.clearError()
                }
            } message: {
                Text(externalMedicalDocumentImportCoordinator.errorMessage ?? "")
            }
            // 医疗文档保存成功 revision 递增后刷新首页数据
            .onChange(of: medicalDocumentUploadViewModel.saveSucceededRevision) { _ in
                Task {
                    await viewModel.refresh()
                }
            }
    }

    private func syncLaunchIntentHostState() {
        launchIntentConsumer.syncHostState(
            activeSheet: viewModel.activeSheet,
            activeFullScreenCover: activeFullScreenCover,
            isUploadPresented: medicalDocumentUploadViewModel.isUploadPresented,
            uploadStage: medicalDocumentUploadViewModel.stage
        )
    }

    private func requestLaunchIntentDrain(reason: String) {
        launchIntentConsumer.requestDrain(reason: reason) { activeFullScreenCover = $0 }
    }

    private func triggerMedicationReminderRebuildIfSignedIn(reason: String) {
        dependencies.medicationReminderSyncCoordinator.activate(accountID: session.accountID)
        dependencies.medicationReminderSyncCoordinator.requestRebuild(
            accountID: session.accountID,
            members: viewModel.dashboard?.members ?? dependencies.memberContextStore.context.members,
            reason: reason,
            immediate: true
        )
    }

}

#if DEBUG
#Preview("Light") {
    CompatibleNavigationContainer {
        HealthHomeView(
            dependencies: .preview,
            viewModel: .preview,
            medicalDocumentUploadViewModel: .preview(),
            externalMedicalDocumentImportCoordinator: AppContainer.preview.externalMedicalDocumentImportCoordinator,
            launchIntentCoordinator: AppContainer.preview.launchIntentCoordinator,
            session: UserSession(
                accountID: 1,
                email: "preview@spark.com",
                displayName: "Spark User",
                signedInAt: .now,
                signInMethod: .apple
            ),
            taskManager: AppContainer.preview.taskManager,
            chatListViewModel: AppContainer.preview.chatListViewModel,
            autoSmallTaskRegistry: AutoSmallTaskRegistry(
                aiConfigCenter: AppContainer.preview.aiConfigCenter,
                logger: AppContainer.preview.logger
            ),
            autoSmallTaskIntentStore: ChatAutoSmallTaskIntentStore(logger: AppContainer.preview.logger)
        )
    }
    .preferredColorScheme(.light)
}

#Preview("Dark") {
    CompatibleNavigationContainer {
        HealthHomeView(
            dependencies: .preview,
            viewModel: .preview,
            medicalDocumentUploadViewModel: .preview(),
            externalMedicalDocumentImportCoordinator: AppContainer.preview.externalMedicalDocumentImportCoordinator,
            launchIntentCoordinator: AppContainer.preview.launchIntentCoordinator,
            session: UserSession(
                accountID: 1,
                email: "preview@spark.com",
                displayName: "Spark User",
                signedInAt: .now,
                signInMethod: .apple
            ),
            taskManager: AppContainer.preview.taskManager,
            chatListViewModel: AppContainer.preview.chatListViewModel,
            autoSmallTaskRegistry: AutoSmallTaskRegistry(
                aiConfigCenter: AppContainer.preview.aiConfigCenter,
                logger: AppContainer.preview.logger
            ),
            autoSmallTaskIntentStore: ChatAutoSmallTaskIntentStore(logger: AppContainer.preview.logger)
        )
    }
    .preferredColorScheme(.dark)
}
#endif

#if DEBUG
extension HomeViewModel {
    static var preview: HomeViewModel {
        let now = Date()
        let accountID: Int64 = 1
        let memberA = Member(
            id: 1,
            name: "本人",
            gender: "female",
            relationship: "self",
            birthDate: now.addingTimeInterval(-86_400 * 365 * 30),
            isPrimary: true,
            binding: .ownerLike(bindingID: 1)
        )
        let memberB = Member(
            id: 2,
            name: "妈妈",
            gender: "female",
            relationship: "mother",
            birthDate: now.addingTimeInterval(-86_400 * 365 * 56),
            isPrimary: false,
            binding: .ownerLike(bindingID: 2)
        )

        let previewSession = UserSession(
            accountID: accountID,
            email: "preview@spark.com",
            displayName: "Spark User",
            signedInAt: now,
            signInMethod: .apple
        )

        let dashboard = HomeDashboard(
            session: previewSession,
            members: [memberA, memberB],
            selectedMemberID: memberA.id,
            medical: HomeMedicalOverview(cards: [
                HomeDashboard.MedicalCard(id: .medicalCases, count: 4, latestDate: now.addingTimeInterval(-86_400), symbol: "doc.text.fill"),
                HomeDashboard.MedicalCard(id: .healthExamReports, count: 2, latestDate: now.addingTimeInterval(-172_800), symbol: "heart.text.square.fill"),
                HomeDashboard.MedicalCard(id: .medicalReports, count: 6, latestDate: now.addingTimeInterval(-259_200), symbol: "list.clipboard.fill"),
                HomeDashboard.MedicalCard(id: .medication, count: 4, latestDate: now.addingTimeInterval(-3_600), symbol: "pills.fill"),
                HomeDashboard.MedicalCard(id: .medicationPlans, count: 3, latestDate: now.addingTimeInterval(-86_400 * 2), symbol: "calendar.badge.clock"),
                HomeDashboard.MedicalCard(id: .familyMedicineCabinet, count: 9, latestDate: now.addingTimeInterval(-86_400 * 5), symbol: "cross.case.fill")
            ], completeData: nil)
        )

        let sessionStore = AppSessionStore(
            restoreSessionUseCase: RestoreSessionUseCase(authRepository: PreviewAuthRepository())
        )
        sessionStore.setAuthenticated(previewSession)

        let previewPersistence = UserDefaultsSelectedMemberIDStore(
            defaults: UserDefaults(suiteName: "SparkClient.Preview.MemberContext") ?? .standard
        )

        let previewLogger = ConsoleLogger()
        let previewBackend = Backend(baseURL: URL(string: "。.local")!, logger: previewLogger)
        let memberContextStore = MemberContextStore(persistence: previewPersistence)
        memberContextStore.configure(manage: ManageHomeMemberUseCase(memberAPI: previewBackend.medicalMembers))

        let viewModel = HomeViewModel(
            sessionStore: sessionStore,
            loadHomeMedicalOverviewUseCase: LoadHomeMedicalOverviewUseCase(
                medicalQueryAPI: SparkMedicalQueryAPI(configuration: previewBackend.configuration),
                selectedMemberIDPersistence: previewPersistence,
                logger: previewLogger
            ),
            loadMembersUseCase: LoadMembersUseCase(
                repository: DefaultMembersRepository(medicalQueryAPI: previewBackend.medicalQuery)
            ),
            memberContextStore: memberContextStore,
            memberModuleSetupUseCase: MemberModuleSetupUseCase(
                medicalQueryAPI: previewBackend.medicalQuery,
                logger: previewLogger
            ),
            shareMemberUseCase: ShareMemberUseCase(memberAPI: previewBackend.medicalMembers),
            memberInviteUseCase: MemberInviteUseCase(memberAPI: previewBackend.medicalMembers),
            manageMemberBindingUseCase: ManageMemberBindingUseCase(memberAPI: previewBackend.medicalMembers),
            notificationClient: PreviewNotificationClient(),
            logger: previewLogger
        )

        viewModel.injectPreviewDashboard(dashboard)
        return viewModel
    }
}

@MainActor
private final class PreviewNotificationClient: NotificationClient {
    func publish(_ intent: NotificationIntent) {}
    func success(_ message: String, title: String?, source: String) {}
    func error(_ message: String, title: String?, source: String) {}
    func warning(_ message: String, title: String?, source: String) {}
    func info(_ message: String, title: String?, source: String) {}
}

private struct PreviewAuthRepository: AuthRepository {
    func restoreSession() async -> UserSession? { nil }

    func signInWithApple(payload: AppleSignInPayload) async throws -> UserSession {
        throw NSError(domain: "PreviewAuthRepository", code: -1)
    }

    func signInWithDevice() async throws -> UserSession {
        throw NSError(domain: "PreviewAuthRepository", code: -1)
    }

    func requestPhoneOTP(phoneNumber: String) async throws -> PhoneOTPRequestContext {
        PhoneOTPRequestContext(otpID: "preview-otp-id", expiresIn: 300)
    }

    func signInWithPhoneOTP(phoneNumber: String, verificationCode: String, otpID: String) async throws -> UserSession {
        throw NSError(domain: "PreviewAuthRepository", code: -1)
    }

    func signOut() async throws {}
}
#endif
