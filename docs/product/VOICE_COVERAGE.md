# What the app can do by voice

The table for step 1 of decision `docs/decisions/2026-11-27-voice-first-doddy.md`: every action a person can tap in the
iPhone app, and whether a voice tool covers it. Built on 27 Nov 2026 from `DoddyApp/Features/` and
`voice-agent/tools.json`. Watch and Mac are paused (ADR-572) and left out. Update a row when a tool lands.

**Status:**
- **voice**: a tool does it.
- **new**: added by the pull request that adds this file.
- **next**: planned for a later step.
- **tap**: stays a tap, for the reason given.

| Screen | Action | Status | Tool or reason |
|---|---|---|---|
| Memories | save, find a note | voice | `save_memory`, `search_memories` |
| Memories | change a note's text | new | `change_note`, at once (the note's history keeps the old words) |
| Memories | delete a note | new | `delete_note`, at once (Undo in Memories) |
| Memories | pin or unpin a note | new | `pin_note`, at once (the opposite undoes it) |
| Memories | undo a delete | tap | the undo window is 10 seconds, shorter than a voice turn: Memories' Undo bar stays the way |
| Memories | make private, change type, read aloud | next | |
| Memories | delete all notes | tap | wipes everything; Settings only |
| Note reminders | set one | voice | `remind_me_about_note` |
| Note reminders | turn one off | new | `cancel_note_reminder`, after a card (it can't be brought back in one step) |
| Note reminders | snooze a due reminder | new | `snooze_note_reminder`, at once (by one hour) |
| Note reminders | done | next | ends a one-off for good: a card, like `cancel_note_reminder` |
| Lists | create, add, tick, remove, read | voice | `create_list`, `add_to_list`, `check_off`, `remove_from_list`, `read_list` |
| Lists | rename, delete, clear ticked | new | `rename_list`, `delete_list`, `clear_ticked`, at once (Undo) |
| Lists | untick all | new | `untick_all`, at once (Undo) |
| Lists | templates, shopping mode, undo a change | next | |
| Sharing | share a list, stop, join, leave | tap | iCloud's own sharing sheet |
| Today | reminders: add, finish, change, delete | voice | `create_reminder`, `change_reminder`, `delete_reminder` |
| Alarms, timers | set, list, turn off an alarm | voice | `set_alarm`, `set_timer`, `list_alarms`, `cancel_alarm` |
| Alarms, timers | stop or pause a timer | next | needs AlarmKit's timers listed (draft #497) |
| Stopwatch (focus off the live agent since 1 Dec 2026) | start, stop, check | voice | `start_stopwatch`, `stop_stopwatch`, `check_stopwatch` (through `clock`); `start_focus`, `stop_focus`, `check_focus` are answered by the app but not on the live agent |
| Focus, stopwatch | pause and resume | new | `pause_resume`, at once (the opposite undoes it) |
| Tasks | hand over, read results | voice | `hand_over_errand`, `check_errands` |
| Tasks | stop a task | new | `cancel_task`, at once ("stop the research") |
| Tasks | delete a task | new | `delete_task`, after a card (it can't be brought back) |
| Studio | make a brief | voice | `make_something` |
| Studio | stop one | new | `cancel_task`, at once |
| Studio | delete one | next | |
| Calls | call me now, later, every morning; stop morning calls | voice | `call_me_now`, `call_me_later`, `call_me_every_morning`, `stop_morning_calls` |
| Calls | cancel a booked call, the call switches, keep a call note | next | the switches with `change_setting` |
| Calls | set the call PIN | tap | a secret is typed, never said aloud |
| Call cases | ask places, book, order | voice | `call_places`; a tap or "tak, zarezerwuj" / "tak, zamów" (step 3) |
| Call cases | call now, cancel, end or take over a live call | next | step 4 (calls protocol) |
| On my radar | follow | voice | `follow_news` |
| On my radar | stop following | new | `unfollow_news` |
| On my radar | reorder, add a feed, summarize or save a story | next | |
| Shopping | find deals | voice | `find_deals` |
| Shopping | price watches and price alerts | next | |
| Trips, flights | plan, find flights | voice | `plan_trip`, `find_flights` |
| Trips, flights | book a flight | voice | `book_flight`; a tap or "tak, zarezerwuj" (step 3) |
| Trips, flights | find trips in email, forget them | next | |
| Parcels | add, refresh, remove | next | |
| Contacts | text a contact from Doddy's number | voice | `text_contact` (step 4): a card with the number and the exact text, then a yes or a tap; the server switch is off until the owner turns it on |
| Contacts | phone a contact and pass on a message | voice | `tell_by_phone` (step 4): a card with the number and exactly what Doddy says, then a tap or "tak, dzwoń"; needs the message agent on the server |
| Contacts | draft a text or email, open a call | voice | `draft_message`, `call_contact` (the user sends or taps Call) |
| Messages, files | ask Claude, make a file | voice | `ask_claude`, `make_document` |
| Messages, files | read Doddy's messages, open a file, delete a conversation | next | |
| Recordings | start, stop, recap | next | |
| Sport, Health | training plan, steps, health week | voice | `open_training_plan`, `read_steps`, `read_health_week` |
| Sport, Health | training log | next | |
| Sport, Health | turn Apple Health on | tap | Apple's own consent sheet |
| Settings | Doddy's style and voice, appearance, his pictures, the island note, listen on open, remember conversations, suggest notes | new | `change_setting`, at once, from a fixed list |
| Settings | routines, notifications, connections | next | each needs its side effect run too |
| Settings | open any of Doddy's screens | new | `open_screen`, at once; the conversation goes on in the Dynamic Island |
| Online accounts | connect, disconnect | tap | Apple and Google require a tap to sign in |
| Online accounts | disconnect | next | |
| Privacy, account | Face ID lock, erase everything, sign out, delete the account | tap | protects everything else; asks Face ID or confirms on screen |
| Payments, invoices | pay for a page | voice | `pay_for_page`; a tap and Face ID (step 3 kept it: Face ID follows anyway) |
| Payments, invoices | the inFakt key | tap | a secret is typed, never said aloud |
| Backup | make, restore | tap | needs Files and a password |
