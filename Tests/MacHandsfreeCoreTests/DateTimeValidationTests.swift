import Foundation
import MacHandsfreeCore
import Testing

struct DateTimeValidationTests {
  @Test(arguments: [
    "2026-02-30T11:00:00Z", "2025-02-29T11:00:00.000Z",
    "2026-12-06T24:30:00Z", "2026-12-06T11:60:00Z", "2026-12-06T11:30:60Z",
    "2026-12-06T11:30:00+25:00", "2026-12-06T11:30:00+09:60",
    "2026-12-06T11:30:00Z\n", "2026-12-06T11:30:00Z\r\n",
    "2026-12-06T11:30:00", "2026-12-06T11:30:00.1234567890Z",
  ])
  func impossibleDateTimesFailBeforeDispatch(value: String) throws {
    #expect(JSONSchema.parseRFC3339(value) == nil)
    let command = try #require(CommandRegistry().command(id: "reminders.items.create"))
    #expect(throws: AgentError.self) {
      try command.inputSchema.validate(.object([
        "title": .string("fixture"), "list_id": .string("fixture-list"), "due": .string(value),
      ]))
    }
  }

  @Test func explicitOffsetsAndSubmillisecondsArePreserved() throws {
    let utc = try #require(JSONSchema.parseRFC3339("2026-12-06T02:30:00Z"))
    #expect(JSONSchema.parseRFC3339("2026-12-06T11:30:00+09:00") == utc)
    #expect(JSONSchema.parseRFC3339("2026-12-05T21:30:00-05:00") == utc)
    #expect(JSONSchema.parseRFC3339("2024-02-29T02:30:00Z") != nil)
    let precise = try #require(JSONSchema.parseRFC3339("2026-12-06T02:30:00.123456789Z"))
    #expect(abs(precise.timeIntervalSince(utc) - 0.123456789) < 0.000001)
    #expect(precise != JSONSchema.parseRFC3339("2026-12-06T02:30:00.123Z"))
  }
}
