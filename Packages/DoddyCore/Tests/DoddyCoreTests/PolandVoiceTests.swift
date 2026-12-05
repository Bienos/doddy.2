import XCTest
@testable import DoddyCore

/// Poland Pack by voice (`get_poland_info`, decision 2026-12-05-poland-pack-by-voice).
final class PolandVoiceTests: XCTestCase {
    private func parse(_ json: String) -> VoiceToolRequest {
        VoiceToolRequest.parse(name: VoiceToolName.getPolandInfo, parametersJSON: Data(json.utf8))
    }

    func testCityFormsAndPolishLetters() {
        XCTAssertEqual(PolishContext.city("Wrocław"), .wroclaw)
        XCTAssertEqual(PolishContext.city("we Wrocławiu"), .wroclaw)
        XCTAssertEqual(PolishContext.city("WROCŁAW"), .wroclaw)
        XCTAssertEqual(PolishContext.city("w Krakowie"), .krakow)
        XCTAssertEqual(PolishContext.city("Wawa"), .warszawa)
        XCTAssertEqual(PolishContext.city("Gdańska"), .gdansk)
        XCTAssertNil(PolishContext.city("Łódź"))
        XCTAssertEqual(PolishContext.topic("Jakość powietrza"), .air)
        XCTAssertEqual(PolishContext.topic("ostrzeżenia"), .warnings)
    }

    func testLocalTopicsNeedANamedCityAndNeverSwapIt() {
        XCTAssertEqual(parse(#"{"topic":"air","city":"Kraków"}"#), .polandInfo(PolandVoiceRequest(topic: .air, city: .krakow)))
        // No city: no silent Warsaw.
        guard case .invalid = parse(#"{"topic":"weather"}"#) else { return XCTFail("a city is needed") }
        guard case .invalid = parse(#"{"topic":"weather","city":"  "}"#) else { return XCTFail("a blank city is no city") }
        // A city outside the five is refused, never read as another one.
        guard case .invalid(_, let reason) = parse(#"{"topic":"warnings","city":"Łódź"}"#) else { return XCTFail("unknown city") }
        XCTAssertTrue(reason.contains("web_search"))
        guard case .invalid = parse(#"{"topic":"horoscope","city":"Gdańsk"}"#) else { return XCTFail("unknown topic") }
        guard case .invalid = parse(#"{}"#) else { return XCTFail("missing topic") }
    }

    func testRatesNeedNoCityAndDropOne() {
        XCTAssertEqual(parse(#"{"topic":"rates"}"#), .polandInfo(PolandVoiceRequest(topic: .rates, city: nil)))
        XCTAssertEqual(parse(#"{"topic":"kursy","city":"Poznań"}"#), .polandInfo(PolandVoiceRequest(topic: .rates, city: nil)))
    }

    func testRunsAtOnceAsAPublicLookUpAndWhereEverythingElseAllows() {
        let request = VoiceToolRequest.polandInfo(PolandVoiceRequest(topic: .rates, city: nil))
        XCTAssertTrue(AskFirst.publicLookups.contains(VoiceToolName.getPolandInfo))
        XCTAssertEqual(CarProfile.decision(for: request), .run)
        XCTAssertTrue(ConnectionPause.applies(to: request))
        XCTAssertTrue(ProtectedDataPolicy.allows(tool: VoiceToolName.getPolandInfo, protectedDataAvailable: false, appLockOn: true))
    }

    func testWeatherAnswerSaysSourceStationTimeAndKeepsMissingValuesOut() throws {
        let json = #"{"stacja":"Kraków","data_pomiaru":"2026-12-05","godzina_pomiaru":"14","temperatura":"3.4","predkosc_wiatru":"2","wilgotnosc_wzgledna":"81.2","suma_opadu":null}"#
        let weather = try JSONDecoder().decode(PolandWeather.self, from: Data(json.utf8))
        let answer = PolandVoiceAnswer.weather(weather, polish: true)
        XCTAssertTrue(answer.contains("IMGW-PIB"))
        XCTAssertTrue(answer.contains("Kraków (2026-12-05 14:00): 3.4 °C"))
        XCTAssertTrue(answer.contains("wiatr 2.0 m/s"))
        XCTAssertFalse(answer.contains("opady"), "missing rain is left out, not read as zero")
        XCTAssertTrue(answer.contains("nie prognoza"))
    }

    func testWarningsAnswerNeverTurnsAnUnmatchedListIntoAllClear() {
        let english = PolandVoiceAnswer.warnings(.locationNotVerified, city: .gdansk, polish: false)
        XCTAssertTrue(english.contains("none names Gdańsk"))
        XCTAssertFalse(english.lowercased().contains("no weather warnings"))
        XCTAssertTrue(PolandVoiceAnswer.warnings(.noWarningsInPoland, city: .gdansk, polish: true).contains("żadnych ostrzeżeń"))
    }

    func testRatesAnswerSaysTheyAreNotBankRatesAndEmptyIsUnavailable() throws {
        let json = #"{"code":"EUR","rates":[{"effectiveDate":"2026-12-04","mid":4.2156}]}"#
        let rate = try JSONDecoder().decode(PolandExchangeRate.self, from: Data(json.utf8))
        let answer = PolandVoiceAnswer.rates([rate], polish: true)
        XCTAssertTrue(answer.contains("1 EUR = 4.2156 PLN (2026-12-04)"))
        XCTAssertTrue(answer.contains("nie są kursy kupna"))
        XCTAssertEqual(PolandVoiceAnswer.rates([], polish: false), PolandVoiceAnswer.unavailable(polish: false))
    }

    func testAirAnswerIsOneStationNotTheCity() {
        let answer = PolandVoiceAnswer.air(PolandAirIndex(category: "Dobry", value: 1, station: "Kraków, Aleja Krasińskiego"), city: .krakow, polish: false)
        XCTAssertTrue(answer.contains("GIOŚ, station Kraków, Aleja Krasińskiego (Kraków): Dobry"))
        XCTAssertTrue(answer.contains("not a city average"))
    }
}
