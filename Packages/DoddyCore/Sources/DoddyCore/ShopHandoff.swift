import Foundation

/// "Find me a quiet dishwasher on Allegro" by voice (decision `2026-11-29-doddy-does-more-on-his-own`, step 5): the agent
/// names one shop from `Shops.all` and what to search for, and the shop's own search page opens with that search filled
/// in. Each address is an https universal link, so the shop's app opens when it is installed and the website otherwise.
/// iPhone apps can't tap inside each other: Doddy opens the search; the person looks, chooses, pays and buys there
/// themselves. Nothing is read from the shop, and nothing is bought, ordered or sent. For comparing many shops in the
/// background the agent uses `hand_over_errand` with kind `shopping` instead.
public struct Shop: Identifiable, Equatable, Sendable {
    /// Stable, lower-case.
    public let id: String
    /// The brand's own name. Never translated.
    public let name: String
    /// The shop's published search address, with `{q}` where the URL-encoded search goes.
    let searchTemplate: String

    /// The search page for these words: https, on the shop's own host, the words percent-encoded into the one place
    /// the template names. Nil when the result wouldn't be such an address (it never is for the literals below).
    public func searchURL(for words: String) -> URL? {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        guard let encoded = words.addingPercentEncoding(withAllowedCharacters: allowed),
              let url = URL(string: searchTemplate.replacingOccurrences(of: "{q}", with: encoded)),
              url.scheme == "https", let host = url.host, !host.isEmpty, url.user == nil, url.port == nil
        else { return nil }
        return url
    }
}

public enum Shops {
    /// Shops in Poland with a published search address, in the order the agent's description lists them.
    public static let all: [Shop] = [
        Shop(id: "allegro", name: "Allegro", searchTemplate: "https://allegro.pl/listing?string={q}"),
        Shop(id: "amazon", name: "Amazon", searchTemplate: "https://www.amazon.pl/s?k={q}"),
        Shop(id: "ceneo", name: "Ceneo", searchTemplate: "https://www.ceneo.pl/;szukaj-{q}"),
        Shop(id: "olx", name: "OLX", searchTemplate: "https://www.olx.pl/oferty/q-{q}/"),
        Shop(id: "empik", name: "Empik", searchTemplate: "https://www.empik.com/szukaj/produkt?q={q}"),
        Shop(id: "zalando", name: "Zalando", searchTemplate: "https://www.zalando.pl/katalog/?q={q}"),
    ]

    /// The shop a person named, by its id or name in any case, with spaces, dots and dashes ignored ("allegro.pl",
    /// "Amazon PL"). Nil for anything else: Doddy never guesses between shops.
    public static func named(_ text: String) -> Shop? {
        let key = text.lowercased().filter { $0.isLetter || $0.isNumber }
        guard !key.isEmpty else { return nil }
        let aliases = ["allegropl": "allegro", "amazonpl": "amazon", "ceneopl": "ceneo", "olxpl": "olx", "empikcom": "empik",
                       "zalandopl": "zalando"]
        let id = aliases[key] ?? key
        return all.first { $0.id == id }
    }

    static var names: String { all.map(\.name).joined(separator: ", ") }
}

public struct ShopHandoff: Equatable, Sendable {
    public let shop: Shop
    public let search: String
    public let openURL: URL

    /// The longest search taken.
    public static let searchMaxLength = 80

    public enum Refusal: Error, Equatable, Sendable {
        case missingShop
        case unknownShop(String)
        case missingSearch
        case searchTooLong
        case searchNotOneLine

        /// What the agent hears: short, with what it can do instead.
        public var reason: String {
            switch self {
            case .missingShop: "missing shop; one of: \(Shops.names)"
            case .unknownShop(let name): "Doddy can't open \"\(name)\"; one of: \(Shops.names). To compare other shops, use hand_over_errand with kind 'shopping'"
            case .missingSearch: "missing search: what to look for in the shop, in the user's words"
            case .searchTooLong: "search is longer than \(ShopHandoff.searchMaxLength) characters; give the product in a few words"
            case .searchNotOneLine: "search must be one line of text"
            }
        }
    }

    /// The agent's arguments. A search that isn't one short line is refused rather than cut, so what opens is exactly
    /// what the agent said.
    public static func parse(shop: String?, search: String?) -> Result<ShopHandoff, Refusal> {
        guard let shop = shop?.trimmingCharacters(in: .whitespacesAndNewlines), !shop.isEmpty else { return .failure(.missingShop) }
        guard let found = Shops.named(shop) else { return .failure(.unknownShop(String(shop.prefix(40)))) }
        let words = search?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !words.isEmpty else { return .failure(.missingSearch) }
        guard !words.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return .failure(.searchNotOneLine)
        }
        guard words.count <= searchMaxLength else { return .failure(.searchTooLong) }
        guard let url = found.searchURL(for: words) else { return .failure(.searchNotOneLine) }
        return .success(ShopHandoff(shop: found, search: words, openURL: url))
    }

    /// What the agent hears once the shop opened. "Opened" never means bought.
    public var openedReply: String {
        "opened: \(shop.name) opened on its search. Nothing was bought: the user looks, chooses and pays there themselves. "
            + "Say in one short line that it's open on their screen.\n"
            + ToolData.block([VoiceToolReply.quoted("Search", search)])
    }

    /// What the agent hears when iOS didn't open it.
    public var notOpenedReply: String { VoiceToolReply.notOpened("\(shop.name) didn't open.") + " Nothing was bought." }
}
