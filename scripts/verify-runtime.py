#!/usr/bin/env python3
"""Verify the built CLI and upstream MCP transport using isolated, disposable data.

Native EventKit checks require --native-eventkit and existing full permissions.
The script never grants permissions, sends messages, or restarts applications.
"""
import argparse
import json
import os
from pathlib import Path
import queue
import signal
import subprocess
import threading
import time
import uuid


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


class Harness:
    def __init__(self, binary, root):
        self.binary = str(binary.resolve())
        self.root = root.resolve()
        self.root.mkdir(parents=True, mode=0o700)
        self.env = dict(os.environ, MAC_HANDSFREE_STATE_DIR=str(self.root / "state"))
        self.commands = {}

    def raw(self, command, data=None, mode=None):
        path = self.commands.get(command, command.replace("_", "-").replace(".", " ")).split()
        result = subprocess.run([self.binary, *path, *([mode] if mode else [])],
                                input=json.dumps(data or {}), text=True, capture_output=True,
                                env=self.env, timeout=45)
        value = json.loads(result.stdout)
        require((result.returncode == 0) == value["ok"], "CLI exit/envelope disagree")
        return value

    def read(self, command, data=None):
        value = self.raw(command, data)
        require(value["ok"], f"{command}: {value.get('error', {}).get('code')}")
        return value["data"]

    def plan(self, command, data):
        value = self.raw(command, data, "plan")
        require(value["ok"], f"{command} plan: {value.get('error', {}).get('code')}")
        return value["data"]["plan"]

    def execute(self, command, plan, key):
        return self.raw(command, {"plan_token": plan["token"], "idempotency_key": key}, "execute")

    def mutate(self, command, data):
        plan, key = self.plan(command, data), str(uuid.uuid4())
        result = self.execute(command, plan, key)
        if not result["ok"]:
            # Preserve exact recovery information locally; never recreate an uncertain mutation.
            pending = self.root / "pending-operation.json"
            pending.write_text(json.dumps({"command": command, "plan": plan, "key": key, "result": result}))
            pending.chmod(0o600)
            raise RuntimeError(f"{command}: {result['error']['code']}; recovery: {pending}")
        receipt = self.read("executions.get", {"idempotency_key": key})["receipt"]
        require(receipt["status"] == "succeeded" and receipt["result"] == result["data"], "Receipt mismatch")
        replay = self.execute(command, plan, key)
        require(replay["ok"] and replay["meta"]["replayed"] and replay["data"] == result["data"], "Replay mismatch")
        return result["data"]


class MCP:
    def __init__(self, h):
        self.process = subprocess.Popen([h.binary, "mcp", "serve"], stdin=subprocess.PIPE,
                                        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                        text=True, env=h.env)
        self.messages = queue.Queue()
        self.diagnostics = []
        def receive():
            for line in self.process.stdout:
                self.messages.put(json.loads(line))
        def diagnostics():
            for line in self.process.stderr:
                self.diagnostics.append(line)
        threading.Thread(target=receive, daemon=True).start()
        threading.Thread(target=diagnostics, daemon=True).start()

    def send(self, identifier, method, params, protocol="2026-07-28"):
        params = dict(params, _meta={"io.modelcontextprotocol/protocolVersion": protocol,
                                    "io.modelcontextprotocol/clientCapabilities": {}})
        self.process.stdin.write(json.dumps({"jsonrpc": "2.0", "id": identifier, "method": method, "params": params}) + "\n")
        self.process.stdin.flush()

    def response(self):
        return self.messages.get(timeout=15)

    def close(self):
        if not self.process.stdin.closed:
            self.process.stdin.close()
        self.process.wait(timeout=15)
        require(self.process.returncode == 0, "MCP server failed to drain")


def verify_runtime(h):
    version = h.read("version")
    commands = h.read("commands.list")["commands"]
    h.commands = {c["id"]: c["cli"] for c in commands}
    require(len(h.commands) == len(commands), "Duplicate command IDs")
    require("executions.get" in h.commands, "Receipt discovery missing")
    absent = h.raw("executions.get", {"idempotency_key": "absent-fixture"})
    require(absent["error"]["code"] == "execution_not_found", "Missing receipt misreported")
    require(not (h.root / "state").exists(), "Read initialized execution state")
    target = h.root / "effect.txt"
    data = {"path": str(target), "content": "검증용 파일\n"}
    plan = h.plan("files.write", data)
    require(not target.exists(), "Prepare changed the filesystem")
    key = str(uuid.uuid4())
    first = h.execute("files.write", plan, key)
    require(first["ok"] and target.read_text() == data["content"], "File execution failed")
    replay = h.execute("files.write", plan, key)
    require(replay["ok"] and replay["meta"]["replayed"] and replay["data"] == first["data"], "Restart replay failed")
    require(h.read("executions.get", {"idempotency_key": key})["receipt"]["result"] == first["data"], "Receipt read failed")
    consumed = h.execute("files.write", plan, str(uuid.uuid4()))
    require(consumed["error"]["code"] == "plan_consumed", "Consumed plan dispatched twice")
    stale = h.plan("files.write", dict(data, overwrite=True))
    target.write_text("changed after review")
    rejected = h.execute("files.write", stale, str(uuid.uuid4()))
    require(not rejected["ok"] and target.read_text() == "changed after review", "Stale preview overwrote current data")
    mcp = MCP(h)
    try:
        mcp.send(1, "tools/list", {})
        tools = mcp.response()["result"]["tools"]
        expected = {c["id"].replace(".", "_") + suffix for c in commands
                    for suffix in (["_plan", "_execute"] if c["kind"] == "mutation" else [""])}
        require({t["name"] for t in tools} == expected, "CLI/MCP discovery diverged")
        mcp.send(2, "tools/call", {"name": "version", "arguments": {}})
        wire_version = mcp.response()["result"]["structuredContent"]["data"]
        require(wire_version == version, "CLI/MCP versions diverged")
        mcp.send(3, "tools/call", {"name": "executions_get", "arguments": {"idempotency_key": key}})
        require(mcp.response()["result"]["structuredContent"]["data"]["receipt"]["status"] == "succeeded", "MCP receipt missing")
        mcp.send(4, "tools/list", {}, protocol="2025-11-25")
        require("error" in mcp.response(), "Unsupported wire protocol accepted")
    finally:
        mcp.close()
    print(f"PASS CLI/MCP discovery ({len(commands)} commands/{len(tools)} tools), no-effect prepare, stale guard, durable replay/receipt, protocol rejection")
    for action in ["cancel", "eof", "kill"]:
        marker = h.root / (action + ".started")
        # The marker proves the child actually started before cancellation/disconnection.
        script = h.root / (action + ".sh")
        script.write_text('#!/bin/sh\necho $$ > "$1"\nsleep 30\n')
        script.chmod(0o700)
        plan = h.plan("process.run", {"executable": str(script), "cwd": str(h.root), "arguments": [str(marker)]})
        key = str(uuid.uuid4())
        mcp = MCP(h)
        mcp.send(10, "tools/call", {"name": "process_run_execute", "arguments": {"plan_token": plan["token"], "idempotency_key": key}})
        try:
            deadline = time.monotonic() + 15
            while not marker.exists() and time.monotonic() < deadline:
                time.sleep(0.05)
            require(marker.exists(), "Child did not launch")
            if action == "cancel":
                mcp.process.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": 10}}) + "\n")
                mcp.process.stdin.flush()
            elif action == "kill":
                mcp.process.kill()
                mcp.process.wait(timeout=5)
            else:
                mcp.close()
            deadline = time.monotonic() + 15
            while True:
                receipt = h.read("executions.get", {"idempotency_key": key})["receipt"]
                if action == "kill" or receipt["status"] != "running" or time.monotonic() > deadline:
                    break
                time.sleep(0.05)
            require(receipt["outcome_uncertain"], "Interrupted effect claimed certainty")
            require(receipt["status"] == ("running" if action == "kill" else "uncertain"), "Interrupted receipt status incorrect")
            retried = h.execute("process.run", plan, key)
            require(not retried["ok"] and retried["error"]["outcome_uncertain"], "Interrupted effect was replayed")
            print(f"PASS MCP {action}: receipt {receipt['status']}; duplicate effect blocked")
        finally:
            if mcp.process.poll() is None:
                mcp.close()
            if action == "kill" and marker.exists():
                # Only our freshly launched child group, whose PID came from its private marker.
                try:
                    os.killpg(int(marker.read_text()), signal.SIGTERM)
                except ProcessLookupError:
                    pass


def verify_eventkit(h):
    privacy = {c["name"]: c["status"] for c in h.read("doctor")["privacy_checks"]}
    require(privacy.get("reminders:access") == "pass" and privacy.get("calendar:access") == "pass",
            "NOT_RUN native EventKit: full Calendar/Reminders permissions required")
    prefix = "macHandsfree 검증 " + uuid.uuid4().hex[:10]
    listing = h.read("reminders.lists.list")
    default = next((v for v in listing["lists"] if v["id"] == listing["default_list_id"]), None)
    require(default is not None and default["editable"], "No editable native default reminder list")
    test_list = h.mutate("reminders.lists.create", {"source_id": default["source_id"], "name": prefix})["list"]
    list_id = test_list["id"]
    # Record only test-created identities, so an interrupted run can be cleaned up explicitly.
    cleanup = h.root / "native-test-identities.json"
    cleanup.write_text(json.dumps({"list_id": list_id, "prefix": prefix}))
    cleanup.chmod(0o600)
    r = h.mutate("reminders.items.create", {"list_id": list_id, "title": prefix,
                 "due": "2030-06-01T11:30:00+09:00", "alarm_dates": [], "recurrence": None})["reminder"]
    rid = r["id"]
    observed = h.read("reminders.items.get", {"reminder_id": rid})["reminder"]
    require(observed["due"] == "2030-06-01T02:30:00.000Z" and observed["alarms"] == [] and not observed["completed"], "Native due/no-alert readback failed")
    updated = h.mutate("reminders.items.update", {"reminder_id": rid, "notes": prefix})["reminder"]
    require(updated["due"] == observed["due"] and updated["alarms"] == [], "Omitted reminder fields changed")
    started = h.mutate("reminders.items.update", {"reminder_id": rid,
                       "start": "2030-05-31T00:30:00Z", "time_zone": "UTC"})["reminder"]
    require(started["start"] == "2030-05-31T00:30:00.000Z" and started["due"] == observed["due"], "Start-only timezone update changed the due")
    stale = h.plan("reminders.items.update", {"reminder_id": rid, "notes": prefix + " stale"})
    h.mutate("reminders.items.update", {"reminder_id": rid, "title": prefix + " changed after review"})
    rejected = h.execute("reminders.items.update", stale, str(uuid.uuid4()))
    require(not rejected["ok"] and rejected["error"]["code"] == "plan_state_changed", "Native stale reminder plan accepted")
    h.mutate("reminders.items.complete", {"reminder_id": rid})
    h.mutate("reminders.items.reopen", {"reminder_id": rid})
    h.mutate("reminders.items.delete", {"reminder_id": rid})
    all_day = h.mutate("reminders.items.create", {"list_id": list_id, "title": prefix + " all-day",
                       "due": "2030-06-02", "alarm_dates": [], "recurrence": {"frequency": "daily", "count": 3}})["reminder"]
    require(all_day["due_is_all_day"] and all_day["recurrence"] is not None, "Native all-day recurrence failed")
    h.mutate("reminders.items.delete", {"reminder_id": all_day["id"]})
    timed = h.mutate("reminders.items.create", {"list_id": list_id, "title": prefix + " timed-repeat",
                     "due": "2030-06-04T09:00:00+09:00", "time_zone": "Asia/Seoul",
                     "alarm_dates": ["2030-06-04T08:30:00+09:00"],
                     "recurrence": {"frequency": "weekly", "count": 3}})["reminder"]
    kept = h.mutate("reminders.items.update", {"reminder_id": timed["id"], "notes": prefix})["reminder"]
    require(kept["alarms"] == timed["alarms"] and kept["recurrence"] == timed["recurrence"], "Omitted alerts/recurrence changed")
    h.mutate("reminders.items.delete", {"reminder_id": kept["id"]})
    h.mutate("reminders.lists.delete", {"list_id": list_id})
    cleanup.unlink()
    calendars = h.read("calendar.calendars.list")
    default_id = calendars["default_calendar_id"]
    require(any(v["id"] == default_id and v["editable"] for v in calendars["calendars"]), "No editable native default calendar")
    e = h.mutate("calendar.events.create", {"calendar_id": default_id, "title": prefix,
                 "start": "2030-06-01T11:30:00+09:00", "end": "2030-06-01T12:00:00+09:00",
                 "notes": prefix, "alarm_offsets_minutes": []})["event"]
    cleanup.write_text(json.dumps({"event_id": e["id"], "occurrence_start": e["occurrence_start"], "prefix": prefix}))
    cleanup.chmod(0o600)
    edited = h.mutate("calendar.events.update", {"event_id": e["id"], "occurrence_start": e["occurrence_start"], "title": prefix + " updated"})["event"]
    require(edited["start"] == e["start"] and edited["notes"] == prefix and edited["alarms"] == [], "Omitted calendar fields changed")
    h.mutate("calendar.events.delete", {"event_id": edited["id"], "occurrence_start": edited["occurrence_start"]})
    cleanup.unlink()
    series = h.mutate("calendar.events.create", {"calendar_id": default_id, "title": prefix + " all-day-series",
                      "start": "2030-06-10", "end": "2030-06-11", "all_day": True,
                      "alarm_offsets_minutes": [], "recurrence": {"frequency": "daily", "count": 3}})["event"]
    cleanup.write_text(json.dumps({"event_id": series["id"], "occurrence_start": series["occurrence_start"], "prefix": prefix}))
    cleanup.chmod(0o600)
    occurrences = h.read("calendar.events.search", {"calendar_ids": [default_id], "query": prefix + " all-day-series",
                          "start": "2030-06-09T00:00:00Z", "end": "2030-06-14T00:00:00Z"})["events"]
    require(len(occurrences) == 3 and all(e["all_day"] for e in occurrences), "Native all-day recurrence expansion failed")
    h.mutate("calendar.events.delete", {"event_id": series["id"], "occurrence_start": series["occurrence_start"], "recurrence_scope": "future"})
    cleanup.unlink()
    print("PASS native EventKit: OS defaults, reminder due/no-alert, start-only UTC, notes/alerts/recurrence preservation, complete/reopen, all-day recurrence; stale native preview rejected; calendar CRUD/all-day recurrence; test data deleted")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--native-eventkit", action="store_true")
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1] / "tmp" / ("verify-" + uuid.uuid4().hex[:10])
    h = Harness(args.binary, root)
    print(f"Artifacts: {root}")
    verify_runtime(h)
    if args.native_eventkit:
        verify_eventkit(h)


if __name__ == "__main__":
    main()
