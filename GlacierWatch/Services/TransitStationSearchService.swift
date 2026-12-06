import Foundation
import Combine
import MapKit
import CoreLocation

struct TransitSearchPlace: Identifiable, Equatable {
    let id = UUID()
    let name: String
    let subtitle: String
    let latitude: Double
    let longitude: Double
    let distanceMeters: Double?

    var formattedDistance: String? {
        guard let d = distanceMeters else { return nil }
        if d >= 1000 {
            return String(format: "%.1f km", d / 1000.0)
        }
        return "\(Int(d.rounded())) m"
    }
}

/// 苹果原生 Apple Maps (MapKit / 国内走高德底层数据，完全免费免 API Key) 地铁/公交站点搜索服务
final class TransitStationSearchService: NSObject, ObservableObject {
    @Published var queryText: String = "" {
        didSet { handleQueryChange() }
    }
    @Published var completions: [MKLocalSearchCompletion] = []
    @Published var resolvedResults: [TransitSearchPlace] = []
    @Published var isSearching: Bool = false
    @Published var errorMessage: String?

    private let completer = MKLocalSearchCompleter()
    private var referenceLocation: CLLocation?
    private var activeSearch: MKLocalSearch?

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.pointOfInterest, .address]
    }

    func updateReferenceLocation(_ location: CLLocation?) {
        referenceLocation = location
        if let coord = location?.coordinate {
            completer.region = MKCoordinateRegion(
                center: coord,
                latitudinalMeters: 35_000,
                longitudinalMeters: 35_000
            )
        }
    }

    private func handleQueryChange() {
        let trimmed = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        errorMessage = nil
        if trimmed.isEmpty {
            completions = []
            resolvedResults = []
            completer.queryFragment = ""
            return
        }
        completer.queryFragment = trimmed
    }

    /// 立即用 MKLocalSearch 搜索地铁站/公交站/目的地并拿到精确经纬度
    func searchNow(query: String? = nil) {
        let q = (query ?? queryText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }

        activeSearch?.cancel()
        isSearching = true
        errorMessage = nil

        let req = MKLocalSearch.Request()
        req.naturalLanguageQuery = q
        if let coord = referenceLocation?.coordinate {
            req.region = MKCoordinateRegion(
                center: coord,
                latitudinalMeters: 40_000,
                longitudinalMeters: 40_000
            )
        }

        let search = MKLocalSearch(request: req)
        activeSearch = search
        search.start { [weak self] response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isSearching = false
                if let error {
                    self.errorMessage = "未搜到相关站点：\(error.localizedDescription)"
                    return
                }
                let items = response?.mapItems ?? []
                self.resolvedResults = items.prefix(8).map { item in
                    let coord = item.placemark.coordinate
                    let loc = CLLocation(latitude: coord.latitude, longitude: coord.longitude)
                    let dist = self.referenceLocation?.distance(from: loc)
                    let title = item.name ?? q
                    let sub = item.placemark.title ?? item.placemark.locality ?? "Apple 地图地点"
                    return TransitSearchPlace(
                        name: title,
                        subtitle: sub,
                        latitude: coord.latitude,
                        longitude: coord.longitude,
                        distanceMeters: dist
                    )
                }
                if self.resolvedResults.isEmpty {
                    self.errorMessage = "未找到「\(q)」，可尝试加上“地铁站”或“公交站”"
                }
            }
        }
    }

    /// 解析用户点选的 Apple Maps 自动补全条目
    func resolveCompletion(_ completion: MKLocalSearchCompletion, onResolved: @escaping (TransitSearchPlace) -> Void) {
        activeSearch?.cancel()
        isSearching = true
        errorMessage = nil

        let req = MKLocalSearch.Request(completion: completion)
        let search = MKLocalSearch(request: req)
        activeSearch = search
        search.start { [weak self] response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isSearching = false
                guard error == nil, let item = response?.mapItems.first else {
                    self.searchNow(query: completion.title)
                    return
                }
                let coord = item.placemark.coordinate
                let loc = CLLocation(latitude: coord.latitude, longitude: coord.longitude)
                let dist = self.referenceLocation?.distance(from: loc)
                let place = TransitSearchPlace(
                    name: item.name ?? completion.title,
                    subtitle: completion.subtitle.isEmpty ? (item.placemark.title ?? "") : completion.subtitle,
                    latitude: coord.latitude,
                    longitude: coord.longitude,
                    distanceMeters: dist
                )
                self.resolvedResults = [place]
                onResolved(place)
            }
        }
    }
}

extension TransitStationSearchService: MKLocalSearchCompleterDelegate {
    func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        DispatchQueue.main.async {
            self.completions = Array(completer.results.prefix(6))
        }
    }

    func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        // 忽略输入过程中的取消/限流提示，保留手动搜索兜底
    }
}
