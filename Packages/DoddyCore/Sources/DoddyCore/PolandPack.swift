import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Poland Pack: official read-only data only. No app login, personal data, or payments.
public enum PolandCity: String, CaseIterable, Identifiable, Sendable {
    case warszawa, krakow, gdansk, wroclaw, poznan

    public var id: String { rawValue }
    public var name: String {
        switch self {
        case .warszawa: "Warszawa"
        case .krakow: "Kraków"
        case .gdansk: "Gdańsk"
        case .wroclaw: "Wrocław"
        case .poznan: "Poznań"
        }
    }
    public var synopStation: String { rawValue }
    /// County-level TERYT prefix. A province-wide alert is not assumed to apply locally.
    public var countyTERYT: String {
        switch self {
        case .warszawa: "1465"
        case .krakow: "1261"
        case .gdansk: "2261"
        case .wroclaw: "0264"
        case .poznan: "3064"
        }
    }
}

public struct PolandWeather: Decodable, Sendable, Equatable {
    public let station: String
    public let date: String
    public let hour: String
    public let temperature: String?
    public let windMetersPerSecond: String?
    public let humidityPercent: String?
    public let precipitationMillimeters: String?

    enum CodingKeys: String, CodingKey {
        case station = "stacja", date = "data_pomiaru", hour = "godzina_pomiaru"
        case temperature = "temperatura"
        case windMetersPerSecond = "predkosc_wiatru"
        case humidityPercent = "wilgotnosc_wzgledna"
        case precipitationMillimeters = "suma_opadu"
    }

    public var observedAt: String { "\(date) \(hour):00" }
    /// A measurement, not a forecast; missing values never become zero.
    public var temperatureCelsius: Double? { Self.value(temperature) }
    public var wind: Double? { Self.value(windMetersPerSecond) }
    public var humidity: Double? { Self.value(humidityPercent) }
    public var precipitation: Double? { Self.value(precipitationMillimeters) }

    private static func value(_ raw: String?) -> Double? {
        guard let raw, let number = Double(raw.replacingOccurrences(of: ",", with: ".")), number.isFinite else { return nil }
        return number
    }
}

public struct PolandWeatherWarning: Decodable, Equatable, Sendable {
    public let event: String
    public let level: String?
    public let text: String?
    public let validFrom: String?
    public let validTo: String?
    public let counties: [String]

    enum CodingKeys: String, CodingKey {
        case event = "nazwa_zdarzenia", level = "stopien", text = "tresc"
        case validFrom = "obowiazuje_od", validTo = "obowiazuje_do", counties = "teryt"
    }

    public init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        event = (try? box.decode(String.self, forKey: .event)) ?? "Ostrzeżenie IMGW"
        level = try? box.decode(String.self, forKey: .level)
        text = try? box.decode(String.self, forKey: .text)
        validFrom = try? box.decode(String.self, forKey: .validFrom)
        validTo = try? box.decode(String.self, forKey: .validTo)
        counties = (try? box.decode([String].self, forKey: .counties)) ?? []
    }
}

public enum PolandWarnings: Sendable, Equatable {
    case noWarningsInPoland
    case matching([PolandWeatherWarning])
    /// Never infer 'no local warning' if the publisher supplied no location identifiers.
    case locationNotVerified

    public static func parse(_ data: Data, city: PolandCity) throws -> PolandWarnings {
        if let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
           let message = object["message"] as? String,
           message.lowercased().contains("brak ostrzeżeń") { return .noWarningsInPoland }
        let warnings = try JSONDecoder().decode([PolandWeatherWarning].self, from: data)
        guard !warnings.isEmpty else { return .noWarningsInPoland }
        let found = warnings.filter { item in
            item.counties.contains { $0 == city.countyTERYT || $0.hasPrefix(city.countyTERYT) }
        }
        return found.isEmpty ? .locationNotVerified : .matching(found)
    }
}

public struct PolandAirStation: Sendable, Equatable {
    public let id: Int
    public let city: String
    public let name: String

    public static func find(in data: Data, city: PolandCity) throws -> PolandAirStation? {
        try all(in: data, city: city).first
    }

    /// More than one GIOŚ station may be present in a city. Some have no current AQI.
    public static func all(in data: Data, city: PolandCity) throws -> [PolandAirStation] {
        guard let response = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let stations = response["Lista stacji pomiarowych"] as? [[String: Any]] else {
            throw PolandDataError.invalidResponse
        }
        // Exact city name; never silently show an unrelated station as local air quality.
        return stations.compactMap { record -> PolandAirStation? in
            guard let id = record["Identyfikator stacji"] as? Int,
                  let stationCity = record["Nazwa miasta"] as? String,
                  let title = record["Nazwa stacji"] as? String,
                  stationCity.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "pl_PL"))
                    == city.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "pl_PL"))
            else { return nil }
            return PolandAirStation(id: id, city: stationCity, name: title)
        }
    }
}

public struct PolandAirIndex: Sendable, Equatable {
    public let category: String
    public let value: Int
    public let station: String

    public static func parse(_ data: Data, station: String) throws -> PolandAirIndex? {
        guard let response = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let index = response["AqIndex"] as? [String: Any] else {
            throw PolandDataError.invalidResponse
        }
        guard let category = index["Nazwa kategorii indeksu"] as? String,
              let number = index["Wartość indeksu"] as? Int,
              (0...5).contains(number),
              !category.lowercased().contains("brak indeksu") else { return nil }
        return PolandAirIndex(category: category, value: number, station: station)
    }
}

public struct PolandExchangeRate: Decodable, Equatable, Sendable {
    public struct Entry: Decodable, Equatable, Sendable {
        public let effectiveDate: String
        public let mid: Double
    }
    public let code: String
    public let rates: [Entry]

    public var latest: Entry? {
        guard let value = rates.first, value.mid.isFinite, value.mid > 0 else { return nil }
        return value
    }
    public func pln(for amount: Double) -> Double? {
        guard amount.isFinite, amount > 0, amount <= 1_000_000, let entry = latest else { return nil }
        return (amount * entry.mid * 100).rounded() / 100
    }
}

public enum PolandDataError: Error, Equatable {
    case invalidResponse
    case unavailable
    case tooLarge
}

/// A tracking handoff is not parcel-account access and does not claim shipment status.
public enum PolandParcel {
    public static func trackingURL(number: String) -> URL? {
        let clean = number.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count == 24, clean.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        var link = URLComponents(string: "https://inpost.pl/sledzenie-przesylek")!
        link.queryItems = [URLQueryItem(name: "number", value: clean)]
        return link.url
    }
    public static let lockerFinder = URL(string: "https://inpost.pl/znajdz-paczkomat")!
}

/// Fixed allowlisted endpoints. The device sends only a manually selected city, never GPS coordinates.
public enum PolandOpenData {
    public static func weatherURL(city: PolandCity) -> URL {
        URL(string: "https://danepubliczne.imgw.pl/api/data/synop/station/\(city.synopStation)")!
    }
    public static let warningsURL = URL(string: "https://danepubliczne.imgw.pl/api/data/warningsmeteo")!
    public static let airStationsURL = URL(string: "https://api.gios.gov.pl/pjp-api/v1/rest/station/findAll?page=0&size=500")!
    public static func airIndexURL(stationID: Int) -> URL? {
        guard (1...1000000).contains(stationID) else { return nil }
        return URL(string: "https://api.gios.gov.pl/pjp-api/v1/rest/aqindex/getIndex/\(stationID)")
    }
    public static func exchangeRateURL(_ currency: String) -> URL? {
        let normalized = currency.uppercased()
        guard ["EUR", "USD", "GBP"].contains(normalized) else { return nil }
        return URL(string: "https://api.nbp.pl/api/exchangerates/rates/a/\(normalized.lowercased())/?format=json")
    }
}

// MARK: - Poland Pack by voice (`get_poland_info`)

/// The few Polish words the voice tool needs to read a topic and a city. A city is never chosen from GPS, and an
/// unknown one is never swapped for another.
public enum PolishContext {
    public static func normalised(_ text: String) -> String {
        // Foundation's diacritic folding leaves Polish Ł/ł as it is.
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "pl_PL"))
            .lowercased()
            .replacingOccurrences(of: "ł", with: "l")
    }

    public static func city(_ text: String) -> PolandCity? {
        switch normalised(text).replacingOccurrences(of: "-", with: "").replacingOccurrences(of: " ", with: "") {
        case "warszawa", "warszawie", "warszawy", "wwarszawie", "warsaw", "wawa", "wwa": .warszawa
        case "krakow", "krakowie", "krakowa", "wkrakowie", "cracow", "krk": .krakow
        case "gdansk", "gdansku", "gdanska", "wgdansku": .gdansk
        case "wroclaw", "wroclawiu", "wroclawia", "wewroclawiu", "wro": .wroclaw
        case "poznan", "poznaniu", "poznania", "wpoznaniu", "poz": .poznan
        default: nil
        }
    }

    public static func topic(_ text: String) -> PolandInfoTopic? {
        switch normalised(text) {
        case "weather", "pogoda", "temperatura", "wiatr": .weather
        case "warnings", "warning", "ostrzezenia", "ostrzezenie", "alerty", "burze": .warnings
        case "air", "powietrze", "jakosc powietrza", "smog": .air
        case "rates", "kursy", "waluty", "kurs", "nbp": .rates
        default: nil
        }
    }
}

public enum PolandInfoTopic: String, Equatable, Sendable, CaseIterable {
    case weather, warnings, air, rates
}

/// One `get_poland_info` call: a topic, and for the local topics the city the person named.
public struct PolandVoiceRequest: Equatable, Sendable {
    public let topic: PolandInfoTopic
    public let city: PolandCity?

    /// Nil when the topic is unknown, when a local topic has no city, or when the city isn't one of the five:
    /// no silent Warsaw, and never another city in its place.
    public init?(topic: String, city: String?) {
        guard let parsed = PolishContext.topic(topic) else { return nil }
        let said = city?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let selected = said.isEmpty ? nil : PolishContext.city(said)
        if parsed == .rates {
            self.init(topic: .rates, city: nil)
            return
        }
        guard let selected else { return nil }
        self.init(topic: parsed, city: selected)
    }

    public init(topic: PolandInfoTopic, city: PolandCity?) {
        self.topic = topic
        self.city = topic == .rates ? nil : city
    }

    /// The source, for the activity log and "What Doddy did".
    public var label: String {
        switch topic {
        case .weather: "IMGW weather"
        case .warnings: "IMGW warnings"
        case .air: "GIOŚ air quality"
        case .rates: "NBP rates"
        }
    }
}

/// What the agent is told, built only from what the publisher returned: the source, the station and the time, and
/// an honest "no data" when the source gave none. Nothing is filled in.
public enum PolandVoiceAnswer {
    public static func unavailable(polish: Bool) -> String {
        polish ? "Oficjalne źródło nie zwróciło teraz danych, które da się sprawdzić. Powiedz to i nie zgaduj wyniku."
            : "The official source returned no data that can be checked right now. Say so and don't guess a result."
    }

    public static func weather(_ measurement: PolandWeather, polish: Bool) -> String {
        let temperature = measurement.temperatureCelsius.map { number(1, $0) + " °C" } ?? (polish ? "brak pomiaru temperatury" : "no temperature reading")
        let parts = [
            measurement.wind.map { (polish ? "wiatr " : "wind ") + number(1, $0) + " m/s" },
            measurement.precipitation.map { (polish ? "opady " : "rain ") + number(1, $0) + " mm" },
        ].compactMap { $0 }
        return (polish ? "IMGW-PIB, pomiar ze stacji " : "IMGW-PIB, reading at the station ")
            + measurement.station + " (" + measurement.observedAt + "): " + temperature
            + (parts.isEmpty ? "" : "; " + parts.joined(separator: "; "))
            + (polish ? ". To pomiar, nie prognoza." : ". This is a measurement, not a forecast.")
    }

    public static func warnings(_ status: PolandWarnings, city: PolandCity, polish: Bool) -> String {
        switch status {
        case .noWarningsInPoland:
            return polish ? "IMGW nie podaje teraz żadnych ostrzeżeń meteorologicznych w Polsce."
                : "IMGW reports no weather warnings in Poland right now."
        case .locationNotVerified:
            return polish
                ? "IMGW ma teraz ostrzeżenia, ale żadne nie wymienia powiatu \(city.name). Szczegóły na meteo.imgw.pl."
                : "IMGW has warnings out now, but none names \(city.name)'s county. Details at meteo.imgw.pl."
        case .matching(let items):
            let summary = items.prefix(3).map { alert in
                alert.event
                    + (alert.level.map { polish ? " (stopień \($0))" : " (level \($0))" } ?? "")
                    + (alert.validTo.map { polish ? " do \($0)" : " until \($0)" } ?? "")
            }.joined(separator: "; ")
            return "IMGW, \(city.name): \(summary). " + (polish ? "Szczegóły na meteo.imgw.pl." : "Details at meteo.imgw.pl.")
        }
    }

    public static func air(_ index: PolandAirIndex, city: PolandCity, polish: Bool) -> String {
        (polish ? "GIOŚ, stacja " : "GIOŚ, station ") + index.station + " (\(city.name)): " + index.category + ". "
            + (polish ? "To indeks z jednej stacji, nie średnia dla miasta." : "This is one station's index, not a city average.")
    }

    public static func rates(_ rates: [PolandExchangeRate], polish: Bool) -> String {
        let values = rates.compactMap { rate -> String? in
            guard let latest = rate.latest else { return nil }
            return "1 \(rate.code) = \(number(4, latest.mid)) PLN (\(latest.effectiveDate))"
        }
        guard !values.isEmpty else { return unavailable(polish: polish) }
        return (polish ? "Średnie kursy NBP: " : "NBP average rates: ") + values.joined(separator: "; ") + ". "
            + (polish ? "To nie są kursy kupna ani sprzedaży w banku." : "These are not a bank's buying or selling rates.")
    }

    /// A dot, whatever the iPhone's region: the agent reads the number out in the conversation's language.
    private static func number(_ digits: Int, _ value: Double) -> String {
        String(format: "%.\(digits)f", locale: Locale(identifier: "en_US_POSIX"), value)
    }
}
