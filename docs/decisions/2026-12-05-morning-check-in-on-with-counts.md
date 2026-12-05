# The morning check-in is on by default, and its notification says how many things wait

- **Date:** 2026-12-05
- **Decided by:** owner, answering "should it be on by default?" and "should the notification show counts like '3 reminders, 2 lists'?": "on by default, yes show counts"
- **Status:** accepted
- **Replaces:** ADR-220's "off until the user turns it on" and "says only 'A quick look at your day?'"

## Why
Doddy speaks up on its own only for things a person set up. The daily heads-up was meant to change that. The morning check-in already gathers today's reminders and lists on the iPhone, but nobody saw it unless they found the switch, and its notification gave no reason to tap.

## Decision
- **Default:** on, 08:00, Monday to Friday (`MorningCheckInSettings.default`, the same as Quick start's suggestion). Weekdays leave the weekend free for Doddy's weekly tips, which skip days a routine comes. Any stored choice wins, so off stays off.
- **No permission prompt at launch:** launch and refreshes never show iOS's notification question; only the Settings switch asks. Settings shows "Notifications are off for Doddy…" until they are allowed.
- **Wording:** the notification gives numbers only: "Today: 3 reminders, 2 lists. A quick look?" / "Na dziś: 3 przypomnienia, 2 listy. Szybki rzut oka?". Polish uses its plural forms. It never gives a note's words or a list's name. Reminders of Private notes are counted, since a number says nothing of their words. With the Face ID lock on (ADR-723), or nothing waiting, it is the plain question.
- **Scheduling:**
  - Mechanism: the next 5 mornings are separate one-time requests, each with its own counts. A repeating request can't change its words.
  - When it reschedules: at launch, and when notes, lists or reminders change (`WidgetSync.refresh` → `MorningCheckInScheduler.refreshIfChanged`), only when a morning's words differ.
  - Budget: 5 is what `NotificationBudget.reserved` already keeps for the check-in.

## Consequences
- **What people see:** existing users who never touched the switch get it too, at 08:00 on weekdays, once notifications are allowed.
- **Lock Screen:** it now shows how many reminders and lists wait, never their content. The privacy policy wording is the owner's (owner queue 26).
- **Stale counts:** counts are as of the last change Doddy saw. A shared list edited by someone else while Doddy is closed can be off. If Doddy isn't opened for five scheduled mornings, the check-ins stop until it is.

## Evidence
Swift package tests (`MorningCheckInTests`: defaults, dates, wording and plurals, counts) ran on Linux. The app code is compiled only by CI's `ios-build`, and nothing has been seen on a device.
