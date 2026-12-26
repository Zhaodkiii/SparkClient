import SwiftUI

/// The pager owns the transition. Keep all three labels at fixed centers while selection changes.
struct CareModuleHeader: View {
    @ObservedObject var routes: AppRouteStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var indicator

    var body: some View {
        HStack(spacing: 0) {
            item(.healthHome, L10n.text("tab.archive"))
            item(.chat, L10n.text("tab.consult"))
            item(.services, L10n.text("tab.services"))
        }
        .frame(minWidth: 156, idealWidth: 202, maxWidth: 240)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: routes.selectedTab)
    }

    private func item(_ tab: AppRouteStore.RootTab, _ title: String) -> some View {
        let selected = routes.selectedTab == tab
        return Button {
            guard !selected else { return }
            routes.selectedTab = tab
        } label: {
            Text(title)
                .font(.headline.weight(selected ? .heavy : .medium))
                .foregroundStyle(selected ? Color.primary : Color.secondary)
                .lineLimit(1).minimumScaleFactor(0.72)
                .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
                .overlay(alignment: .bottom) {
                    if selected {
                        Capsule().fill(Color.blue).frame(width: 18, height: 3)
                            .matchedGeometryEffect(id: "selection", in: indicator)
                            .padding(.bottom, 3)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
