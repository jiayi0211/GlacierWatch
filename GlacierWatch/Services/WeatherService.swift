import Foundation
import CoreLocation

/// 免 API Key 的 Open-Meteo 气象拉取服务（仅在用户触发/定时更新时拉取，不上传账号信息）
final class WeatherService: NSObject, ObservableObject {
    @Published var currentWeather: WeatherSnapshot = .sample
    @Published var isFetching: Bool = false

    private let locationManager = CLLocationManager()
    private var pendingContinuation: CheckedContinuation<CLLocationCoordinate2D?, Never>?

    override init() {
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyKilometer
    }

    func fetchLiveWeather() async -> WeatherSnapshot {
        await MainActor.run { self.isFetching = true }
        defer {
            Task { @MainActor in self.isFetching = false }
        }

        let coord = await requestCurrentCoordinate() ?? CLLocationCoordinate2D(latitude: 39.9042, longitude: 116.4074)
        let cityLabel = await reverseGeocodeCity(coord) ?? "当前位置"

        let urlString = String(
            format: "https://api.open-meteo.com/v1/forecast?latitude=%.4f&longitude=%.4f&current=temperature_2m,apparent_temperature,weather_code,surface_pressure&daily=temperature_2m_max,temperature_2m_min,uv_index_max,precipitation_probability_max,sunrise,sunset&timezone=auto&forecast_days=1",
            coord.latitude,
            coord.longitude
        )

        guard let url = URL(string: urlString) else {
            return currentWeather
        }

        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let decoded = try JSONDecoder().decode(OpenMeteoResponse.self, from: data)
            let code = decoded.current.weatherCode
            let snap = WeatherSnapshot(
                cityName: cityLabel,
                temperatureC: decoded.current.temperature2m,
                minTempC: decoded.daily.temperature2mMin.first ?? (decoded.current.temperature2m - 5),
                maxTempC: decoded.daily.temperature2mMax.first ?? (decoded.current.temperature2m + 4),
                pressureHPa: decoded.current.surfacePressure ?? 1013.0,
                weatherCode: code,
                conditionText: Self.chineseDescription(forWMO: code),
                updatedAt: Date(),
                apparentTempC: decoded.current.apparentTemperature,
                uvIndexMax: decoded.daily.uvIndexMax?.first,
                precipProbability: decoded.daily.precipitationProbabilityMax?.first,
                sunriseText: Self.extractHHMM(decoded.daily.sunrise?.first),
                sunsetText: Self.extractHHMM(decoded.daily.sunset?.first)
            )
            await MainActor.run {
                self.currentWeather = snap
            }
            return snap
        } catch {
            return currentWeather
        }
    }

    private func requestCurrentCoordinate() async -> CLLocationCoordinate2D? {
        if let loc = locationManager.location {
            return loc.coordinate
        }
        return await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                self.pendingContinuation = continuation
                self.locationManager.requestWhenInUseAuthorization()
                self.locationManager.requestLocation()
                DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
                    if let cont = self?.pendingContinuation {
                        self?.pendingContinuation = nil
                        cont.resume(returning: nil)
                    }
                }
            }
        }
    }

    private func reverseGeocodeCity(_ coord: CLLocationCoordinate2D) async -> String? {
        let geocoder = CLGeocoder()
        let location = CLLocation(latitude: coord.latitude, longitude: coord.longitude)
        do {
            let marks = try await geocoder.reverseGeocodeLocation(location)
            return marks.first?.locality ?? marks.first?.administrativeArea
        } catch {
            return nil
        }
    }

    static func extractHHMM(_ iso: String?) -> String? {
        guard let iso, let tIdx = iso.firstIndex(of: "T") else { return nil }
        let after = iso[iso.index(after: tIdx)...]
        return String(after.prefix(5))
    }

    static func chineseDescription(forWMO code: Int) -> String {
        switch code {
        case 0: return "晴"
        case 1, 2: return "多云"
        case 3: return "阴"
        case 45, 48: return "雾"
        case 51...57: return "毛毛雨"
        case 61...67: return "雨"
        case 71...77: return "雪"
        case 80...82: return "阵雨"
        case 95...99: return "雷阵雨"
        default: return "多云"
        }
    }
}

extension WeatherService: CLLocationManagerDelegate {
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        if let cont = pendingContinuation {
            pendingContinuation = nil
            cont.resume(returning: locations.first?.coordinate)
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if let cont = pendingContinuation {
            pendingContinuation = nil
            cont.resume(returning: nil)
        }
    }
}

private struct OpenMeteoResponse: Decodable {
    struct Current: Decodable {
        let temperature2m: Double
        let apparentTemperature: Double?
        let weatherCode: Int
        let surfacePressure: Double?

        enum CodingKeys: String, CodingKey {
            case temperature2m = "temperature_2m"
            case apparentTemperature = "apparent_temperature"
            case weatherCode = "weather_code"
            case surfacePressure = "surface_pressure"
        }
    }

    struct Daily: Decodable {
        let temperature2mMax: [Double]
        let temperature2mMin: [Double]
        let uvIndexMax: [Double]?
        let precipitationProbabilityMax: [Int]?
        let sunrise: [String]?
        let sunset: [String]?

        enum CodingKeys: String, CodingKey {
            case temperature2mMax = "temperature_2m_max"
            case temperature2mMin = "temperature_2m_min"
            case uvIndexMax = "uv_index_max"
            case precipitationProbabilityMax = "precipitation_probability_max"
            case sunrise
            case sunset
        }
    }

    let current: Current
    let daily: Daily
}
