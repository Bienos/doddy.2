import Foundation

/// Settings → What leaves this iPhone (docs/design/SETTINGS_AND_CONNECTIONS.md §6): one row per
/// place data can go, built from the user's current settings, so the screen changes when a
/// switch does. The wording restates the Privacy paragraph in SettingsView row by row; change
/// both together.
public struct DataFlowState: Equatable, Sendable {
    public var rememberConversations: Bool
    public var shareProfileWithVoice: Bool
    public var tokenServerSet: Bool
    /// Device connections switched on in Settings → Connections.
    public var connectionsOn: Set<VoiceConnection>
    public var pauseAll: Bool
    /// The app is using Doddy's server (ADR-721): it has an address for it (the built-in one; in a
    /// development build also one typed in Settings) and has signed in there, or made the device ID
    /// that signs in. Until then nothing has been sent. Since ADR-563 the phone signs itself in, so
    /// this is true for an ordinary user once an online feature has been used, with no address typed.
    /// The server is behind web search, the online accounts, Connected Apps and "Doddy on the web".
    public var doddyServerSet: Bool
    public var askDoddyOn: Bool
    public var askDoddyUsesNotes: Bool
    /// A Doddy messaging server address is set (notifications, texts, calls, news; ADR-139).
    public var messagingServerSet: Bool
    /// The user turned Doddy's notifications on.
    public var pushOn: Bool
    /// The user turned on the server copy of their notes for phone calls.
    public var memoryCopyOn: Bool
    /// Texts the user sends Doddy's number are kept as notes (ADR-753), as the server last said. No model reads them.
    public var textsToDoddyOn: Bool
    /// The user chose to keep notes, and conversations, as text on Doddy's server so the web can show them
    /// and answer questions about them (ADR-603). Both off by default.
    public var webNotesKept: Bool
    public var webConversationsKept: Bool
    /// The morning check-in is on (ADR-220).
    public var morningCheckInOn: Bool
    /// Siri may read saved notes aloud (ADR-248).
    public var siriReadsNotes: Bool
    /// Lists shared through iCloud, by this user or with them (ADR-263).
    public var sharedLists: Int
    /// Settings → What I've learned → "Use in voice conversations" (ADR-440).
    public var learnedSharedWithVoice: Bool
    /// Who writes the daily news on the messaging server, as it reported it
    /// (`NewsSettings.Available.writerProvider`: "anthropic" or "openai"). Nil until it is known.
    public var newsWriterProvider: String?
    /// The person saved their own inFakt key in this iPhone's Keychain (ADR-640).
    public var inFaktKeySaved: Bool
    /// "Remember what we talked about" is on and the person let Doddy's server write recaps this iPhone can't
    /// (decision 2026-11-09-conversation-recaps).
    public var recapsOnServer: Bool
    /// "Remember what we talked about" is on, so the messaging server writes a recap of each call to and from
    /// Doddy's phone line from what ElevenLabs sends it after the call (decision 2026-11-09-conversation-recaps).
    public var phoneRecapsOn: Bool
    /// Logbook's switch, `LogbookModel.isOn`: on unless the person turned it off in Settings › Doddy on the web
    /// (decision 2026-11-09-usage-counts-on-by-default). The only analytics the app has.
    public var logbookOn: Bool
    /// This build has Doddy accounts set up (decision 2026-11-08-required-account): everyone signs in with Apple or
    /// Google through Supabase before using Doddy.
    public var doddyAccountsSet: Bool

    public init(
        rememberConversations: Bool, shareProfileWithVoice: Bool, tokenServerSet: Bool,
        connectionsOn: Set<VoiceConnection>, pauseAll: Bool, doddyServerSet: Bool,
        askDoddyOn: Bool, askDoddyUsesNotes: Bool,
        messagingServerSet: Bool = false, pushOn: Bool = false, memoryCopyOn: Bool = false,
        morningCheckInOn: Bool = false,
        siriReadsNotes: Bool = false, sharedLists: Int = 0,
        learnedSharedWithVoice: Bool = false,
        newsWriterProvider: String? = nil,
        webNotesKept: Bool = false, webConversationsKept: Bool = false,
        inFaktKeySaved: Bool = false,
        textsToDoddyOn: Bool = false,
        recapsOnServer: Bool = false,
        phoneRecapsOn: Bool = false,
        logbookOn: Bool = true,
        doddyAccountsSet: Bool = false
    ) {
        self.logbookOn = logbookOn
        self.doddyAccountsSet = doddyAccountsSet
        self.recapsOnServer = recapsOnServer
        self.phoneRecapsOn = phoneRecapsOn
        self.textsToDoddyOn = textsToDoddyOn
        self.inFaktKeySaved = inFaktKeySaved
        self.webNotesKept = webNotesKept
        self.webConversationsKept = webConversationsKept
        self.learnedSharedWithVoice = learnedSharedWithVoice
        self.newsWriterProvider = newsWriterProvider
        self.morningCheckInOn = morningCheckInOn
        self.sharedLists = sharedLists
        self.rememberConversations = rememberConversations
        self.shareProfileWithVoice = shareProfileWithVoice
        self.tokenServerSet = tokenServerSet
        self.connectionsOn = connectionsOn
        self.pauseAll = pauseAll
        self.doddyServerSet = doddyServerSet
        self.askDoddyOn = askDoddyOn
        self.askDoddyUsesNotes = askDoddyUsesNotes
        self.messagingServerSet = messagingServerSet
        self.pushOn = pushOn
        self.memoryCopyOn = memoryCopyOn
        self.siriReadsNotes = siriReadsNotes
    }
}

public struct DataFlowRow: Equatable, Identifiable, Sendable {
    public let id: String
    /// Where it goes, e.g. "ElevenLabs (Doddy's voice)".
    public let destination: String
    /// What goes there, in plain words.
    public let what: String
    public let when: String
    /// True when the current settings let data go there.
    public let isActive: Bool
    /// Extra fact, or why it is off right now.
    public let note: String?
}

public enum DataFlow {
    public static func rows(_ state: DataFlowState) -> [DataFlowRow] {
        let apps = state.pauseAll ? [] : state.connectionsOn
        var voice = ["your voice", "the conversation", "your saved notes", "your list names (items only when Doddy reads or changes a list)", "your personality settings"]
        if state.rememberConversations { voice.append("your last few conversations") }
        if state.morningCheckInOn { voice.append("today's Doddy reminders (not those of notes you mark Private) and lists with things left, when you talk through the morning check-in") }
        if state.shareProfileWithVoice { voice.append("your introduction answers") }
        if state.learnedSharedWithVoice { voice.append("the facts and routines you confirmed under What I've learned") }
        if !apps.isEmpty { voice.append("calendar entries, reminders, contact names and birthdays (day and month) or drafts Doddy uses (\(names(apps)))") }
        if state.doddyServerSet && !state.pauseAll { voice.append("results from your online accounts that Doddy uses") }

        var messaging = ["an anonymous account token"]
        if state.pushOn { messaging.append("this iPhone's notification token") }
        messaging.append("your phone number, only if you confirm it with a code for texts or calls")
        messaging.append("the news topics and feeds you pick, if you turn on daily news")
        // ADR-656: the follows go with each request to the feed and are not stored there.
        messaging.append("the topics, words and own feed addresses you follow, each time you open or refresh On my radar (the server keeps none of them)")
        // Decision 2026-11-10-radar-alerts: only a follow the person let the server check is kept there.
        messaging.append("a follow you let Doddy's server check for you, only that one: its name, words or feed address, the words to look out for, how and when to tell you, and your time zone, kept with the stories it found (14 days) until you turn checking off")
        if state.memoryCopyOn { messaging.append("a copy of your saved notes, for phone calls with Doddy") }
        if state.textsToDoddyOn { messaging.append("the texts you send Doddy's number, kept as notes until you save or discard them") }

        // The server can use either provider (ADR-197); name one only when the server said which.
        let writer = switch state.newsWriterProvider {
        case "anthropic": "Anthropic"
        case "openai": "OpenAI"
        default: "Anthropic or OpenAI, as the server is set up"
        }

        var webKept: [String] = []
        if state.webNotesKept { webKept.append("a copy of your saved notes (not private ones), as text") }
        if state.webConversationsKept { webKept.append("the text of your conversations (not private ones), never audio") }

        var ask = "Typed questions, with a photo or file you attach to one (not kept)"
        if state.askDoddyUsesNotes { ask += ", and the saved notes that match them" }

        return [
            DataFlowRow(
                id: "elevenlabs", destination: "ElevenLabs (Doddy's voice)",
                what: sentence(voice),
                when: "Only while a conversation is open.",
                isActive: true,
                note: "ElevenLabs keeps a recording and transcript of each conversation. Notes you mark Private are never sent."),
            DataFlowRow(
                id: "translator", destination: "ElevenLabs (translator mode)",
                what: "The other person's voice too, and everything said while translating. Opened from Translate on Home, your notes, conversations and profile aren't sent. Started in a conversation, what Doddy already had in it stays there, and he is told never to repeat it to them.",
                when: "Only while translator mode is on.", isActive: true,
                note: "Listen only hears whoever is near you. Nothing of it is kept on this iPhone unless you tap Copy or Save within 5 minutes of the end."),
            DataFlowRow(
                id: "backup", destination: "Where you save a backup file",
                what: "Your notes, lists, photos, voice memos, time reminders and About you answers, locked with your passphrase.",
                when: "Only when you make a backup file and choose where to save it.", isActive: true,
                note: "Doddy has no copy of the passphrase or the file. Without the passphrase nobody can open it."),
            DataFlowRow(
                id: "iCloudSharing", destination: "Your iCloud (Apple) and the people you share lists with",
                what: "The name and items of each list you share or joined, and every change to them; a reminder's place only if you tap Share this place.",
                when: "While a list is shared.", isActive: state.sharedLists > 0,
                note: state.sharedLists > 0
                    ? "Only the lists you chose. Stop sharing deletes the copy in your iCloud; Leave takes you off someone else's list."
                    : "No list is shared, so nothing goes there."),
            DataFlowRow(
                id: "lookups", destination: "Open-Meteo and Wikipedia",
                what: "A place name and its coordinates; search words.",
                when: "Only when you ask about the weather or a fact.", isActive: true,
                note: "ElevenLabs makes these requests for Doddy; this app doesn't contact them."),
            DataFlowRow(
                id: "exchangeRates", destination: "European Central Bank (exchange rates)",
                what: "Nothing about you: the app downloads the ECB's public daily rates file.",
                when: "When you ask Doddy to convert money, at most every six hours.", isActive: !state.pauseAll,
                note: state.pauseAll ? "Connections are paused, so the rates aren't fetched." : "The amount and currencies stay on this iPhone; the conversion is worked out here."),
            // Shopping list+ (ADR-631): a scanned product's barcode, asked by this iPhone.
            DataFlowRow(
                id: "openFoodFacts", destination: "Open Food Facts (product barcodes)",
                what: "Only the barcode number of a product you scan on a list; nothing about you.",
                when: "Only when you scan a barcode on a list, at most 10 a minute.", isActive: !state.pauseAll,
                note: state.pauseAll ? "Connections are paused, so barcodes aren't looked up." : "The photo stays on this iPhone and isn't kept; the barcode is read here. Nothing is added until you tap Add."),
            // Parcels (ADR-641): a tracking number you add, asked by this iPhone at InPost's public address.
            DataFlowRow(
                id: "inPost", destination: "InPost (parcel status)",
                what: "Only the parcel number you add to Przesyłki or tap Refresh on. No account, no key, nothing else about you.",
                when: "Only when you add a parcel or tap Refresh, at most 20 a minute.", isActive: !state.pauseAll,
                note: state.pauseAll
                    ? "Connections are paused, so parcels aren't looked up."
                    : "InPost's tracking address asks for no sign-in, and sees this iPhone's internet address as any website would. A number in a message or an email is never looked up by itself."),
            // Invoices (ADR-640): only an invoice you confirmed, from this iPhone to inFakt with your own key.
            // Off until a sandbox call has settled how inFakt takes it (InFaktAPI.createVerified).
            DataFlowRow(
                id: "inFakt", destination: "inFakt (invoices)",
                what: "Only an invoice you confirmed, exactly as its card showed it: the buyer's name, NIP and address, the lines, amounts and dates. Your own inFakt key goes with it. Doddy's server sees neither.",
                when: "Only when you tap Confirm on an invoice card.",
                isActive: InFaktAPI.createVerified && state.inFaktKeySaved && !state.pauseAll,
                note: !InFaktAPI.createVerified
                    ? "Sending invoices to inFakt isn't switched on in this build, so nothing goes there. A key you saved stays in this iPhone's Keychain."
                    : !state.inFaktKeySaved
                        ? "No inFakt key is saved, so nothing goes there."
                        : state.pauseAll ? "Connections are paused, so invoices aren't sent." : nil),
            // Registers (ADR-685): only a buyer's NIP the person said for an invoice, to fill in their official name and address.
            DataFlowRow(
                id: "vatRegister", destination: "Ministry of Finance (VAT register)",
                what: "Only a buyer's NIP you said for an invoice, to fill in their official name and address. Nothing about you or the invoice.",
                when: "When you dictate an invoice and say the buyer's NIP, at most 6 a minute.", isActive: !state.pauseAll,
                note: state.pauseAll
                    ? "Connections are paused, so no NIP is looked up."
                    : "The register asks for no account or key and sees this iPhone's internet address as any website would. The bank accounts it lists aren't read or kept."),
            DataFlowRow(
                id: "ceidg", destination: "CEIDG (register of sole traders), through Doddy's messaging server",
                what: "Only a buyer's NIP the VAT register doesn't know or couldn't check. Your messaging server asks CEIDG with Doddy's own key and keeps nothing.",
                when: "When you dictate an invoice and the VAT register has no such taxpayer or couldn't be asked.",
                isActive: state.messagingServerSet && !state.pauseAll,
                note: !state.messagingServerSet
                    ? "Your messaging server isn't set up in this build, so CEIDG isn't asked."
                    : state.pauseAll ? "Connections are paused, so no NIP is looked up."
                    : "Only when CEIDG is switched on on the server; otherwise it answers that it isn't, and nothing is asked."),
            DataFlowRow(
                id: "placeSearch", destination: "Apple Maps (place search and travel time)",
                what: "The words you type to find a place, and roughly where you are if Doddy already knows. For a leave reminder: where your iPhone is and the place you're going. For My shops: the shops' chain names and roughly where you are. For Food: the dish and the delivery address you type. When you ask Doddy by voice for places near you: what you're looking for, and an area about 3 km wide around where you are, its centre rounded to about a kilometre; the exact distances are worked out on this iPhone and never sent to Doddy's server.",
                when: "Only when you search for a place for a reminder, ask when to leave, look for your shops in Cheapest this week, search for food in Food, or ask Doddy for places near you.", isActive: true,
                note: "Doddy keeps only the place you pick, and only on this iPhone. iOS watches a reminder's place itself; Doddy doesn't follow where you go."),
            // Decision 2026-11-14-approximate-location-by-voice: `where_am_i`, read once when asked; Pause all stops it.
            DataFlowRow(
                id: "whereAmI", destination: "Apple, ElevenLabs and your searches (roughly where you are, by voice)",
                what: "When you ask Doddy where you are, or for something near you without naming a town: your iPhone's position rounded to about a kilometre goes to Apple's geocoder, which names the district and town. That area and the rounded position go to ElevenLabs as part of the conversation, and on to a search when Doddy puts the town or district in one (places or the web, through your Doddy server, or the weather, through Open-Meteo).",
                when: "Only when you ask, and only while location is allowed for Doddy (While Using the App; iPhone asks you the first time).",
                isActive: !state.pauseAll,
                note: state.pauseAll
                    ? "Connections are paused, so Doddy doesn't look up where you are."
                    : "The app keeps no reading, coordinates or place of its own: no note, and no place in What Doddy did."
                        + (state.rememberConversations ? " What Doddy says about it is part of the conversation, which this iPhone keeps while Remember what we talked about is on." : "")
                        + " ElevenLabs keeps each conversation's recording and transcript, which can include the area."),
            DataFlowRow(
                id: "tokenServer", destination: "Voice token server",
                what: "A short-lived Doddy session credential and the selected voice provider/model. Apple sign-in is verified here to create your account; the session authorizes voice access. No voice, transcript, notes or profile details are sent to this server for token requests.",
                when: "When you sign in or refresh your session, and when a conversation requests an ElevenLabs connection credential.", isActive: state.tokenServerSet,
                note: state.tokenServerSet ? "Provider credentials stay on Doddy's server. Your voice and any approved conversation context go directly to ElevenLabs." : "Voice isn't set up yet."),
            // Decision 2026-11-08-required-account: the app talks to Supabase Auth itself (DoddyAccount.swift); the
            // account's id is the user id on every Doddy server, and the owner's /admin page shows its email and method.
            DataFlowRow(
                id: "doddyAccount", destination: "Doddy accounts (Supabase, which runs Doddy's sign-in)",
                what: "When you sign in with Apple or Google, their proof of who you are, which gives your account its email address (with Apple, possibly a private relay address Apple forwards) and whatever else they include, such as your name; with a code, the email address you type. Then the account's session, which this iPhone renews and every Doddy server checks.",
                when: "When you sign in, and when this iPhone renews the session (about every hour while Doddy is used).",
                isActive: state.doddyAccountsSet,
                note: state.doddyAccountsSet
                    ? "Every Doddy user has an account. Doddy's team can see each account's email address, how it signs in and when. Deleting your account (Settings › About › Your Doddy account) deletes it there."
                    : "This build has no Doddy accounts set up, so nothing goes there."),
            // ADR-563: the phone signs itself in to the built-in server with a random device ID, so there is a
            // Doddy server for every ordinary user once an online feature has been used, with no address typed
            // (ADR-721). Before that nothing has been sent, and the row says so instead of "no server is set".
            // ADR-575: web, news and places searches run at once, without asking, and go on to Monid.
            DataFlowRow(
                id: "doddyServer", destination: "Your Doddy server (web search; Google, Microsoft Outlook, Notion, Todoist via Composio)",
                what: "A random device ID that Doddy made and keeps in this iPhone's Keychain; it signs this iPhone in. Then what you ask for: the words of a web, news or places search, which go at once without asking and on to Monid, the search service Doddy's server uses; for an evening out, also the day, time, number of people and budget you mention, which stay on Doddy's server and don't go on to Monid; a date or a search word for a look-up in one of your accounts, when you ask for it; and the text of a draft, email, reply or task, only after you tap its card to confirm. An email you send or forward goes on to its recipient. Never your saved notes, except the copy you choose to keep on Doddy's server (see the rows below). With Read an email or Read a Notion page on, that one email or page comes back. If you start a payment, the web address of the page you pay for goes there too: the server reads the price from that site, and pays only after you confirm with Face ID. If you tap Find my trips in Gmail (Trips, with Read an email on), the server reads up to 25 booking emails from Gmail, removes links, PINs and card numbers, and sends the rest of each email to Anthropic to read the booking; it keeps none of it, and the trips are saved on this iPhone only. If you use Plan a trip (Trips), or ask Doddy to plan a trip in a conversation, the words you type or say about the trip go to Doddy's server and to Anthropic to be turned into a brief (in a conversation at once, without asking), and then only the places, dates, number of people and bags go to Kiwi.com to search flights; nothing is saved, and Doddy books and pays nothing. When you ask Doddy to research something in a conversation, your question goes at once, without asking, to Doddy's server and to Anthropic, whose Claude searches the web and reads a few pages for it, so search words made from your question go to Anthropic's search provider and the sites it opens see Anthropic's visit; Doddy's server keeps none of the words.",
                when: "When this iPhone signs in or renews its session (about every 30 days), when Doddy looks something up on the web or uses an online-account tool you switched on, when you use Online accounts or Connected Apps, when you search Gmail for your trips or plan a trip, and when you start a payment.",
                isActive: state.doddyServerSet,
                note: !state.doddyServerSet
                    ? "Nothing has been sent to Doddy's server yet. The first time you use something online (web search, an online account, Doddy on the web), this iPhone signs in there with a random device ID, and this row moves up."
                    : state.pauseAll ? "Connections are paused, so Doddy doesn't use it in conversations. The Connected Apps screen still works when you open it." : nil),
            // ADR-600: the phone vouches for a browser; the browser sees what the server already keeps.
            DataFlowRow(
                id: "webSignIn", destination: "A browser you sign in to Doddy on the web",
                what: "From this iPhone only a request for a sign-in code, to your Doddy server. The browser you type the code into then sees what that server already keeps for you: files Doddy made, your online accounts and their tools, and Doddy's receipts. "
                    + (webKept.isEmpty ? "Never your saved notes, lists, profile or conversations." : "It also sees the notes and conversations you keep on Doddy's server (see the next row). Never your lists or profile."),
                when: "When you tap Get a sign-in code, and while that browser stays signed in (30 days at most; sign it out in Settings › Doddy on the web).",
                isActive: state.doddyServerSet,
                note: state.doddyServerSet ? nil : "Nothing has been sent to Doddy's server yet. A sign-in code is asked for only when you tap Get a sign-in code in Settings › Doddy on the web."),
            // ADR-603: only what the person chose to keep there, as text, and only while a switch is on.
            DataFlowRow(
                id: "webMemory", destination: "Your Doddy server, and Anthropic when you ask a question on the web (notes and conversations you keep there)",
                what: webKept.isEmpty ? "Nothing: both switches are off." : sentence(webKept),
                when: "Once when you turn a switch on, then whenever a note changes or a conversation ends. Claude reads the best matches only when you ask a question on the web.",
                isActive: state.doddyServerSet && !webKept.isEmpty,
                note: webKept.isEmpty
                    ? "Keep on Doddy's server is off in Settings › Doddy on the web, so nothing goes there."
                    : !state.doddyServerSet
                        ? "Keep on Doddy's server is on, but this iPhone hasn't signed in there yet, so nothing has been sent. It is sent once it has."
                        : "Stored encrypted; the server can read it so the web can search it. Never audio, never private notes or private conversations. Conversations are kept 1 year. Turning a switch off, or Delete everything, removes it from Doddy's server."),
            // Messages on the web (owner, 28 Oct 2026: "sync always on"): ThreadSync, backend/src/messages. Text only.
            DataFlowRow(
                id: "messagesCopy", destination: "Your Doddy server (a copy of Messages for Doddy on the web)",
                what: "The text of your newest 200 messages in Messages and of Doddy's answers, with when each was written and whether it was sent. For a message with a photo, only that it had one; for a file, its name and kind, never the file or its link. Each change replaces the copy.",
                when: "After every change to Messages, once this iPhone has signed in to Doddy's server.",
                isActive: state.doddyServerSet,
                note: state.doddyServerSet
                    ? "Stored encrypted; Doddy's server can read it so Doddy on the web can show it. Delete conversation in Messages deletes this copy too, and says so only once the server confirms. A copy this iPhone stops sending is deleted after a year."
                    : "Nothing has been sent to Doddy's server yet. Once this iPhone has signed in there, the text of Messages is copied for Doddy on the web."),
            // Logbook (ADR-602; decision 2026-11-09-usage-counts-on-by-default): LogbookDay is the whole payload, counts only.
            DataFlowRow(
                id: "logbook", destination: "Your Doddy server (Logbook: counts of how you use Doddy)",
                what: "Counts only, for each day: how many conversations and how long, in which hours, how they started and ended and in which languages; how often each of Doddy's tools was used and how it went; how many notes of each kind and list items were added or ticked; tasks handed over and minutes of translating. Never a word anyone said, a note's text, a name, a place or an address. Private notes and private conversations aren't counted.",
                when: "While Logbook is on, which it is unless you turn it off in Settings › Doddy on the web: the last 7 days and today the first time, then today at most once an hour, and each day once more after it ends.",
                isActive: state.logbookOn && state.doddyServerSet,
                note: !state.logbookOn
                    ? "Logbook is off, so nothing is counted or sent. Turning it off asks Doddy's server to delete the counts it holds."
                    : !state.doddyServerSet
                        ? "Logbook is on, but this iPhone hasn't signed in to Doddy's server yet, so nothing has been sent."
                        : "You see the counts in Logbook on Doddy on the web, and Doddy's team can see them with your account. When you ask Doddy a question on the web, the counts added up go with it to Anthropic. Kept for a year; turning Logbook off deletes them on the server."),
            DataFlowRow(
                id: "messagingServer", destination: "Your Doddy messaging server (Apple, Twilio, ElevenLabs, \(writer), GNews)",
                what: sentence(messaging),
                when: "When you turn on notifications, texts, phone calls or daily news, or use Ask Doddy, tasks, leaflets or watched prices (they have rows of their own), and while they are on; and each time you open or refresh On my radar.",
                isActive: state.messagingServerSet,
                note: state.messagingServerSet
                    ? "It sends notifications through Apple and texts and calls through Twilio; calls run on ElevenLabs. Daily news sends your topics and public headlines to \(writer), and your own keywords to GNews. On my radar fetches the publishers' public feeds for what you follow, and your own feed from its address, and sends your own words to GNews when the server has a key; no AI sees them. A follow it checks for you sends its notifications through Apple; a daily summary sends the day's public headlines to \(writer) to write short lines."
                    : "No messaging server is set, so nothing goes there."),
            // Messages to the user (POST /v1/updates, ADR-148, review of 4 Nov 2026): the app itself sends only the two
            // test messages, on a tap (UpdatesModel.sendTest); what the other features send has its own rows. Text with
            // Doddy (SMS_CHAT.md) is read from the server's code and from SMSChatConsent.text.
            DataFlowRow(
                id: "updates", destination: "Apple (notifications) and Twilio (texts), through your Doddy messaging server",
                what: "The words of a message Doddy sends to you. The app writes one kind itself: a short test, \"Test from Doddy: notifications are working.\" or \"Test from Doddy: texts are working.\" Other notifications and texts (a finished task or call, a price you watch, the daily news) come from those features and are described in their own rows. If you also turn on Text with Doddy, a text you send to Doddy's number goes through Twilio to Doddy's server and to Anthropic, whose Claude writes one reply by text; by text Doddy can't read your notes or change anything.",
                when: "Only when you tap Send a test notification or Send a test text in Settings › Notifications and texts. Notifications need to be on; texts need your verified number and Texts from Doddy on. Doddy answers a text only from your verified number, and only if you turned on Text with Doddy.",
                isActive: state.messagingServerSet,
                note: state.messagingServerSet
                    ? "The server keeps a message's text, encrypted, only until it is sent, and caps the texts it sends per day. Apple delivers notifications and Twilio sends texts, so each sees the message it delivers. Text with Doddy is off until you turn it on."
                    : "No messaging server is set, so nothing goes there."),
            // ADR-570: a task handed to Doddy's background worker.
            DataFlowRow(
                id: "errands", destination: "Your Doddy messaging server and Anthropic (tasks you hand over)",
                what: "The words of a task you hand to Doddy, Doddy's one-line note on it and its language, and for a shopping task what matters most to you. Anthropic's Claude searches the web and reads pages for it, so search words made from your task go to Anthropic's search provider. For a shopping task, search words Claude writes also go to Serper (Google Shopping results), and Doddy's server opens shops' pages; your own words go to neither. Never your saved notes, lists, profile or earlier conversations.",
                // ADR-716: handing a task over is tap-only, so a spoken yes no longer starts one.
                when: "Only when you tap Yes on the card to hand a task over, until its result is saved on this iPhone.",
                isActive: state.messagingServerSet,
                note: state.messagingServerSet
                    ? "The server keeps the words and the result, encrypted, until the result is saved on this iPhone, then deletes them; a result never fetched is deleted after 30 days. The notification has no words from the task."
                    : "No messaging server is set, so tasks can't be handed over."),
            // ADR-740: Studio, a research brief and an infographic made in the background.
            DataFlowRow(
                id: "studio", destination: "Your Doddy messaging server and Anthropic (Studio)",
                what: "The topic you ask Doddy to research, your own words about it, who it's for, its length, style and language, and any pages you picked. Anthropic's Claude searches the web and reads pages for it, so search words made from your topic go to Anthropic's search provider, then makes the files in Anthropic's container. Never your saved notes, lists, profile or earlier conversations.",
                when: "Only when you tap Allow on a Studio job's card.",
                isActive: state.messagingServerSet,
                note: state.messagingServerSet
                    ? "Web research and code execution at Anthropic aren't zero-retention, so Anthropic keeps that work under its normal retention. The server keeps the job and the files, encrypted, until you delete them in Studio. The notification has no words from the job."
                    : "No messaging server is set, so Studio can't make anything."),
            // 9 Nov 2026: "tell me when the file is done", a notification when a file Doddy is making is ready.
            DataFlowRow(
                id: "fileReady", destination: "Your Doddy messaging server and Apple (one notification)",
                what: "The private link of a file Doddy is making for you (a deck, document, spreadsheet, PDF or text) and the language the notification is written in. Never the file, its words or its name. The messaging server uses the link only to ask Doddy's own server whether the file is done.",
                when: "Only after you said yes to a file Doddy makes, and only until it is done (the server stops asking after 15 minutes).",
                isActive: state.messagingServerSet,
                note: state.messagingServerSet
                    ? "The server keeps the link, encrypted, until the file is done or for at most a day. The notification has fixed words and nothing from the file. It reaches you only if notifications are on."
                    : "No messaging server is set, so no notification comes when a file is ready."),
            // ADR-500..507 (docs/decisions/calls.md): a call Doddy places for the user, from Settings › Notifications ›
            // Phone calls › Calls for you. Read from CallBriefDraft.requestBody, CallCasesModel and server/messaging/src/
            // taskCalls (payload, twiml, worker, cases, writer), review of 4 Nov 2026.
            DataFlowRow(
                id: "callCases", destination: "Your Doddy messaging server, Twilio, ElevenLabs and Anthropic (calls Doddy places for you)",
                what: "A call you set up in Settings › Phone calls › Calls for you, or that you ask Doddy for in a conversation (up to three places Doddy found, on one card, with your first name from About you and no facts). When you prepare its card, the brief goes to the server: the name and Polish phone number of whom Doddy calls, who the call is for, the goal, the one question, and only the facts you ticked (a PESEL or an address only if you tick it as that kind). Unticked facts never leave. Nothing is dialled until you approve the card. Then the server has Twilio ring the number and ElevenLabs speak as Doddy, so ElevenLabs also hears the other person. Twilio transcribes both sides while the call runs (the server asks for Twilio's Google engine) and is told not to record it. Anthropic's Claude reads the call's transcript, with your question and goal, to write the answer card, where the server is set up for that. If you tap Take over, the server rings your own verified number. The server also gets a token so it can update the call's Live Activity (phase and times, never words). For places from a conversation, the server calls them one at a time after your one tap and stops at the first clear yes; if the card says so, it texts the answer, with the place's name and the words it quoted, to your own verified number through Twilio.",
                when: "When you prepare a call's card (nothing is dialled), when you approve it (the call is placed between 8:00 and 23:00 Warsaw time and lasts at most 5 minutes, plus a few seconds to say goodbye), and while it runs (this iPhone reads the live lines from the server).",
                isActive: state.messagingServerSet,
                note: state.messagingServerSet
                    ? "The server keeps the brief, the live lines and the answer card encrypted. It deletes the answer and the live lines once this iPhone has saved the answer, and the brief when the case is done, each with a receipt; an answer never fetched is deleted after 7 days. It asks ElevenLabs to delete its copy of the conversation once the answer card is made. A notification says only that an answer is waiting. Calls work only once your number is verified and the server's calling line is set up; the app says when they aren't."
                    : "No messaging server is set, so calls can't be placed."),
            // SHOPPING.md section 2: leaflets read on request; nothing that identifies the user goes to the chains
            // (Rossmann gets the item names as a search on rossmann.pl, from Doddy's server).
            DataFlowRow(
                id: "deals", destination: "Your Doddy messaging server, the shops' leaflet pages and Anthropic (leaflets)",
                what: "The names of the items you ask about and which shops to check. Doddy's server fetches the shops' leaflet pages itself and, for leaflets that are only pictures, sends those pages and the item names to Anthropic's Claude to read. For Rossmann, the item names go to rossmann.pl as a search from Doddy's server. Nothing that identifies you goes to any shop. Never your saved notes, lists or profile.",
                when: "Only when you ask Doddy to check this week's leaflets.",
                isActive: state.messagingServerSet && !state.pauseAll,
                note: !state.messagingServerSet
                    ? "No messaging server is set, so leaflets can't be checked."
                    : state.pauseAll
                        ? "Connections are paused, so leaflets aren't checked."
                        : "The server keeps no leaflet pages, offers or item names, only daily counts of checks."),
            // SHOPPING_WATCH.md (ADR-614): a price Doddy's server watches for the user. No model is involved, so
            // nothing here goes to an AI service; the shop's own page is read by Doddy's server, not by this app.
            DataFlowRow(
                id: "watches", destination: "Your Doddy messaging server and the shops' pages (prices you watch)",
                what: "For each price you ask Doddy to watch: the shop's name and page address, the product's title and the price you want. Doddy's server reads that shop's page a few times a day for 30 days, as a polite automated reader that follows the shop's rules, and sends you one notification if the price it read reaches yours. The notification has no product words. Nothing is bought, ordered or signed in. Never your saved notes, lists or profile.",
                // A watch starts only from the card's "Yes, watch" button (WatchCard): no voice tool starts one.
                when: "Only when you tap Yes on the card to watch a price, until it ends (30 days at most) or you stop or delete it.",
                isActive: state.messagingServerSet && !state.pauseAll,
                note: !state.messagingServerSet
                    ? "No messaging server is set, so prices can't be watched."
                    : state.pauseAll
                        ? "Connections are paused, so no new price is watched. Prices you already watch keep being checked by Doddy's server until you stop or delete them."
                        : "The server keeps the words encrypted only while the watch runs and for 30 days after it ends; Delete removes it at once. It keeps no page content, only the prices it read and when."),
            // Decision 2026-11-14-price-alerts-screen (server: 2026-11-13-leaflet-results-and-deal-watches): an alert Doddy's
            // server checks against the leaflets it has already read. No page is read and no model is involved for the
            // check, so nothing here goes to an AI service or to a shop.
            DataFlowRow(
                id: "dealWatches", destination: "Your Doddy messaging server (price alerts)",
                what: "For each price alert you add: the item's words, the price you set (if you set one), the shops you pick and your language. Doddy's server keeps them encrypted and, once a day after it has read the shops' leaflets, checks them against what it already read; no leaflet page is read again and no AI is used for this. When something new matches, it sends one notification through Apple that says only that an offer was found: not the item, the shop or the price. Nothing is bought. Opening Price alerts also asks the server for your list of alerts; that request carries no words. Never your saved notes, lists or profile.",
                when: "Only when you add a price alert, until it ends (its end date is on it) or you delete it. The screen is shown only while Doddy's server has price alerts switched on.",
                isActive: state.messagingServerSet && !state.pauseAll,
                note: !state.messagingServerSet
                    ? "No messaging server is set, so price alerts can't be kept."
                    : state.pauseAll
                        ? "Connections are paused, so no new price alert is saved and the list isn't asked for. Alerts you already have keep being checked by Doddy's server until they end or you delete them."
                        : "Delete removes an alert, and what it found, from the server at once. When an alert ends, the server deletes it."),
            // SHOPPING.md "Shopify": a search or a cart for a Shopify shop's product. Doddy's server asks Shopify's Shop
            // service (mcp.shop.com); the app never talks to Shopify or a shop itself. Read from backend/src/shopify/ucp.ts.
            DataFlowRow(
                id: "shopify", destination: "Your Doddy server and Shopify's Shop service (products of Shopify shops)",
                what: "The words you search for. When you tap Prepare checkout on an offer: that offer's variant ID, the shop's domain and the quantity, so the shop can make a cart and a checkout. Doddy's server sends Shopify a fixed country (Poland) and currency (zloty), and no name, account, address or payment detail of yours.",
                when: "Only when you tap search in Shopify shops, and when you tap Prepare checkout on one offer. A prepared checkout is a cart at that shop; it places no order and takes no payment.",
                isActive: state.doddyServerSet && !state.pauseAll,
                note: !state.doddyServerSet
                    ? "Nothing has been sent to Doddy's server yet."
                    : state.pauseAll
                        ? "Connections are paused, so Shopify shops aren't searched."
                        : "Doddy's server doesn't log the words you search for. Shopify sees the request coming from Doddy's server, not from you. You finish and pay on the shop's own page."),
            DataFlowRow(
                id: "siri", destination: "Apple (Siri)",
                what: "What you ask Siri to look for, and the note Siri reads back with when you saved it.",
                when: "Only when you say \"Ask Doddy what I saved\" with your iPhone unlocked (and Doddy unlocked, if you use the Face ID lock). Notes you mark Private are never read out.",
                isActive: state.siriReadsNotes,
                note: state.siriReadsNotes
                    ? "Doddy searches on this iPhone; Siri hears the request and speaks the answer as your Siri settings allow, which can include Apple's servers."
                    : "Reading notes aloud with Siri is off, so Siri gets no notes from Doddy."),
            DataFlowRow(
                id: "askDoddy", destination: "Your Doddy messaging server and Anthropic (Ask Doddy)",
                what: ask + ".", when: "Only when you send a typed question in Messages.",
                isActive: state.askDoddyOn && state.messagingServerSet,
                note: !state.askDoddyOn
                    ? "Ask Doddy is off, so nothing goes there."
                    : state.messagingServerSet
                        ? "Your messaging server passes it to Anthropic and keeps only counts, not words. The conversation itself stays on this iPhone."
                        : "No messaging server is set, so typed questions can't be sent."),
            // Decision 2026-11-09-doddy-looks-at-the-screen: POST /v1/screen/look on doddy-messaging, one picture per question.
            DataFlowRow(
                id: "screenLook", destination: "Your Doddy messaging server and Anthropic (Doddy looks at your screen)",
                what: "One picture of your screen as it is at that moment, made smaller, with the question you asked about it and your language. Only while you share your screen with Doddy; iOS shows that it is shared.",
                when: "Each time you ask Doddy about your screen in a conversation while sharing is on. A picture more than 10 seconds old is never sent.",
                isActive: state.messagingServerSet,
                note: state.messagingServerSet
                    ? "Anthropic's Claude reads the picture once, with no tools, to answer. Doddy's server keeps neither the picture nor the question. Stopping sharing deletes the picture on this iPhone."
                    : "No messaging server is set, so Doddy can't look at your screen."),
            DataFlowRow(
                id: "recaps", destination: "Your Doddy messaging server and Anthropic (recaps)",
                what: "The text of a conversation with Doddy, or the words of a recording written out on this iPhone, to write a short recap of what was discussed, when this iPhone can't write it itself.",
                when: "Only after a conversation ends or you tap \"Write a recap\" on a recording, with \"Recaps on Doddy's server\" on (and \"Remember what we talked about\" on for the automatic ones). Never a Private conversation.",
                isActive: state.recapsOnServer && state.messagingServerSet,
                note: !state.recapsOnServer
                    ? "Recaps are written on this iPhone or not at all, so nothing goes there."
                    : state.messagingServerSet
                        ? "Your messaging server passes the text to Anthropic for this one recap and keeps only counts, not words. The recap is saved as a note on this iPhone."
                        : "No messaging server is set, so recaps can't be written there."),
            DataFlowRow(
                id: "phoneRecaps", destination: "Your Doddy messaging server and Anthropic (recaps of phone calls)",
                what: "What was said in a call to or from Doddy's phone line, which ElevenLabs sends to your messaging server after the call, to write a short recap of what was discussed.",
                when: "Only after such a call, with \"Remember what we talked about\" on. The server keeps only the recap (three short lists), not the words, until this iPhone saves it as a note, or for 30 days. ElevenLabs keeps its own copy of the call for the time set for the phone agent.",
                isActive: state.phoneRecapsOn && state.messagingServerSet,
                note: !state.phoneRecapsOn
                    ? "Recaps are off, so the server writes none."
                    : state.messagingServerSet
                        ? "Your messaging server passes the call's text to Anthropic for that one recap and stores only the recap. It is saved as a note on this iPhone, then deleted on the server."
                        : "No messaging server is set, so recaps of phone calls can't be written."),
        ]
    }

    /// Settings → Privacy "Network": where something can go right now, built from `rows` so it
    /// never lists less than What leaves this iPhone (audit 2026-10-12 §5 #6, ADR-447).
    public static func networkSummary(_ state: DataFlowState) -> String {
        let names = rows(state).filter(\.isActive).compactMap { networkNames[$0.id] }
        guard let last = names.last else { return "None" }
        let list = names.count == 1 ? last : names.dropLast().joined(separator: ", ") + " and " + last
        return list + ". Each only when you use it; What leaves this iPhone says what goes."
    }

    /// Settings → Privacy "Cloud AI": the AI services that can get what you say or type right now.
    public static func cloudAISummary(_ state: DataFlowState) -> String {
        let active = Set(rows(state).filter(\.isActive).map(\.id))
        var parts: [String] = []
        if active.contains("elevenlabs") { parts.append("ElevenLabs (voice)") }
        if active.contains("askDoddy") { parts.append("Anthropic (Ask Doddy)") }
        // Decision 2026-11-09-doddy-looks-at-the-screen: one picture per question, read once.
        if active.contains("screenLook") { parts.append("Anthropic (your screen, when you share it and ask about it)") }
        // Decision 2026-11-09-conversation-recaps: only when this iPhone can't write a recap itself.
        if active.contains("recaps") { parts.append("Anthropic (recaps of conversations and recordings this iPhone can't write)") }
        if active.contains("phoneRecaps") { parts.append("Anthropic (recaps of calls to Doddy's phone line)") }
        // ADR-603: Claude reads the best matches of what you keep on Doddy's server, when you ask on the web.
        if active.contains("webMemory") { parts.append("Anthropic (questions you ask on the web about what you keep on Doddy's server)") }
        // research_now (14 Nov 2026): the question goes to Claude on Doddy's server, which searches and reads pages; plan_trip: the
        // words about a trip go to Claude there to become a brief. Not while connections are paused, when Doddy doesn't use the
        // server in conversations.
        if active.contains("doddyServer") && !state.pauseAll {
            parts.append("Anthropic (research and trip plans you ask for in a conversation, through your Doddy server)")
        }
        if active.contains("messagingServer") {
            parts.append("ElevenLabs (phone calls) and \(newsWriter(state)) (daily news) on your messaging server")
        }
        // ADR-570: Claude researches the tasks you hand over.
        if active.contains("errands") { parts.append("Anthropic (tasks you hand over)") }
        // ADR-740: Claude researches and makes what you ask Studio for.
        if active.contains("studio") { parts.append("Anthropic (Studio)") }
        // ADR-504: Claude reads a call's transcript to write its answer card.
        if active.contains("callCases") { parts.append("Anthropic (the answer card of calls Doddy places for you)") }
        // SHOPPING.md: item names and leaflet pages, for leaflets that are only pictures.
        if active.contains("deals") { parts.append("Anthropic (leaflets you check)") }
        return parts.isEmpty ? "None" : parts.joined(separator: "; ")
    }

    /// Settings › Privacy "Analytics": Logbook is the only analytics the app has (decision
    /// 2026-11-09-usage-counts-on-by-default), so the line follows its switch (`LogbookModel.isOn`) and the
    /// `logbook` row, never a fixed text.
    public static func analyticsSummary(_ state: DataFlowState) -> String {
        guard state.logbookOn else {
            return "Off: Logbook is off, so nothing about how you use Doddy is counted. No ads or tracking"
        }
        let sent = rows(state).first { $0.id == "logbook" }?.isActive ?? false
        return sent
            ? "On: Logbook sends counts of how you use Doddy, never words, to Doddy's server, where you and Doddy's team can see them. Turn it off in Settings › Doddy on the web. No ads or tracking"
            : "On: Logbook counts how you use Doddy, never words; nothing has been sent yet. Turn it off in Settings › Doddy on the web. No ads or tracking"
    }

    /// The short name each row has in the Network summary. Every row id is here or in
    /// `notInNetworkSummary` (DataFlowTests), so a new row can't be left out by accident.
    static let networkNames: [String: String] = [
        "elevenlabs": "ElevenLabs (while talking)",
        "iCloudSharing": "iCloud (lists you share)",
        "lookups": "Open-Meteo and Wikipedia (looked up by ElevenLabs)",
        "exchangeRates": "the European Central Bank (exchange rates; nothing about you)",
        "openFoodFacts": "Open Food Facts (barcodes you scan; nothing about you)",
        "inPost": "InPost (parcel numbers you look up; nothing else about you)",
        "vatRegister": "the Ministry of Finance's VAT register (buyers' NIPs for invoices)",
        "ceidg": "CEIDG through your messaging server (buyers' NIPs the VAT register doesn't know)",
        "inFakt": "inFakt (invoices you confirm, with your own key)",
        "placeSearch": "Apple Maps (place searches)",
        "whereAmI": "Apple's geocoder (roughly where you are, when you ask Doddy)",
        "tokenServer": "your voice token server",
        "doddyAccount": "Supabase (your Doddy account's sign-in)",
        "doddyServer": "your Doddy server (web search, online accounts and the web)",
        "messagingServer": "your Doddy messaging server",
        "errands": "Anthropic (tasks you hand over, through your messaging server)",
        "studio": "Anthropic (Studio, through your messaging server)",
        "fileReady": "Apple (a notification that a file is ready, through your messaging server)",
        "callCases": "Twilio, ElevenLabs and Anthropic (calls Doddy places for you, through your messaging server)",
        "updates": "Apple and Twilio (notifications and texts from Doddy, through your messaging server)",
        "deals": "the shops' leaflet pages and Anthropic (leaflets you check, through your messaging server)",
        "watches": "the shops' pages, read by your messaging server (prices you watch)",
        "dealWatches": "your messaging server (price alerts)",
        "shopify": "Shopify's Shop service, asked by your Doddy server (Shopify shops' products you search)",
        "siri": "Siri (when you ask it)",
        "askDoddy": "Anthropic (Ask Doddy, through your messaging server)",
        "recaps": "Anthropic (recaps of conversations and recordings, through your messaging server)",
        "phoneRecaps": "Anthropic (recaps of calls to Doddy's phone line, through your messaging server)",
        "webMemory": "your Doddy server and Anthropic (notes and conversations you keep there)",
        "messagesCopy": "your Doddy server (a copy of Messages for the web)",
        "logbook": "your Doddy server (Logbook: counts of how you use Doddy, never words)",
        "screenLook": "Anthropic (your screen when you share it and ask, through your messaging server)",
    ]

    /// Covered by another name (translator mode goes to ElevenLabs, which is
    /// named), or not sent by the app (a backup file goes where you save it).
    // webSignIn: the same Doddy server the doddyServer row already names.
    static let notInNetworkSummary: Set<String> = ["translator", "backup", "webSignIn"]

    private static func newsWriter(_ state: DataFlowState) -> String {
        switch state.newsWriterProvider {
        case "anthropic": "Anthropic"
        case "openai": "OpenAI"
        default: "Anthropic or OpenAI"
        }
    }

    /// What never leaves, apart from the uses listed above.
    public static func staysOnPhone(_ state: DataFlowState) -> [String] {
        [
            "Your saved notes, except as listed above.",
            // ADR-362: drafts are never searched, sent, exported or backed up.
            "Unfinished notes: what you typed before tapping Save, until you save or discard it (30 days at most).",
            // ADR-252: the corrections table is read only by the note screen and exports.
            "Earlier wordings of notes you corrected, except in files you export.",
            "What Doddy did (the activity list).",
            state.rememberConversations
                ? "Remembered conversations, except the last few at the start of a conversation."
                : "Conversations: none are remembered.",
            "Your calendar, reminders and contacts, except the items Doddy uses in a conversation.",
            "Places you set for reminders, and when you arrive or leave: iOS checks this on this iPhone.",
            // Decision 2026-11-13-food-search-nearby: typed, kept for the next search, sent only to Apple Maps.
            "The delivery address you type in Food, until you clear it there; it goes to Apple Maps only when you search.",
            "Notes suggested after a conversation: picked from your own words on this iPhone.",
            // ADR-440: proposals are picked here; only what you confirm and switch on is ever handed over.
            "What Doddy learned (facts, routines, and counts of what you corrected): kept here; confirmed ones go to a conversation only if you turn that on.",
            "Doddy voice refresh sessions and connected-app credentials, in this iPhone's Keychain; short-lived provider credentials stay in memory.",
            // ADR-640/641: the key is the person's own, and the list is theirs.
            "Your inFakt key, if you saved one: in this iPhone's Keychain only, never on Doddy's server. Your list of parcels.",
        ]
    }

    private static func names(_ connections: Set<VoiceConnection>) -> String {
        VoiceConnection.allCases.filter(connections.contains).map(\.title).joined(separator: ", ")
    }

    private static func sentence(_ parts: [String]) -> String {
        guard let last = parts.last else { return "" }
        let text = parts.count == 1 ? last : parts.dropLast().joined(separator: ", ") + " and " + last
        return text.prefix(1).uppercased() + text.dropFirst() + "."
    }
}
