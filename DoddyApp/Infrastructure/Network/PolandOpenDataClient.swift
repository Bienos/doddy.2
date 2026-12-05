import DoddyCore
import Foundation

/// IMGW, GIOŚ and NBP's public data, read on this iPhone for the Poland Pack screen and for `get_poland_info`
/// (decision 2026-12-05-poland-pack-by-voice). Every request goes through `AppHTTPTransport` (ephemeral, no
/// redirects, a size limit) to the fixed addresses in `PolandOpenData`; only the city the person chose is in one.
enum PolandPackFetcher {
    static func data(_ url: URL) async throws -> Data {
        let response = try await AppHTTPTransport().send(GatewayHTTPRequest(
            url: url,
            method: "GET",
            headers: ["Accept": "application/json, application/ld+json"],
            body: nil,
            timeout: 12
        ))
        guard response.status == 200 else { throw PolandDataError.unavailable }
        return response.body
    }

    static func weather(_ city: PolandCity) async throws -> PolandWeather {
        try JSONDecoder().decode(PolandWeather.self, from: await data(PolandOpenData.weatherURL(city: city)))
    }

    static func warnings(_ city: PolandCity) async throws -> PolandWarnings {
        try PolandWarnings.parse(await data(PolandOpenData.warningsURL), city: city)
    }

    static func exchangeRates() async -> [PolandExchangeRate] {
        async let eur = exchangeRate("EUR")
        async let usd = exchangeRate("USD")
        async let gbp = exchangeRate("GBP")
        return [await eur, await usd, await gbp].compactMap { $0 }
    }

    private static func exchangeRate(_ code: String) async -> PolandExchangeRate? {
        guard let url = PolandOpenData.exchangeRateURL(code),
              let payload = try? await data(url),
              let result = try? JSONDecoder().decode(PolandExchangeRate.self, from: payload),
              result.latest != nil else { return nil }
        return result
    }

    /// The first of up to five GIOŚ stations in the city that has an index now. Never another city's station, and
    /// never a guessed category.
    static func air(_ city: PolandCity) async -> PolandAirIndex? {
        // The station list is GIOŚ's slowest endpoint (2 requests a minute), so it is kept in memory for 15 minutes.
        guard let listing = try? await PolandStationsCache.shared.current(),
              let stations = try? PolandAirStation.all(in: listing, city: city) else { return nil }
        for station in stations.prefix(5) {
            guard !Task.isCancelled else { return nil }
            if let url = PolandOpenData.airIndexURL(stationID: station.id),
               let payload = try? await data(url),
               let reading = try? PolandAirIndex.parse(payload, station: station.name) {
                return reading
            }
        }
        return nil
    }
}

/// In memory only, shared by the screen and voice.
private actor PolandStationsCache {
    static let shared = PolandStationsCache()
    private var cached: (date: Date, data: Data)?

    func current() async throws -> Data {
        if let cached, Date().timeIntervalSince(cached.date) < 15 * 60 { return cached.data }
        let listing = try await PolandPackFetcher.data(PolandOpenData.airStationsURL)
        cached = (Date(), listing)
        return listing
    }
}

/// `get_poland_info`'s answer: only what the source returned, worded by `PolandVoiceAnswer` in DoddyCore.
enum PolandVoiceReader {
    static func answer(_ request: PolandVoiceRequest, polish: Bool) async -> String {
        let unavailable = PolandVoiceAnswer.unavailable(polish: polish)
        switch request.topic {
        case .weather:
            guard let city = request.city, let reading = try? await PolandPackFetcher.weather(city) else { return unavailable }
            return PolandVoiceAnswer.weather(reading, polish: polish)
        case .warnings:
            guard let city = request.city, let status = try? await PolandPackFetcher.warnings(city) else { return unavailable }
            return PolandVoiceAnswer.warnings(status, city: city, polish: polish)
        case .air:
            guard let city = request.city, let index = await PolandPackFetcher.air(city) else { return unavailable }
            return PolandVoiceAnswer.air(index, city: city, polish: polish)
        case .rates:
            return PolandVoiceAnswer.rates(await PolandPackFetcher.exchangeRates(), polish: polish)
        }
    }
}
