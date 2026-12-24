from __future__ import annotations

from datetime import datetime, timedelta, timezone
import importlib.util
import io
import json
from pathlib import Path
import queue
import sys
import threading
import time
import types
import unittest
from unittest import mock

BRIDGE_PATH = Path(__file__).resolve().parents[1] / "scripts" / "colab_bridge.py"
_SPEC = importlib.util.spec_from_file_location("colab_bridge", BRIDGE_PATH)
assert _SPEC is not None and _SPEC.loader is not None
colab_bridge = importlib.util.module_from_spec(_SPEC)
sys.modules["colab_bridge"] = colab_bridge
_SPEC.loader.exec_module(colab_bridge)


class PipeTextStream:
    def __init__(self) -> None:
        self._queue: queue.Queue[str | None] = queue.Queue()

    def push(self, obj: dict) -> None:
        self._queue.put(json.dumps(obj) + "\n")

    def close(self) -> None:
        self._queue.put(None)

    def __iter__(self):
        return self

    def __next__(self) -> str:
        item = self._queue.get()
        if item is None:
            raise StopIteration
        return item


class LiveOutStream:
    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._cond = threading.Condition(self._lock)
        self.raw_lines: list[str] = []

    def write(self, data: str) -> int:
        with self._cond:
            for line in data.splitlines(keepends=True):
                self.raw_lines.append(line)
            self._cond.notify_all()
        return len(data)

    def flush(self) -> None:
        return None

    def events(self) -> list[dict]:
        with self._lock:
            return [json.loads(line) for line in self.raw_lines if line.strip()]

    def wait_for(self, predicate, timeout: float = 5.0) -> dict:
        with self._cond:
            end = time.monotonic() + timeout
            while True:
                for line in self.raw_lines:
                    if not line.strip():
                        continue
                    ev = json.loads(line)
                    if predicate(ev):
                        return ev
                remaining = end - time.monotonic()
                if remaining <= 0:
                    raise TimeoutError(f"Timed out waiting for event; saw {self.raw_lines!r}")
                self._cond.wait(timeout=remaining)


class FakeSession:
    def __init__(
        self,
        name: str = "demo",
        token: str = "secret-proxy-token-xyz",
        url: str = "https://example.colab.proxy",
        token_expires_at: datetime | None = None,
        kernel_id: str | None = "k-123",
        session_id: str | None = "s-456",
    ) -> None:
        self.name = name
        self.token = token
        self.url = url
        self.endpoint = "ep-1"
        self.token_expires_at = token_expires_at or (
            datetime.now(timezone.utc) + timedelta(hours=1)
        )
        self.variant = "GPU"
        self.accelerator = "T4"
        self.machine_shape = "STANDARD"
        self.kernel_id = kernel_id
        self.session_id = session_id


class FakeWsClient:
    def __init__(self) -> None:
        self.connection_ready = threading.Event()
        self.connection_ready.set()


class FakeManager:
    def __init__(self) -> None:
        self.client = FakeWsClient()


class FakeKernelClient:
    def __init__(self, on_interrupt=None) -> None:
        self._own_kernel = True
        self._manager = FakeManager()
        self.interrupt_calls = 0
        self._on_interrupt = on_interrupt

    def interrupt(self, timeout: float = 10.0) -> None:
        self.interrupt_calls += 1
        if self._on_interrupt is not None:
            self._on_interrupt()


def build_fake_modules(
    *,
    sessions: dict[str, FakeSession] | None = None,
    get_session_side_effect=None,
    execute_fn=None,
    restart_fn=None,
    on_interrupt=None,
    emit_stray_prints: bool = False,
    connect_side_effect=None,
):
    created_runtimes: list = []
    saved_sessions: list = []
    get_session_calls: list[str] = []

    class FakeColabRuntime:
        def __init__(
            self,
            url,
            token,
            session_name=None,
            history=None,
            kernel_id=None,
            session_id=None,
            on_kernel_started=None,
            on_session_started=None,
        ) -> None:
            self.url = url
            self.token = token
            self.session_name = session_name
            self.kernel_id = kernel_id
            self.session_id = session_id
            self.on_kernel_started = on_kernel_started
            self.on_session_started = on_session_started
            self._kernel_client = None
            self.stop_calls: list[bool] = []
            self.restart_calls = 0
            self.execute_calls: list[tuple[str, float | None]] = []
            created_runtimes.append(self)
            if emit_stray_prints:
                print("[colab] stray banner in __init__")

        @property
        def kernel_client(self):
            if self._kernel_client is None:
                if emit_stray_prints:
                    print("[colab] stray banner in kernel_client")
                if connect_side_effect is not None:
                    connect_side_effect(self)
                kc = FakeKernelClient(on_interrupt=on_interrupt)
                kc._own_kernel = False
                self._kernel_client = kc
                if not self.kernel_id:
                    self.kernel_id = "k-new"
                    if self.on_kernel_started:
                        self.on_kernel_started(self.kernel_id)
                if not self.session_id:
                    self.session_id = "s-new"
                    if self.on_session_started:
                        self.on_session_started(self.session_id)
            return self._kernel_client

        def _execute_streaming(self, code, output_hook, timeout):
            self.execute_calls.append((code, timeout))
            if emit_stray_prints:
                print("[colab] stray banner during execute")
            if execute_fn is not None:
                return execute_fn(self, code, output_hook, timeout)
            return {"content": {"status": "ok", "execution_count": len(self.execute_calls)}}

        def restart(self, timeout=None):
            self.restart_calls += 1
            if emit_stray_prints:
                print("[colab] stray banner during restart")
            if restart_fn is not None:
                restart_fn(self)

        def stop(self, shutdown_kernel=False):
            if emit_stray_prints:
                print("[colab] stray banner during stop")
            self.stop_calls.append(bool(shutdown_kernel))

    class FakeStore:
        def add(self, s):
            saved_sessions.append(s)

    class FakeState:
        def __init__(self) -> None:
            self.store = FakeStore()

        def get_session(self, name: str, ignore_missing_session: bool = False):
            get_session_calls.append(name)
            if emit_stray_prints:
                print("[colab] stray banner in get_session")
            if get_session_side_effect is not None:
                return get_session_side_effect(name, ignore_missing_session)
            return (sessions or {}).get(name)

    colab_pkg = types.ModuleType("colab_cli")
    colab_pkg.__version__ = "0.8.0-test"
    common_mod = types.ModuleType("colab_cli.common")
    common_mod.state = FakeState()
    runtime_mod = types.ModuleType("colab_cli.runtime")
    runtime_mod.ColabRuntime = FakeColabRuntime
    jkc_mod = types.ModuleType("jupyter_kernel_client")
    jkc_mod.KernelClient = FakeKernelClient

    modules = {
        "colab_cli": colab_pkg,
        "colab_cli.common": common_mod,
        "colab_cli.runtime": runtime_mod,
        "jupyter_kernel_client": jkc_mod,
    }
    tracker = {
        "runtimes": created_runtimes,
        "saved_sessions": saved_sessions,
        "get_session_calls": get_session_calls,
    }
    return modules, tracker


class ColabBridgeTest(unittest.TestCase):
    def test_check_reports_compatibility_without_touching_state(self) -> None:
        modules, tracker = build_fake_modules(emit_stray_prints=True)
        out = io.StringIO()
        err = io.StringIO()
        with mock.patch.dict(sys.modules, modules), mock.patch.object(sys, "stderr", err):
            code = colab_bridge.main(["--check"], proto_in=io.StringIO(""), proto_out=out)

        self.assertEqual(code, 0)
        lines = [ln for ln in out.getvalue().splitlines() if ln.strip()]
        self.assertEqual(len(lines), 1)
        payload = json.loads(lines[0])
        self.assertTrue(payload["ok"])
        self.assertEqual(payload["protocol"], 1)
        self.assertIn("colab_cli_version", payload)
        self.assertIn("python_version", payload)
        self.assertEqual(tracker["get_session_calls"], [])
        self.assertEqual(tracker["runtimes"], [])

    def test_simulated_import_error_exits_2(self) -> None:
        def fail_import(name, *args, **kwargs):
            if name.startswith("colab_cli") or name == "jupyter_kernel_client":
                raise ImportError(f"No module named {name!r}")
            return real_import(name, *args, **kwargs)

        real_import = colab_bridge.importlib.import_module
        out_check = io.StringIO()
        with mock.patch.object(colab_bridge.importlib, "import_module", side_effect=fail_import):
            code_check = colab_bridge.main(["--check"], proto_in=io.StringIO(""), proto_out=out_check)

        self.assertEqual(code_check, 2)
        check_payload = json.loads(out_check.getvalue().strip())
        self.assertFalse(check_payload["ok"])
        self.assertEqual(check_payload["code"], "import_error")

        out_sess = io.StringIO()
        with mock.patch.object(colab_bridge.importlib, "import_module", side_effect=fail_import):
            code_sess = colab_bridge.main(
                ["--session", "demo"], proto_in=io.StringIO(""), proto_out=out_sess
            )

        self.assertEqual(code_sess, 2)
        sess_ev = json.loads(out_sess.getvalue().strip())
        self.assertEqual(sess_ev["ev"], "error")
        self.assertEqual(sess_ev["code"], "import_error")
        self.assertFalse(sess_ev["recoverable"])

    def test_missing_session_exits_3_and_never_creates_runtime(self) -> None:
        modules, tracker = build_fake_modules(sessions={})
        out = io.StringIO()
        with mock.patch.dict(sys.modules, modules):
            code = colab_bridge.main(
                ["--session", "missing"], proto_in=io.StringIO(""), proto_out=out
            )

        self.assertEqual(code, 3)
        ev = json.loads(out.getvalue().strip())
        self.assertEqual(ev["ev"], "error")
        self.assertEqual(ev["code"], "session_missing")
        self.assertFalse(ev["recoverable"])
        self.assertEqual(tracker["runtimes"], [])

    def test_auth_failure_exits_4_and_redacts_secrets(self) -> None:
        def auth_boom(name, ignore_missing_session=False):
            raise RuntimeError("401 Unauthorized for colab-runtime-proxy-token=supersecret123")

        modules, _ = build_fake_modules(get_session_side_effect=auth_boom)
        out = io.StringIO()
        with mock.patch.dict(sys.modules, modules):
            code = colab_bridge.main(
                ["--session", "demo"], proto_in=io.StringIO(""), proto_out=out
            )

        self.assertEqual(code, 4)
        raw = out.getvalue()
        self.assertNotIn("supersecret123", raw)
        ev = json.loads(raw.strip())
        self.assertEqual(ev["ev"], "error")
        self.assertEqual(ev["code"], "auth_failed")
        self.assertFalse(ev["recoverable"])

    def test_handshake_streaming_outputs_clear_output_and_update_display(self) -> None:
        session = FakeSession(name="demo", token="tok-never-leak-999")

        def run_exec(rt, code, output_hook, timeout):
            output_hook({
                "header": {"msg_type": "stream"},
                "content": {"name": "stdout", "text": "hello\n"},
            })
            output_hook({
                "header": {"msg_type": "display_data"},
                "content": {
                    "data": {"text/plain": "chart", "image/png": "iVBORw=="},
                    "metadata": {"image/png": {"width": 10}},
                    "transient": {"display_id": "disp-1"},
                },
            })
            output_hook({
                "header": {"msg_type": "update_display_data"},
                "content": {
                    "data": {"text/plain": "chart-v2"},
                    "metadata": {},
                    "transient": {"display_id": "disp-1"},
                },
            })
            output_hook({
                "header": {"msg_type": "clear_output"},
                "content": {"wait": True},
            })
            output_hook({
                "header": {"msg_type": "execute_result"},
                "content": {
                    "execution_count": 7,
                    "data": {"text/plain": "42"},
                    "metadata": {},
                },
            })
            output_hook({
                "header": {"msg_type": "error"},
                "content": {
                    "ename": "ValueError",
                    "evalue": "bad",
                    "traceback": ["Traceback...", "ValueError: bad"],
                },
            })
            return {
                "content": {
                    "status": "error",
                    "execution_count": 7,
                    "ename": "ValueError",
                    "evalue": "bad",
                    "traceback": ["Traceback...", "ValueError: bad"],
                }
            }

        modules, tracker = build_fake_modules(sessions={"demo": session}, execute_fn=run_exec)
        cmds = "\n".join([
            json.dumps({"op": "execute", "job_id": "j1", "code": "1/0", "timeout_sec": 0}),
            json.dumps({"op": "shutdown", "req_id": "s1"}),
        ]) + "\n"
        out = io.StringIO()
        with mock.patch.dict(sys.modules, modules):
            code = colab_bridge.main(["--session", "demo"], proto_in=io.StringIO(cmds), proto_out=out)

        self.assertEqual(code, 0)
        raw = out.getvalue()
        self.assertNotIn("tok-never-leak-999", raw)
        events = [json.loads(line) for line in raw.splitlines() if line.strip()]

        self.assertEqual(events[0]["ev"], "ready")
        self.assertEqual(events[0]["session"], "demo")
        self.assertEqual(events[0]["kernel_id"], "k-123")
        self.assertNotIn("token", events[0])

        self.assertEqual(events[1], {"ev": "status", "state": "busy"})
        self.assertEqual(
            events[2],
            {
                "ev": "output",
                "job_id": "j1",
                "output": {"output_type": "stream", "name": "stdout", "text": "hello\n"},
            },
        )
        self.assertEqual(events[3]["ev"], "output")
        self.assertEqual(events[3]["output"]["output_type"], "display_data")
        self.assertEqual(events[3]["output"]["transient"], {"display_id": "disp-1"})

        self.assertEqual(
            events[4],
            {
                "ev": "update_display",
                "job_id": "j1",
                "data": {"text/plain": "chart-v2"},
                "metadata": {},
                "transient": {"display_id": "disp-1"},
            },
        )
        self.assertEqual(
            events[5],
            {"ev": "clear_output", "job_id": "j1", "wait": True},
        )
        self.assertEqual(events[6]["ev"], "output")
        self.assertEqual(events[6]["output"]["output_type"], "execute_result")
        self.assertEqual(events[6]["output"]["execution_count"], 7)

        self.assertEqual(events[7]["ev"], "output")
        self.assertEqual(events[7]["output"]["output_type"], "error")
        self.assertEqual(events[7]["output"]["ename"], "ValueError")

        self.assertEqual(
            events[8],
            {
                "ev": "job_done",
                "job_id": "j1",
                "status": "error",
                "execution_count": 7,
                "error": "ValueError: bad",
            },
        )
        self.assertEqual(events[9], {"ev": "status", "state": "idle"})
        self.assertEqual(events[10], {"ev": "op_done", "req_id": "s1", "ok": True})

        rt = tracker["runtimes"][0]
        self.assertEqual(rt.execute_calls, [("1/0", None)])
        self.assertEqual(rt.stop_calls, [False])
        self.assertFalse(rt._kernel_client._own_kernel)

    def test_concurrent_ping_and_interrupt_while_execution_blocked(self) -> None:
        session = FakeSession(name="demo")
        started = threading.Event()
        interrupted = threading.Event()

        def blocking_exec(rt, code, output_hook, timeout):
            started.set()
            was_interrupted = interrupted.wait(timeout=5.0)
            if not was_interrupted:
                return {"content": {"status": "ok", "execution_count": 1}}
            output_hook({
                "header": {"msg_type": "error"},
                "content": {
                    "ename": "KeyboardInterrupt",
                    "evalue": "",
                    "traceback": ["KeyboardInterrupt"],
                },
            })
            return {
                "content": {
                    "status": "error",
                    "execution_count": 1,
                    "ename": "KeyboardInterrupt",
                    "evalue": "",
                    "traceback": ["KeyboardInterrupt"],
                }
            }

        modules, tracker = build_fake_modules(
            sessions={"demo": session},
            execute_fn=blocking_exec,
            on_interrupt=lambda: interrupted.set(),
        )
        pipe_in = PipeTextStream()
        live_out = LiveOutStream()
        result_holder: list[int] = []

        def run_bridge() -> None:
            with mock.patch.dict(sys.modules, modules):
                rc = colab_bridge.main(["--session", "demo"], proto_in=pipe_in, proto_out=live_out)
                result_holder.append(rc)

        thread = threading.Thread(target=run_bridge, daemon=True)
        thread.start()

        live_out.wait_for(lambda ev: ev.get("ev") == "ready")
        pipe_in.push({"op": "execute", "job_id": "slow-1", "code": "import time; time.sleep(60)"})
        self.assertTrue(started.wait(timeout=5.0), "execution did not start")

        pipe_in.push({"op": "ping", "req_id": "p1"})
        ping_ev = live_out.wait_for(lambda ev: ev.get("ev") == "op_done" and ev.get("req_id") == "p1")
        self.assertTrue(ping_ev["ok"])
        self.assertFalse(interrupted.is_set(), "ping must complete while cell is still blocked")

        pipe_in.push({"op": "interrupt", "req_id": "int-1", "job_id": "slow-1"})
        int_ev = live_out.wait_for(lambda ev: ev.get("ev") == "op_done" and ev.get("req_id") == "int-1")
        self.assertTrue(int_ev["ok"])

        done_ev = live_out.wait_for(lambda ev: ev.get("ev") == "job_done" and ev.get("job_id") == "slow-1")
        self.assertEqual(done_ev["status"], "error")
        self.assertIn("KeyboardInterrupt", done_ev["error"])

        pipe_in.push({"op": "shutdown", "req_id": "shut-1"})
        live_out.wait_for(lambda ev: ev.get("ev") == "op_done" and ev.get("req_id") == "shut-1")
        pipe_in.close()
        thread.join(timeout=5.0)

        self.assertEqual(result_holder, [0])
        rt = tracker["runtimes"][0]
        self.assertEqual(rt._kernel_client.interrupt_calls, 1)
        self.assertFalse(rt._kernel_client._own_kernel)

    def test_restart_and_shutdown_preserve_own_kernel_false(self) -> None:
        session = FakeSession(name="demo")
        modules, tracker = build_fake_modules(sessions={"demo": session})
        cmds = "\n".join([
            json.dumps({"op": "restart", "req_id": "r1"}),
            json.dumps({"op": "shutdown", "req_id": "s1"}),
        ]) + "\n"
        out = io.StringIO()
        with mock.patch.dict(sys.modules, modules):
            code = colab_bridge.main(["--session", "demo"], proto_in=io.StringIO(cmds), proto_out=out)

        self.assertEqual(code, 0)
        events = [json.loads(line) for line in out.getvalue().splitlines() if line.strip()]
        self.assertEqual(events[0]["ev"], "ready")
        self.assertEqual(events[1], {"ev": "status", "state": "restarting"})
        self.assertEqual(events[2], {"ev": "op_done", "req_id": "r1", "ok": True})
        self.assertEqual(events[3], {"ev": "status", "state": "idle"})
        self.assertEqual(events[4], {"ev": "op_done", "req_id": "s1", "ok": True})

        rt = tracker["runtimes"][0]
        self.assertEqual(rt.restart_calls, 1)
        self.assertEqual(rt.stop_calls, [False])
        self.assertFalse(rt._kernel_client._own_kernel)

    def test_stray_prints_redirected_to_stderr_not_ndjson(self) -> None:
        session = FakeSession(name="demo")
        modules, _ = build_fake_modules(sessions={"demo": session}, emit_stray_prints=True)
        cmds = "\n".join([
            json.dumps({"op": "execute", "job_id": "j1", "code": "x = 1"}),
            json.dumps({"op": "restart", "req_id": "r1"}),
            json.dumps({"op": "shutdown", "req_id": "s1"}),
        ]) + "\n"
        out = io.StringIO()
        err = io.StringIO()
        with mock.patch.dict(sys.modules, modules), mock.patch.object(sys, "stderr", err):
            code = colab_bridge.main(["--session", "demo"], proto_in=io.StringIO(cmds), proto_out=out)

        self.assertEqual(code, 0)
        lines = [line for line in out.getvalue().splitlines() if line.strip()]
        self.assertGreaterEqual(len(lines), 5)
        for line in lines:
            parsed = json.loads(line)
            self.assertIsInstance(parsed, dict)
            self.assertNotIn("stray banner", line)
        self.assertIn("stray banner", err.getvalue())

    def test_token_refresh_before_execute_and_no_mid_execution_replay(self) -> None:
        initial = FakeSession(
            name="demo",
            token="tok-old-111",
            token_expires_at=datetime.now(timezone.utc) + timedelta(minutes=1),
        )
        refreshed = FakeSession(
            name="demo",
            token="tok-new-222",
            token_expires_at=datetime.now(timezone.utc) + timedelta(hours=1),
        )
        fetch_count = 0

        def get_sess(name, ignore_missing_session=False):
            nonlocal fetch_count
            fetch_count += 1
            return initial if fetch_count == 1 else refreshed

        def exec_fail_once(rt, code, output_hook, timeout):
            if code == "boom()":
                raise RuntimeError(f"Connection was lost with token={rt.token}")
            return {"content": {"status": "ok", "execution_count": 1}}

        modules, tracker = build_fake_modules(
            get_session_side_effect=get_sess,
            execute_fn=exec_fail_once,
        )
        cmds = "\n".join([
            json.dumps({"op": "execute", "job_id": "j1", "code": "boom()"}),
            json.dumps({"op": "shutdown", "req_id": "s1"}),
        ]) + "\n"
        out = io.StringIO()
        with mock.patch.dict(sys.modules, modules):
            code = colab_bridge.main(["--session", "demo"], proto_in=io.StringIO(cmds), proto_out=out)

        self.assertEqual(code, 0)
        raw = out.getvalue()
        self.assertNotIn("tok-old-111", raw)
        self.assertNotIn("tok-new-222", raw)
        events = [json.loads(line) for line in raw.splitlines() if line.strip()]
        done = [e for e in events if e.get("ev") == "job_done"][0]
        self.assertEqual(done["status"], "error")
        self.assertIn("REDACTED", done["error"])

        self.assertEqual(len(tracker["runtimes"]), 2)
        self.assertEqual(tracker["runtimes"][0].token, "tok-old-111")
        self.assertEqual(tracker["runtimes"][0].stop_calls, [False])
        self.assertEqual(tracker["runtimes"][0].execute_calls, [])
        self.assertEqual(tracker["runtimes"][1].token, "tok-new-222")
        self.assertEqual(len(tracker["runtimes"][1].execute_calls), 1)

    def test_mid_session_fatal_auth_failed_exits_promptly_without_idle(self) -> None:
        expiring = FakeSession(
            name="demo",
            token="tok-expiring-1",
            token_expires_at=datetime.now(timezone.utc) - timedelta(seconds=10),
        )
        fetch_count = 0

        def get_sess(name, ignore_missing_session=False):
            nonlocal fetch_count
            fetch_count += 1
            if fetch_count == 1:
                return expiring
            raise RuntimeError("401 Unauthorized for token=tok-expiring-1")

        modules, _ = build_fake_modules(get_session_side_effect=get_sess)
        pipe_in = PipeTextStream()
        live_out = LiveOutStream()
        result_holder: list[int] = []

        def run_bridge() -> None:
            with mock.patch.dict(sys.modules, modules):
                rc = colab_bridge.main(["--session", "demo"], proto_in=pipe_in, proto_out=live_out)
                result_holder.append(rc)

        thread = threading.Thread(target=run_bridge, daemon=True)
        thread.start()
        try:
            live_out.wait_for(lambda ev: ev.get("ev") == "ready")
            pipe_in.push({"op": "execute", "job_id": "j-auth", "code": "x = 1"})
            thread.join(timeout=3.0)
            self.assertFalse(
                thread.is_alive(),
                "bridge hung waiting on open blocking stdin after fatal auth_failed",
            )
        finally:
            pipe_in.close()

        self.assertEqual(result_holder, [colab_bridge.EXIT_AUTH_FAILED])
        events = live_out.events()
        err_idx = next(
            i for i, ev in enumerate(events)
            if ev.get("ev") == "error" and ev.get("code") == "auth_failed"
        )
        self.assertFalse(events[err_idx]["recoverable"])
        self.assertNotIn("tok-expiring-1", events[err_idx]["detail"])
        done_ev = next(ev for ev in events if ev.get("ev") == "job_done" and ev.get("job_id") == "j-auth")
        self.assertEqual(done_ev["status"], "error")
        idle_after = [
            ev for ev in events[err_idx:]
            if ev.get("ev") == "status" and ev.get("state") == "idle"
        ]
        self.assertEqual(idle_after, [])

    def test_fatal_session_missing_during_restart_omits_idle(self) -> None:
        expiring = FakeSession(
            name="demo",
            token_expires_at=datetime.now(timezone.utc) - timedelta(seconds=10),
        )
        fetch_count = 0

        def get_sess(name, ignore_missing_session=False):
            nonlocal fetch_count
            fetch_count += 1
            return expiring if fetch_count == 1 else None

        modules, _ = build_fake_modules(get_session_side_effect=get_sess)
        pipe_in = PipeTextStream()
        live_out = LiveOutStream()
        result_holder: list[int] = []

        def run_bridge() -> None:
            with mock.patch.dict(sys.modules, modules):
                rc = colab_bridge.main(["--session", "demo"], proto_in=pipe_in, proto_out=live_out)
                result_holder.append(rc)

        thread = threading.Thread(target=run_bridge, daemon=True)
        thread.start()
        try:
            live_out.wait_for(lambda ev: ev.get("ev") == "ready")
            pipe_in.push({"op": "restart", "req_id": "r-miss"})
            thread.join(timeout=3.0)
            self.assertFalse(thread.is_alive(), "bridge hung after fatal session_missing during restart")
        finally:
            pipe_in.close()

        self.assertEqual(result_holder, [colab_bridge.EXIT_SESSION_MISSING])
        events = live_out.events()
        self.assertIn({"ev": "status", "state": "restarting"}, events)
        err_ev = next(ev for ev in events if ev.get("ev") == "error" and ev.get("code") == "session_missing")
        self.assertFalse(err_ev["recoverable"])
        op_ev = next(ev for ev in events if ev.get("ev") == "op_done" and ev.get("req_id") == "r-miss")
        self.assertFalse(op_ev["ok"])
        self.assertNotIn({"ev": "status", "state": "idle"}, events)

    def test_interrupt_avoids_lazy_kernel_client_and_concurrent_redact_is_thread_safe(self) -> None:
        session = FakeSession(name="demo")
        modules, tracker = build_fake_modules(sessions={"demo": session})
        with mock.patch.dict(sys.modules, modules):
            backend = colab_bridge.ColabBackend.load()

        out = io.StringIO()
        writer = colab_bridge.ProtocolWriter(out)
        bridge = colab_bridge.BridgeSession(backend=backend, writer=writer, session_name="demo")

        kc_accesses = 0

        class GuardedRuntime:
            @property
            def kernel_client(self):
                nonlocal kc_accesses
                kc_accesses += 1
                raise AssertionError("kernel_client must not be lazily accessed by _handle_interrupt")

            def stop(self, shutdown_kernel=False):
                return None

        bridge._runtime = GuardedRuntime()
        bridge._handle_interrupt("int-before-attach")
        self.assertEqual(kc_accesses, 0)

        bridge._runtime = None
        self.assertEqual(bridge.connect(), colab_bridge.EXIT_OK)
        self.assertEqual(len(tracker["runtimes"]), 1)
        bridge._close_current_runtime()
        bridge._handle_interrupt("int-after-close")

        events = [json.loads(line) for line in out.getvalue().splitlines() if line.strip()]
        before_ev = next(ev for ev in events if ev.get("req_id") == "int-before-attach")
        after_ev = next(ev for ev in events if ev.get("req_id") == "int-after-close")
        self.assertFalse(before_ev["ok"])
        self.assertEqual(before_ev["detail"], "Runtime is not connected.")
        self.assertFalse(after_ev["ok"])
        self.assertEqual(after_ev["detail"], "Runtime is not connected.")

        errors: list[BaseException] = []

        def writer_worker() -> None:
            try:
                for i in range(400):
                    bridge._remember_session(FakeSession(token=f"tok-race-{i:04d}"))
            except BaseException as exc:
                errors.append(exc)

        def reader_worker() -> None:
            try:
                for i in range(400):
                    bridge._redact(f"error carrying tok-race-{i:04d}")
            except BaseException as exc:
                errors.append(exc)

        t1 = threading.Thread(target=writer_worker)
        t2 = threading.Thread(target=reader_worker)
        t1.start()
        t2.start()
        t1.join(timeout=5.0)
        t2.join(timeout=5.0)
        self.assertEqual(errors, [])
        self.assertNotIn("tok-race-0399", bridge._redact("leak tok-race-0399"))

    def test_boolean_timeout_sec_rejected_and_broken_pipe_handled_cleanly(self) -> None:
        session = FakeSession(name="demo")
        modules, tracker = build_fake_modules(sessions={"demo": session})
        cmds = "\n".join([
            json.dumps({"op": "execute", "job_id": "j-true", "code": "1+1", "timeout_sec": True}),
            json.dumps({"op": "execute", "job_id": "j-false", "code": "2+2", "timeout_sec": False}),
            json.dumps({"op": "shutdown", "req_id": "s1"}),
        ]) + "\n"
        out = io.StringIO()
        with mock.patch.dict(sys.modules, modules):
            code = colab_bridge.main(["--session", "demo"], proto_in=io.StringIO(cmds), proto_out=out)

        self.assertEqual(code, 0)
        events = [json.loads(line) for line in out.getvalue().splitlines() if line.strip()]
        self.assertIn(
            {
                "ev": "job_done",
                "job_id": "j-true",
                "status": "error",
                "execution_count": None,
                "error": "Invalid timeout_sec.",
            },
            events,
        )
        self.assertIn(
            {
                "ev": "job_done",
                "job_id": "j-false",
                "status": "error",
                "execution_count": None,
                "error": "Invalid timeout_sec.",
            },
            events,
        )
        self.assertEqual(tracker["runtimes"][0].execute_calls, [])

        write_attempts = 0
        broken_callbacks = 0

        class BrokenStream:
            def write(self, data: str) -> int:
                nonlocal write_attempts
                write_attempts += 1
                raise BrokenPipeError("pipe closed")

            def flush(self) -> None:
                return None

        def on_broken() -> None:
            nonlocal broken_callbacks
            broken_callbacks += 1

        pw = colab_bridge.ProtocolWriter(BrokenStream(), on_broken_pipe=on_broken)
        self.assertFalse(pw.emit({"ev": "status", "state": "idle"}))
        self.assertTrue(pw.closed)
        self.assertEqual(write_attempts, 1)
        self.assertEqual(broken_callbacks, 1)
        self.assertFalse(pw.emit({"ev": "status", "state": "busy"}))
        self.assertEqual(write_attempts, 1)
        self.assertEqual(broken_callbacks, 1)


if __name__ == "__main__":
    unittest.main()
