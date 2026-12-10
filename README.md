# 余屿 iOS

面向新余学院学生的校园课表与生活服务聚合应用，移植自 Android 开源项目 [余屿](https://github.com/043520lxy-cmd/YUYU)（MIT License），UI 按 iOS 26 Liquid Glass 重构（低版本系统自动降级为毛玻璃材质）。

## 功能

- **课表**：周视图网格、教务账号同步（凭据存 iOS Keychain）、网页导入兜底、手动添加/编辑/删除、拖拽排课与冲突检测、隐藏/自定义课程、多作息预设、周次校准、课程笔记与本地通知提醒、课表洞察统计。
- **学习通通知中心**：作业/签到/公告汇总，待办/课表异动/通知原文三视图，后台检查（BGAppRefreshTask）。
- **校园服务**：喝水（手机号登录/扫码绑定/一键启动）、洗澡（账户/余额/CoreBluetooth 开关水）、校园快递聚合、校园地图（GeoJSON + 3D 资源、建筑检索、步行路线）、洗衣（设备查询与完成通知）、充电费/报修指引。
- **桌面组件**：WidgetKit 下一节课 / 今日概览 / 喝水洗澡快捷入口（App Group 共享数据）。
- **外观与更新**：跟随系统/浅色/深色主题，应用内检查 GitHub Releases 更新。
- 所有账号凭据仅存 iOS Keychain（对应原 Android Keystore），不上传任何服务器。

## 与 Android 版的差异（iOS 平台限制）

- 快递：iOS 无通知监听权限，无法自动解析其他 App 的取件通知；改为粘贴短信/通知文本解析 + 手动添加 + 电商网页入口。
- 喝水：原项目饮水服务网关配置（water.properties）未公开，需在 App 内自行填写 API 网关与 CID 后才能使用登录/启动功能。
- 提醒：Android 精确闹钟在 iOS 上对应本地通知（UNUserNotificationCenter），系统可能有少量延迟；后台检查受 BGAppRefreshTask 调度限制，不保证准时。
- 桌面组件：iOS 组件内不能直接执行蓝牙开关水，喝水/洗澡组件为点按跳转 App 对应服务。
- 地图步行路线：iOS 版使用 MapKit/MKDirections 与原 GeoJSON 建筑数据，路线算法与 Android 版自研路网路由不完全一致。

## 构建

需要 Xcode 26（Liquid Glass API）与 iOS 17+ 部署目标。

```bash
xcodebuild -project YuYu.xcodeproj -scheme YuYu \
  -configuration Release -sdk iphoneos \
  -derivedDataPath build CODE_SIGNING_ALLOWED=NO build
```

GitHub Actions 会在 push `main` 时自动构建无签名 IPA 并发布到 Release `ios-latest`。下载 IPA 后用 AltStore / SideStore 以自己的 Apple ID 重签名安装（覆盖安装可保留登录态）。

## 致谢

- 原项目：[043520lxy-cmd/YUYU](https://github.com/043520lxy-cmd/YUYU)（MIT License）
- 部分基础功能源自开源项目「有梧」（MIT License），见原项目 THIRD_PARTY_NOTICES。

## 许可证

MIT License，见 [LICENSE](LICENSE)。

### 补充差异

- 洗澡蓝牙：iOS 拿不到设备 MAC、不能按 MAC 直连；附近扫描仅用于把外设 UUID 关联到已绑定的设备（有关联确认弹窗），控制连接按 UUID。Android 的「扫描附近直接按 MAC 绑定」在 iOS 不可实现。
- 洗衣支付宝支付：需支付宝 iOS SDK，接口层已移植但 UI 暂未开放，引导余额支付；微信支付同原版不支持。
- 学习通课表异动：一键改课表未接（只展示识别结果）。
- 课程周次：原版任意周次集合在 iOS 拆为等价连续段/单双周段，语义不变。
