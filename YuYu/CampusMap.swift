import CoreLocation
import MapKit
import SwiftUI
import UIKit

// 移植自 Android 原项目（MIT）data/campus/ 全部与 ui/campus/CampusMapSupport.kt。
// iOS 差异：
// - 原版自绘 Canvas 矢量地图；iOS 改用 MapKit 底图 + GeoJSON 多边形/折线/标注叠加。
//   GeoJSON 为 WGS-84，Apple 地图在中国大陆使用 GCJ-02，故渲染与 MKDirections
//   目的地先做 WGS-84 -> GCJ-02 转换（转换算法对照原 CampusGeoMath）。
// - 原版校内沿路 Dijkstra（CampusRoadRouter）未移植，步行路线改用 MKDirections
//   （.walking）；校内小路覆盖取决于 Apple 地图路网，可能绕行校外道路。
// - 外部地图拉起保留高德/百度/腾讯，iOS 高德 scheme 为 iosamap://
//   （Android 为 amapuri://）；需在 Info.plist 的 LSApplicationQueriesSchemes
//   声明 iosamap、baidumap、qqmap 才能用 canOpenURL 预检（本文件用 open 回调兜底）。

// MARK: - 模型（对照 CampusMapModels.kt）

struct GeoPoint: Equatable, Hashable {
    var lat: Double
    var lng: Double

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: lat, longitude: lng)
    }
}

/// 校园局部平面米制坐标：以校园中心为原点，+x 向东，+y 向南。
struct MapPoint: Equatable, Hashable {
    var x: Float
    var y: Float
}

enum CampusCategory: String, CaseIterable {
    case teaching
    case dorm
    case dining
    case sports
    case service
    case water
    case gate
    case parking
    case green
    case structure
    case boundary
    case road

    var label: String {
        switch self {
        case .teaching: return "教学"
        case .dorm: return "宿舍"
        case .dining: return "餐饮"
        case .sports: return "运动"
        case .service: return "服务"
        case .water: return "景观"
        case .gate: return "校门"
        case .parking: return "停车"
        case .green: return "绿地"
        case .structure: return "连廊"
        case .boundary: return "校界"
        case .road: return "道路"
        }
    }

    var interactive: Bool {
        switch self {
        case .structure, .boundary, .road: return false
        default: return true
        }
    }

    static let filterable: [CampusCategory] = [
        .teaching, .dorm, .dining, .sports, .service, .water, .gate, .parking,
    ]

    static func fromKey(_ key: String) -> CampusCategory {
        CampusCategory(rawValue: key.lowercased()) ?? .service
    }

    /// 填充/描边色（对照 CampusMapSupport 浅色配色）。
    var fillColor: Color {
        switch self {
        case .teaching: return Color(red: 0.81, green: 0.89, blue: 0.98)
        case .dorm: return Color(red: 0.89, green: 0.85, blue: 0.97)
        case .dining: return Color(red: 0.99, green: 0.89, blue: 0.76)
        case .sports: return Color(red: 0.78, green: 0.92, blue: 0.83)
        case .service: return Color(red: 0.79, green: 0.92, blue: 0.92)
        case .water: return Color(red: 0.67, green: 0.85, blue: 0.97)
        case .gate: return Color(red: 0.97, green: 0.85, blue: 0.81)
        case .parking: return Color(red: 0.82, green: 0.85, blue: 0.90)
        case .green: return Color(red: 0.74, green: 0.89, blue: 0.66)
        default: return Color(red: 0.88, green: 0.90, blue: 0.93)
        }
    }

    var strokeColor: Color {
        switch self {
        case .teaching: return Color(red: 0.29, green: 0.48, blue: 0.77)
        case .dorm: return Color(red: 0.49, green: 0.36, blue: 0.76)
        case .dining: return Color(red: 0.85, green: 0.49, blue: 0.14)
        case .sports: return Color(red: 0.21, green: 0.60, blue: 0.40)
        case .service: return Color(red: 0.18, green: 0.56, blue: 0.60)
        case .water: return Color(red: 0.35, green: 0.55, blue: 0.80)
        case .gate: return Color(red: 0.79, green: 0.30, blue: 0.23)
        case .parking: return Color(red: 0.32, green: 0.46, blue: 0.62)
        case .green: return Color(red: 0.31, green: 0.59, blue: 0.31)
        default: return Color(red: 0.60, green: 0.64, blue: 0.70)
        }
    }
}

enum CampusGeometryType {
    case polygon
    case lineString
    case point
}

/// 校园地图中的单个建筑、区域、水系、连廊、停车场、校门或道路要素。
struct CampusFeature: Identifiable, Equatable, Hashable {
    let id: String
    let name: String
    let shortName: String
    let category: CampusCategory
    let zone: String
    let priority: Int
    let description: String
    let tips: String
    let aliases: [String]
    let geometryType: CampusGeometryType
    /// 外环（Polygon）/ 折线点（LineString）/ 单点（Point），WGS-84。
    let geoPoints: [GeoPoint]
    /// 多边形内环洞（WGS-84）。
    let geoHoles: [[GeoPoint]]
    let localPoints: [MapPoint]
    let centerGeo: GeoPoint
    let centerLocal: MapPoint
    let minX: Float
    let maxX: Float
    let minY: Float
    let maxY: Float
    var height: Float = 16
    var baseHeight: Float = 0
    var roadLevel: String = ""
    var subType: String = ""
    var showLabel: Bool = true

    /// MapKit 渲染坐标（GCJ-02）。
    var displayCoordinates: [CLLocationCoordinate2D] {
        geoPoints.map { CampusGeoMath.wgs84ToGcj02($0).coordinate }
    }

    var displayCenter: CLLocationCoordinate2D {
        CampusGeoMath.wgs84ToGcj02(centerGeo).coordinate
    }
}

struct CampusMapData {
    let boundary: CampusFeature?
    var greens: [CampusFeature] = []
    let roads: [CampusFeature]
    let structures: [CampusFeature]
    let features: [CampusFeature]
    let origin: GeoPoint
    let minX: Float
    let maxX: Float
    let minY: Float
    let maxY: Float
}

// MARK: - 地理计算（对照 CampusGeoMath.kt）

enum CampusGeoMath {
    private static let earthRadiusM = 6_371_000.0
    private static let metersPerDegLat = 111_320.0
    static let walkingSpeedMPerMin = 75.0

    static func toLocalMeters(_ point: GeoPoint, origin: GeoPoint) -> MapPoint {
        let metersPerDegLng = metersPerDegLat * cos(origin.lat * .pi / 180)
        return MapPoint(
            x: Float((point.lng - origin.lng) * metersPerDegLng),
            y: Float((origin.lat - point.lat) * metersPerDegLat)
        )
    }

    static func fromLocalMeters(_ local: MapPoint, origin: GeoPoint) -> GeoPoint {
        let metersPerDegLng = metersPerDegLat * cos(origin.lat * .pi / 180)
        return GeoPoint(
            lat: origin.lat - Double(local.y) / metersPerDegLat,
            lng: origin.lng + Double(local.x) / metersPerDegLng
        )
    }

    /// Haversine 球面距离（米）。
    static func distanceMeters(_ a: GeoPoint, _ b: GeoPoint) -> Double {
        let dLat = (b.lat - a.lat) * .pi / 180
        let dLng = (b.lng - a.lng) * .pi / 180
        let lat1 = a.lat * .pi / 180
        let lat2 = b.lat * .pi / 180
        let sinLat = sin(dLat / 2)
        let sinLng = sin(dLng / 2)
        let h = sinLat * sinLat + cos(lat1) * cos(lat2) * sinLng * sinLng
        return 2 * earthRadiusM * atan2(sqrt(h), sqrt(max(1 - h, 0)))
    }

    static func walkingMinutes(distanceMeters: Double) -> Int {
        max(Int((distanceMeters / walkingSpeedMPerMin).rounded()), 1)
    }

    static func formatDistance(_ distanceMeters: Double) -> String {
        if distanceMeters < 10 { return "10 米内" }
        if distanceMeters < 1000 { return "\(Int(distanceMeters.rounded())) 米" }
        return String(format: "%.1f 公里", distanceMeters / 1000)
    }

    /// 射线法 Point-in-Polygon。
    static func pointInPolygon(_ point: MapPoint, polygon: [MapPoint]) -> Bool {
        guard polygon.count >= 3 else { return false }
        var inside = false
        var j = polygon.count - 1
        for i in polygon.indices {
            let xi = polygon[i].x
            let yi = polygon[i].y
            let xj = polygon[j].x
            let yj = polygon[j].y
            let denominator = abs(yj - yi) > 1e-7 ? (yj - yi) : 1e-7
            let intersects = ((yi > point.y) != (yj > point.y))
            && (point.x < (xj - xi) * (point.y - yi) / denominator + xi)
            if intersects { inside.toggle() }
            j = i
        }
        return inside
    }

    /// 教室名/关键词匹配建筑（按最长别名优先，对照 matchPlaceToFeature）。
    static func matchPlaceToFeature(_ place: String, features: [CampusFeature]) -> CampusFeature? {
        let normalized = normalizePlace(place)
        guard !normalized.isEmpty else { return nil }
        var bestFeature: CampusFeature?
        var bestScore = -1
        for feature in features where feature.category.interactive {
            let candidates = Array(Set(
                    (feature.aliases + [feature.name, feature.shortName])
                    .map(normalizePlace)
                    .filter { !$0.isEmpty }
            ))
            for alias in candidates {
                let matched: Int
                if normalized == alias {
                    matched = 1000 + alias.count * 10
                } else if normalized.hasPrefix(alias) {
                    matched = 500 + alias.count * 10
                } else if alias.count >= 2, normalized.contains(alias) {
                    matched = 200 + alias.count * 10
                } else {
                    matched = -1
                }
                if matched > bestScore {
                    bestScore = matched
                    bestFeature = feature
                }
            }
        }
        return bestFeature
    }

    private static func normalizePlace(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespaces).uppercased()
        text = text.replacingOccurrences(of: "（", with: "(")
        text = text.replacingOccurrences(of: "）", with: ")")
        return text.filter { !$0.isWhitespace && !"_-·—".contains($0) }
    }

    // 中国大陆坐标系转换（MapKit 渲染与外部地图跳转时使用）

    private static let aAxis = 6_378_245.0
    private static let ee = 0.00669342162296594323

    static func wgs84ToGcj02(_ point: GeoPoint) -> GeoPoint {
        if outOfChina(lat: point.lat, lng: point.lng) { return point }
        var dLat = transformLat(x: point.lng - 105, y: point.lat - 35)
        var dLng = transformLng(x: point.lng - 105, y: point.lat - 35)
        let radLat = point.lat / 180 * .pi
        var magic = sin(radLat)
        magic = 1 - ee * magic * magic
        let sqrtMagic = sqrt(magic)
        dLat = (dLat * 180) / ((aAxis * (1 - ee)) / (magic * sqrtMagic) * .pi)
        dLng = (dLng * 180) / (aAxis / sqrtMagic * cos(radLat) * .pi)
        return GeoPoint(lat: point.lat + dLat, lng: point.lng + dLng)
    }

    static func wgs84ToBd09(_ point: GeoPoint) -> GeoPoint {
        let gcj = wgs84ToGcj02(point)
        let x = gcj.lng
        let y = gcj.lat
        let z = sqrt(x * x + y * y) + 0.00002 * sin(y * .pi * 3000 / 180)
        let theta = atan2(y, x) + 0.000003 * cos(x * .pi * 3000 / 180)
        return GeoPoint(lat: z * sin(theta) + 0.006, lng: z * cos(theta) + 0.0065)
    }

    private static func outOfChina(lat: Double, lng: Double) -> Bool {
        lng < 72.004 || lng > 137.8347 || lat < 0.8293 || lat > 55.8271
    }

    private static func transformLat(x: Double, y: Double) -> Double {
        var ret = -100 + 2 * x + 3 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x))
        ret += (20 * sin(6 * x * .pi) + 20 * sin(2 * x * .pi)) * 2 / 3
        ret += (20 * sin(y * .pi) + 40 * sin(y / 3 * .pi)) * 2 / 3
        ret += (160 * sin(y / 12 * .pi) + 320 * sin(y * .pi / 30)) * 2 / 3
        return ret
    }

    private static func transformLng(x: Double, y: Double) -> Double {
        var ret = 300 + x + 2 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x))
        ret += (20 * sin(6 * x * .pi) + 20 * sin(2 * x * .pi)) * 2 / 3
        ret += (20 * sin(x * .pi) + 40 * sin(x / 3 * .pi)) * 2 / 3
        ret += (150 * sin(x / 12 * .pi) + 300 * sin(x / 30 * .pi)) * 2 / 3
        return ret
    }
}

// MARK: - GeoJSON 加载（对照 CampusMapRepository.kt）

enum CampusMapRepository {
    /// 从 Bundle 读取 xinyu_campus.geojson（资源由工程带入，见文件头说明）。
    static func loadFromBundle() -> CampusMapData? {
        guard let url = Bundle.main.url(forResource: "xinyu_campus", withExtension: "geojson"),
        let data = try? Data(contentsOf: url),
        let raw = String(data: data, encoding: .utf8) else {
            return nil
        }
        return parseGeoJSON(raw)
    }

    /// 纯函数解析器：Polygon（含内环洞）/ LineString / Point，其余几何类型跳过。
    static func parseGeoJSON(_ rawJSON: String) -> CampusMapData? {
        guard let data = rawJSON.data(using: .utf8),
        let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let rawFeatures = root["features"] as? [[String: Any]] else {
            return nil
        }

        struct RawEntry {
            let props: [String: Any]
            let geometryType: CampusGeometryType
            let geoPoints: [GeoPoint]
            let geoHoles: [[GeoPoint]]
        }

        var entries: [RawEntry] = []
        for element in rawFeatures {
            let props = element["properties"] as? [String: Any] ?? [:]
            guard let geom = element["geometry"] as? [String: Any],
            let type = geom["type"] as? String,
            let coordinates = geom["coordinates"] else {
                continue
            }
            switch type {
            case "Polygon":
                guard let rings = coordinates as? [[[Double]]],
                let outerRing = rings.first else { continue }
                let pts = cleanRing(parsePointList(outerRing))
                guard pts.count >= 3 else { continue }
                let holes = rings.dropFirst().compactMap { ring -> [GeoPoint]? in
                    let holePts = cleanRing(parsePointList(ring))
                    return holePts.count >= 3 ? holePts : nil
                }
                entries.append(RawEntry(props: props, geometryType: .polygon, geoPoints: pts, geoHoles: holes))
            case "LineString":
                guard let line = coordinates as? [[Double]] else { continue }
                let pts = parsePointList(line)
                guard pts.count >= 2 else { continue }
                entries.append(RawEntry(props: props, geometryType: .lineString, geoPoints: pts, geoHoles: []))
            case "Point":
                guard let pair = coordinates as? [Double],
                let pt = parsePoint(pair) else { continue }
                entries.append(RawEntry(props: props, geometryType: .point, geoPoints: [pt], geoHoles: []))
            default:
                continue
            }
        }
        guard !entries.isEmpty else { return nil }

        let boundaryRaw = entries.first {
            ($0.props["category"] as? String) == CampusCategory.boundary.rawValue
        }
        let originPoints = boundaryRaw?.geoPoints ?? entries.flatMap(\.geoPoints)
        let minLat = originPoints.map(\.lat).min() ?? 27.8566
        let maxLat = originPoints.map(\.lat).max() ?? 27.8673
        let minLng = originPoints.map(\.lng).min() ?? 114.9864
        let maxLng = originPoints.map(\.lng).max() ?? 114.9958
        let origin = GeoPoint(lat: (minLat + maxLat) / 2, lng: (minLng + maxLng) / 2)

        let built: [CampusFeature] = entries.enumerated().map { idx, entry in
            let props = entry.props
            let name = props["name"] as? String ?? "未命名区域"
            let localPoints = entry.geoPoints.map { CampusGeoMath.toLocalMeters($0, origin: origin) }
            let centerLocal = computeCentroid(localPoints, type: entry.geometryType)
            return CampusFeature(
                id: props["id"] as? String ?? "feature_\(idx)",
                name: name,
                shortName: props["shortName"] as? String ?? name,
                category: CampusCategory.fromKey(props["category"] as? String ?? ""),
                zone: props["zone"] as? String ?? "新余学院主校区",
                priority: (props["priority"] as? NSNumber)?.intValue ?? 2,
                description: props["description"] as? String ?? "",
                tips: props["tips"] as? String ?? "",
                aliases: props["aliases"] as? [String] ?? [name],
                geometryType: entry.geometryType,
                geoPoints: entry.geoPoints,
                geoHoles: entry.geoHoles,
                localPoints: localPoints,
                centerGeo: CampusGeoMath.fromLocalMeters(centerLocal, origin: origin),
                centerLocal: centerLocal,
                minX: localPoints.map(\.x).min() ?? 0,
                maxX: localPoints.map(\.x).max() ?? 0,
                minY: localPoints.map(\.y).min() ?? 0,
                maxY: localPoints.map(\.y).max() ?? 0,
                height: (props["height"] as? NSNumber)?.floatValue ?? 16,
                baseHeight: (props["baseHeight"] as? NSNumber)?.floatValue ?? 0,
                roadLevel: props["roadLevel"] as? String ?? "",
                subType: props["subType"] as? String ?? "",
                showLabel: (props["showLabel"] as? NSNumber)?.boolValue ?? true
            )
        }

        let boundary = built.first { $0.category == .boundary }
        let greens = built.filter { $0.category == .green && $0.subType != "field" }
        let roads = built.filter { $0.category == .road }
        let structures = built.filter { $0.category == .structure }
        let interactive = built.filter {
            $0.category.interactive && !($0.category == .green && $0.subType != "field")
        }
        let boundsSource = boundary.map { [$0] } ?? interactive

        return CampusMapData(
            boundary: boundary,
            greens: greens,
            roads: roads,
            structures: structures,
            features: interactive,
            origin: origin,
            minX: boundsSource.map(\.minX).min() ?? -500,
            maxX: boundsSource.map(\.maxX).max() ?? 500,
            minY: boundsSource.map(\.minY).min() ?? -600,
            maxY: boundsSource.map(\.maxY).max() ?? 600
        )
    }

    private static func cleanRing(_ pts: [GeoPoint]) -> [GeoPoint] {
        if pts.count > 3, pts.first == pts.last { return Array(pts.dropLast()) }
        return pts
    }

    private static func parsePointList(_ array: [[Double]]) -> [GeoPoint] {
        array.compactMap(parsePoint)
    }

    private static func parsePoint(_ pair: [Double]) -> GeoPoint? {
        guard pair.count >= 2 else { return nil }
        return GeoPoint(lat: pair[1], lng: pair[0])
    }

    private static func computeCentroid(_ points: [MapPoint], type: CampusGeometryType) -> MapPoint {
        guard !points.isEmpty else { return MapPoint(x: 0, y: 0) }
        let average = MapPoint(
            x: points.map(\.x).reduce(0, +) / Float(points.count),
            y: points.map(\.y).reduce(0, +) / Float(points.count)
        )
        guard type == .polygon, points.count >= 3 else { return average }
        var area2 = 0.0
        var cx = 0.0
        var cy = 0.0
        for i in points.indices {
            let a = points[i]
            let b = points[(i + 1) % points.count]
            let cross = Double(a.x) * Double(b.y) - Double(b.x) * Double(a.y)
            area2 += cross
            cx += Double(a.x + b.x) * cross
            cy += Double(a.y + b.y) * cross
        }
        guard abs(area2) >= 1e-4 else { return average }
        return MapPoint(x: Float(cx / (3 * area2)), y: Float(cy / (3 * area2)))
    }
}

// MARK: - 外部地图（对照 CampusMapSupport.CampusExternalNavigator）

enum ExternalMapApp: String, CaseIterable, Identifiable {
    case amap
    case baidu
    case tencent

    var id: String { rawValue }

    var label: String {
        switch self {
        case .amap: return "高德地图"
        case .baidu: return "百度地图"
        case .tencent: return "腾讯地图"
        }
    }

    /// 步行导航 URL：高德/腾讯用 GCJ-02，百度用 BD-09（与原项目一致）。
    func navigationURL(for feature: CampusFeature) -> URL? {
        let name = "新余学院 \(feature.name)"
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? name
        let gcj = CampusGeoMath.wgs84ToGcj02(feature.centerGeo)
        let bd = CampusGeoMath.wgs84ToBd09(feature.centerGeo)
        switch self {
        case .amap:
            // iOS 高德 scheme（Android 原版为 amapuri://route/plan/）
            return URL(string: "iosamap://path?sourceApplication=yuyu&dlat=\(gcj.lat)&dlon=\(gcj.lng)&dname=\(encoded)&dev=0&t=2")
        case .baidu:
            return URL(string: "baidumap://map/direction?destination=name:\(encoded)|latlng:\(bd.lat),\(bd.lng)&coord_type=bd09ll&mode=walking&src=yuyu")
        case .tencent:
            return URL(string: "qqmap://map/routeplan?type=walk&to=\(encoded)&tocoord=\(gcj.lat),\(gcj.lng)&referer=yuyu")
        }
    }
}

// MARK: - 定位

@MainActor
final class CampusLocationProvider: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published private(set) var location: CLLocation?
    private let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
    }

    func requestLocation() {
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways:
            manager.requestLocation()
        default:
            break
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager.authorizationStatus == .authorizedWhenInUse
        || manager.authorizationStatus == .authorizedAlways {
            manager.requestLocation()
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let last = locations.last
        Task { @MainActor in location = last }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // 定位失败时步行路线退回以校园中心为起点，UI 会注明。
    }
}

// MARK: - 地图视图

struct CampusMapView: View {
    @State private var mapData: CampusMapData?
    @State private var loadFailed = false
    @State private var query = ""
    @State private var categoryFilter: CampusCategory?
    @State private var selected: CampusFeature?
    @State private var route: MKRoute?
    @State private var routeMessage: String?
    @State private var cameraPosition: MapCameraPosition = .automatic
    @StateObject private var locationProvider = CampusLocationProvider()

    var body: some View {
        ZStack(alignment: .bottom) {
            if let mapData {
                mapView(data: mapData)
                topControls(data: mapData)
                if let selected {
                    detailCard(feature: selected, data: mapData)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                }
            } else if loadFailed {
                missingResourceView
            } else {
                ProgressView("加载校园地图…")
            }
        }
        .task {
            if mapData == nil {
                let loaded = CampusMapRepository.loadFromBundle()
                mapData = loaded
                loadFailed = loaded == nil
                if let loaded {
                    cameraPosition = .region(MKCoordinateRegion(
                            center: CampusGeoMath.wgs84ToGcj02(loaded.origin).coordinate,
                            span: MKCoordinateSpan(latitudeDelta: 0.013, longitudeDelta: 0.012)
                    ))
                }
            }
        }
    }

    private func mapView(data: CampusMapData) -> some View {
        Map(position: $cameraPosition, selection: $selected) {
            // 绿地与建筑多边形
            ForEach(data.greens) { feature in
                polygonContent(feature)
            }
            ForEach(visibleFeatures(data: data)) { feature in
                polygonContent(feature)
            }
            // 道路折线
            ForEach(data.roads) { road in
                MapPolyline(coordinates: road.displayCoordinates)
                .stroke(Color.white.opacity(0.85), lineWidth: road.roadLevel == "main" ? 5 : 3)
            }
            // 校界
            if let boundary = data.boundary {
                MapPolygon(coordinates: boundary.displayCoordinates)
                .stroke(Color.teal.opacity(0.7), lineWidth: 2)
            }
            // 步行路线（MKDirections）
            if let route {
                MapPolyline(route.polyline)
                .stroke(Color.blue, lineWidth: 5)
            }
            // 建筑标注：仅高优先级且 showLabel 的要素，避免标注拥挤
            ForEach(labelFeatures(data: data)) { feature in
                Annotation(feature.shortName, coordinate: feature.displayCenter) {
                    Image(systemName: "mappin.circle.fill")
                    .foregroundStyle(feature.category.strokeColor)
                    .background(Circle().fill(.white))
                }
                .tag(feature)
            }
            if let selected {
                Marker(selected.name, coordinate: selected.displayCenter)
                .tint(.red)
            }
            UserAnnotation()
        }
        .mapStyle(.standard(elevation: .flat))
        .ignoresSafeArea(edges: .top)
    }

    @MapContentBuilder
    private func polygonContent(_ feature: CampusFeature) -> some MapContent {
        if feature.geometryType == .polygon {
            let interior = feature.geoHoles.map { hole in
                MKPolygon(coordinates: hole.map { CampusGeoMath.wgs84ToGcj02($0).coordinate },
                    count: hole.count)
            }
            let polygon = MKPolygon(
                coordinates: feature.displayCoordinates,
                count: feature.displayCoordinates.count,
                interiorPolygons: interior.isEmpty ? nil : interior
            )
            MapPolygon(polygon)
            .foregroundStyle(feature.category.fillColor.opacity(0.75))
            .stroke(feature.category.strokeColor, lineWidth: 1)
        } else if feature.geometryType == .lineString {
            MapPolyline(coordinates: feature.displayCoordinates)
            .stroke(feature.category.strokeColor, lineWidth: 3)
        } else {
            Annotation(feature.shortName, coordinate: feature.displayCenter) {
                Image(systemName: "mappin.circle.fill")
                .foregroundStyle(feature.category.strokeColor)
            }
            .tag(feature)
        }
    }

    private func visibleFeatures(data: CampusMapData) -> [CampusFeature] {
        guard let categoryFilter else { return data.features }
        return data.features.filter { $0.category == categoryFilter }
    }

    private func labelFeatures(data: CampusMapData) -> [CampusFeature] {
        visibleFeatures(data: data).filter { $0.showLabel && $0.priority <= 1 }
    }

    private func searchResults(data: CampusMapData) -> [CampusFeature] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return [] }
        let matched = data.features.filter { feature in
            feature.name.contains(trimmed)
            || feature.shortName.contains(trimmed)
            || feature.aliases.contains { $0.contains(trimmed) }
            || feature.zone.contains(trimmed)
        }
        if matched.isEmpty,
        let best = CampusGeoMath.matchPlaceToFeature(trimmed, features: data.features) {
            return [best]
        }
        return Array(matched.prefix(12))
    }

    @ViewBuilder
    private func topControls(data: CampusMapData) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                TextField("搜索建筑，如 图书馆 / 主教学楼", text: $query)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .glassCapsule()

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    categoryChip(title: "全部", category: nil)
                    ForEach(CampusCategory.filterable, id: \.self) { category in
                        categoryChip(title: category.label, category: category)
                    }
                }
                .padding(.horizontal, 2)
            }

            let results = searchResults(data: data)
            if !results.isEmpty {
                VStack(spacing: 0) {
                    ForEach(results) { feature in
                        Button {
                            select(feature)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(feature.name)
                                    .font(.subheadline.weight(.medium))
                                    Text("\(feature.category.label) · \(feature.zone)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if feature.id != results.last?.id {
                            Divider().padding(.leading, 14)
                        }
                    }
                }
                .glassCard(cornerRadius: 16)
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
    }

    private func categoryChip(title: String, category: CampusCategory?) -> some View {
        Button {
            categoryFilter = category
        } label: {
            Text(title)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .foregroundStyle(categoryFilter == category ? Color.white : Color.primary)
            .background {
                if categoryFilter == category {
                    Capsule().fill(Color.teal.gradient)
                }
            }
            .glassCapsule()
        }
        .buttonStyle(.plain)
    }

    private func detailCard(feature: CampusFeature, data: CampusMapData) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(feature.name)
                    .font(.headline)
                    Text("\(feature.category.label) · \(feature.zone)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    selected = nil
                    route = nil
                    routeMessage = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            if !feature.description.isEmpty {
                Text(feature.description)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
            if !feature.tips.isEmpty {
                Text(feature.tips)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            if let routeMessage {
                Text(routeMessage)
                .font(.caption.weight(.medium))
                .foregroundStyle(.blue)
            }
            HStack(spacing: 10) {
                Button {
                    Task { await planWalkingRoute(to: feature, data: data) }
                } label: {
                    Label("步行路线", systemImage: "figure.walk")
                    .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                Menu {
                    ForEach(ExternalMapApp.allCases) { app in
                        Button(app.label) { openExternal(app, feature: feature) }
                    }
                    Button("Apple 地图") { openInAppleMaps(feature: feature) }
                } label: {
                    Label("外部导航", systemImage: "arrow.triangle.turn.up.right.diamond")
                    .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard()
    }

    private var missingResourceView: some View {
        VStack(spacing: 10) {
            Image(systemName: "map")
            .font(.largeTitle)
            .foregroundStyle(.secondary)
            Text("校园地图资源缺失")
            .font(.headline)
            Text("未在 App Bundle 中找到 xinyu_campus.geojson，请确认资源文件已加入工程后重试。")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        .padding(24)
        .glassCard()
        .padding(.horizontal, 24)
    }

    private func select(_ feature: CampusFeature) {
        selected = feature
        route = nil
        routeMessage = nil
        query = ""
        withAnimation {
            cameraPosition = .region(MKCoordinateRegion(
                    center: feature.displayCenter,
                    span: MKCoordinateSpan(latitudeDelta: 0.004, longitudeDelta: 0.004)
            ))
        }
    }

    /// 步行路线：MKDirections（.walking）。与原版校内路网 Dijkstra 的差异见文件头。
    private func planWalkingRoute(to feature: CampusFeature, data: CampusMapData) async {
        locationProvider.requestLocation()
        let request = MKDirections.Request()
        if locationProvider.location != nil {
            request.source = MKMapItem.forCurrentLocation()
        } else {
            // 无定位时以校园中心为起点，并在结果中注明
            request.source = MKMapItem(placemark: MKPlacemark(
                    coordinate: CampusGeoMath.wgs84ToGcj02(data.origin).coordinate
            ))
        }
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: feature.displayCenter))
        request.transportType = .walking
        do {
            let response = try await MKDirections(request: request).calculate()
            guard let best = response.routes.first else {
                routeMessage = "未找到步行路线，可尝试外部导航。"
                return
            }
            route = best
            let minutes = max(Int((best.expectedTravelTime / 60).rounded()), 1)
            let originNote = locationProvider.location == nil ? "（以校园中心为起点）" : ""
            routeMessage = "步行约 \(CampusGeoMath.formatDistance(best.distance)) · 约 \(minutes) 分钟\(originNote)"
        } catch {
            routeMessage = "路线规划失败：\(error.localizedDescription)"
        }
    }

    private func openExternal(_ app: ExternalMapApp, feature: CampusFeature) {
        guard let url = app.navigationURL(for: feature) else { return }
        UIApplication.shared.open(url) { success in
            if !success {
                routeMessage = "未能打开\(app.label)，请确认已安装该 App。"
            }
        }
    }

    private func openInAppleMaps(feature: CampusFeature) {
        let item = MKMapItem(placemark: MKPlacemark(coordinate: feature.displayCenter))
        item.name = "新余学院 \(feature.name)"
        item.openInMaps(launchOptions: [
                MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeWalking,
        ])
    }
}
