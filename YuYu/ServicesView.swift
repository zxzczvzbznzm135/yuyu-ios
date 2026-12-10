import SwiftUI

struct ServiceEntry: Identifiable {
    let id = UUID()
    let title: String
    let subtitle: String
    let icon: String
    let color: Color
    let kind: Kind

    enum Kind {
        case web(URL)
        case native(String) // 原生模块标识，由 ServicesView 路由
    }
}

struct ServicesView: View {
    @State private var webPage: WebPage?
    @State private var nativeRoute: String?

    private let entries: [ServiceEntry] = [
        ServiceEntry(title: "手机门户", subtitle: "教务课表同步入口", icon: "building.columns", color: .teal,
                     kind: .web(URL(string: "https://ehallmobile.xyc.edu.cn")!)),
        ServiceEntry(title: "正方教务", subtitle: "成绩 / 选课 / 考试", icon: "graduationcap", color: .indigo,
                     kind: .web(URL(string: "https://zfjwxt.xyc.edu.cn")!)),
        ServiceEntry(title: "学习通", subtitle: "课程与作业", icon: "book", color: .red,
                     kind: .web(URL(string: "https://i.chaoxing.com")!)),
        ServiceEntry(title: "学习通通知", subtitle: "作业 / 签到 / 公告汇总", icon: "bell.badge", color: .orange,
                     kind: .native("notice")),
        ServiceEntry(title: "校园快递", subtitle: "取件码聚合", icon: "shippingbox", color: .brown,
                     kind: .native("parcel")),
        ServiceEntry(title: "喝水", subtitle: "扫码绑定 / 一键启动", icon: "drop", color: .blue,
                     kind: .native("water")),
        ServiceEntry(title: "洗澡", subtitle: "蓝牙开关水 / 余额", icon: "shower", color: .cyan,
                     kind: .native("shower")),
        ServiceEntry(title: "校园洗衣", subtitle: "设备查询 / 完成通知", icon: "washer", color: .purple,
                     kind: .native("laundry")),
        ServiceEntry(title: "校园地图", subtitle: "建筑检索 / 步行路线", icon: "map", color: .green,
                     kind: .native("map")),
        ServiceEntry(title: "充电费", subtitle: "校园e码通指引", icon: "bolt", color: .yellow,
                     kind: .native("electricity")),
        ServiceEntry(title: "校园报修", subtitle: "湘诚小智指引", icon: "wrench.and.screwdriver", color: .gray,
                     kind: .native("repair")),
        ServiceEntry(title: "课表洞察", subtitle: "课时与空闲统计", icon: "chart.bar", color: .pink,
                     kind: .native("stats"))
    ]

    private let columns = [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)]

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("校园服务")
                        .font(.title2.bold())
                    Text("新余学院一站式聚合")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                LazyVGrid(columns: columns, spacing: 14) {
                    ForEach(entries) { entry in
                        Button {
                            switch entry.kind {
                            case .web(let url):
                                webPage = WebPage(title: entry.title, url: url)
                            case .native(let route):
                                nativeRoute = route
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 10) {
                                Image(systemName: entry.icon)
                                    .font(.title2)
                                    .foregroundStyle(.white)
                                    .frame(width: 46, height: 46)
                                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(entry.color.gradient))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.title)
                                        .font(.headline)
                                        .foregroundStyle(.primary)
                                    Text(entry.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                        }
                        .buttonStyle(.plain)
                        .glassCard(cornerRadius: 22, interactive: true)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 8)
        }
        .onReceive(NotificationCenter.default.publisher(for: .yuyuOpenService)) { note in
            if let route = note.object as? String {
                nativeRoute = route
            }
        }
        .fullScreenCover(item: $webPage) { page in
            WebPageView(page: page)
        }
        .sheet(item: Binding(
            get: { nativeRoute.map { RouteBox(route: $0) } },
            set: { nativeRoute = $0?.route }
        )) { box in
            NativeRouteView(route: box.route)
        }
    }
}

struct RouteBox: Identifiable {
    let route: String
    var id: String { route }
}

/// 原生模块路由。各模块视图由对应移植文件提供。
struct NativeRouteView: View {
    let route: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                GlassBackground()
                content
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch route {
        case "notice": NoticeCenterView()
        case "parcel": ParcelView()
        case "water": WaterView()
        case "shower": ShowerView()
        case "laundry": LaundryView()
        case "map": CampusMapView()
        case "electricity": ElectricityGuideView()
        case "repair": RepairGuideView()
        case "stats": StatsView()
        default: Text("待接入")
        }
    }
}
