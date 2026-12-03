#if canImport(AppKit)
import AppKit
import CoreLocation
import Foundation
import QuotaTurtlesCore

/// What the little sky above the nest should show.
enum SkyWeather: String, Sendable {
    case clear, partly, cloudy, fog, rain, snow, thunder

    static func from(wmo code: Int) -> SkyWeather {
        switch code {
        case 0, 1: return .clear
        case 2: return .partly
        case 3: return .cloudy
        case 45, 48: return .fog
        case 51...67, 80...82: return .rain
        case 71...77, 85, 86: return .snow
        case 95...99: return .thunder
        default: return .partly
        }
    }

    var chinese: String { L10n.t(chineseName) }

    var chineseName: String {
        switch self {
        case .clear: return "晴"
        case .partly: return "多云间晴"
        case .cloudy: return "阴"
        case .fog: return "雾"
        case .rain: return "雨"
        case .snow: return "雪"
        case .thunder: return "雷雨"
        }
    }
}

struct SkyState: Equatable, Sendable {
    var weather: SkyWeather = .partly
    var sunrise: Date? = nil
    var sunset: Date? = nil
    var temperature: Double? = nil
    var place = ""
    var known = false          // false until the first successful fetch (offline → time-of-day only)
}

/// Fetches the current weather from Open-Meteo (free, no key) every 30 minutes.
/// Location (automatic, nothing hard-coded):
///   1. city / coordinates typed in Settings
///   2. macOS location (when-in-use permission) + reverse geocoding for the name
///   3. IP geolocation, only as a hint and only if its time zone equals the Mac's (rejects proxy/VPN exits)
///   4. a representative city for the Mac's time zone (labelled 「按时区估计」)
/// Sun / moon / sky timing always use the Mac's clock and time zone.
@MainActor
final class WeatherService: NSObject, CLLocationManagerDelegate {
    private(set) var sky = SkyState()
    private(set) var statusLine = "天气：尚未获取"
    private(set) var sourceLine = ""
    private weak var model: AppModel?
    private var timer: Timer?
    private var task: Task<Void, Never>?
    private let location = CLLocationManager()
    private var systemFix: (CLLocationCoordinate2D, String)?

    init(model: AppModel) {
        self.model = model
        super.init()
        location.delegate = self
        location.desiredAccuracy = kCLLocationAccuracyKilometer
    }

    func start() {
        switch location.authorizationStatus {
        case .notDetermined: location.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorized: location.requestLocation()
        default: break
        }
        refresh()
        let timer = Timer(timeInterval: 30 * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Settings button: ask for permission again / open the privacy pane if it was denied.
    func useSystemLocation() {
        switch location.authorizationStatus {
        case .denied, .restricted:
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
                NSWorkspace.shared.open(url)
            }
        case .notDetermined:
            location.requestWhenInUseAuthorization()
        default:
            location.requestLocation()
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        let coordinate = loc.coordinate
        MainActor.assumeIsolated {
            CLGeocoder().reverseGeocodeLocation(loc) { [weak self] marks, _ in
                let name = marks?.first.map { $0.locality ?? $0.administrativeArea ?? $0.country ?? "" } ?? ""
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let first = self.systemFix == nil
                    self.systemFix = (coordinate, name.isEmpty ? "本机定位" : name)
                    if first { self.refresh() }
                }
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated {
            let status = manager.authorizationStatus
            if status == .authorizedAlways || status == .authorized { manager.requestLocation() }
        }
    }

    func refresh() {
        guard let model, model.config.weatherEnabled else { return }
        task?.cancel()
        let config = model.config
        let logURL = model.supportURL().appendingPathComponent("weather.log")
        let systemFix = self.systemFix.map { (lat: $0.0.latitude, lon: $0.0.longitude, name: $0.1) }
        task = Task { [weak self] in
            let result = await WeatherService.fetch(config: config, systemFix: systemFix)
            guard let self, !Task.isCancelled else { return }
            switch result {
            case let .success(state, source):
                self.sky = state
                let temp = state.temperature.map { String(format: " %.0f°C", $0) } ?? ""
                self.statusLine = "天气：\(state.place) \(state.weather.chinese)\(temp)"
                self.sourceLine = source
            case let .failure(reason):
                self.sky.known = false
                self.statusLine = "天气：获取失败（\(reason)），只按时间显示太阳和月亮"
            }
            let stamp = ISO8601DateFormatter().string(from: Date())
            try? Data((stamp + " " + self.statusLine + " | source=" + self.sourceLine + "\n").utf8).write(to: logURL)
            self.model?.onInterfaceChange?()
        }
    }

    private enum Outcome {
        case success(SkyState, String)
        case failure(String)
    }

    private nonisolated static func geocode(_ name: String) async -> (lat: Double, lon: Double, name: String)? {
        var comps = URLComponents(string: "https://geocoding-api.open-meteo.com/v1/search")!
        let language = Locale.current.language.languageCode?.identifier ?? "en"
        comps.queryItems = [.init(name: "name", value: name), .init(name: "count", value: "1"), .init(name: "language", value: language)]
        guard let url = comps.url, let json = await json(url),
              let first = (json["results"] as? [[String: Any]])?.first,
              let a = first["latitude"] as? Double, let b = first["longitude"] as? Double else { return nil }
        return (a, b, first["name"] as? String ?? name)
    }

    private nonisolated static func json(_ url: URL) async -> [String: Any]? {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("QuotaTurtles", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Representative city per IANA time zone (used only when nothing better is known).
    private nonisolated static let zoneCities: [String: (String, Double, Double)] = [
        "Asia/Shanghai": ("上海", 31.23, 121.47), "Asia/Chongqing": ("重庆", 29.56, 106.55), "Asia/Urumqi": ("乌鲁木齐", 43.83, 87.62),
        "Asia/Hong_Kong": ("香港", 22.32, 114.17), "Asia/Macau": ("澳门", 22.20, 113.55), "Asia/Taipei": ("台北", 25.03, 121.57),
        "Asia/Tokyo": ("東京", 35.68, 139.69), "Asia/Seoul": ("서울", 37.57, 126.98), "Asia/Pyongyang": ("Pyongyang", 39.03, 125.75),
        "Asia/Singapore": ("Singapore", 1.35, 103.82), "Asia/Kuala_Lumpur": ("Kuala Lumpur", 3.14, 101.69), "Asia/Bangkok": ("Bangkok", 13.76, 100.50),
        "Asia/Ho_Chi_Minh": ("Ho Chi Minh City", 10.82, 106.63), "Asia/Saigon": ("Ho Chi Minh City", 10.82, 106.63), "Asia/Jakarta": ("Jakarta", -6.21, 106.85),
        "Asia/Manila": ("Manila", 14.60, 120.98), "Asia/Kolkata": ("Kolkata", 22.57, 88.36), "Asia/Calcutta": ("Kolkata", 22.57, 88.36),
        "Asia/Dhaka": ("Dhaka", 23.81, 90.41), "Asia/Karachi": ("Karachi", 24.86, 67.01), "Asia/Kathmandu": ("Kathmandu", 27.72, 85.32),
        "Asia/Dubai": ("Dubai", 25.20, 55.27), "Asia/Riyadh": ("Riyadh", 24.71, 46.68), "Asia/Tehran": ("Tehran", 35.69, 51.39),
        "Asia/Jerusalem": ("Jerusalem", 31.77, 35.21), "Asia/Tel_Aviv": ("Tel Aviv", 32.09, 34.78), "Asia/Almaty": ("Almaty", 43.24, 76.89),
        "Asia/Tashkent": ("Tashkent", 41.30, 69.24), "Asia/Yangon": ("Yangon", 16.87, 96.20), "Asia/Colombo": ("Colombo", 6.93, 79.86),
        "Asia/Ulaanbaatar": ("Ulaanbaatar", 47.89, 106.91), "Asia/Vladivostok": ("Vladivostok", 43.12, 131.89), "Asia/Novosibirsk": ("Novosibirsk", 55.01, 82.93),
        "Europe/London": ("London", 51.51, -0.13), "Europe/Dublin": ("Dublin", 53.35, -6.26), "Europe/Lisbon": ("Lisbon", 38.72, -9.14),
        "Europe/Paris": ("Paris", 48.86, 2.35), "Europe/Berlin": ("Berlin", 52.52, 13.40), "Europe/Madrid": ("Madrid", 40.42, -3.70),
        "Europe/Rome": ("Rome", 41.90, 12.50), "Europe/Amsterdam": ("Amsterdam", 52.37, 4.90), "Europe/Brussels": ("Brussels", 50.85, 4.35),
        "Europe/Zurich": ("Zurich", 47.38, 8.54), "Europe/Vienna": ("Vienna", 48.21, 16.37), "Europe/Prague": ("Prague", 50.08, 14.44),
        "Europe/Warsaw": ("Warsaw", 52.23, 21.01), "Europe/Stockholm": ("Stockholm", 59.33, 18.07), "Europe/Oslo": ("Oslo", 59.91, 10.75),
        "Europe/Copenhagen": ("Copenhagen", 55.68, 12.57), "Europe/Helsinki": ("Helsinki", 60.17, 24.94), "Europe/Athens": ("Athens", 37.98, 23.73),
        "Europe/Istanbul": ("Istanbul", 41.01, 28.98), "Europe/Kiev": ("Kyiv", 50.45, 30.52), "Europe/Kyiv": ("Kyiv", 50.45, 30.52),
        "Europe/Moscow": ("Moscow", 55.76, 37.62), "Europe/Bucharest": ("Bucharest", 44.43, 26.10), "Europe/Budapest": ("Budapest", 47.50, 19.04),
        "Africa/Cairo": ("Cairo", 30.04, 31.24), "Africa/Lagos": ("Lagos", 6.52, 3.38), "Africa/Nairobi": ("Nairobi", -1.29, 36.82),
        "Africa/Johannesburg": ("Johannesburg", -26.20, 28.05), "Africa/Casablanca": ("Casablanca", 33.57, -7.59),
        "America/New_York": ("New York", 40.71, -74.01), "America/Toronto": ("Toronto", 43.65, -79.38), "America/Chicago": ("Chicago", 41.88, -87.63),
        "America/Denver": ("Denver", 39.74, -104.99), "America/Phoenix": ("Phoenix", 33.45, -112.07), "America/Los_Angeles": ("Los Angeles", 34.05, -118.24),
        "America/Vancouver": ("Vancouver", 49.28, -123.12), "America/Anchorage": ("Anchorage", 61.22, -149.90), "America/Halifax": ("Halifax", 44.65, -63.57),
        "America/Mexico_City": ("Mexico City", 19.43, -99.13), "America/Bogota": ("Bogotá", 4.71, -74.07), "America/Lima": ("Lima", -12.05, -77.04),
        "America/Santiago": ("Santiago", -33.45, -70.67), "America/Sao_Paulo": ("São Paulo", -23.55, -46.63), "America/Argentina/Buenos_Aires": ("Buenos Aires", -34.60, -58.38),
        "America/Caracas": ("Caracas", 10.48, -66.90), "Pacific/Honolulu": ("Honolulu", 21.31, -157.86), "Pacific/Auckland": ("Auckland", -36.85, 174.76),
        "Australia/Sydney": ("Sydney", -33.87, 151.21), "Australia/Melbourne": ("Melbourne", -37.81, 144.96), "Australia/Brisbane": ("Brisbane", -27.47, 153.03),
        "Australia/Perth": ("Perth", -31.95, 115.86), "Australia/Adelaide": ("Adelaide", -34.93, 138.60),
    ]

    private nonisolated static func fetch(config: AppConfig, systemFix: (lat: Double, lon: Double, name: String)?) async -> Outcome {
        var lat: Double?
        var lon: Double?
        var place = ""
        var source = ""
        let zone = TimeZone.current.identifier
        if let a = config.weatherLatitude, let b = config.weatherLongitude {
            lat = a; lon = b
            place = config.weatherCity.isEmpty ? String(format: "%.2f, %.2f", a, b) : config.weatherCity
            source = "settings-coordinates"
        } else if !config.weatherCity.isEmpty {
            if let hit = await geocode(config.weatherCity) {
                lat = hit.lat; lon = hit.lon; place = hit.name; source = "settings-city"
            } else {
                return .failure("找不到城市「\(config.weatherCity)」或网络不通")
            }
        } else if let fix = systemFix {
            lat = fix.lat; lon = fix.lon; place = fix.name; source = "macOS-location"
        } else {
            // IP geolocation only as a hint: accepted only when its time zone equals the Mac's.
            if let json = await json(URL(string: "https://ipwho.is/")!),
               (json["success"] as? Bool) == true,
               let tz = (json["timezone"] as? [String: Any])?["id"] as? String, tz == zone,
               let a = json["latitude"] as? Double, let b = json["longitude"] as? Double {
                lat = a; lon = b; place = json["city"] as? String ?? ""; source = "ip-hint(tz match)"
            }
            if lat == nil {
                if let city = zoneCities[zone] {
                    lat = city.1; lon = city.2; place = (L10n.isEnglish ? (zone.split(separator: "/").last.map { $0.replacingOccurrences(of: "_", with: " ") } ?? city.0) : city.0) + "（按时区估计）"
                } else if let last = zone.split(separator: "/").last.map({ $0.replacingOccurrences(of: "_", with: " ") }),
                          let hit = await geocode(last) {
                    lat = hit.lat; lon = hit.lon; place = hit.name + "（按时区估计）"
                } else {
                    return .failure("无法确定位置：请在设置里填城市或允许 macOS 定位")
                }
                source = "timezone-estimate(\(zone))"
            }
        }
        guard let lat, let lon else { return .failure("没有位置") }
        var comps = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        comps.queryItems = [
            .init(name: "latitude", value: String(lat)), .init(name: "longitude", value: String(lon)),
            .init(name: "current", value: "weather_code,cloud_cover,temperature_2m,is_day"),
            .init(name: "daily", value: "sunrise,sunset"), .init(name: "timezone", value: TimeZone.current.identifier),
            .init(name: "forecast_days", value: "1"),
        ]
        guard let url = comps.url, let json = await json(url),
              let current = json["current"] as? [String: Any],
              let code = current["weather_code"] as? Int else {
            return .failure("离线或 Open-Meteo 不可用")
        }
        var state = SkyState()
        state.weather = SkyWeather.from(wmo: code)
        state.temperature = current["temperature_2m"] as? Double
        state.place = place
        state.known = true
        let offset = json["utc_offset_seconds"] as? Int ?? TimeZone.current.secondsFromGMT()
        let parser = DateFormatter()
        parser.dateFormat = "yyyy-MM-dd'T'HH:mm"
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = TimeZone(secondsFromGMT: offset)
        if let daily = json["daily"] as? [String: Any] {
            state.sunrise = (daily["sunrise"] as? [String])?.first.flatMap { parser.date(from: $0) }
            state.sunset = (daily["sunset"] as? [String])?.first.flatMap { parser.date(from: $0) }
        }
        return .success(state, source)
    }
}
#endif
