"""Exercise the remote CLI against a real Unix listener and stub tunnel transports."""

import concurrent.futures
import json
import os
import runpy
import signal
import socket
import subprocess
import sys
import tempfile
import unittest
import uuid
from pathlib import Path
from unittest.mock import Mock, patch


ROOT = Path(__file__).resolve().parents[2]
CLI = ROOT / "scripts/glance-remote"
TUNNEL = ROOT / "scripts/glance-tunnel.sh"
REVIEW_ID = "64f2c4b8-41d2-418e-b659-539e2bbae6d9"
PARENT_ID = "0DB9BEE8-2C36-43F4-88EE-989983EBC1C4"
REVIEW_KEY = "build-42"
FAILED_CROP_WARNING = (
    "Warning: Upload failed for 2 visual crops. "
    "No local Mac path was sent for the failed uploads.\n"
)


class RemoteCLITests(unittest.TestCase):
    def setUp(self):
        # macOS has a short sockaddr_un limit. Keep mock paths under it.
        directory = tempfile.TemporaryDirectory(dir="/tmp", prefix="glance-")
        self.addCleanup(directory.cleanup)
        self.home = Path(directory.name)
        self.sock = self.home / "hud.sock"
        self.env = dict(os.environ, HOME=str(self.home), GLANCE_SOCKET=str(self.sock))
        for key in ("GLANCE_SERVER", "REX_SERVER", "REX_BLOCK", "REX_SESSION"):
            self.env.pop(key, None)

    def run_cli(self, *args):
        return subprocess.run(
            [sys.executable, str(CLI), *args], cwd=self.home, env=self.env,
            capture_output=True, text=True, timeout=8,
        )

    def exchange(self, args, response, path=None):
        def serve(listener):
            connection, _ = listener.accept()
            with connection, connection.makefile("rb") as request_stream:
                connection.settimeout(5)
                frame = request_stream.readline()
                self.assertTrue(frame.endswith(b"\n"), frame)
                request = json.loads(frame)
                if callable(response):
                    reply = response(request)
                else:
                    reply = response
                if not isinstance(reply, bytes):
                    reply = (json.dumps(reply, ensure_ascii=False) + "\n").encode("utf-8")
                try:
                    connection.sendall(reply[:5])
                    connection.sendall(reply[5:])
                except (BrokenPipeError, ConnectionResetError):
                    if len(reply) <= 1024 * 1024:
                        raise
                return request

        path = self.sock if path is None else path
        path.parent.mkdir(parents=True, exist_ok=True)
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
            listener.settimeout(5)
            listener.bind(str(path))
            listener.listen()
            try:
                with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
                    exchange = pool.submit(serve, listener)
                    process = self.run_cli(*args)
                    request = exchange.result()
            finally:
                path.unlink()
        self.assertGreater(request["sentAtEpochMs"], 0)
        return process, request

    def assert_success(self, process):
        self.assertEqual(process.returncode, 0, process.stderr)
        self.assertEqual(process.stderr, "")

    def test_ping_status_and_close(self):
        for args, command, response, output in (
            (["ping", "--local"], "ping", {"ok": True, "message": "pong"}, None),
            (["ping", "--json"], "ping", {"ok": True, "message": "pong"}, '{"message":"pong","ok":true}'),
            (["status"], "status", {"ok": True, "recentTargets": ["src/app.ts"]},
             '{"ok":true,"recentTargets":["src/app.ts"]}'),
            (["close"], "close", {"ok": True, "message": "HUD closed"}, "HUD closed"),
        ):
            with self.subTest(args=args):
                process, request = self.exchange(args, response)
                self.assert_success(process)
                self.assertEqual(request["command"], command)
                self.assertNotIn("target", request)
                if output is None:
                    self.assertRegex(process.stdout, r"^[0-9]+\.[0-9]{2} ms\n$")
                else:
                    self.assertEqual(process.stdout, output + "\n")

    def test_status_text_and_json_with_optional_web_forwards(self):
        message = "Ready — hud.sock active"
        labels = [
            "devbox-b.example.test 127.0.0.1:49152 → localhost:3000",
            "devbox-a.example.test 127.0.0.1:49153 → localhost:5173",
        ]
        for forwards in (None, [], labels):
            response = {"ok": True, "message": message}
            if forwards is not None:
                response["activeForwards"] = forwards
            with self.subTest(forwards=forwards):
                text, request = self.exchange(["status", "--text"], response)
                self.assert_success(text)
                self.assertEqual(request["command"], "status")
                expected_text = message + "\n"
                if forwards:
                    expected_text += f"Web forwards (2):\n  - {labels[0]}\n  - {labels[1]}\n"
                self.assertEqual(text.stdout, expected_text)

                raw, request = self.exchange(["status", "--json"], response)
                self.assert_success(raw)
                self.assertEqual(request["command"], "status")
                self.assertEqual(json.loads(raw.stdout), response)

    def test_inbox_text_and_json(self):
        items = [
            {"label": "src/app.ts", "status": "queued", "question": "Looks good?"},
            {"label": "README.md", "status": "active"},
        ]
        response = {"ok": True, "inboxItems": items}
        process, request = self.exchange(["inbox"], response)
        self.assert_success(process)
        self.assertEqual(request["command"], "inbox")
        self.assertEqual(process.stdout, "src/app.ts [queued] — Looks good?\nREADME.md [active]\n")
        process, _ = self.exchange(["inbox", "--json"], response)
        self.assert_success(process)
        self.assertEqual(json.loads(process.stdout), response)

    def test_empty_inbox_and_next(self):
        process, _ = self.exchange(["inbox"], {"ok": True, "inboxItems": []})
        self.assert_success(process)
        self.assertEqual(process.stdout, "Review Inbox is empty.\n")
        process, request = self.exchange(
            ["inbox", "next"], {"ok": True, "inboxItems": [], "message": "Inbox item opened"}
        )
        self.assert_success(process)
        self.assertEqual(request["command"], "inbox_next")
        self.assertEqual(process.stdout, "Inbox item opened\n")

    def test_open_target_context_and_flag_precedence(self):
        self.env.update(GLANCE_SERVER="environment-host", REX_SERVER="rex-host",
                        REX_BLOCK="env-block", REX_SESSION="env-session")
        process, request = self.exchange(
            ["open", "src/app.ts:42:8", "--server", "my-devbox", "--mode", "diff",
             "--base", "main", "--clipboard", "--line", "43", "--pwd", "/remote/repo"],
            {"ok": True, "latencyMs": 1.2},
        )
        self.assert_success(process)
        self.assertEqual(process.stdout, "HUD summoned (1.20 ms)\n")
        self.assertEqual(request["command"], "open")
        self.assertEqual(request["target"], {
            "server": "my-devbox", "blockID": "env-block", "sessionID": "env-session",
            "pwd": "/remote/repo", "path": "src/app.ts", "line": 43, "column": 8,
            "mode": "diff", "fallbackClipboard": True, "literalPath": False,
            "diffBaseRef": "main", "callouts": [],
        })

    def test_server_and_pane_defaults(self):
        self.env.update(GLANCE_SERVER="environment-host", REX_SERVER="rex-host",
                        REX_BLOCK="env-block", REX_SESSION="env-session", PWD="/wrong")
        args = ["open", "--block", "explicit-block", "--session", "explicit-session"]
        process, request = self.exchange(args, {"ok": True})
        self.assert_success(process)
        target = request["target"]
        self.assertEqual(target["server"], "environment-host")
        self.assertEqual(target["blockID"], "explicit-block")
        self.assertEqual(target["sessionID"], "explicit-session")
        self.assertEqual(Path(target["pwd"]).resolve(), self.home.resolve())
        self.assertNotIn("path", target)
        del self.env["GLANCE_SERVER"]
        process, request = self.exchange(["open"], {"ok": True})
        self.assert_success(process)
        self.assertEqual(request["target"]["server"], "rex-host")

    def test_missing_server_and_local_override(self):
        for command in ("open", "review"):
            with self.subTest(command=command):
                process = self.run_cli(command, "README.md")
                self.assertEqual(process.returncode, 2)
                self.assertIn("export GLANCE_SERVER=<ssh-host-alias>", process.stderr)
        process, request = self.exchange(["open", "--local", "README.md"], {"ok": True})
        self.assert_success(process)
        self.assertNotIn("server", request["target"])

    def test_literal_path_and_option_delimiter(self):
        process, request = self.exchange(
            ["open", "--local", "--literal-path", "--col", "9", "--", "-asset:10:2"], {"ok": True}
        )
        self.assert_success(process)
        target = request["target"]
        self.assertEqual(target["path"], "-asset:10:2")
        self.assertTrue(target["literalPath"])
        self.assertNotIn("line", target)
        self.assertEqual(target["column"], 9)

    def test_scope_callouts_across_review_targets(self):
        process, request = self.exchange(
            ["review", "--local", "--pwd", "/remote/repo", "src/app.ts:9",
             "--callout", "9:Check café: spelling", "src/lib.ts",
             "--callout", "10-11:question: Why?",
             "--callout", "/remote/repo/./src/lib.ts:12:warn: Check bounds",
             "--callout", "src/other.ts:4-5:Only for another file"],
            {"ok": True, "message": "Review queued"},
        )
        self.assert_success(process)
        self.assertEqual(process.stdout, "Review queued\n")
        review = request["review"]
        self.assertFalse(review["wait"])
        self.assertNotIn("timeoutSeconds", review)
        self.assertEqual(review["actions"], ["approve", "request-changes"])
        app, lib = review["targets"]
        self.assertEqual((app["path"], app["line"], lib["path"]), ("src/app.ts", 9, "src/lib.ts"))
        self.assertEqual(app["callouts"], lib["callouts"][:2])
        self.assertEqual(
            [(c["startLine"], c["endLine"], c["severity"], c["message"]) for c in lib["callouts"]],
            [(9, 9, "info", "Check café: spelling"), (10, 11, "question", "Why?"),
             (12, 12, "warning", "Check bounds")],
        )
        self.assertEqual(lib["callouts"][2]["path"], "/remote/repo/./src/lib.ts")
        for callout in lib["callouts"]:
            uuid.UUID(callout["id"])

    def test_compare_paths(self):
        for paths in (["--compare", "old.png:3", "new.png:4"],
                      ["new.png:4", "--compare", "old.png:3"]):
            with self.subTest(paths=paths):
                process, request = self.exchange(["open", "--local", *paths], {"ok": True})
                self.assert_success(process)
                target = request["target"]
                self.assertEqual(target["compareBeforePath"], "old.png:3")
                self.assertEqual(target["path"], "new.png:4")
                self.assertEqual(target["mode"], "asset")
                self.assertTrue(target["literalPath"])
                self.assertNotIn("line", target)

    def test_blocking_review_output_and_exit_codes(self):
        decisions = (
            ("approved", "Approved", 0),
            ("changes_requested", "Changes requested", 0),
            ("dismissed", "Review dismissed", 2),
            ("timed_out", "Review timed out", 2),
        )
        for decision, label, code in decisions:
            for json_output in (False, True):
                with self.subTest(decision=decision, json=json_output):
                    def reply(request):
                        return {"ok": True, "reviewResult": {
                            "reviewID": request["review"]["reviewID"], "decision": decision,
                            "formattedNotes": "Line 5: Check edge cases", "notes": [],
                        }}

                    args = ["review", "src/app.ts", "--server", "my-devbox", "--wait",
                            "--question", "Check this?", "test/app.ts:5:1",
                            "--timeout", "12.5", "--actions", "request-changes, approve,approve"]
                    if json_output:
                        args.append("--json")
                    process, request = self.exchange(args, reply)
                    self.assertEqual(process.returncode, 0 if json_output else code, process.stderr)
                    self.assertEqual(process.stderr, "")
                    self.assertEqual(request["command"], "review")
                    review = request["review"]
                    uuid.UUID(review["reviewID"])
                    self.assertTrue(review["wait"])
                    self.assertEqual(review["question"], "Check this?")
                    self.assertEqual(review["timeoutSeconds"], 12.5)
                    self.assertEqual(review["actions"], ["request-changes", "approve"])
                    self.assertEqual([t["path"] for t in review["targets"]], ["src/app.ts", "test/app.ts"])
                    if json_output:
                        result = json.loads(process.stdout)
                        self.assertEqual(list(result), sorted(result))
                        self.assertEqual(result, reply(request)["reviewResult"])
                    else:
                        self.assertEqual(process.stdout, label + "\nLine 5: Check edge cases\n")

    def test_delta_review_sends_normalized_parent_uuid(self):
        parent = PARENT_ID.lower()
        for flags in (["--parent", parent], [f"--parent={parent}"]):
            with self.subTest(flags=flags):
                process, request = self.exchange(
                    ["review", "--local", "src/app.ts", *flags], {"ok": True, "message": "Review queued"},
                )
                self.assert_success(process)
                self.assertEqual(request["review"]["parentReviewID"], PARENT_ID)

    def test_delta_review_rejects_invalid_parent_before_contacting_socket(self):
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
            listener.bind(str(self.sock))
            listener.listen()
            listener.setblocking(False)
            for flags, message in (
                (["--parent"], "expected one argument"),
                (["--parent", "not-a-uuid"], "requires a valid review UUID"),
                (["--parent", ""], "requires a valid review UUID"),
                (["--parent="], "requires a valid review UUID"),
            ):
                with self.subTest(flags=flags):
                    process = self.run_cli("review", "--local", *flags)
                    self.assertEqual(process.returncode, 2, process.stderr)
                    self.assertEqual(process.stdout, "")
                    self.assertIn("--parent", process.stderr)
                    self.assertIn(message, process.stderr)
                    with self.assertRaises(BlockingIOError):
                        listener.accept()

    def test_review_and_status_preserve_and_summarize_reviewed_manifest(self):
        artifact = {
            "host": "local", "worktree": "/repo", "base": "main", "path": "src/app.ts",
            "diffSide": "working", "contentDigest": "content", "diffDigest": "diff",
            "frameDigest": "frame", "viewed": True,
        }
        manifest = {
            "parentReviewID": PARENT_ID, "capturedAt": 800000000,
            "viewedArtifacts": [
                artifact, dict(artifact, diffSide="base"), dict(artifact, path="src/lib.ts", viewed=False),
            ],
            "scopePaths": ["src/app.ts", "src/lib.ts"],
        }
        result = {"reviewID": REVIEW_ID, "decision": "approved", "reviewedManifest": manifest}
        receipt = {"reviewID": REVIEW_ID, "state": "completed", "result": result}
        queued = {"ok": True, "reviewID": REVIEW_ID, "reviewReceipt": receipt}
        for args, response, expected_json, expected_text in (
            (["review", "--local", "--wait"], {"ok": True, "reviewResult": result}, result, "Approved\n"),
            (["review", "--local"], queued, queued, f"Review ID: {REVIEW_ID}\n"),
            (["review", "status", REVIEW_ID], {"ok": True, "reviewReceipt": receipt},
             receipt, f"Approved\nReview ID: {REVIEW_ID}\n"),
        ):
            with self.subTest(args=args):
                process, _ = self.exchange([*args, "--json"], response)
                self.assert_success(process)
                self.assertEqual(json.loads(process.stdout), expected_json)
                process, _ = self.exchange([*args, "--text"], response)
                self.assert_success(process)
                self.assertEqual(process.stdout, expected_text + f"Reviewed: 1/2 files (parent: {PARENT_ID})\n")

    def test_idempotent_review_enqueue(self):
        receipt = {
            "reviewID": REVIEW_ID, "idempotencyKey": REVIEW_KEY,
            "state": "pending", "createdAt": 800000000, "hasParkedDraft": False,
        }
        response = {"ok": True, "message": "Review queued", "reviewID": REVIEW_ID,
                    "reviewReceipt": receipt}
        args = ["review", "--local", "app.py", "--idempotency-key", REVIEW_KEY]
        for flags in ([], ["--json"]):
            with self.subTest(flags=flags):
                process, request = self.exchange(args + flags, response)
                self.assert_success(process)
                self.assertEqual(request["command"], "review")
                self.assertEqual(request["review"]["idempotencyKey"], REVIEW_KEY)
                self.assertFalse(request["review"]["wait"])
                self.assertNotIn("idempotencyKey", request)
                if flags:
                    self.assertEqual(json.loads(process.stdout), response)
                else:
                    self.assertEqual(process.stdout, f"Review queued\nReview ID: {REVIEW_ID}\n")

    def test_idempotent_review_conflict(self):
        message = "Idempotency key already used with a different payload."
        response = {"ok": False, "message": message, "conflict": True, "reviewID": REVIEW_ID}
        args = ["review", "--local", "other.py", "--idempotency-key", REVIEW_KEY]
        for flags in ([], ["--json"]):
            with self.subTest(flags=flags):
                process, _ = self.exchange(args + flags, response)
                self.assertEqual(process.returncode, 1)
                self.assertEqual(process.stderr, f"glance-remote: {message}\n")
                if flags:
                    self.assertEqual(json.loads(process.stdout), response)
                else:
                    self.assertEqual(process.stdout, "")

    def test_review_status_pending(self):
        socket_override = self.home / "receipt.sock"
        for lookup, locator in (
            ([REVIEW_ID.upper()], {"reviewID": REVIEW_ID}),
            (["--idempotency-key", REVIEW_KEY], {"idempotencyKey": REVIEW_KEY}),
        ):
            for parked in (False, True):
                receipt = {
                    "reviewID": REVIEW_ID, "idempotencyKey": REVIEW_KEY, "state": "pending",
                    "createdAt": 800000000, "deadlineAt": 800000060, "hasParkedDraft": parked,
                }
                for flags in ([], ["--json"]):
                    with self.subTest(lookup=lookup, parked=parked, flags=flags):
                        process, request = self.exchange(
                            ["review", "status", *lookup, "--socket", str(socket_override), *flags],
                            {"ok": True, "reviewID": REVIEW_ID, "reviewReceipt": receipt},
                            path=socket_override,
                        )
                        self.assert_success(process)
                        request.pop("sentAtEpochMs")
                        self.assertEqual(request, {"command": "review_status", "wait": False, **locator})
                        if flags:
                            self.assertEqual(json.loads(process.stdout), receipt)
                        else:
                            suffix = " — parked draft" if parked else ""
                            self.assertEqual(process.stdout, f"Pending ({REVIEW_ID}){suffix}\n")

    def test_review_status_decisions(self):
        for decision, state, label, code in (
            ("approved", "completed", "Approved", 0),
            ("changes_requested", "completed", "Changes requested", 0),
            ("dismissed", "completed", "Review dismissed", 2),
            ("timed_out", "expired", "Review timed out", 2),
        ):
            result = {"reviewID": REVIEW_ID, "decision": decision, "notes": [],
                      "formattedNotes": "Line 5: Check edge cases"}
            receipt = {
                "reviewID": REVIEW_ID, "idempotencyKey": REVIEW_KEY, "state": state,
                "createdAt": 800000000, "completedAt": 800000060, "hasParkedDraft": False,
                "result": result,
            }
            for lookup in ([REVIEW_ID], ["--idempotency-key", REVIEW_KEY]):
                for flags in ([], ["--json"]):
                    with self.subTest(decision=decision, lookup=lookup, flags=flags):
                        process, request = self.exchange(
                            ["review", "status", *lookup, "--wait", "--timeout", "2.5", *flags],
                            {"ok": True, "reviewID": REVIEW_ID, "reviewReceipt": receipt},
                        )
                        self.assertTrue(request["wait"])
                        self.assertEqual(request["timeoutSeconds"], 2.5)
                        self.assertEqual(process.returncode, 0 if flags else code, process.stderr)
                        self.assertEqual(process.stderr, "")
                        if flags:
                            self.assertEqual(json.loads(process.stdout), receipt)
                        else:
                            self.assertEqual(
                                process.stdout, f"{label}\nReview ID: {REVIEW_ID}\n{result['formattedNotes']}\n"
                            )

    def test_review_status_uses_top_level_result_and_json_fallback(self):
        result = {"reviewID": REVIEW_ID, "decision": "approved", "notes": []}
        response = {"ok": True, "reviewID": REVIEW_ID, "reviewResult": result}
        args = ["review", "status", REVIEW_ID]
        for extra in ({}, {"reviewReceipt": {"reviewID": REVIEW_ID, "state": "completed"}}):
            with self.subTest(extra=extra):
                process, _ = self.exchange(args, {**response, **extra})
                self.assert_success(process)
                self.assertEqual(process.stdout, f"Approved\nReview ID: {REVIEW_ID}\n")
        process, _ = self.exchange(args + ["--json"], response)
        self.assert_success(process)
        self.assertEqual(json.loads(process.stdout), response)

    def test_review_status_error_uses_stderr_in_both_formats(self):
        for flags in ([], ["--json"]):
            with self.subTest(flags=flags):
                process, _ = self.exchange(
                    ["review", "status", REVIEW_ID, *flags],
                    {"ok": False, "message": "Review not found."},
                )
                self.assertEqual(process.returncode, 1)
                self.assertEqual(process.stderr, "glance-remote: Review not found.\n")
                self.assertEqual(process.stdout, "")

    def test_review_status_command_preserves_file_reviews(self):
        self.env["GLANCE_SERVER"] = "devbox"
        for args, expected_path in (
            (["status.py"], "status.py"),
            (["--", "status"], "status"),
            (["--local", "status"], "status"),
        ):
            with self.subTest(args=args):
                process, request = self.exchange(["review", *args], {"ok": True})
                self.assert_success(process)
                self.assertEqual(request["command"], "review")
                self.assertEqual(request["review"]["targets"][0]["path"], expected_path)
                self.assertNotIn("idempotencyKey", request["review"])

    def test_failed_crop_warning_in_review_and_status(self):
        result = {"reviewID": REVIEW_ID, "decision": "approved", "failedCropCount": 2}
        receipt = {"reviewID": REVIEW_ID, "state": "completed", "result": result}
        for args, response, json_value, text in (
            (["review", "--local", "--wait"], {"ok": True, "reviewResult": result},
             result, "Approved\n"),
            (["review", "status", REVIEW_ID], {"ok": True, "reviewReceipt": receipt},
             receipt, f"Approved\nReview ID: {REVIEW_ID}\n"),
        ):
            with self.subTest(args=args):
                process, _ = self.exchange(args, response)
                self.assertEqual(process.returncode, 0)
                self.assertEqual(process.stdout, text)
                self.assertEqual(process.stderr, FAILED_CROP_WARNING)
                process, _ = self.exchange(args + ["--json"], response)
                self.assert_success(process)
                self.assertEqual(json.loads(process.stdout), json_value)

    def test_nonpositive_or_noninteger_crop_counts_do_not_warn(self):
        for count in (0, -1, "2", 2.0, True):
            with self.subTest(count=count):
                process, _ = self.exchange(
                    ["review", "--local", "--wait"],
                    {"ok": True, "reviewResult": {"decision": "approved", "failedCropCount": count}},
                )
                self.assert_success(process)

    def test_review_receipt_argument_validation(self):
        for args, error in (
            (["review", "status"], "one of the arguments"),
            (["review", "status", REVIEW_ID, "--idempotency-key", REVIEW_KEY], "not allowed"),
            (["review", "status", "invalid"], "valid review UUID"),
            (["review", "status", "--idempotency-key", ""], "non-empty idempotency key"),
            (["review", "status", "--idempotency-key", " \t"], "non-empty idempotency key"),
            (["review", "--local", "--idempotency-key", ""], "non-empty idempotency key"),
            (["review", "--local", "--idempotency-key", " \t"], "non-empty idempotency key"),
            (["review", "status", REVIEW_ID, "--timeout", "0"], "positive duration"),
            (["review", "status", REVIEW_ID, "--timeout", "nan"], "positive duration"),
        ):
            with self.subTest(args=args):
                process = self.run_cli(*args)
                self.assertEqual(process.returncode, 2, process.stderr)
                self.assertIn("usage:", process.stderr)
                self.assertIn(error, process.stderr)

    def test_malformed_review_receipt(self):
        for receipt in ("pending", [], True):
            with self.subTest(receipt=receipt):
                process, _ = self.exchange(
                    ["review", "status", REVIEW_ID],
                    {"ok": True, "reviewID": REVIEW_ID, "reviewReceipt": receipt},
                )
                self.assertEqual(process.returncode, 1)
                self.assertEqual(process.stdout, "")
                self.assertEqual(process.stderr, "glance-remote: Rex Glance returned an invalid review receipt.\n")

    def test_socket_timeout_selection(self):
        main = runpy.run_path(str(CLI))["main"]
        for args, timeout, review_timeout in (
            (["ping", "--json"], 5, None),
            (["review", "--local", "--timeout", "2"], 5, 2.0),
            (["review", "--local", "--wait", "--timeout", "2"], 17.0, 2.0),
            (["review", "--local", "--wait"], None, None),
        ):
            with self.subTest(args=args):
                send = Mock(return_value=({"ok": True, "reviewResult": {"decision": "approved"}}, 0.0))
                with patch.dict(main.__globals__, {"round_trip": send}), patch("sys.stdout"):
                    self.assertEqual(main(args), 0)
                _, request, actual_timeout = send.call_args.args
                self.assertEqual(actual_timeout, timeout)
                self.assertEqual(request.get("review", {}).get("timeoutSeconds"), review_timeout)

    def test_review_status_socket_timeout_selection(self):
        main = runpy.run_path(str(CLI))["main"]
        response = {"ok": True, "reviewReceipt": {"reviewID": REVIEW_ID, "state": "pending"}}
        for flags, socket_timeout, wire_timeout in (
            ([], 5, None),
            (["--timeout", "2.5"], 5, 2.5),
            (["--wait"], None, None),
            (["--wait", "--timeout", "2.5"], 17.5, 2.5),
        ):
            with self.subTest(flags=flags):
                send = Mock(return_value=(response, 0.0))
                with patch.dict(main.__globals__, {"round_trip": send}), patch("sys.stdout"):
                    self.assertEqual(main(["review", "status", REVIEW_ID, *flags]), 0)
                _, request, actual_timeout = send.call_args.args
                self.assertEqual(actual_timeout, socket_timeout)
                self.assertEqual(request["wait"], "--wait" in flags)
                if wire_timeout is None:
                    self.assertNotIn("timeoutSeconds", request)
                else:
                    self.assertEqual(request["timeoutSeconds"], wire_timeout)

    def test_interrupt_blocking_review(self):
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
            listener.settimeout(5)
            listener.bind(str(self.sock))
            listener.listen()
            with subprocess.Popen(
                [sys.executable, str(CLI), "review", "--local", "--wait"],
                env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            ) as child:
                try:
                    connection, _ = listener.accept()
                    with connection, connection.makefile("rb") as request:
                        connection.settimeout(5)
                        self.assertTrue(json.loads(request.readline())["review"]["wait"])
                        child.send_signal(signal.SIGINT)
                        stdout, stderr = child.communicate(timeout=5)
                        self.assertEqual(child.returncode, 130)
                        self.assertEqual(stdout, "")
                        self.assertIn("Interrupted", stderr)
                finally:
                    if child.poll() is None:
                        child.kill()

    def test_socket_resolution(self):
        default = self.home / ".cache/rex-glance/hud.sock"
        mac = self.home / "Library/Caches/RexGlance/hud.sock"
        default.parent.mkdir(parents=True)
        default.touch()
        for args, configured, path in (
            (["ping", "--socket", str(self.sock)], "/does/not/exist.sock", self.sock),
            (["ping"], "~/hud.sock", self.sock),
            (["ping"], None, default),
            (["ping"], None, mac),
        ):
            with self.subTest(args=args, configured=configured, path=path):
                if configured is None:
                    self.env.pop("GLANCE_SOCKET", None)
                else:
                    self.env["GLANCE_SOCKET"] = configured
                if path == default:
                    default.unlink()
                    mac.parent.mkdir(parents=True)
                    mac.touch()
                elif path == mac:
                    mac.unlink()
                process, _ = self.exchange(args, {"ok": True}, path=path)
                self.assert_success(process)

    def test_missing_and_unreachable_socket(self):
        for path in (self.sock, self.home / "stale.sock"):
            with self.subTest(path=path):
                if path != self.sock:
                    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as stale:
                        stale.bind(str(path))
                process = self.run_cli("ping", "--socket", str(path))
                self.assertEqual(process.returncode, 1)
                self.assertIn(f"Cannot connect to Rex Glance socket at {path}", process.stderr)
                self.assertIn("./scripts/glance-tunnel.sh <host>", process.stderr)

    def test_server_errors_and_missing_review_decision(self):
        response = {"ok": False, "message": "HUD rejected request"}
        process, _ = self.exchange(["open", "--local"], response)
        self.assertEqual(process.returncode, 1)
        self.assertIn(response["message"], process.stderr)
        process, _ = self.exchange(["open", "--local", "--json"], response)
        self.assertEqual(process.returncode, 1)
        self.assertEqual(json.loads(process.stdout), response)
        process, _ = self.exchange(["review", "--local", "--wait", "--json"], {"ok": True})
        self.assertEqual(process.returncode, 1)
        self.assertIn("did not return a review decision", process.stderr)

    def test_malformed_and_oversized_replies(self):
        for reply, error in (
            (b'{"ok":true}', "complete JSON message"),
            (b'invalid\n', "invalid JSON"),
            (b'{"ok":"true"}\n', "invalid response"),
            (b'x' * (1024 * 1024 + 1) + b'\n', "1 MiB size limit"),
        ):
            with self.subTest(error=error):
                process, _ = self.exchange(["ping"], reply)
                self.assertEqual(process.returncode, 1)
                self.assertIn(error, process.stderr)
        for cmd, reply, error in (
            (["inbox"], {"ok": True, "inboxItems": [None]}, "invalid inbox item"),
            (["inbox"], {"ok": True, "inboxItems": [{"label": "only-label"}]}, "invalid inbox item"),
            (["inbox"], {"ok": True, "inboxItems": "not-a-list"}, "invalid inbox list"),
            (["open", "--local"], {"ok": True, "latencyMs": "fast"}, "invalid latency"),
        ):
            with self.subTest(cmd=cmd, reply=reply):
                process, _ = self.exchange(cmd, reply)
                self.assertEqual(process.returncode, 1)
                self.assertIn(error, process.stderr)
                self.assertNotIn("Traceback", process.stderr)

    def test_help_and_invalid_arguments(self):
        process = self.run_cli("--help")
        self.assert_success(process)
        self.assertIn("review", process.stdout)
        process = self.run_cli("review", "-h")
        self.assert_success(process)
        self.assertIn("--wait", process.stdout)
        self.assertIn("--idempotency-key", process.stdout)
        self.assertIn("glance-remote review status --help", process.stdout)
        process = self.run_cli("review", "status", "-h")
        self.assert_success(process)
        for term in ("REVIEW_ID", "--idempotency-key", "--wait", "--timeout", "--json", "--socket"):
            self.assertIn(term, process.stdout)
        for args in (
            ["inbox", "bad"], ["open", "--local", "a", "b"],
            ["open", "--local", "--callout", "4-2:invalid"],
            ["open", "--local", "--compare", "before"],
            ["open", "--local", "--compare", "before", "after", "--compare", "another"],
            ["open", "--local", "--line", "0"], ["review", "--local", "--actions", "bad"],
            ["review", "--local", "--timeout", "nan"], ["review", "--local", "--timeout", "0"],
            ["open", "--local", "--base="], ["review", "--local", "--base", ""],
            ["review", "--local", "--base", "   "],
        ):
            with self.subTest(args=args):
                process = self.run_cli(*args)
                self.assertEqual(process.returncode, 2, process.stderr)
                self.assertIn("usage:", process.stderr)


    def test_open_web_urls_preserve_ports_and_remote_context(self):
        for path, flags, mode, literal in (
            ("http://localhost:3000", [], "auto", False),
            ("HTTPS://localhost:5173", ["--mode", "web"], "web", False),
            ("http://localhost:3000/app?tab=1:42", ["--url"], "web", True),
        ):
            with self.subTest(path=path, flags=flags):
                process, request = self.exchange(
                    ["open", "--server", "devbox", *flags, path], {"ok": True}
                )
                self.assert_success(process)
                target = request["target"]
                self.assertEqual(target["path"], path)
                self.assertEqual(target["server"], "devbox")
                self.assertEqual(target["mode"], mode)
                self.assertEqual(target["literalPath"], literal)
                self.assertNotIn("line", target)
                self.assertNotIn("column", target)

    def test_open_and_review_preserve_loopback_url_and_origin_over_hud_socket(self):
        host = "devbox-b.example.test"
        session = "session:demo"
        url = "http://localhost:3000/app"
        self.env.update(GLANCE_SERVER=host, REX_SESSION=session)
        for command in ("open", "review"):
            with self.subTest(command=command):
                process, request = self.exchange([command, url], {"ok": True})
                self.assert_success(process)
                self.assertEqual(request["command"], command)
                if command == "review":
                    target, = request["review"]["targets"]
                else:
                    target = request["target"]
                self.assertEqual(
                    (target["server"], target["sessionID"], target["path"]),
                    (host, session, url),
                )

    def test_review_url_alongside_positional_targets(self):
        positional = "https://127.0.0.1:5173"
        url = "http://localhost:3000/settings?tab=1"
        result = {"decision": "approved", "notes": []}
        process, request = self.exchange(
            ["review", "--server", "devbox", positional, "app.py:42", "--url", url, "--wait", "--json"],
            {"ok": True, "reviewResult": result},
        )
        self.assert_success(process)
        self.assertEqual(json.loads(process.stdout), result)
        self.assertTrue(request["review"]["wait"])
        first, file, explicit = request["review"]["targets"]
        self.assertEqual(first["path"], positional)
        self.assertNotIn("line", first)
        self.assertEqual((file["path"], file["line"]), ("app.py", 42))
        self.assertEqual((explicit["path"], explicit["mode"], explicit["server"]), (url, "web", "devbox"))
        self.assertTrue(explicit["literalPath"])

    def test_invalid_web_url_arguments(self):
        url = "http://localhost:3000"
        for args, error in (
            (["--url", ""], "HTTP or HTTPS URL"),
            (["--url", " \t"], "HTTP or HTTPS URL"),
            (["--url", "file:///tmp/qa.html"], "HTTP or HTTPS URL"),
            (["--url", "javascript:alert(1)"], "HTTP or HTTPS URL"),
            (["--url", "data:text/html,hi"], "HTTP or HTTPS URL"),
            (["--url", "ftp://example.test"], "HTTP or HTTPS URL"),
            (["--url", "about:blank"], "HTTP or HTTPS URL"),
            (["--url", "http:///missing-host"], "HTTP or HTTPS URL"),
            (["--url", "http://localhost:3000\nevil"], "HTTP or HTTPS URL"),
            (["--mode", "web"], "HTTP or HTTPS URL"),
            (["--mode", "web", "file:///tmp/qa.html"], "HTTP or HTTPS URL"),
            (["--mode", "web", "javascript:alert(1)"], "HTTP or HTTPS URL"),
            (["--mode", "web", "http:///missing-host"], "HTTP or HTTPS URL"),
            (["http:///missing-host"], "HTTP or HTTPS URL"),
            (["http://localhost:3000\nevil"], "HTTP or HTTPS URL"),
            (["--url", url, "--url", url], "only be used once"),
            (["--compare", "before.png", "--url", url], "--compare cannot"),
            (["--compare", url, "after.png"], "--compare cannot"),
            (["--compare", "before.png", url], "--compare cannot"),
            (["--base", "main", url], "--base cannot"),
        ):
            with self.subTest(args=args):
                # Point to a nonexistent socket; usage rejection must happen before any IPC connect.
                process = self.run_cli("open", "--local", "--socket", "/tmp/never-connect.sock", *args)
                self.assertEqual(process.returncode, 2, process.stderr)
                self.assertIn(error, process.stderr)


class TunnelTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="glance-tunnel-")
        self.addCleanup(directory.cleanup)
        self.home = Path(directory.name)
        self.bin = self.home / "bin"
        self.bin.mkdir()
        self.remote_home = self.home / "remote home"
        self.log = self.home / "transport.log"
        self.env = dict(
            os.environ, HOME=str(self.home), PATH=f"{self.bin}:/usr/bin:/bin",
            TRANSPORT_LOG=str(self.log), REMOTE_HOME=str(self.remote_home),
        )

    def stub(self, name, script, path=None):
        executable = self.bin / name if path is None else path
        executable.parent.mkdir(parents=True, exist_ok=True)
        executable.write_text("#!/bin/bash\nset -eu\n" + script, encoding="utf-8")
        executable.chmod(0o755)

    def run_tunnel(self, *args):
        return subprocess.run(
            [str(TUNNEL), *args], env=self.env, capture_output=True, text=True, timeout=8,
        )

    def test_help_syntax_and_argument_validation(self):
        syntax = subprocess.run(["bash", "-n", str(TUNNEL)], capture_output=True, timeout=8)
        self.assertEqual(syntax.returncode, 0, syntax.stderr)
        process = self.run_tunnel("--help")
        self.assertEqual(process.returncode, 0, process.stderr)
        self.assertIn("--install-remote", process.stdout)
        for args in (
            [], ["my-devbox", "--mode", "invalid"], ["my-devbox", "--session"],
            ["my-devbox", "--unknown"], ["my-devbox", "extra"],
            ["my-devbox", "--remote-socket", "relative.sock"],
            ["my-devbox", "--remote-socket", "~/a:b.sock"],
        ):
            with self.subTest(args=args):
                process = self.run_tunnel(*args)
                self.assertEqual(process.returncode, 2, process.stderr)
                self.assertIn("Usage:", process.stderr)
        self.assertFalse(self.log.exists())

    def test_auto_prefers_bundled_rex_and_keeps_remote_tilde(self):
        bundled = self.home / (
            "Library/Application Support/com.superlogical.rex/RexServer/Versions/"
            "Current/Rex Server.app/Contents/MacOS/rex"
        )
        self.stub("rex", """
if [[ "$*" == "forward new --help" ]]; then
    exit 0
fi
printf '%s\\n' "$@" > "$TRANSPORT_LOG"
""", path=bundled)
        process = self.run_tunnel("my-devbox", "--session", "work session")
        self.assertEqual(process.returncode, 0, process.stderr)
        local = self.home / "Library/Caches/RexGlance/hud.sock"
        self.assertEqual(self.log.read_text().splitlines(), [
            "-S", "my-devbox", "forward", "new", "-R",
            f"~/.cache/rex-glance/hud.sock:{local}", "-s", "work session",
        ])
        self.assertIn("HUD socket is missing", process.stderr)
        self.assertIn("export GLANCE_SERVER=my-devbox", process.stdout)
        self.assertIn("glance-remote ping", process.stdout)

    def test_ssh_fallback_install_quotes_remote_path_and_passes_options(self):
        self.stub("rex", "exit 1\n")
        self.stub("ssh", """
if [[ "$1" == "-N" ]]; then
    printf '%s\\n' "$@" > "$TRANSPORT_LOG"
elif [[ "$1" == "-n" ]]; then
    HOME="$REMOTE_HOME" /bin/sh -c "$3" </dev/null
else
    HOME="$REMOTE_HOME" /bin/sh -c "$2"
fi
""")
        custom = "~/agent's sockets/hud.sock"
        local = self.home / "local sockets/hud.sock"
        process = self.run_tunnel("my-devbox", "--install-remote", "--remote-socket",
                                  custom, "--local-socket", "~/local sockets/hud.sock")
        self.assertEqual(process.returncode, 0, process.stderr)
        installed = self.remote_home / ".local/bin/glance-remote"
        self.assertTrue(os.access(installed, os.X_OK))
        self.assertEqual(installed.read_bytes(), CLI.read_bytes())
        remote = self.remote_home / "agent's sockets/hud.sock"
        self.assertTrue(remote.parent.is_dir())
        self.assertEqual(self.log.read_text().splitlines(), [
            "-N", "-o", "ExitOnForwardFailure=yes", "-o", "ServerAliveInterval=30",
            "-o", "ServerAliveCountMax=3", "-o", "StreamLocalBindUnlink=yes",
            "-R", f"{remote}:{local}", "my-devbox",
        ])
        self.assertIn("export GLANCE_SOCKET=", process.stdout)

    def test_ssh_mode_unlinks_stale_remote_socket_and_rejects_active_socket(self):
        self.stub("rex", "exit 1\n")
        self.stub("ssh", """
if [[ "$1" == "-N" ]]; then
    printf '%s\\n' "$@" > "$TRANSPORT_LOG"
elif [[ "$1" == "-n" ]]; then
    HOME="$REMOTE_HOME" /bin/sh -c "$3" </dev/null
else
    HOME="$REMOTE_HOME" /bin/sh -c "$2"
fi
""")
        # Use a short socket path under /tmp so AF_UNIX fits within macOS sun_path limits.
        short_dir = tempfile.TemporaryDirectory(prefix="gs-", dir="/tmp")
        self.addCleanup(short_dir.cleanup)
        sock_path = Path(short_dir.name) / "hud.sock"

        # 1. Create a stale Unix socket (bound and closed without unlinking).
        stale = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        stale.bind(str(sock_path))
        stale.close()
        self.assertTrue(sock_path.exists())

        process = self.run_tunnel("my-devbox", "--mode", "ssh", "--remote-socket", str(sock_path))
        self.assertEqual(process.returncode, 0, process.stderr)
        self.assertFalse(sock_path.exists(), "Stale remote socket should be unlinked before binding")

        # 2. Create an actively listening Unix socket and verify tunnel refuses to clobber it.
        active = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(active.close)
        active.bind(str(sock_path))
        active.listen(1)
        process = self.run_tunnel("my-devbox", "--mode", "ssh", "--remote-socket", str(sock_path))
        self.assertNotEqual(process.returncode, 0)
        self.assertIn("already active", process.stderr)
        self.assertTrue(sock_path.exists(), "Active remote socket must not be unlinked")


if __name__ == "__main__":
    unittest.main()
