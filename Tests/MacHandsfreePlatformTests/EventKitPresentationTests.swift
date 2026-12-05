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

    @Test(arguments: ["title", "list_id", "notes", "due", "completed", "alarms", "start", "due_is_all_day"])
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
