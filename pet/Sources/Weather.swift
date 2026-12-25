import CoreLocation
import Foundation

/// Where you are, for the weather (you tell her the city once).
enum WeatherPrefs {
    private static let d = UserDefaults.standard
    /// Say today's weather in the morning brief.
    static var on: Bool {
        get { d.object(forKey: "weather.on") as? Bool ?? true }
        set { d.set(newValue, forKey: "weather.on") }
    }
    static var city: String? { d.string(forKey: "weather.city") }
    static var lat: Double { d.double(forKey: "weather.lat") }
    static var lon: Double { d.double(forKey: "weather.lon") }
    static var hasCity: Bool { city != nil && !(lat == 0 && lon == 0) }

    static func store(_ city: String, _ c: CLLocationCoordinate2D) {
        d.set(city, forKey: "weather.city")
        d.set(c.latitude, forKey: "weather.lat")
        d.set(c.longitude, forKey: "weather.lon")
    }
}

/// Today's weather in one sentence, for the morning brief and for her brain.
/// From Open-Meteo: free, no key, no account; only the city's coordinates are
/// sent. Fetched at most every two hours, and only while you use it.
final class Weather {
    static let shared = Weather()

    struct Today {
        let day: String
        let text: String
        let fetched: Date
        let code: Int?
        let temperature: Double?
    }

    private(set) var today: Today?
    private(set) var fetching = false
    private var lastFail: Date?
    private var revision = 0
    private var cityRequest = 0

    /// Today's weather if it has been fetched today.
    func todayLine() -> String? {
        guard WeatherPrefs.on, let t = today, t.day == Life.today() else { return nil }
        return t.text
    }

    func refreshIfStale() {
        guard WeatherPrefs.on, WeatherPrefs.hasCity, !fetching else { return }
        if let t = today, t.day == Life.today(), Date().timeIntervalSince(t.fetched) < 2 * 3600 { return }
        if let f = lastFail, Date().timeIntervalSince(f) < 600 { return }
        refresh()
    }

    func refresh(done: ((String?) -> Void)? = nil) {
        guard WeatherPrefs.hasCity else { done?(nil); return }
        revision += 1
        let request = revision
        fetching = true
        fetch(WeatherPrefs.lat, WeatherPrefs.lon, city: WeatherPrefs.city ?? "") { forecast in
            guard request == self.revision else { done?(nil); return }
            self.fetching = false
            if let forecast {
                self.today = forecast
                self.lastFail = nil
            } else {
                self.lastFail = Date()
            }
            done?(forecast?.text)
        }
    }

    /// The debug channel: a city's weather now, without remembering the city.
    func probe(_ name: String, done: @escaping (String?) -> Void) {
        locate(name) { c in
            guard let c = c else { done(nil); return }
            self.fetch(c.latitude, c.longitude, city: name) { done($0?.text) }
        }
    }

    /// One sentence for that place (on the main thread).
    private func fetch(_ lat: Double, _ lon: Double, city: String, done: @escaping (Today?) -> Void) {
        var c = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        c.queryItems = [
            URLQueryItem(name: "latitude", value: String(format: "%.4f", lat)),
            URLQueryItem(name: "longitude", value: String(format: "%.4f", lon)),
            URLQueryItem(name: "current", value: "temperature_2m,weather_code"),
            URLQueryItem(name: "daily", value: "weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max"),
            URLQueryItem(name: "hourly", value: "precipitation_probability,weather_code"),
            URLQueryItem(name: "timezone", value: "auto"),
            URLQueryItem(name: "forecast_days", value: "1"),
        ]
        var req = URLRequest(url: c.url!)
        req.timeoutInterval = 15
        URLSession.shared.dataTask(with: req) { data, _, _ in
            let forecast = data.flatMap { Self.forecast($0, city: city) }
            DispatchQueue.main.async { done(forecast) }
        }.resume()
    }

    static func forecast(_ data: Data, city: String) -> Today? {
        guard let text = describe(data, city: city) else { return nil }
        let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let current = root?["current"] as? [String: Any]
        return Today(day: Life.today(), text: text, fetched: Date(),
                     code: current?["weather_code"] as? Int, temperature: num(current?["temperature_2m"]))
    }

    /// Finds the city (Apple's geocoder first, then Open-Meteo's) and remembers it.
    func setCity(_ name: String, done: @escaping (Bool) -> Void) {
        let name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(30))
        guard !name.isEmpty else { done(false); return }
        cityRequest += 1
        let request = cityRequest
        locate(name) { c in
            guard request == self.cityRequest else { return }
            if let c = c { self.found(name, c, done) } else { done(false) }
        }
    }

    /// Where a place is (main thread): Apple's geocoder, then Open-Meteo's.
    private func locate(_ name: String, done: @escaping (CLLocationCoordinate2D?) -> Void) {
        CLGeocoder().geocodeAddressString(name) { marks, _ in
            if let loc = marks?.first?.location {
                DispatchQueue.main.async { done(loc.coordinate) }
                return
            }
            self.openMeteoPlace(name) { c in DispatchQueue.main.async { done(c) } }
        }
    }

    private func found(_ name: String, _ c: CLLocationCoordinate2D, _ done: @escaping (Bool) -> Void) {
        WeatherPrefs.store(name, c)
        today = nil
        lastFail = nil
        refresh { _ in done(true) }
    }

    private func openMeteoPlace(_ name: String, done: @escaping (CLLocationCoordinate2D?) -> Void) {
        // Chinese names first; then the same name in pinyin ("杭州" → "hangzhou").
        let pinyin = name.applyingTransform(.mandarinToLatin, reverse: false)?
            .applyingTransform(.stripDiacritics, reverse: false)?
            .replacingOccurrences(of: " ", with: "")
        let tries = [name, pinyin].compactMap { $0 }.filter { !$0.isEmpty }
        func attempt(_ i: Int) {
            guard i < tries.count else { done(nil); return }
            var c = URLComponents(string: "https://geocoding-api.open-meteo.com/v1/search")!
            c.queryItems = [URLQueryItem(name: "name", value: tries[i]), URLQueryItem(name: "count", value: "1"),
                            URLQueryItem(name: "language", value: "zh"), URLQueryItem(name: "format", value: "json")]
            var req = URLRequest(url: c.url!)
            req.timeoutInterval = 12
            URLSession.shared.dataTask(with: req) { data, _, _ in
                if let data = data,
                   let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let r = (j["results"] as? [[String: Any]])?.first,
                   let lat = (r["latitude"] as? NSNumber)?.doubleValue,
                   let lon = (r["longitude"] as? NSNumber)?.doubleValue {
                    done(CLLocationCoordinate2D(latitude: lat, longitude: lon))
                } else {
                    attempt(i + 1)
                }
            }.resume()
        }
        attempt(0)
    }

    // MARK: - one sentence

    static func describe(_ data: Data, city: String) -> String? {
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let daily = j["daily"] as? [String: Any],
              let code = num((daily["weather_code"] as? [Any])?.first).map({ Int($0) }),
              let hi = num((daily["temperature_2m_max"] as? [Any])?.first),
              let lo = num((daily["temperature_2m_min"] as? [Any])?.first) else { return nil }
        var s = "\(city)今天\(name(code))，\(Int(lo.rounded())) 到 \(Int(hi.rounded())) 度"

        // When rain or snow is likely, from now until late evening.
        let hourNow = Calendar.current.component(.hour, from: Date())
        var wet: (hour: Int, chance: Int, snow: Bool)?
        if let hourly = j["hourly"] as? [String: Any],
           let times = hourly["time"] as? [String],
           let chances = hourly["precipitation_probability"] as? [Any] {
            let codes = hourly["weather_code"] as? [Any] ?? []
            for (i, t) in times.enumerated() where i < chances.count {
                guard t.count >= 13, let h = Int(t.dropFirst(11).prefix(2)), h >= hourNow, h <= 22,
                      let p = num(chances[i]).map({ Int($0) }), p >= 50 else { continue }
                let c = i < codes.count ? num(codes[i]).map({ Int($0) }) ?? code : code
                wet = (h, p, isSnow(c))
                break
            }
        }
        if let w = wet {
            let what = w.snow ? "下雪" : "下雨"
            s += w.hour <= hourNow ? "，现在就可能\(what)" : "，\(clock(w.hour))后可能\(what)"
            s += "（\(w.chance)%），记得带伞"
        } else if isWet(code) && hourNow < 12 {
            s += "，记得带伞"
        }
        if lo <= 3 {
            s += "，很冷，多穿点"
        } else if hi - lo >= 10 {
            s += "，早晚温差大"
        }
        if hi >= 33 { s += "，很热，多喝水" }
        return s
    }

    private static func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }

    private static func clock(_ h: Int) -> String {
        switch h {
        case ..<12: return "上午 \(h) 点"
        case 12: return "中午 12 点"
        case 13..<18: return "下午 \(h - 12) 点"
        default: return "晚上 \(h - 12) 点"
        }
    }

    private static func isSnow(_ c: Int) -> Bool { (71...77).contains(c) || c == 85 || c == 86 }
    private static func isWet(_ c: Int) -> Bool { (51...67).contains(c) || (80...82).contains(c) || (95...99).contains(c) || isSnow(c) }

    /// WMO weather codes, as you would say them.
    static func name(_ c: Int) -> String {
        switch c {
        case 0: return "晴"
        case 1: return "晴间多云"
        case 2: return "多云"
        case 3: return "阴"
        case 45, 48: return "有雾"
        case 51, 53, 55: return "有毛毛雨"
        case 56, 57: return "有冻毛毛雨"
        case 61: return "有小雨"
        case 63: return "有中雨"
        case 65: return "有大雨"
        case 66, 67: return "有冻雨"
        case 71: return "有小雪"
        case 73: return "有中雪"
        case 75: return "有大雪"
        case 77: return "有雪粒"
        case 80, 81: return "有阵雨"
        case 82: return "有强阵雨"
        case 85, 86: return "有阵雪"
        case 95: return "有雷阵雨"
        case 96, 97, 99: return "有雷阵雨，可能夹冰雹"
        default: return "天气一般"
        }
    }
}
