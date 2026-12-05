import Foundation
@testable import MacHandsfreeCore
import MacHandsfreeSQLite
import MacHandsfreeState
import Testing

struct ExecutionRecoveryTests {
  @Test func reopeningRunningExecutionPreservesUncertaintyAndLedger() async throws {
    let directory = try fixtureDirectory()
    defer { removeFixture(directory) }
    let state = try stateStore(in: directory)
    let input = plannedInput(in: directory)
    let preview = JSONValue.object(["expected_revision": .string("fixture-revision")])
    let plan = try await state.createPlan(
      command: "files.write", input: input, preview: preview, lifetime: 600)
    let key = "running-state-fixture"
    let decision = try await state.beginExecution(
      command: plan.command, planToken: plan.token, idempotencyKey: key)
    #expect(decision == .execute(input: input, preview: preview))
    let before = try executionRow(in: directory, key: key)

    let reopened = try stateStore(in: directory)
    do {
      _ = try await reopened.beginExecution(
        command: plan.command, planToken: plan.token, idempotencyKey: key)
      Issue.record("A persisted running execution must not be dispatched or replayed")
    } catch let error as AgentError {
      #expect(error.code == "operation_in_progress")
      #expect(error.exitCode == 6)
      #expect(error.outcomeUncertain)
    }

    let after = try executionRow(in: directory, key: key)
    #expect(after == before)
    #expect(after["status"]?.text == "running")
    #expect(after["result_json"] == SQLiteValue.null)
  }

  @Test func executingPersistedRunningPlanReportsUncertaintyWithoutAnotherEffect() async throws {
    let directory = try fixtureDirectory()
    defer { removeFixture(directory) }
    let state = try stateStore(in: directory)
    let plan = try await state.createPlan(
      command: "files.write", input: plannedInput(in: directory),
      preview: .object(["expected_revision": .string("fixture-revision")]), lifetime: 600)
    let key = "running-pipeline-fixture"
    _ = try await state.beginExecution(
      command: plan.command, planToken: plan.token, idempotencyKey: key)
    let before = try executionRow(in: directory, key: key)

    let executor = RecordingExecutor(result: .object(["written": .bool(true)]))
    let pipeline = ExecutionPipeline(executor: executor, state: try stateStore(in: directory))
    let resolved = try CommandRegistry().resolve(arguments: ["files", "write", "execute"])
    let response = await pipeline.invoke(
      resolved, input: executionInput(plan: plan, key: key))

    #expect(!response.ok)
    #expect(response.error?.code == "operation_in_progress")
    #expect(response.error?.outcomeUncertain == true)
    #expect(response.json["error"]?["outcome_uncertain"]?.boolValue == true)
    #expect(response.json["meta"]?["replayed"]?.boolValue == false)
    #expect(await executor.mutationCount == 0)
    #expect(try executionRow(in: directory, key: key) == before)
    #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "effect.txt").path))
  }

  @Test func completedExecutionReplaysPersistedResultWithoutAnotherEffect() async throws {
    let directory = try fixtureDirectory()
    defer { removeFixture(directory) }
    let state = try stateStore(in: directory)
    let plan = try await state.createPlan(
      command: "files.write", input: plannedInput(in: directory),
      preview: .object(["expected_revision": .string("fixture-revision")]), lifetime: 600)
    let key = "succeeded-pipeline-fixture"
    let result = JSONValue.object(["written": .bool(true), "revision": .string("new-revision")])
    let executor = RecordingExecutor(result: result)
    let pipeline = ExecutionPipeline(executor: executor, state: state)
    let resolved = try CommandRegistry().resolve(arguments: ["files", "write", "execute"])
    let first = await pipeline.invoke(resolved, input: executionInput(plan: plan, key: key))
    try #require(first.ok)
    #expect(first.json["data"] == result)
    #expect(first.json["meta"]?["replayed"]?.boolValue == false)
    #expect(await executor.mutationCount == 1)
    let before = try executionRow(in: directory, key: key)

    let resumedExecutor = RecordingExecutor(result: .null)
    let resumed = ExecutionPipeline(
      executor: resumedExecutor, state: try stateStore(in: directory))
    let replay = await resumed.invoke(resolved, input: executionInput(plan: plan, key: key))

    #expect(replay.ok)
    #expect(replay.error == nil)
    #expect(replay.json["data"] == result)
    #expect(replay.json["meta"]?["replayed"]?.boolValue == true)
    #expect(await resumedExecutor.mutationCount == 0)
    #expect(try executionRow(in: directory, key: key) == before)
  }

  @Test(arguments: ["running", "succeeded", "failed", "uncertain"])
  func receiptInspectionPreservesTheOriginalExecution(status: String) async throws {
    let directory = try fixtureDirectory()
    defer { removeFixture(directory) }
    let state = try stateStore(in: directory)
    let plan = try await state.createPlan(
      command: "files.write", input: plannedInput(in: directory), preview: .object([:]), lifetime: 600)
    let key = "receipt-fixture-" + status
    _ = try await state.beginExecution(command: plan.command, planToken: plan.token, idempotencyKey: key)
    let outcome = JSONValue.object(["written": .bool(true), "outcome_uncertain": .bool(true)])
    if status == "succeeded" {
      try await state.completeSuccess(idempotencyKey: key, result: outcome)
    } else if status != "running" {
      try await state.completeFailure(idempotencyKey: key, error: AgentError(
        code: "fixture_failure", message: "Keep the original failure", outcomeUncertain: status == "uncertain"))
    }
    let before = try executionRow(in: directory, key: key)
    let executor = RecordingExecutor(result: .null)
    let lazy = LazyExecutionStateStore(directory: try StateDirectory(environment: ["MAC_HANDSFREE_STATE_DIR": directory.path]))
    let pipeline = ExecutionPipeline(executor: executor, state: lazy)
    let read = try CommandRegistry().resolve(arguments: ["executions", "get"])
    let response = await pipeline.invoke(read, input: .object(["idempotency_key": .string(key)]))
    try #require(response.ok)
    let receipt = try #require(response.json["data"]?["receipt"])
    #expect(receipt["status"] == .string(status))
    #expect(receipt["command"] == .string(plan.command))
    #expect(receipt["outcome_uncertain"] == .bool(status == "running" || status == "uncertain"))
    #expect(receipt["result"] == (status == "succeeded" ? outcome : .null))
    if status == "failed" || status == "uncertain" {
      #expect(receipt["error"]?["code"] == .string("fixture_failure"))
    }
    #expect(try executionRow(in: directory, key: key) == before)
    #expect(await executor.mutationCount == 0)
    // Terminal failures and uncertain outcomes remain terminal after inspection.
    if status == "failed" || status == "uncertain" {
      await #expect(throws: AgentError.self) {
        try await state.beginExecution(command: plan.command, planToken: plan.token, idempotencyKey: key)
      }
      #expect(try executionRow(in: directory, key: key) == before)
    }
  }

  @Test func missingReceiptDoesNotInitializeState() async throws {
    let directory = try fixtureDirectory()
    defer { removeFixture(directory) }
    let absent = directory.appending(path: "absent")
    let state = LazyExecutionStateStore(directory: try StateDirectory(environment: ["MAC_HANDSFREE_STATE_DIR": absent.path]))
    #expect(try await state.executionReceipt(idempotencyKey: "unknown-fixture") == nil)
    #expect(!FileManager.default.fileExists(atPath: absent.path))
  }

  @Test func malformedReceiptCannotClaimSuccess() async throws {
    let directory = try fixtureDirectory()
    defer { removeFixture(directory) }
    let state = try stateStore(in: directory)
    let plan = try await state.createPlan(
      command: "files.write", input: plannedInput(in: directory), preview: .object([:]), lifetime: 600)
    let key = "malformed-receipt-fixture"
    _ = try await state.beginExecution(command: plan.command, planToken: plan.token, idempotencyKey: key)
    let database = try SQLiteDatabase(path: directory.appending(path: "state.sqlite3").path)
    try database.execute("UPDATE executions SET status = 'succeeded' WHERE idempotency_key = ?", values: [.text(key)])
    await #expect(throws: AgentError.self) { try await state.executionReceipt(idempotencyKey: key) }
  }

  @Test func simultaneousConnectionsCannotDispatchTheSamePlanTwice() async throws {
    let directory = try fixtureDirectory()
    defer { removeFixture(directory) }
    let state = try stateStore(in: directory)
    let other = try stateStore(in: directory)
    let plan = try await state.createPlan(
      command: "files.write", input: plannedInput(in: directory), preview: .object([:]), lifetime: 600)
    let executor = RecordingExecutor(result: .object(["written": .bool(true)]))
    let first = ExecutionPipeline(executor: executor, state: state)
    let second = ExecutionPipeline(executor: executor, state: other)
    let command = try CommandRegistry().resolve(arguments: ["files", "write", "execute"])
    async let left = first.invoke(command, input: executionInput(plan: plan, key: "concurrent-fixture"))
    async let right = second.invoke(command, input: executionInput(plan: plan, key: "concurrent-fixture"))
    let responses = await [left, right]
    #expect(responses.contains { $0.ok })
    #expect(responses.allSatisfy { $0.ok || ($0.error?.code == "operation_in_progress" && $0.error?.outcomeUncertain == true) })
    #expect(await executor.mutationCount == 1)
  }

  @Test func aKeyCannotBeReboundToDifferentInput() async throws {
    let directory = try fixtureDirectory()
    defer { removeFixture(directory) }
    let state = try stateStore(in: directory)
    let first = try await state.createPlan(
      command: "files.write", input: plannedInput(in: directory), preview: .object([:]), lifetime: 600)
    let second = try await state.createPlan(
      command: "files.write", input: .object(["different": .bool(true)]), preview: .object([:]), lifetime: 600)
    _ = try await state.beginExecution(command: first.command, planToken: first.token, idempotencyKey: "conflict-fixture")
    let before = try executionRow(in: directory, key: "conflict-fixture")
    do {
      _ = try await state.beginExecution(command: second.command, planToken: second.token, idempotencyKey: "conflict-fixture")
      Issue.record("An existing operation key must not bind new input")
    } catch let error as AgentError {
      #expect(error.code == "idempotency_conflict")
    }
    #expect(try executionRow(in: directory, key: "conflict-fixture") == before)
  }

  private func fixtureDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return directory
  }

  private func stateStore(in directory: URL) throws -> SQLiteExecutionStateStore {
    try SQLiteExecutionStateStore(
      directory: StateDirectory(environment: ["MAC_HANDSFREE_STATE_DIR": directory.path]))
  }

  private func plannedInput(in directory: URL) -> JSONValue {
    .object([
      "path": .string(directory.appending(path: "effect.txt").path),
      "content": .string("fixture content"),
    ])
  }

  private func executionInput(plan: MutationPlan, key: String) -> JSONValue {
    .object(["plan_token": .string(plan.token), "idempotency_key": .string(key)])
  }

  private func executionRow(in directory: URL, key: String) throws -> [String: SQLiteValue] {
    let database = try SQLiteDatabase(path: directory.appending(path: "state.sqlite3").path)
    return try #require(database.query(
      "SELECT * FROM executions WHERE idempotency_key = ?", values: [.text(key)]).first)
  }

  private func removeFixture(_ directory: URL) {
    do { try FileManager.default.removeItem(at: directory) }
    catch { Issue.record("Execution recovery fixture cleanup failed: \(error)") }
  }
}

private actor RecordingExecutor: CommandExecutor {
  private let result: JSONValue
  private(set) var mutationCount = 0

  init(result: JSONValue) {
    self.result = result
  }

  func preview(command: CommandSpec, input: JSONValue) async throws -> CommandPreview {
    throw AgentError.invalid("This fixture only accepts mutation execution")
  }

  func execute(command: CommandSpec, input: JSONValue) async throws -> JSONValue {
    throw AgentError.invalid("This fixture only accepts mutation execution")
  }

  func executeMutation(
    command: CommandSpec, input: JSONValue, plannedPreview: JSONValue
  ) async throws -> JSONValue {
    mutationCount += 1
    return result
  }
}
