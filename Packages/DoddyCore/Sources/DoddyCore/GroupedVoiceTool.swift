import Foundation

/// One voice tool that stands for several (owner, 30 Nov 2026: "efficient, fast, reliable"; decision
/// `2026-11-30-fewer-voice-tools`). The agent sees `calendar` with an `action` instead of ten calendar and reminder
/// tools, so it reads fewer tool definitions on every turn and has fewer near-identical tools to pick between. The
/// online accounts are grouped the same way, one group for each account's reads and one for its changes, so the reads
/// still finish while the user talks and every change keeps its card.
///
/// Nothing about how a call is checked changes: the app swaps a grouped call for the one tool its action names, with
/// only that tool's own arguments, before anything else looks at it. That tool's tier (runs at once, a card, a yes),
/// its connection switch, the lock check and its handler are the ones it always had. The old tool names keep working,
/// so an agent that still has them and one that has `calendar` both run on the same app build.
public enum GroupedVoiceTool {
    /// What one action runs: the tool, and the arguments that tool takes (every other argument is dropped).
    public struct Target: Equatable, Sendable {
        public let tool: String
        public let arguments: Set<String>

        public init(_ tool: String, _ arguments: Set<String>) {
            self.tool = tool
            self.arguments = arguments
        }
    }

    /// A grouped call, swapped for the tool it names.
    public enum Expansion: Equatable, Sendable {
        /// Not a grouped tool: run the call as it came.
        case notGrouped
        /// Run this tool with these arguments.
        case tool(name: String, parametersJSON: Data)
        /// A grouped tool with no action, an unknown one, or arguments that aren't a JSON object. Nothing runs.
        case invalid(reason: String)
    }

    /// Group name → action → target. `GroupedVoiceToolTests` checks this against `voice-agent/tools.json`: the
    /// group's `action` enum equals these actions, and each target's arguments equal that tool's own parameters.
    public static let groups: [String: [String: Target]] = [
        VoiceToolName.calendar: [
            "read": Target(VoiceToolName.readCalendar, ["range", "from", "to"]),
            "free_time": Target(VoiceToolName.findFreeTime, ["from", "to", "min_minutes", "earliest", "latest"]),
            "add_event": Target(VoiceToolName.createCalendarEvent,
                                ["title", "start", "end", "all_day", "location", "notes", "said_time", "repeat", "repeat_until"]),
            "change_event": Target(VoiceToolName.changeCalendarEvent,
                                   ["title", "start", "new_start", "new_end", "new_location", "add_note", "new_title",
                                    "replace_notes", "clear_notes"]),
            "delete_event": Target(VoiceToolName.deleteCalendarEvent, ["title", "start"]),
            "clear_time": Target(VoiceToolName.deleteCalendarEvents, ["from", "to"]),
            "add_reminder": Target(VoiceToolName.createReminder, ["title", "due", "notes", "said_time", "repeat", "repeat_until"]),
            "change_reminder": Target(VoiceToolName.changeReminder,
                                      ["title", "new_due", "done", "add_note", "priority", "move_to_list", "new_title",
                                       "repeat", "repeat_until", "replace_notes", "clear_notes"]),
            "delete_reminder": Target(VoiceToolName.deleteReminder, ["title"]),
            "move_reminders": Target(VoiceToolName.moveReminders, ["due_by", "to"]),
        ],
        VoiceToolName.gmail: [
            "check": Target("check_email", ["query", "max"]),
            "read": Target("read_email", ["query"]),
        ],
        VoiceToolName.gmailChange: [
            "draft": Target("draft_email", ["to", "subject", "body"]),
            "draft_reply": Target("draft_email_reply", ["query", "body"]),
            "send": Target("send_email", ["to", "subject", "body"]),
            "reply": Target("reply_to_email", ["query", "body"]),
            "forward": Target("forward_email", ["query", "to", "note"]),
            "change": Target("change_email", ["query", "change"]),
            "trash": Target("trash_email", ["query"]),
        ],
        VoiceToolName.outlook: [
            "check": Target("check_outlook_email", ["query", "max"]),
            "read": Target("read_outlook_email", ["query"]),
            "calendar": Target("read_outlook_calendar", ["from", "to"]),
        ],
        VoiceToolName.outlookChange: [
            "draft": Target("draft_outlook_email", ["to", "subject", "body"]),
            "send": Target("send_outlook_email", ["to", "subject", "body"]),
            "reply": Target("reply_outlook_email", ["query", "body"]),
            "forward": Target("forward_outlook_email", ["query", "to", "note"]),
            "move": Target("move_outlook_email", ["query", "to_folder"]),
            "mark": Target("mark_outlook_email", ["query", "mark"]),
            "add_event": Target("create_outlook_event", ["title", "start", "end", "location"]),
            "change_event": Target("change_outlook_event", ["title", "start", "new_start", "new_end", "new_title"]),
            "delete_event": Target("delete_outlook_event", ["title", "start"]),
            "accept_invite": Target("accept_outlook_invite", ["title", "start", "tentative"]),
            "decline_invite": Target("decline_outlook_invite", ["title", "start"]),
        ],
        VoiceToolName.googleCalendarChange: [
            "add_event": Target("create_google_event", ["title", "start", "end", "location"]),
            "change_event": Target("change_google_event", ["title", "start", "new_start", "new_end", "new_title"]),
            "delete_event": Target("delete_google_event", ["title", "start"]),
            "answer_invite": Target("answer_google_invite", ["title", "start", "answer"]),
        ],
        VoiceToolName.notion: [
            "search": Target("search_notion", ["query"]),
            "read": Target("read_notion_page", ["query"]),
        ],
        VoiceToolName.notionChange: [
            "create": Target("create_notion_page", ["query", "title", "text"]),
            "append": Target("append_notion_page", ["query", "text"]),
            "trash": Target("trash_notion_page", ["query"]),
        ],
        VoiceToolName.todoistChange: [
            "add": Target("add_todoist_task", ["content", "due", "due_lang"]),
            "complete": Target("complete_todoist_task", ["task_id"]),
            "move": Target("move_todoist_task", ["task_id", "due", "due_lang"]),
            "rename": Target("rename_todoist_task", ["task_id", "content"]),
        ],
        VoiceToolName.list: [
            "read": Target("read_list", ["list"]),
            "add": Target("add_to_list", ["list", "items"]),
            "tick": Target("check_off", ["list", "items"]),
            "add_ingredients": Target("add_ingredients", ["list", "dish", "items"]),
            "rename": Target("rename_list", ["list", "new_name"]),
            "delete": Target("delete_list", ["list"]),
            "clear_ticked": Target("clear_ticked", ["list"]),
            "untick_all": Target("untick_all", ["list"]),
        ],
        VoiceToolName.listChange: [
            "remove": Target("remove_from_list", ["list", "items"]),
            "create": Target("create_list", ["name", "items", "template"]),
        ],
        VoiceToolName.clock: [
            "set_alarm": Target("set_alarm", ["time", "repeat", "label"]),
            "list_alarms": Target("list_alarms", []),
            "start_stopwatch": Target("start_stopwatch", ["label"]),
            "stop_stopwatch": Target("stop_stopwatch", []),
            "check_stopwatch": Target("check_stopwatch", []),
            "start_focus": Target("start_focus", ["minutes", "label"]),
            "stop_focus": Target("stop_focus", []),
            "check_focus": Target("check_focus", []),
            "start_wind_down": Target("start_wind_down", ["minutes"]),
            "stop_wind_down": Target("stop_wind_down", []),
        ],
        VoiceToolName.note: [
            "change": Target("change_note", ["note", "text"]),
            "delete": Target("delete_note", ["note"]),
        ],
        VoiceToolName.noteReminder: [
            "remind": Target("remind_me_about_note", ["note", "list", "due", "place", "when_leaving", "repeat", "said_time", "ring"]),
            "cancel_reminder": Target("cancel_note_reminder", ["note"]),
        ],
        // Fourth groups: each group's tools belong to one feature switch (ReleaseScope), so hiding a feature hides its group.
        VoiceToolName.flights: [
            "search": Target(CloudToolName.findFlights,
                             ["from", "to", "departure_date", "return_date", "flex_days", "adults", "children", "infants", "cabin",
                              "direct_only", "max_price_pln"]),
            "bookable": Target(CloudToolName.findBookableFlights,
                               ["from", "to", "departure_date", "return_date", "adults", "child_ages", "cabin", "direct_only"]),
            "booking": Target(CloudToolName.checkFlightBooking, ["offer_id"]),
        ],
        VoiceToolName.places: [
            "find": Target("find_places", ["query", "near"]),
            "evening": Target(CloudToolName.planEvening, ["what", "area", "day", "time", "party_size", "budget"]),
        ],
        // calculate stays a tool of its own: inside numbers, "15% z 80" read the calendar 3 times in 8 on the test
        // branch, and 0 in 8 on its own (decision 2026-11-30-fewer-voice-tools).
        VoiceToolName.numbers: [
            "units": Target(VoiceToolName.convertUnits, ["value", "from", "to"]),
            "currency": Target(VoiceToolName.convertCurrency, ["amount", "from", "to"]),
        ],
        VoiceToolName.callMe: [
            "now": Target(VoiceToolName.callMeNow, []),
            "later": Target(VoiceToolName.callMeLater, ["time", "reason", "said_time"]),
            "every_morning": Target(VoiceToolName.callMeEveryMorning, ["time", "days"]),
            "stop_mornings": Target(VoiceToolName.stopMorningCalls, []),
        ],
        VoiceToolName.following: [
            "follow": Target(VoiceToolName.followNews, ["topic", "name", "words", "alert_words", "tell_me", "daily_time"]),
            "stop": Target(VoiceToolName.unfollowNews, ["name"]),
        ],
    ]

    /// True for a grouped tool's name.
    public static func isGroup(_ name: String) -> Bool { groups[name] != nil }

    /// The tools a group stands for (empty for a name that isn't a group).
    public static func members(of name: String) -> Set<String> { Set(groups[name]?.values.map(\.tool) ?? []) }

    /// The groups whose every tool is in `tools`: a feature that owns a group's tools owns the group too.
    public static func groups(within tools: Set<String>) -> Set<String> {
        Set(groups.keys.filter { !members(of: $0).isEmpty && members(of: $0).isSubset(of: tools) })
    }

    /// The tool a grouped call runs as, with only that tool's arguments. A call that isn't grouped is `.notGrouped`.
    public static func expand(name: String, parametersJSON: Data) -> Expansion {
        guard let actions = groups[name] else { return .notGrouped }
        let choices = actions.keys.sorted().joined(separator: ", ")
        guard let object = (try? JSONSerialization.jsonObject(with: parametersJSON.isEmpty ? Data("{}".utf8) : parametersJSON))
            as? [String: Any]
        else { return .invalid(reason: "the arguments are not an object") }
        guard let raw = object["action"] as? String else { return .invalid(reason: "missing action (one of \(choices))") }
        let action = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let target = actions[action] else { return .invalid(reason: "unknown action \(raw) (one of \(choices))") }
        let kept = object.filter { target.arguments.contains($0.key) }
        guard let data = try? JSONSerialization.data(withJSONObject: kept, options: [.sortedKeys]) else {
            return .invalid(reason: "the arguments could not be read")
        }
        return .tool(name: target.tool, parametersJSON: data)
    }
}
