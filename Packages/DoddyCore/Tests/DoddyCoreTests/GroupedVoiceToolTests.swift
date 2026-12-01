import Foundation
import XCTest
@testable import DoddyCore

/// `calendar` with an action runs as exactly one of the ten calendar and reminder tools, with that tool's own
/// arguments and approval (decision 2026-11-30-fewer-voice-tools).
final class GroupedVoiceToolTests: XCTestCase {
    private let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    private func json(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private func object(_ data: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    private func specTools() throws -> [[String: Any]] {
        let data = try Data(contentsOf: repoRoot.appendingPathComponent("voice-agent/tools.json"))
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(root["tools"] as? [[String: Any]])
    }

    // MARK: Expansion

    func testAToolThatIsNotGroupedRunsAsItCame() {
        XCTAssertEqual(GroupedVoiceTool.expand(name: "read_calendar", parametersJSON: json(["range": "today"])), .notGrouped)
        XCTAssertFalse(GroupedVoiceTool.isGroup("read_calendar"))
        XCTAssertTrue(GroupedVoiceTool.isGroup(VoiceToolName.calendar))
    }

    func testEachActionRunsAsItsToolWithOnlyThatToolsArguments() {
        let expansion = GroupedVoiceTool.expand(
            name: "calendar",
            parametersJSON: json(["action": "add_reminder", "title": "Zapłacić czynsz", "due": "2026-12-01T09:00",
                                  "range": "today", "new_start": "2026-12-02T10:00"]))
        guard case .tool(let name, let parameters) = expansion else { return XCTFail("\(expansion)") }
        XCTAssertEqual(name, "create_reminder")
        let arguments = object(parameters)
        XCTAssertEqual(Set(arguments.keys), ["title", "due"], "action and other actions' arguments are dropped")
        XCTAssertEqual(arguments["title"] as? String, "Zapłacić czynsz")
    }

    func testEveryActionNamesTheToolItStandsFor() {
        let expected = [
            "read": "read_calendar", "free_time": "find_free_time", "add_event": "create_calendar_event",
            "change_event": "change_calendar_event", "delete_event": "delete_calendar_event",
            "clear_time": "delete_calendar_events", "add_reminder": "create_reminder", "change_reminder": "change_reminder",
            "delete_reminder": "delete_reminder", "move_reminders": "move_reminders",
        ]
        XCTAssertEqual(GroupedVoiceTool.groups[VoiceToolName.calendar]?.mapValues(\.tool), expected)
        for (action, tool) in expected {
            guard case .tool(let name, _) = GroupedVoiceTool.expand(name: "calendar", parametersJSON: json(["action": action])) else {
                return XCTFail(action)
            }
            XCTAssertEqual(name, tool, action)
        }
    }

    func testBooleansAndNumbersSurviveTheSwap() {
        guard case .tool(_, let parameters) = GroupedVoiceTool.expand(
            name: "calendar", parametersJSON: json(["action": "change_reminder", "title": "Czynsz", "done": true])) else {
            return XCTFail()
        }
        XCTAssertEqual(object(parameters)["done"] as? Bool, true)
        guard case .tool(_, let free) = GroupedVoiceTool.expand(
            name: "calendar", parametersJSON: json(["action": "free_time", "from": "2026-12-01", "min_minutes": 60])) else {
            return XCTFail()
        }
        XCTAssertEqual(object(free)["min_minutes"] as? Int, 60)
    }

    func testANoActionAnUnknownOneOrABrokenCallRunsNothing() {
        for data in [json([:]), json(["title": "x"]), json(["action": "book_flight"]), json(["action": 3]), Data("[1]".utf8),
                     Data("not json".utf8)] {
            guard case .invalid = GroupedVoiceTool.expand(name: "calendar", parametersJSON: data) else {
                return XCTFail(String(decoding: data, as: UTF8.self))
            }
        }
        XCTAssertEqual(
            GroupedVoiceTool.expand(name: "calendar", parametersJSON: Data()),
            .invalid(reason: "missing action (one of add_event, add_reminder, change_event, change_reminder, clear_time, delete_event, delete_reminder, free_time, move_reminders, read)"))
        // The action is read the way a model may write it.
        guard case .tool(let name, _) = GroupedVoiceTool.expand(name: "calendar", parametersJSON: json(["action": " Read "])) else {
            return XCTFail()
        }
        XCTAssertEqual(name, "read_calendar")
    }

    // MARK: The request and its approval are the target tool's

    func testAGroupedCallParsesExactlyLikeItsTool() {
        let now = Date(timeIntervalSince1970: 1_796_000_000)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Warsaw")!
        let pairs: [([String: Any], String, [String: Any])] = [
            (["action": "read", "range": "today"], "read_calendar", ["range": "today"]),
            (["action": "add_event", "title": "Dentysta", "start": "2026-12-03T10:00"], "create_calendar_event",
             ["title": "Dentysta", "start": "2026-12-03T10:00"]),
            (["action": "add_reminder", "title": "Czynsz", "due": "2026-12-03T09:00"], "create_reminder",
             ["title": "Czynsz", "due": "2026-12-03T09:00"]),
            (["action": "delete_reminder", "title": "Czynsz"], "delete_reminder", ["title": "Czynsz"]),
            (["action": "clear_time", "from": "2026-12-03", "to": "2026-12-03"], "delete_calendar_events",
             ["from": "2026-12-03", "to": "2026-12-03"]),
        ]
        for (grouped, tool, own) in pairs {
            let viaGroup = VoiceToolRequest.parse(name: "calendar", parametersJSON: json(grouped), now: now, calendar: calendar)
            let direct = VoiceToolRequest.parse(name: tool, parametersJSON: json(own), now: now, calendar: calendar)
            XCTAssertEqual(viaGroup, direct, tool)
            XCTAssertEqual(AskFirst.need(for: viaGroup, calendar: calendar), AskFirst.need(for: direct, calendar: calendar), tool)
        }
        guard case .invalid(let name, _) = VoiceToolRequest.parse(name: "calendar", parametersJSON: json([:])) else {
            return XCTFail()
        }
        XCTAssertEqual(name, "calendar")
    }

    func testAnAccountGroupRunsAsItsToolWithTheSameApproval() {
        // Reads run at once, changes keep the server's card: grouping changes neither (decision 2026-11-30-fewer-voice-tools).
        let pairs: [(String, [String: Any], String, [String: Any])] = [
            ("gmail", ["action": "check", "query": "is:unread"], "check_email", ["query": "is:unread"]),
            ("gmail", ["action": "read", "query": "from:marta"], "read_email", ["query": "from:marta"]),
            ("gmail_change", ["action": "send", "to": "anna@example.com", "subject": "Hej", "body": "Będę o 18"], "send_email",
             ["to": "anna@example.com", "subject": "Hej", "body": "Będę o 18"]),
            ("gmail_change", ["action": "trash", "query": "from:spam"], "trash_email", ["query": "from:spam"]),
            ("outlook", ["action": "calendar", "from": "2026-12-01", "to": "2026-12-02"], "read_outlook_calendar",
             ["from": "2026-12-01", "to": "2026-12-02"]),
            ("notion_change", ["action": "append", "query": "Trip", "text": "Bilety"], "append_notion_page", ["query": "Trip", "text": "Bilety"]),
            ("todoist_change", ["action": "complete", "task_id": "123"], "complete_todoist_task", ["task_id": "123"]),
        ]
        for (group, grouped, tool, own) in pairs {
            let viaGroup = VoiceToolRequest.parse(name: group, parametersJSON: json(grouped))
            let direct = VoiceToolRequest.parse(name: tool, parametersJSON: json(own))
            XCTAssertEqual(viaGroup, direct, "\(group) → \(tool)")
            XCTAssertEqual(AskFirst.need(for: viaGroup), AskFirst.need(for: direct), "\(group) → \(tool)")
        }
        for read in [VoiceToolName.gmail, VoiceToolName.outlook, VoiceToolName.notion] {
            XCTAssertTrue(AskFirst.runsAtOnce(read), read)
            XCTAssertEqual(ToolCatalog.descriptor(read)?.approval, .runsNow, read)
        }
        for change in [VoiceToolName.gmailChange, VoiceToolName.outlookChange, VoiceToolName.googleCalendarChange,
                       VoiceToolName.notionChange, VoiceToolName.todoistChange, VoiceToolName.calendar] {
            XCTAssertFalse(AskFirst.runsAtOnce(change), change)
            XCTAssertNotEqual(ToolCatalog.descriptor(change)?.approval, .runsNow, change)
        }
        // A plan step can name an account group too (draft_email and add_todoist_task are plan steps).
        let plan = PlanProposal.parse(parametersJSON: json(["steps": #"[{"tool":"todoist_change","action":"add","content":"Kupić mleko"}]"#]))
        guard case .plan(let parsed) = plan else { return XCTFail("\(plan)") }
        XCTAssertEqual(parsed.first?.toolName, "add_todoist_task")
    }

    func testListsClocksAndNotesRunAsTheirToolsWithTheSameApproval() {
        // Decision 2026-11-30-fewer-voice-tools, third groups: own things at once, list and note-reminder changes behind a card.
        let pairs: [(String, [String: Any], String, [String: Any])] = [
            ("list", ["action": "add", "list": "Zakupy", "items": ["mleko"]], "add_to_list", ["list": "Zakupy", "items": ["mleko"]]),
            ("list", ["action": "read", "list": "Zakupy"], "read_list", ["list": "Zakupy"]),
            ("list", ["action": "untick_all", "list": "Pakowanie"], "untick_all", ["list": "Pakowanie"]),
            ("list_change", ["action": "remove", "list": "Zakupy", "items": ["chleb"]], "remove_from_list", ["list": "Zakupy", "items": ["chleb"]]),
            ("clock", ["action": "set_alarm", "time": "2026-12-01T07:00", "label": "praca"], "set_alarm", ["time": "2026-12-01T07:00", "label": "praca"]),
            ("clock", ["action": "check_stopwatch"], "check_stopwatch", [:]),
            ("note", ["action": "delete", "note": "Kod do bramy 1234"], "delete_note", ["note": "Kod do bramy 1234"]),
            ("note_reminder", ["action": "cancel_reminder", "note": "Leki"], "cancel_note_reminder", ["note": "Leki"]),
        ]
        for (group, grouped, tool, own) in pairs {
            let viaGroup = VoiceToolRequest.parse(name: group, parametersJSON: json(grouped))
            let direct = VoiceToolRequest.parse(name: tool, parametersJSON: json(own))
            XCTAssertEqual(viaGroup, direct, "\(group) → \(tool)")
            XCTAssertEqual(AskFirst.need(for: viaGroup), AskFirst.need(for: direct), "\(group) → \(tool)")
        }
        for atOnce in [VoiceToolName.list, VoiceToolName.clock, VoiceToolName.note] {
            XCTAssertTrue(AskFirst.runsAtOnce(atOnce), atOnce)
            XCTAssertTrue(ReleaseScope.coreTools.contains(atOnce), atOnce)
        }
        for card in [VoiceToolName.listChange, VoiceToolName.noteReminder] {
            XCTAssertFalse(AskFirst.runsAtOnce(card), card)
            XCTAssertEqual(ToolCatalog.descriptor(card)?.approval, .card, card)
            XCTAssertTrue(ReleaseScope.coreTools.contains(card), card)
        }
        // pause_resume has its own `action` parameter, so it can't be grouped; it stays a tool of its own.
        XCTAssertFalse(GroupedVoiceTool.members(of: VoiceToolName.clock).contains(VoiceToolName.pauseResume))
        // A timer stays its own tool: in the agent tests a clock group with set_timer sent "minutnik" to a calendar reminder
        // 2 times in 10 (decision 2026-11-30-fewer-voice-tools).
        XCTAssertFalse(GroupedVoiceTool.members(of: VoiceToolName.clock).contains(VoiceToolName.setTimer))
        guard case .invalid = GroupedVoiceTool.expand(name: VoiceToolName.clock, parametersJSON: json(["action": "set_timer", "minutes": 10])) else {
            return XCTFail("clock must not run set_timer")
        }
        // Focus and wind-down left the live agent on 1 Dec 2026 (owner); the group no longer offers them.
        for gone in ["start_focus", "stop_focus", "check_focus", "start_wind_down", "stop_wind_down"] {
            XCTAssertFalse(GroupedVoiceTool.members(of: VoiceToolName.clock).contains(gone), gone)
        }
    }

    func testLookUpsAndCallsToTheUserRunAsTheirToolsWithTheSameApproval() {
        // Decision 2026-11-30-fewer-voice-tools, fourth groups: look-ups at once, the morning-call setup behind its card.
        let pairs: [(String, [String: Any], String, [String: Any])] = [
            ("flights", ["action": "search", "from": "Warszawa", "to": "Barcelona", "departure_date": "2026-12-12", "flex_days": 1],
             "find_flights", ["from": "Warszawa", "to": "Barcelona", "departure_date": "2026-12-12", "flex_days": 1]),
            ("flights", ["action": "bookable", "from": "WAW", "to": "LHR", "departure_date": "2026-12-12", "child_ages": ["7"], "flex_days": 2],
             "find_bookable_flights", ["from": "WAW", "to": "LHR", "departure_date": "2026-12-12", "child_ages": ["7"]]),
            ("flights", ["action": "booking", "offer_id": "off_1"], "check_flight_booking", ["offer_id": "off_1"]),
            ("places", ["action": "find", "query": "apteka", "near": "Mokotów, Warszawa"], "find_places", ["query": "apteka", "near": "Mokotów, Warszawa"]),
            ("places", ["action": "evening", "what": "kino", "area": "Kraków", "day": "tomorrow"], "plan_evening", ["what": "kino", "area": "Kraków", "day": "tomorrow"]),
            ("numbers", ["action": "units", "value": 5, "from": "mi", "to": "km"], "convert_units", ["value": 5, "from": "mi", "to": "km"]),
            ("numbers", ["action": "currency", "amount": 50, "from": "EUR", "to": "PLN"], "convert_currency", ["amount": 50, "from": "EUR", "to": "PLN"]),
            ("call_me", ["action": "now"], "call_me_now", [:]),
            ("call_me", ["action": "later", "time": "2026-12-01T18:00", "reason": "Ciasto", "said_time": "o szóstej"],
             "call_me_later", ["time": "2026-12-01T18:00", "reason": "Ciasto", "said_time": "o szóstej"]),
            ("call_me", ["action": "every_morning", "time": "08:00", "days": "weekdays"], "call_me_every_morning", ["time": "08:00", "days": "weekdays"]),
            ("call_me", ["action": "stop_mornings"], "stop_morning_calls", [:]),
            ("following", ["action": "follow", "name": "CPK"], "follow_news", ["name": "CPK"]),
            ("following", ["action": "stop", "name": "CPK"], "unfollow_news", ["name": "CPK"]),
        ]
        for (group, grouped, tool, own) in pairs {
            let viaGroup = VoiceToolRequest.parse(name: group, parametersJSON: json(grouped))
            let direct = VoiceToolRequest.parse(name: tool, parametersJSON: json(own))
            XCTAssertEqual(viaGroup, direct, "\(group) → \(tool)")
            XCTAssertEqual(AskFirst.need(for: viaGroup), AskFirst.need(for: direct), "\(group) → \(tool)")
        }
        // An argument of another action is dropped: flex_days belongs to search, not to bookable (checked above).
        for atOnce in [VoiceToolName.flights, VoiceToolName.places, VoiceToolName.numbers, VoiceToolName.following] {
            XCTAssertTrue(AskFirst.runsAtOnce(atOnce), atOnce)
        }
        // call_me holds the morning-call setup, which has a card, so the group as a whole asks; its now and later
        // actions still run at once, because the app runs each action as its own tool.
        XCTAssertFalse(AskFirst.runsAtOnce(VoiceToolName.callMe))
        XCTAssertEqual(ToolCatalog.descriptor(VoiceToolName.callMe)?.approval, .card)
        // Each group comes and goes with the one feature switch its tools belong to.
        XCTAssertTrue(Feature.flights.tools.contains(VoiceToolName.flights))
        XCTAssertTrue(Feature.webSearch.tools.contains(VoiceToolName.places))
        XCTAssertTrue(ReleaseScope.coreTools.contains(VoiceToolName.numbers))
        // A sum is calculate on its own, never an action of numbers.
        XCTAssertFalse(GroupedVoiceTool.members(of: VoiceToolName.numbers).contains(VoiceToolName.calculate))
        guard case .invalid = GroupedVoiceTool.expand(name: VoiceToolName.numbers, parametersJSON: json(["action": "math", "expression": "2+2"]))
        else { return XCTFail("math is not an action of numbers") }
        XCTAssertTrue(Feature.phoneCalls.tools.contains(VoiceToolName.callMe))
        XCTAssertTrue(Feature.following.tools.contains(VoiceToolName.following))
        // book_flight keeps its strong yes as a tool of its own; web_search, the most used look-up, stays on its own too.
        XCTAssertFalse(GroupedVoiceTool.isGroup(CloudToolName.bookFlight))
        XCTAssertTrue(GroupedVoiceTool.groups.values.allSatisfy { !$0.values.map(\.tool).contains(CloudToolName.bookFlight) })
        XCTAssertTrue(GroupedVoiceTool.groups.values.allSatisfy { !$0.values.map(\.tool).contains(CloudToolName.webSearch) })
    }

    // MARK: The table against voice-agent/tools.json

    func testTheTableMatchesTheSpec() throws {
        let tools = try specTools()
        let byName = Dictionary(uniqueKeysWithValues: tools.compactMap { tool in (tool["name"] as? String).map { ($0, tool) } })
        for (group, actions) in GroupedVoiceTool.groups {
            let tool = try XCTUnwrap(byName[group], "\(group) is not in tools.json")
            let parameters = try XCTUnwrap(tool["parameters"] as? [String: Any])
            let properties = try XCTUnwrap(parameters["properties"] as? [String: Any])
            let action = try XCTUnwrap(properties["action"] as? [String: Any])
            XCTAssertEqual(Set(action["enum"] as? [String] ?? []), Set(actions.keys), group)
            let x = try XCTUnwrap(tool["x_doddy"] as? [String: Any])
            XCTAssertEqual(x["actions"] as? [String: String], actions.mapValues(\.tool), group)
            for (name, target) in actions {
                let own = try XCTUnwrap(byName[target.tool], target.tool)
                let ownProperties = ((own["parameters"] as? [String: Any])?["properties"] as? [String: Any]) ?? [:]
                XCTAssertEqual(Set(ownProperties.keys), target.arguments, "\(group).\(name): the arguments of \(target.tool)")
                XCTAssertEqual((own["x_doddy"] as? [String: Any])?["grouped_into"] as? String, group, target.tool)
            }
        }
    }
}
