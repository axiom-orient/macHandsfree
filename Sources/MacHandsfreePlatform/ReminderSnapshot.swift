import Foundation
import MacHandsfreeCore

struct ReminderSnapshot: Sendable, Equatable {
  let id: String
  let listID: String
  let title: String
  let notes: String?
  let url: String?
  let recurrence: JSONValue?
  let completed: Bool
  let completionDate: Date?
  let alarms: [JSONValue]
  let startComponents: DateComponents?
  let start: Date?
  let dueComponents: DateComponents?
  let due: Date?
  let priority: Int

  var json: JSONValue {
    .object([
      "id": .string(id),
      "list_id": .string(listID),
      "title": .string(title),
      "notes": notes.map(JSONValue.string) ?? .null,
      "url": url.map(JSONValue.string) ?? .null,
      "recurrence": recurrence ?? .null,
      "completed": .bool(completed),
      "completion_date": completionDate.map {
        .string(ISO8601DateFormatter.agentString(from: $0))
      } ?? .null,
      "alarms": .array(alarms),
      "start": start.map { .string(ISO8601DateFormatter.agentString(from: $0)) } ?? .null,
      "start_components": startComponents.map(reminderDateComponentsJSON) ?? .null,
      "start_is_all_day": allDayValue(startComponents),
      "due": due.map { .string(ISO8601DateFormatter.agentString(from: $0)) } ?? .null,
      "due_components": dueComponents.map(reminderDateComponentsJSON) ?? .null,
      "due_is_all_day": allDayValue(dueComponents),
      "priority": .integer(Int64(priority)),
    ])
  }

  /// EventKit may synthesize an omitted start from the due date and omit zero nanoseconds.
  /// Keep the returned source unchanged; compare only these equivalent native representations.
  static func matchesSavedContent(
    requested: JSONValue, observed: JSONValue, allowImplicitStart: Bool
  ) throws -> Bool {
    try mismatchedSavedFields(requested: requested, observed: observed, allowImplicitStart: allowImplicitStart).isEmpty
  }

  static func mismatchedSavedFields(
    requested: JSONValue, observed: JSONValue, allowImplicitStart: Bool
  ) throws -> [String] {
    var expected = try comparableContent(requested)
    var actual = try comparableContent(observed)
    let expectedHasNoStart = expected["start"] == .null
      && expected["start_components"] == .null && expected["start_is_all_day"] == .null
    let expectedHasDueStart = expected["start"] != .null && expected["start"] == expected["due"]
      && implicitStartMatchesDue(expected)
    if allowImplicitStart, expectedHasNoStart || expectedHasDueStart,
      actual["due"] != nil, actual["due"] != .null,
      actual["start"] == actual["due"],
      implicitStartMatchesDue(actual)
    {
      // EventKit may synthesize the omitted start either before or during the committed save.
      expected["start"] = .null
      expected["start_components"] = .null
      expected["start_is_all_day"] = .null
      actual["start"] = .null
      actual["start_components"] = .null
      actual["start_is_all_day"] = .null
    }
    return Set(expected.keys).union(actual.keys).filter { expected[$0] != actual[$0] }.sorted()
  }

  private static func implicitStartMatchesDue(_ content: [String: JSONValue]) -> Bool {
    if content["start_components"] == content["due_components"],
      content["start_is_all_day"] == content["due_is_all_day"] { return true }
    // Observed on macOS: an all-day recurring due can synthesize a floating midnight start.
    // Only omitted starts qualify; all other component fields must still match the due exactly.
    guard content["due_is_all_day"] == .bool(true), content["start_is_all_day"] == .bool(false),
      var start = content["start_components"]?.objectValue,
      let due = content["due_components"]?.objectValue,
      start["time_zone"] == .null, due["time_zone"] == .null
    else { return false }
    for field in ["hour", "minute", "second"] {
      guard start[field] == .integer(0), due[field] == .null else { return false }
      start[field] = .null
    }
    return start == due
  }

  private static func comparableContent(_ value: JSONValue) throws -> [String: JSONValue] {
    var content = try value.requiredObject()
    for key in ["id", "completion_date", "list_name", "source_title"] { content.removeValue(forKey: key) }
    if content["notes"] == .string("") { content["notes"] = .null }
    if content["recurrence"] == .array([]) { content["recurrence"] = .null }
    for key in ["start_components", "due_components"] {
      if case .object(var parts) = content[key], parts["nanosecond"] == .null {
        parts["nanosecond"] = .integer(0)
        content[key] = .object(parts)
      }
    }
    return content
  }

}

private func allDayValue(_ components: DateComponents?) -> JSONValue {
  components.map { .bool($0.hour == nil && $0.minute == nil && $0.second == nil) } ?? .null
}

private func reminderDateComponentsJSON(_ components: DateComponents) -> JSONValue {
  func integer(_ value: Int?) -> JSONValue { value.map { .integer(Int64($0)) } ?? .null }
  return .object([
    "calendar": .string(String(describing: components.calendar?.identifier ?? .gregorian)),
    "calendar_time_zone": components.calendar.map { .string($0.timeZone.identifier) } ?? .null,
    "time_zone": components.timeZone.map { .string($0.identifier) } ?? .null,
    "year": integer(components.year), "month": integer(components.month), "day": integer(components.day),
    "hour": integer(components.hour), "minute": integer(components.minute),
    "second": integer(components.second), "nanosecond": integer(components.nanosecond),
  ])
}
