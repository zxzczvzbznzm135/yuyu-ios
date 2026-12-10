import SwiftUI
import UIKit

/// 充电费指引（对照原项目 ElectricityScreen：微信小程序「校园e码通」）。
struct ElectricityGuideView: View {
    @State private var copied = false

    private let steps: [(String, String)] = [
        ("微信搜索「校园e码通」", "点击下方按钮自动复制小程序名并打开微信，在微信顶部搜索栏粘贴搜索，进入中国建设银行「校园e码通」小程序。"),
        ("选择学校「新余学院」", "在学校列表中点击「新余学院」（未置顶可在顶部搜索），进入身份验证页。"),
        ("身份验证", "按页面提示填写学号等信息完成绑定。"),
        ("选择宿舍并充值", "选择所在宿舍房间，输入金额完成支付，电费到账后宿舍自动供电。"),
        ("线下充值", "也可到学生事务中心二楼「学生公寓用电充值」窗口，报身份证和房号即可。")
    ]

    var body: some View {
        GuideListView(title: "宿舍电费充值", steps: steps, actionTitle: "去充宿舍电费", copied: $copied) {
            UIPasteboard.general.string = "校园e码通"
            openWeChat()
        }
    }
}

/// 校园报修指引（对照原项目 RepairScreen：微信公众号「湘诚小智」）。
struct RepairGuideView: View {
    @State private var copied = false

    private let steps: [(String, String)] = [
        ("微信搜索「湘诚小智」", "点击下方按钮自动复制公众号名并打开微信，在微信顶部搜索栏粘贴搜索并关注公众号。"),
        ("进入报修入口", "在公众号菜单中找到报修/物业服务入口。"),
        ("填写报修单", "填写宿舍楼栋、房间号、故障类型与描述，上传照片更方便维修人员定位。"),
        ("等待上门", "提交后留意公众号消息与电话，维修人员会联系确认上门时间。")
    ]

    var body: some View {
        GuideListView(title: "校园报修", steps: steps, actionTitle: "我要报修", copied: $copied) {
            UIPasteboard.general.string = "湘诚小智"
            openWeChat()
        }
    }
}

private func openWeChat() {
    if let url = URL(string: "weixin://") {
        UIApplication.shared.open(url)
    }
}

struct GuideListView: View {
    let title: String
    let steps: [(String, String)]
    let actionTitle: String
    @Binding var copied: Bool
    let action: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    Text(title)
                        .font(.title2.bold())
                    ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                        HStack(alignment: .top, spacing: 12) {
                            Text("\(index + 1)")
                                .font(.headline)
                                .foregroundStyle(.white)
                                .frame(width: 30, height: 30)
                                .background(Circle().fill(Color.teal.gradient))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(step.0).font(.headline)
                                Text(step.1)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                        .glassCard(cornerRadius: 20)
                    }
                }
                .padding(16)
            }

            Button {
                action()
                copied = true
            } label: {
                Text(copied ? "已复制，打开微信粘贴搜索" : actionTitle)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .background(Capsule().fill(Color.teal.gradient))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
    }
}
