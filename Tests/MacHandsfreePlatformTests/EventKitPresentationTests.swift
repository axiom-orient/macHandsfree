import Foundation
import MacHandsfreeCore
import Testing

#if os(macOS)
  import EventKit
  @testable import MacHandsfreePlatform

  struct EventKitPresentationTests {
    @Test func capturedEnumValuesUseTheSameNamesAsNativePresentation() throws {
      let snapshot = JSONValue.object([
        "status": .integer(Int64(EKEventStatus.confirmed.rawValue)),
        "availability": .integer(Int64(EKEventAvailability.free.rawValue)),
      ])
      let result = try CalendarMutationSnapshot.presentation(snapshot)
      #expect(result["status"]?.stringValue == "confirmed")
      #expect(result["status"]?.stringValue == eventStatus(EKEventStatus.confirmed))
      #expect(result["availability"]?.stringValue == "free")
      #expect(result["availability"]?.stringValue == eventAvailability(EKEventAvailability.free))
      #expect(eventStatus(Int.max) == "unknown")
      #expect(eventAvailability(Int.max) == "unknown")
    }

    @Test func exactSnapshotNumbersKeepTheirStringRepresentationAndRejectNonfiniteValues() throws {
      #expect(try EventKitMutationSnapshot.number(1.25) == JSONValue.string("1.25"))
      do {
        _ = try EventKitMutationSnapshot.number(.infinity)
        Issue.record("A non-finite snapshot value must not be serialized")
      } catch let error as AgentError {
        #expect(error.code == "eventkit_snapshot_unavailable")
      }
    }

    @Test func replacingTimeAlertsPreservesGeofencesAndCustomActions() throws {
      let oldTime = EKAlarm(relativeOffset: -60)
      let custom = EKAlarm(relativeOffset: -120)
      custom.emailAddress = "fixture@example.invalid"
      let geofence = EKAlarm()
      geofence.structuredLocation = EKStructuredLocation(title: "fixture location")
      geofence.proximity = .enter
      let requested = EKAlarm(relativeOffset: -300)
      let replaced = replacingTimeDisplayAlarms([oldTime, custom, geofence], with: [requested])
      #expect(replaced.count == 3)
      #expect(replaced[0] === custom)
      #expect(replaced[1] === geofence)
      #expect(replaced[2] === requested)
      let cleared = replacingTimeDisplayAlarms(replaced, with: [])
      #expect(cleared.count == 2)
      #expect(cleared[0] === custom && cleared[1] === geofence)
    }

    @Test func reminderDateConversionUsesItsFrozenTimeZone() throws {
      let seoul = try #require(TimeZone(identifier: "Asia/Seoul"))
      let newYork = try #require(TimeZone(identifier: "America/New_York"))
      let input = "2026-12-06T11:30:00+09:00"
      let first = try parseReminderDate(input, property: "start", timeZone: seoul)
      let second = try parseReminderDate(input, property: "start", timeZone: newYork)
      #expect(first.date == second.date)
      #expect(first.components.hour == 11)
      #expect(second.components.hour == 21)
      #expect(second.components.day == 5)
      #expect(reminderDateFromComponents(first.components) == first.date)
      #expect(reminderDateFromComponents(second.components) == second.date)
    }

    @Test func allDayDatesRespectDSTAndRejectSkippedLocalDays() throws {
      let newYork = try #require(TimeZone(identifier: "America/New_York"))
      let springStart = try parseCalendarBoundary("2026-03-08", property: "start", allDay: true, timeZone: newYork)
      let springEnd = try parseCalendarBoundary("2026-03-09", property: "end", allDay: true, timeZone: newYork)
      #expect(springEnd.timeIntervalSince(springStart) == 23 * 3600)
      let fallStart = try parseCalendarBoundary("2026-11-01", property: "start", allDay: true, timeZone: newYork)
      let fallEnd = try parseCalendarBoundary("2026-11-02", property: "end", allDay: true, timeZone: newYork)
      #expect(fallEnd.timeIntervalSince(fallStart) == 25 * 3600)
      let apia = try #require(TimeZone(identifier: "Pacific/Apia"))
      #expect(throws: AgentError.self) {
        try parseCalendarBoundary("2011-12-30", property: "start", allDay: true, timeZone: apia)
      }
      #expect(throws: AgentError.self) {
        try parseReminderDate("2011-12-30", property: "due", timeZone: apia)
      }
      let reminder = try parseReminderDate("2026-03-08", property: "due", timeZone: newYork)
      #expect(reminder.components.hour == nil)
      #expect(reminder.components.timeZone == nil)
    }

    @Test func repeatedWallClockTimesCannotSilentlySelectAnotherInstant() throws {
      let zone = try #require(TimeZone(identifier: "America/New_York"))
      let early = try parseReminderDate("2026-11-01T01:30:00-04:00", property: "due", timeZone: zone)
      #expect(throws: AgentError.self) {
        try parseReminderDate("2026-11-01T01:30:00-05:00", property: "due", timeZone: zone)
      }
      let utc = try #require(TimeZone(identifier: "UTC"))
      let late = try parseReminderDate("2026-11-01T01:30:00-05:00", property: "due", timeZone: utc)
      #expect(late.date.timeIntervalSince(early.date) == 3600)
      #expect(reminderDateFromComponents(early.components) == early.date)
      #expect(reminderDateFromComponents(late.components) == late.date)
    }

    private func reminderContent(start: Bool, nanosecond: JSONValue) -> JSONValue {
      let parts = JSONValue.object([
        "calendar": .string("gregorian"), "calendar_time_zone": .string("Asia/Seoul"),
        "time_zone": .string("Asia/Seoul"), "year": .integer(2026), "month": .integer(12), "day": .integer(6),
        "hour": .integer(11), "minute": .integer(30), "second": .integer(0), "nanosecond": nanosecond,
      ])
      let due = JSONValue.string("2026-12-06T02:30:00.000Z")
      return .object([
        "id": .string("fixture"), "list_id": .string("fixture-list"), "title": .string("검증용 할 일"),
        "notes": .null, "url": .null, "completed": .bool(false), "completion_date": .null,
        "priority": .integer(0),
        "recurrence": .null, "alarms": .array([]), "due": due, "due_components": parts,
        "due_is_all_day": .bool(false),
        "start": start ? due : .null, "start_components": start ? parts : .null,
        "start_is_all_day": start ? .bool(false) : .null,
      ])
    }

    @Test func nativeReminderDueSaveAcceptsOnlyEquivalentImplicitStartAndZeroNanoseconds() throws {
      let before = reminderContent(start: false, nanosecond: .integer(0))
      let after = reminderContent(start: true, nanosecond: .null)
      #expect(
        try ReminderSnapshot.matchesSavedContent(requested: before, observed: after, allowImplicitStart: true)
      )
      #expect(
        try !ReminderSnapshot.matchesSavedContent(
          requested: before, observed: after, allowImplicitStart: false))
      let fraction = reminderContent(start: false, nanosecond: .integer(250_000_000))
      #expect(
        try !ReminderSnapshot.matchesSavedContent(
          requested: fraction, observed: after, allowImplicitStart: true))
    }

    @Test func nativeAllDayDueMaySynthesizeOnlyAnOmittedFloatingMidnightStart() throws {
      var before = try reminderContent(start: false, nanosecond: .null).requiredObject()
      var due = try #require(before["due_components"]?.objectValue)
      due["time_zone"] = .null
      for field in ["hour", "minute", "second"] { due[field] = .null }
      before["due_components"] = .object(due)
      before["due_is_all_day"] = .bool(true)
      before["due"] = .string("2026-12-05T15:00:00.000Z")
      var after = before
      var start = due
      for field in ["hour", "minute", "second"] { start[field] = .integer(0) }
      after["start_components"] = .object(start)
      after["start"] = before["due"]
      after["start_is_all_day"] = .bool(false)
      #expect(try ReminderSnapshot.matchesSavedContent(requested: .object(before), observed: .object(after), allowImplicitStart: true))
      #expect(try !ReminderSnapshot.matchesSavedContent(requested: .object(before), observed: .object(after), allowImplicitStart: false))
      // Setting the recurrence can already synthesize an all-day start before the save.
      var synthesizedBeforeSave = before
      synthesizedBeforeSave["start"] = before["due"]
      synthesizedBeforeSave["start_components"] = before["due_components"]
      synthesizedBeforeSave["start_is_all_day"] = .bool(true)
      #expect(try ReminderSnapshot.matchesSavedContent(requested: .object(synthesizedBeforeSave), observed: .object(after), allowImplicitStart: true))
      #expect(try !ReminderSnapshot.matchesSavedContent(requested: .object(synthesizedBeforeSave), observed: .object(after), allowImplicitStart: false))
      for field in ["hour", "minute", "second", "day", "nanosecond", "time_zone", "calendar_time_zone"] {
        var changed = after
        var changedStart = start
        changedStart[field] = field.contains("zone") ? .string("UTC") : .integer(1)
        changed["start_components"] = .object(changedStart)
        #expect(try !ReminderSnapshot.matchesSavedContent(requested: .object(before), observed: .object(changed), allowImplicitStart: true))
      }
    }

    @Test(arguments: ["title", "list_id", "notes", "due", "completed", "alarms", "start", "due_is_all_day", "recurrence", "url", "priority"])
    func nativeReminderSaveStillRejectsChangedContent(field: String) throws {
      let before = reminderContent(start: false, nanosecond: .integer(0))
      var actual = try reminderContent(start: true, nanosecond: .null).requiredObject()
      switch field {
      case "completed", "due_is_all_day": actual[field] = .bool(true)
      case "alarms": actual[field] = .array([.object(["absolute_date": .string("2026-12-06T02:30:00Z")])])
      default: actual[field] = .string("unexpected change")
      }
      #expect(
        try !ReminderSnapshot.matchesSavedContent(
          requested: before, observed: .object(actual), allowImplicitStart: true))
    }

  }
#endif
