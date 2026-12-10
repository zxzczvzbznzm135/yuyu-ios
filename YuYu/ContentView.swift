import SwiftUI

enum AppTab: String, CaseIterable {
    case timetable = "课表"
    case services = "服务"
    case profile = "我的"

    var icon: String {
        switch self {
        case .timetable: return "calendar"
        case .services: return "square.grid.2x2"
        case .profile: return "person.crop.circle"
        }
    }
}

struct ContentView: View {
    @State private var tab: AppTab = .timetable

    var body: some View {
        ZStack(alignment: .bottom) {
            GlassBackground()

            Group {
                switch tab {
                case .timetable:
                    TimetableView()
                case .services:
                    ServicesView()
                case .profile:
                    ProfileView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.bottom, 84)

            floatingTabBar
                .padding(.horizontal, 36)
                .padding(.bottom, 14)
        }
        .onOpenURL { url in
            // Widget 快捷入口：yuyu://water / yuyu://shower
            guard url.scheme == "yuyu", let host = url.host else { return }
            tab = .services
            NotificationCenter.default.post(name: .yuyuOpenService, object: host)
        }
    }

    private var floatingTabBar: some View {
        HStack(spacing: 6) {
            ForEach(AppTab.allCases, id: \.self) { item in
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                        tab = item
                    }
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: item.icon)
                            .font(.system(size: 19, weight: .semibold))
                        Text(item.rawValue)
                            .font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(tab == item ? Color.white : Color.primary.opacity(0.65))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background {
                        if tab == item {
                            Capsule().fill(Color.teal.gradient)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(6)
        .glassCapsule()
    }
}

extension Notification.Name {
    static let yuyuOpenService = Notification.Name("yuyu.openService")
}
