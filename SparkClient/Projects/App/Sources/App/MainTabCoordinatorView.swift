import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// 主 Tab：`Knowledge` 为本地 Markdown 知识库入口，与 Chat 中 `search_knowledge_bag` 共用数据。
struct MainTabCoordinatorView: View {
    let session: UserSession
    @ObservedObject var routeStore: AppRouteStore
    let homeDependencies: HomeFeatureDependencies
    let knowledgeDependencies: KnowledgeFeatureDependencies
    let popularScienceDependencies: PopularScienceFeatureDependencies
    @ObservedObject var taskManager: TaskManager
    @ObservedObject var homeViewModel: HomeViewModel
    @ObservedObject var medicalDocumentUploadViewModel: MedicalDocumentUploadViewModel
    @ObservedObject var knowledgeViewModel: KnowledgeLibraryViewModel
    @ObservedObject var popularScienceViewModel: PopularScienceHomeViewModel
    @ObservedObject var chatStateStore: ChatStateStore
    @ObservedObject var chatListViewModel: ChatListViewModel
    @ObservedObject var chatDetailViewModel: ChatDetailViewModel
    @ObservedObject var chatAutoSmallTaskIntentStore: ChatAutoSmallTaskIntentStore
    let chatAutoSmallTaskCoordinator: ChatAutoSmallTaskCoordinator
    let autoSmallTaskRegistry: AutoSmallTaskRegistry
    @ObservedObject var settingsViewModel: SettingsViewModel
    @ObservedObject var accountManagementViewModel: AccountManagementViewModel
    @ObservedObject var aiSettingsViewModel: AISettingsViewModel
    @ObservedObject var versionUpdateCoordinator: AppVersionUpdateCoordinator
    let pushAdapter: PushAdapter
    @ObservedObject var externalMedicalDocumentImportCoordinator: ExternalMedicalDocumentImportCoordinator
    @ObservedObject var launchIntentCoordinator: LaunchIntentCoordinator
    @Binding var activeHomeFullScreenCover: HomeFullScreenCover?
    let guideHomeDestinationBuilder: ChatGuideHomeDestinationBuilder

    @ObservedObject private var homeStylePreferenceStore = HomeStylePreferenceStore.shared

    @State private var consultationID: UUID?
    @Environment(\.colorScheme) private var colorScheme

    private var destinationBuilder: MainTabRouteDestinationBuilder {
        MainTabRouteDestinationBuilder(
            routeStore: routeStore,
            session: session,
            homeDependencies: homeDependencies,
            knowledgeDependencies: knowledgeDependencies,
            popularScienceDependencies: popularScienceDependencies,
            homeViewModel: homeViewModel,
            knowledgeViewModel: knowledgeViewModel,
            taskManager: taskManager,
            chatStateStore: chatStateStore,
            chatListViewModel: chatListViewModel,
            chatDetailViewModel: chatDetailViewModel,
            chatAutoSmallTaskCoordinator: chatAutoSmallTaskCoordinator,
            accountManagementViewModel: accountManagementViewModel,
            aiSettingsViewModel: aiSettingsViewModel,
            guideHomeDestinationBuilder: guideHomeDestinationBuilder
        )
    }

    private var actionHandler: IOS26HomeDashboardActionHandler {
        IOS26HomeDashboardActionHandler(
            routeStore: homeDependencies.routeStore,
            homeViewModel: homeViewModel,
            medicalDocumentUploadViewModel: medicalDocumentUploadViewModel,
            chatListViewModel: chatListViewModel,
            notificationClient: homeDependencies.notificationClient,
            autoSmallTaskRegistry: autoSmallTaskRegistry,
            autoSmallTaskIntentStore: chatAutoSmallTaskIntentStore,
            ownerAccountID: session.accountID
        )
    }

    private var usesDashboardHomeStyle: Bool {
        homeStylePreferenceStore.style == .dashboard
    }

    private var visibleTabs: Set<AppRouteStore.RootTab> {
        [.healthHome, .chat, .services, .settings]
    }

    var body: some View {
        CompatibleRouteNavigationContainer(path: routePath(routeStore.selectedTab)) {
            Group {
                if routeStore.selectedTab == .settings {
                    settingsTab
                } else {
                    TabView(selection: $routeStore.selectedTab) {
                        healthHomeTab
                        chatTab
                        CareServicesView(home: homeViewModel, members: homeDependencies.memberContextStore,
                                         dependencies: homeDependencies, session: session, openConsultation: startServiceConsultation)
                            .tag(AppRouteStore.RootTab.services)
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { tabToolbar }
            .toolbarBackground(routeStore.selectedTab == .healthHome
                ? (colorScheme == .dark ? Color(red: 0.08, green: 0.25, blue: 0.42) : Color(red: 0.4, green: 0.75, blue: 1))
                : Color(uiColor: .systemBackground), for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
        } destination: { route in
            destinationBuilder.destination(route)
        }
        .onChange(of: session.isDeviceAccount) { _, isDeviceAccount in
            if isDeviceAccount == false {
                if case .deviceAccountUpgrade = homeViewModel.activeSheet {
                    homeViewModel.activeSheet = nil
                }
            }
        }
        .onChange(of: session.accountID) { _, _ in
            consultationID = nil
            if session.isDeviceAccount == false {
                if case .deviceAccountUpgrade = homeViewModel.activeSheet {
                    homeViewModel.activeSheet = nil
                }
            }
        }
        .onChange(of: homeStylePreferenceStore.style) { _, _ in
            ensureSelectedTabIsVisible()
        }
        .onChange(of: routeStore.selectedTab) { _, _ in
            ensureSelectedTabIsVisible()
        }

        .onChange(of: chatStateStore.selectedThreadID) { _, id in
            guard routeStore.selectedTab == .chat, consultationID != nil else { return }
            consultationID = id
        }
        .onAppear {
            ensureSelectedTabIsVisible()
            launchIntentCoordinator.updateReadiness { $0.mainTabReady = true }
        }
        .onDisappear {
            launchIntentCoordinator.updateReadiness { $0.mainTabReady = false }
        }
    }

    @ViewBuilder
    private var healthHomeTab: some View {
        Group {
            if usesDashboardHomeStyle {
                dashboardHomeContainer
            } else {
                classicHomeContainer
            }
        }
        .tag(AppRouteStore.RootTab.healthHome)
    }

    @ViewBuilder
    private var dashboardHomeContainer: some View {
        IOS26HomeView(
            dependencies: homeDependencies,
            viewModel: homeViewModel,
            taskManager: taskManager,
            medicalDocumentUploadViewModel: medicalDocumentUploadViewModel,
            externalMedicalDocumentImportCoordinator: externalMedicalDocumentImportCoordinator,
            launchIntentCoordinator: launchIntentCoordinator,
            session: session,
            actionHandler: actionHandler,
            chatListViewModel: chatListViewModel,
            activeFullScreenCover: $activeHomeFullScreenCover
        )
        
    }

    private var classicHomeContainer: some View {
        HealthHomeView(
            dependencies: homeDependencies,
            viewModel: homeViewModel,
            medicalDocumentUploadViewModel: medicalDocumentUploadViewModel,
            externalMedicalDocumentImportCoordinator: externalMedicalDocumentImportCoordinator,
            launchIntentCoordinator: launchIntentCoordinator,
            session: session,
            taskManager: taskManager,
            chatListViewModel: chatListViewModel,
            autoSmallTaskRegistry: autoSmallTaskRegistry,
            autoSmallTaskIntentStore: chatAutoSmallTaskIntentStore,
            activeFullScreenCover: $activeHomeFullScreenCover
        )
    }

    /// Start in the existing consultation tab. No automatic run before the user submits.
    private func startServiceConsultation(_ mode: ChatQuickStartMode) async {
        let epoch = chatStateStore.sessionEpoch
        guard let id = await chatListViewModel.createQuickStartThread(mode: mode, source: "services"),
              epoch == chatStateStore.sessionEpoch, routeStore.selectedTab == .services else { return }
        if mode == .reportInterpretation {
            chatStateStore.setDraft("", for: id)
            chatStateStore.setConsultationMode(.report, for: id)
        }
        consultationID = id
        routeStore.route(to: .chatList, replaceStack: true)
    }

    private var chatTab: some View {
        Group {
            if let consultationID {
                ChatView(
                    threadID: consultationID, stateStore: chatStateStore,
                    listViewModel: chatListViewModel, detailViewModel: chatDetailViewModel,
                    knowledgeDependencies: knowledgeDependencies, knowledgeViewModel: knowledgeViewModel,
                    taskManager: taskManager, homeViewModel: homeViewModel,
                    aiSettingsViewModel: aiSettingsViewModel, autoSmallTaskCoordinator: chatAutoSmallTaskCoordinator,
                    guideHomeDestinationBuilder: guideHomeDestinationBuilder, embeddedInCare: true,
                    moduleActive: routeStore.selectedTab == .chat
                )
            } else {
                conversationList
            }
        }
        .tag(AppRouteStore.RootTab.chat)
    }

    private var conversationList: some View {
        ChatConversationListPage(
            stateStore: chatStateStore,
            listViewModel: chatListViewModel,
            detailViewModel: chatDetailViewModel,
            knowledgeDependencies: knowledgeDependencies,
            knowledgeViewModel: knowledgeViewModel,
            taskManager: taskManager,
            homeViewModel: homeViewModel,
            aiSettingsViewModel: aiSettingsViewModel,
            pushAdapter: pushAdapter,
            guideHomeDestinationBuilder: guideHomeDestinationBuilder,
            isModuleActive: routeStore.selectedTab == .chat,
            onPresentChat: { request in
                guard routeStore.selectedTab == .chat else { return }
                consultationID = request.threadID
            }
        )
    }

    private var settingsTab: some View {
        SettingsView(
            viewModel: settingsViewModel,
            aiSettingsViewModel: aiSettingsViewModel,
            accountManagementViewModel: accountManagementViewModel,
            versionUpdateCoordinator: versionUpdateCoordinator,
            memberContextStore: homeDependencies.memberContextStore,
            session: session,
            onShowDeviceAccountUpgrade: {
                homeViewModel.activeSheet = .deviceAccountUpgrade
            }
        )
    }



    @ToolbarContentBuilder
    private var tabToolbar: some ToolbarContent {
        if routeStore.selectedTab != .settings {
            ToolbarItem(placement: .principal) { CareModuleHeader(routes: routeStore) }
        }
        if routeStore.selectedTab != .settings && routeStore.selectedTab != .chat {
            ToolbarItem(placement: .topBarTrailing) {
                MainNavigationLink {
                    settingsTab
                } label: {
                    Image(systemName: "gearshape")
                }.accessibilityLabel(L10n.text("settings.title"))
            }
        }
        switch routeStore.selectedTab {
        case .healthHome:
            ToolbarItem(placement: .topBarLeading) {
                Button { homeViewModel.openFamilyArchiveEntry() } label: {
                    Image(systemName: "person.2")
                }.accessibilityLabel(L10n.text("home.archive.member"))
            }
        case .chat:
            ToolbarItem(placement: .topBarLeading) {
                if consultationID != nil {
                    Button { chatDetailViewModel.toolInteractionCoordinator.presentConversationList() } label: {
                        Image(systemName: "line.3.horizontal")
                    }.accessibilityLabel(L10n.text("chat.conversation_list.open"))
                } else {
                    MainNavigationLink {
                        KnowledgeLibraryView(dependencies: knowledgeDependencies, viewModel: knowledgeViewModel)
                    } label: {
                        Image(systemName: "backpack.fill")
                    }.accessibilityLabel(L10n.text("knowledge.library.title"))
                }
            }
        case .services:
            ToolbarItem(placement: .topBarLeading) { memberSelectorHeader }
        case .settings:
            ToolbarItem(placement: .topBarLeading) {
                Button { routeStore.selectedTab = .healthHome } label: {
                    Image(systemName: "chevron.backward")
                }.accessibilityLabel(L10n.text("tab.archive"))
            }
        default:
            ToolbarItem(placement: .automatic) { EmptyView() }
        }
    }

    @ViewBuilder
    private var memberSelectorHeader: some View {
        let members = homeViewModel.dashboard?.members ?? homeViewModel.memberContextStoreForBinding.context.members
        let resolvedMember: Member? = {
            if let selectedMemberID = homeViewModel.selectedMemberID {
                return members.first(where: { $0.id == selectedMemberID }) ?? members.first
            }
            return members.first
        }()

        if let member = resolvedMember, members.isEmpty == false {
            MemberProfileBindingMenu(
                memberContextStore: homeViewModel.memberContextStoreForBinding,
                selectedMemberID: homeViewModel.selectedMemberID,
                homeDependencies: homeDependencies,
                onSelect: { memberID in
                    guard let memberID, memberID != homeViewModel.selectedMemberID else { return }
                    homeViewModel.selectMember(memberID)
                    triggerHaptic(style: .light)
                }
            ) {
                Image(systemName: "person.crop.circle")
            }
            .accessibilityLabel(
                String(
                    format: L10n.text("home.medical.medication_execution.member_switch.accessibility"),
                    member.name
                )
            )
        }
    }

    private func triggerHaptic(style: UIImpactFeedbackGenerator.FeedbackStyle) {
#if canImport(UIKit)
        UIImpactFeedbackGenerator(style: style).impactOccurred()
#endif
    }

    private func ensureSelectedTabIsVisible() {
        routeStore.ensureSelectedTabIsVisible(visibleTabs: visibleTabs)
    }

    private func routePath(_ tab: AppRouteStore.RootTab) -> Binding<[AppRoute]> {
        Binding(
            get: {
                routeStore.routes(for: tab)
            },
            set: { routes in
                routeStore.synchronizeStack(routes, for: tab)
            }
        )
    }
}
