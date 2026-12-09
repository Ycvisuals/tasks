import SwiftUI

struct WeatherPlace: Codable, Hashable {
    let id: Int?
    let name: String
    let latitude: Double
    let longitude: Double
    let timezone: String?
    let admin1: String?
    let country: String?

    var isValid: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        (-90...90).contains(latitude) && (-180...180).contains(longitude)
    }

    var area: String {
        [admin1, country].compactMap { $0 }.filter { !$0.isEmpty && $0 != name }.joined(separator: " · ")
    }

    static func legacy(_ id: String?) -> WeatherPlace {
        let previous: (String, Double, Double)
        switch id {
        case "krayot": previous = ("הקריות", 32.833, 35.077)
        case "safed": previous = ("הגליל · צפת", 32.9657, 35.4983)
        case "katzrin": previous = ("הגולן · קצרין", 32.991, 35.690)
        case "netanya": previous = ("נתניה", 32.3215, 34.8532)
        case "telAviv": previous = ("תל אביב", 32.0853, 34.7818)
        case "jerusalem": previous = ("ירושלים", 31.7683, 35.2137)
        case "ashdod": previous = ("אשדוד", 31.8044, 34.6553)
        case "beerSheva": previous = ("באר שבע", 31.252, 34.7915)
        case "eilat": previous = ("אילת", 29.5581, 34.9482)
        default: previous = ("חיפה", 32.794, 34.9896)
        }
        return WeatherPlace(id: nil, name: previous.0, latitude: previous.1, longitude: previous.2,
                            timezone: "Asia/Jerusalem", admin1: nil, country: nil)
    }
}

private func weatherData(host: String, path: String, query: [URLQueryItem]) async throws -> Data {
    var endpoint = URLComponents()
    endpoint.scheme = "https"
    endpoint.host = host
    endpoint.path = path
    endpoint.queryItems = query
    guard let url = endpoint.url else { throw URLError(.badURL) }
    var request = URLRequest(url: url, timeoutInterval: 12)
    request.httpShouldHandleCookies = false
    let (bytes, response) = try await URLSession.shared.data(for: request)
    guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
        throw URLError(.badServerResponse)
    }
    return bytes
}

private struct CurrentWeather: Decodable {
    let time: TimeInterval
    let temperature: Double
    let code: Int?
    let daylight: Int?

    enum CodingKeys: String, CodingKey {
        case time
        case temperature = "temperature_2m"
        case code = "weather_code"
        case daylight = "is_day"
    }

    var condition: (label: String, symbol: String)? { weatherCondition(code, daylight: daylight) }
}

private func weatherCondition(_ code: Int?, daylight: Int?) -> (label: String, symbol: String)? {
    switch code ?? -1 {
    case 0: return ("בהיר", daylight == 0 ? "moon.stars" : "sun.max")
    case 1: return ("בהיר ברובו", daylight == 0 ? "cloud.moon" : "cloud.sun")
    case 2: return ("מעונן חלקית", daylight == 0 ? "cloud.moon" : "cloud.sun")
    case 3: return ("מעונן", "cloud")
    case 45, 48: return ("ערפל", "cloud.fog")
    case 51...57: return ("טפטוף", "cloud.drizzle")
    case 61...67, 80...82: return ("גשם", "cloud.rain")
    case 71...77, 85, 86: return ("שלג", "cloud.snow")
    case 95...99: return ("סופת רעמים", "cloud.bolt.rain")
    default: return nil
    }
}

private struct WeatherResponse: Decodable {
    struct Hours: Decodable {
        let time: [TimeInterval]
        let temperature: [Double?]
        let rainChance: [Int?]?
        let code: [Int?]?
        let daylight: [Int?]?

        enum CodingKeys: String, CodingKey {
            case time
            case temperature = "temperature_2m"
            case rainChance = "precipitation_probability"
            case code = "weather_code"
            case daylight = "is_day"
        }
    }

    struct Point: Identifiable {
        let date: Date
        let temperature: Double
        let rainChance: Int?
        let code: Int?
        let daylight: Int?
        var id: Date { date }
    }

    let current: CurrentWeather
    let hourly: Hours?
    let timezone: String?

    static func fetch(for place: WeatherPlace) async throws -> WeatherResponse {
        let bytes = try await weatherData(host: "api.open-meteo.com", path: "/v1/forecast", query: [
            URLQueryItem(name: "latitude", value: String(place.latitude)),
            URLQueryItem(name: "longitude", value: String(place.longitude)),
            URLQueryItem(name: "current", value: "temperature_2m,weather_code,is_day"),
            URLQueryItem(name: "hourly", value: "temperature_2m,precipitation_probability,weather_code,is_day"),
            URLQueryItem(name: "timeformat", value: "unixtime"),
            URLQueryItem(name: "timezone", value: "auto"),
            URLQueryItem(name: "forecast_days", value: "2")
        ])
        let response = try JSONDecoder().decode(Self.self, from: bytes)
        let age = Date().timeIntervalSince1970 - response.current.time
        guard response.current.temperature.isFinite, (-900...3600).contains(age) else {
            throw URLError(.cannotDecodeContentData)
        }
        return response
    }

    func upcoming(at now: Date, in place: WeatherPlace) -> (label: String, zone: TimeZone, points: [Point], peakRain: Int?)? {
        guard let hourly else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = (timezone ?? place.timezone).flatMap(TimeZone.init(identifier:)) ?? .current
        let later = zip(hourly.time, hourly.temperature).enumerated().compactMap { index, pair -> Point? in
            let date = Date(timeIntervalSince1970: pair.0)
            guard pair.0.isFinite, date > now, date.timeIntervalSince(now) <= 48 * 3600,
                  let temperature = pair.1, temperature.isFinite else { return nil }
            let probability = hourly.rainChance.flatMap { $0.indices.contains(index) ? $0[index] : nil }
            let rainChance = probability.flatMap { (0...100).contains($0) ? $0 : nil }
            let code = hourly.code.flatMap { $0.indices.contains(index) ? $0[index] : nil }
            let daylight = hourly.daylight.flatMap { $0.indices.contains(index) ? $0[index] : nil }
            return Point(date: date, temperature: temperature, rainChance: rainChance, code: code, daylight: daylight)
        }
        guard let first = later.first else { return nil }
        let sameDay = later.filter { calendar.isDate($0.date, inSameDayAs: first.date) }
        let points = stride(from: 0, to: min(sameDay.count, 7), by: 3).map { sameDay[$0] }
        let label = calendar.isDate(first.date, inSameDayAs: now) ? "להמשך היום" : "מחר"
        return (label, calendar.timeZone, points, sameDay.compactMap(\.rainChance).max())
    }
}

private struct WeatherUpdate {
    let place: WeatherPlace
    let forecast: WeatherResponse?
    let checkedAt: Date
    let failed: Bool
}

struct WeatherLine: View {
    let place: WeatherPlace
    @State private var lastUpdate: WeatherUpdate?

    var body: some View {
        let update = lastUpdate.flatMap { $0.place == place ? $0 : nil }
        let weather = update?.forecast?.current
        let isOld = update?.failed == true
        let detail = isOld ? (weather == nil ? "לא זמין כרגע" : "נתון אחרון")
            : weather?.condition?.label ?? (weather == nil ? "ממתין לעדכון" : "")
        let next = isOld ? nil : update?.forecast?.upcoming(at: Date(), in: place)
        Group {
            if let next {
                ViewThatFits(in: .horizontal) {
                    weatherRow(weather, detail: detail, points: next.points[...], zone: next.zone, day: next.label)
                    weatherRow(weather, detail: detail, points: next.points.prefix(2), zone: next.zone, day: next.label)
                    weatherRow(weather, detail: detail, points: next.points.prefix(1), zone: next.zone, day: next.label)
                    weatherRow(weather, detail: detail)
                }
            } else {
                weatherRow(weather, detail: detail)
            }
        }
        .frame(minHeight: 32)
        .padding(.horizontal, 8)
        .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 7))
        .help(weatherHelp(weather, day: next?.label, rain: next?.peakRain))
        .contextMenu {
            Link("נתוני מזג האוויר מ־Open-Meteo", destination: URL(string: "https://open-meteo.com/")!)
            Link("רישיון CC BY 4.0", destination: URL(string: "https://creativecommons.org/licenses/by/4.0/")!)
        }
        .task(id: place) { await refresh(place) }
    }

    private func weatherRow(_ weather: CurrentWeather?, detail: String,
                            points: ArraySlice<WeatherResponse.Point> = [], zone: TimeZone = .current,
                            day: String = "") -> some View {
        let degrees = weather?.temperature.formatted(.number.precision(.fractionLength(0)))
        let spokenCurrent = [degrees.map { $0 + " מעלות" }, detail.isEmpty ? nil : detail]
            .compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: weather?.condition?.symbol ?? "cloud")
                    .boardIconFont(13, weight: .medium).foregroundStyle(boardAccent)
                Text(rtl(place.name)).boardFont(BoardText.caption, weight: .semibold).lineLimit(1)
                if let degrees {
                    Text(degrees + "°").boardFont(BoardText.body, weight: .semibold).monospacedDigit()
                        .fixedSize().environment(\.layoutDirection, .leftToRight)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("מזג אוויר · " + place.name)
            .accessibilityValue(spokenCurrent)
            Spacer(minLength: 2)
            if points.isEmpty {
                if !detail.isEmpty {
                    Text(detail).boardFont(BoardText.caption).foregroundStyle(.secondary)
                        .lineLimit(1).accessibilityHidden(true)
                }
            } else {
                Rectangle().fill(.white.opacity(0.16)).frame(width: 1, height: 14)
                    .accessibilityHidden(true)
                ForEach(points) { point in forecastPoint(point, in: zone, day: day) }
            }
        }.lineLimit(1)
    }

    private func weatherHelp(_ weather: CurrentWeather?, day: String?, rain: Int?) -> String {
        guard let weather else { return "מזג אוויר מ־Open-Meteo" }
        let source = "Open-Meteo · נתוני מודל לשעה \(dateText(Date(timeIntervalSince1970: weather.time)))"
        guard let day, let rain else { return source }
        return source + "\nתחזית \(day) · עד \(rain)% סיכוי למשקעים"
    }

    private func forecastPoint(_ point: WeatherResponse.Point, in zone: TimeZone, day: String) -> some View {
        let clock = hourLabel(point.date, in: zone)
        let degrees = point.temperature.formatted(.number.precision(.fractionLength(0)))
        let condition = weatherCondition(point.code, daylight: point.daylight)
        let rain = point.rainChance.map { "\($0) אחוז סיכוי למשקעים" }
        let description = ["\(day) \(clock)", degrees + " מעלות", condition?.label, rain]
            .compactMap { $0 }.joined(separator: ", ")
        return HStack(spacing: 4) {
            Text(clock).foregroundStyle(.secondary)
            if let condition {
                Image(systemName: condition.symbol).boardIconFont(11, weight: .medium)
                    .foregroundStyle(boardAccent)
            }
            Text(degrees + "°").fontWeight(.semibold)
        }
        .boardFont(BoardText.caption - 1).monospacedDigit().fixedSize()
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(description)
        .help(description)
    }

    private func hourLabel(_ date: Date, in zone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "he_IL")
        formatter.timeZone = zone
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    private func refresh(_ place: WeatherPlace) async {
        if isFixture {
            let name = place.id.map { "weather-\($0).json" } ?? "weather-fixture.json"
            let forecast = (try? Data(contentsOf: root.appendingPathComponent(name)))
                .flatMap { try? JSONDecoder().decode(WeatherResponse.self, from: $0) }
            lastUpdate = WeatherUpdate(place: place, forecast: forecast, checkedAt: Date(), failed: forecast == nil)
            return
        }
        guard !isRendering else { return }
        while !Task.isCancelled {
            let previous = lastUpdate.flatMap { $0.place == place ? $0 : nil }
            if let checkedAt = previous?.checkedAt {
                let delay = 900 - Date().timeIntervalSince(checkedAt)
                if delay > 0 {
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                }
            }
            guard !Task.isCancelled else { return }
            let forecast = try? await WeatherResponse.fetch(for: place)
            guard !Task.isCancelled else { return }
            lastUpdate = WeatherUpdate(place: place, forecast: forecast ?? previous?.forecast,
                                       checkedAt: Date(), failed: forecast == nil)
        }
    }
}

private struct WeatherPlaces: Decodable {
    let results: [WeatherPlace]?

    static func search(_ query: String) async throws -> [WeatherPlace] {
        let bytes: Data
        if isFixture {
            bytes = try Data(contentsOf: root.appendingPathComponent("weather-search.json"))
        } else {
            bytes = try await weatherData(host: "geocoding-api.open-meteo.com", path: "/v1/search", query: [
                .init(name: "name", value: query), .init(name: "count", value: "12"), .init(name: "language", value: "he")
            ])
        }
        let places = try JSONDecoder().decode(Self.self, from: bytes).results ?? []
        var seen = Set<Int>()
        return places.filter { place in
            guard place.isValid, let id = place.id, seen.insert(id).inserted else { return false }
            return !isFixture || place.name.localizedStandardContains(query)
        }
    }
}

struct WeatherPlaceSearch: View {
    let current: WeatherPlace
    let choose: (WeatherPlace) -> Void
    let close: () -> Void
    @State private var query = ""
    @State private var searched = ""
    @State private var results: [WeatherPlace] = []
    @State private var failed = false
    @FocusState private var searchFocused: Bool

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("חפש עיר או יישוב", text: $query).textFieldStyle(.roundedBorder)
                .accessibilityLabel("חפש עיר או יישוב").focused($searchFocused)
            if term.count < 2 {
                Text("אזור נוכחי · " + current.name).foregroundStyle(.secondary)
                Spacer()
            } else if term != searched {
                Text("מחפש…").foregroundStyle(.secondary)
                Spacer()
            } else if failed || results.isEmpty {
                Text(failed ? "החיפוש לא זמין כרגע" : "לא נמצאו מקומות").foregroundStyle(.secondary)
                Spacer()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(results, id: \.id) { place in
                            Button { choose(place) } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(place.name).fontWeight(.semibold)
                                    if !place.area.isEmpty {
                                        Text(place.area).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).boardControlFocus()
                        }
                    }
                }
            }
            HStack {
                Link("נתוני מיקום מ־Open-Meteo ו־GeoNames", destination: URL(string: "https://open-meteo.com/en/docs/geocoding-api#attribution")!)
                    .font(.caption)
                Spacer()
                Button("סגור", action: close).keyboardShortcut(.cancelAction)
            }
        }
        .padding(14).frame(width: 375, height: 285)
        .environment(\.layoutDirection, .rightToLeft)
        .multilineTextAlignment(.leading)
        .onAppear { searchFocused = true }
        .task(id: term) {
            let search = term
            guard (2...120).contains(search.count) else {
                searched = search; results = []; failed = false
                return
            }
            do {
                try await Task.sleep(for: .milliseconds(300))
                let places = try await WeatherPlaces.search(search)
                guard !Task.isCancelled else { return }
                searched = search; results = places; failed = false
            } catch {
                guard !Task.isCancelled else { return }
                searched = search; results = []; failed = true
            }
        }
    }
}
