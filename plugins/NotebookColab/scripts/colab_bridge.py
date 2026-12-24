from __future__ import annotations

import argparse
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
import importlib
import importlib.metadata
import io
import json
import math
import platform
import queue
import re
import sys
import threading
from typing import Any, Callable, Iterable, Optional, TextIO

PROTOCOL_VERSION = 1

EXIT_OK = 0
EXIT_IMPORT_ERROR = 2
EXIT_SESSION_MISSING = 3
EXIT_AUTH_FAILED = 4

DEFAULT_TOKEN_REFRESH_MARGIN_SEC = 300.0

_SECRET_RE = re.compile(
    r"""
    (\b(?:authorization|cookie|set-cookie|x-colab-runtime-proxy-token
        |x-goog-colab-token)(?:['"]?\s*:|['"]\s*,)\s*(?:b?['"])?
        (?:(?:bearer|basic)\s+)?)[^'"\r\n]+
    |((?<![\w-])b?\\?['"](?:[\w-]*token|client_secret|code_verifier)\\?['"]\s*:\s*b?\\?['"])
        (?:[^'"\\]|\\[^'"])*
    |((?:(?<![\w-])|(?<=%[0-9a-f]{2})|(?<=%25[0-9a-f]{2})
        |(?<=\\u[0-9a-f]{4}))
        (?:[\w-]*token|client_secret|code_verifier)(?:=|%(?:25)?3D|\\u003d))
        (?:[^&\s'"#%]|%(?!(?:25)?26)[0-9a-f]{2})*
    |(\b(?:bearer|basic)\s+)[\w.~+/=-]{8,}
    """,
    re.IGNORECASE | re.VERBOSE,
)


@dataclass(frozen=True)
class ExecuteCmd:
    job_id: str
    code: str
    timeout_sec: Optional[float]


@dataclass(frozen=True)
class RestartCmd:
    req_id: Optional[str]


@dataclass(frozen=True)
class ShutdownCmd:
    req_id: Optional[str]


def redact_text(text: str, secrets: Iterable[str] = ()) -> str:
    result = text
    for secret in secrets:
        if secret:
            result = result.replace(secret, "REDACTED")
    return _SECRET_RE.sub(lambda m: m.group(m.lastindex) + "REDACTED", result)


def token_needs_refresh(
    expires_at: Optional[datetime],
    now: Optional[datetime] = None,
    margin_sec: float = DEFAULT_TOKEN_REFRESH_MARGIN_SEC,
) -> bool:
    if expires_at is None:
        return True
    current = now or datetime.now(timezone.utc)
    if current.tzinfo is None:
        current = current.replace(tzinfo=timezone.utc)
    target = expires_at
    if target.tzinfo is None:
        target = target.replace(tzinfo=timezone.utc)
    return (target - current) <= timedelta(seconds=margin_sec)


def get_http_status_code(exc: BaseException) -> Optional[int]:
    response = getattr(exc, "response", None)
    if response is not None:
        code = getattr(response, "status_code", None)
        if isinstance(code, int):
            return code
    code = getattr(exc, "status_code", None)
    if isinstance(code, int):
        return code
    return None


def is_auth_exception(exc: BaseException) -> bool:
    if isinstance(exc, (EOFError, SystemExit)):
        return True
    status = get_http_status_code(exc)
    if status == 401:
        return True
    cls_name = type(exc).__name__.lower()
    mod_name = type(exc).__module__.lower()
    if "auth" in mod_name or "auth" in cls_name or "credential" in cls_name:
        return True
    msg = str(exc).lower()
    return "401" in msg or "unauthorized" in msg or "oauth" in msg


def is_not_found_exception(exc: BaseException) -> bool:
    status = get_http_status_code(exc)
    if status == 404:
        return True
    msg = str(exc).lower()
    return "404" in msg or "not found" in msg


def translate_iopub_message(job_id: str, msg: dict[str, Any]) -> Optional[dict[str, Any]]:
    header = msg.get("header") or {}
    content = msg.get("content") or {}
    msg_type = header.get("msg_type")

    if msg_type == "stream":
        return {
            "ev": "output",
            "job_id": job_id,
            "output": {
                "output_type": "stream",
                "name": content.get("name", "stdout"),
                "text": content.get("text", ""),
            },
        }

    if msg_type == "display_data":
        output: dict[str, Any] = {
            "output_type": "display_data",
            "data": content.get("data") or {},
            "metadata": content.get("metadata") or {},
        }
        if content.get("transient") is not None:
            output["transient"] = content["transient"]
        return {"ev": "output", "job_id": job_id, "output": output}

    if msg_type == "execute_result":
        output = {
            "output_type": "execute_result",
            "data": content.get("data") or {},
            "metadata": content.get("metadata") or {},
            "execution_count": content.get("execution_count"),
        }
        if content.get("transient") is not None:
            output["transient"] = content["transient"]
        return {"ev": "output", "job_id": job_id, "output": output}

    if msg_type == "error":
        return {
            "ev": "output",
            "job_id": job_id,
            "output": {
                "output_type": "error",
                "ename": content.get("ename", "Error"),
                "evalue": content.get("evalue", ""),
                "traceback": content.get("traceback") or [],
            },
        }

    if msg_type == "clear_output":
        return {
            "ev": "clear_output",
            "job_id": job_id,
            "wait": bool(content.get("wait", False)),
        }

    if msg_type == "update_display_data":
        return {
            "ev": "update_display",
            "job_id": job_id,
            "data": content.get("data") or {},
            "metadata": content.get("metadata") or {},
            "transient": content.get("transient") or {},
        }

    return None


class ProtocolWriter:
    def __init__(
        self,
        stream: TextIO,
        on_broken_pipe: Optional[Callable[[], None]] = None,
    ) -> None:
        self._stream = stream
        self._lock = threading.Lock()
        self._closed = False
        self._on_broken_pipe = on_broken_pipe

    @property
    def closed(self) -> bool:
        return self._closed

    def set_on_broken_pipe(self, callback: Optional[Callable[[], None]]) -> None:
        with self._lock:
            self._on_broken_pipe = callback
            already_closed = self._closed
        if already_closed and callback is not None:
            callback()

    def emit(self, payload: dict[str, Any]) -> bool:
        line = json.dumps(payload, ensure_ascii=False) + "\n"
        broken = False
        callback: Optional[Callable[[], None]] = None
        with self._lock:
            if self._closed:
                return False
            try:
                self._stream.write(line)
                self._stream.flush()
            except (BrokenPipeError, OSError):
                self._closed = True
                broken = True
                callback = self._on_broken_pipe
        if broken and callback is not None:
            callback()
        return not broken


class ColabBackend:
    def __init__(self, common_mod: Any, runtime_mod: Any, jkc_mod: Any) -> None:
        self._common = common_mod
        self._runtime_mod = runtime_mod
        self._jkc = jkc_mod

    @classmethod
    def load(cls) -> "ColabBackend":
        common_mod = importlib.import_module("colab_cli.common")
        runtime_mod = importlib.import_module("colab_cli.runtime")
        jkc_mod = importlib.import_module("jupyter_kernel_client")

        state_obj = getattr(common_mod, "state", None)
        if state_obj is None or not callable(getattr(state_obj, "get_session", None)):
            raise ImportError("colab_cli.common.state.get_session is unavailable")

        runtime_cls = getattr(runtime_mod, "ColabRuntime", None)
        if runtime_cls is None:
            raise ImportError("colab_cli.runtime.ColabRuntime is unavailable")
        for attr in ("_execute_streaming", "restart", "stop"):
            if not callable(getattr(runtime_cls, attr, None)):
                raise ImportError(f"ColabRuntime.{attr} is unavailable")

        client_cls = (
            getattr(jkc_mod, "ColabKernelClient", None)
            or getattr(jkc_mod, "KernelClient", None)
            or getattr(jkc_mod, "JupyterKernelClient", None)
        )
        if client_cls is None or not callable(getattr(client_cls, "interrupt", None)):
            raise ImportError("jupyter_kernel_client client class with interrupt() is unavailable")

        return cls(common_mod, runtime_mod, jkc_mod)

    @staticmethod
    def package_version() -> str:
        try:
            return importlib.metadata.version("google-colab-cli")
        except importlib.metadata.PackageNotFoundError:
            colab_pkg = sys.modules.get("colab_cli")
            return str(getattr(colab_pkg, "__version__", "unknown"))

    def get_session(self, name: str) -> Any:
        state_obj = self._common.state
        try:
            return state_obj.get_session(name, ignore_missing_session=True)
        except TypeError:
            try:
                return state_obj.get_session(name)
            except SystemExit:
                return None

    def save_session(self, session: Any) -> None:
        store = getattr(self._common.state, "store", None)
        if store is not None and callable(getattr(store, "add", None)):
            store.add(session)

    def create_runtime(
        self,
        session: Any,
        on_kernel_started: Optional[Callable[[str], None]] = None,
        on_session_started: Optional[Callable[[str], None]] = None,
    ) -> Any:
        runtime_cls = self._runtime_mod.ColabRuntime
        return runtime_cls(
            session.url,
            session.token,
            session_name=getattr(session, "name", None),
            kernel_id=getattr(session, "kernel_id", None),
            session_id=getattr(session, "session_id", None),
            on_kernel_started=on_kernel_started,
            on_session_started=on_session_started,
        )


def _close_runtime_safely(runtime: Any) -> None:
    if runtime is None:
        return
    kc = getattr(runtime, "_kernel_client", None)
    if kc is not None:
        # KernelClient.__del__ checks _own_kernel when tearing down, so keep it False.
        try:
            kc._own_kernel = False
        except Exception:
            pass
    try:
        runtime.stop(shutdown_kernel=False)
    except TypeError:
        try:
            runtime.stop()
        except Exception:
            pass
    except Exception:
        pass


def _is_ws_disconnected(runtime: Any) -> bool:
    kc = getattr(runtime, "_kernel_client", None)
    if kc is None:
        return False
    mgr = getattr(kc, "_manager", None)
    ws_client = getattr(mgr, "client", None) if mgr is not None else None
    ready = getattr(ws_client, "connection_ready", None) if ws_client is not None else None
    if ready is not None and callable(getattr(ready, "is_set", None)):
        return not ready.is_set()
    return False


class BridgeSession:
    def __init__(
        self,
        backend: ColabBackend,
        writer: ProtocolWriter,
        session_name: str,
    ) -> None:
        self._backend = backend
        self._writer = writer
        self._session_name = session_name
        self._session: Any = None
        self._runtime: Any = None
        self._kernel_client: Any = None
        self._runtime_lock = threading.Lock()
        self._work_queue: queue.Queue[Any] = queue.Queue()
        self._secrets: set[str] = set()
        self._secrets_lock = threading.Lock()
        self._exit_code = EXIT_OK
        self._fatal = threading.Event()
        self._pipe_broken = threading.Event()
        self._done_event = threading.Event()
        set_broken = getattr(writer, "set_on_broken_pipe", None)
        if callable(set_broken):
            set_broken(self._on_pipe_broken)

    def _on_pipe_broken(self) -> None:
        self._pipe_broken.set()
        self._done_event.set()
        self._work_queue.put(ShutdownCmd(req_id=None))

    def _remember_session(self, session: Any) -> None:
        self._session = session
        token = getattr(session, "token", None)
        if isinstance(token, str) and token:
            with self._secrets_lock:
                self._secrets.add(token)

    def _redact(self, text: str) -> str:
        with self._secrets_lock:
            secrets = tuple(self._secrets)
        return redact_text(text, secrets)

    def _load_session(self) -> tuple[Optional[Any], Optional[int]]:
        try:
            session = self._backend.get_session(self._session_name)
        except (Exception, SystemExit) as exc:
            if is_auth_exception(exc):
                self._writer.emit({
                    "ev": "error",
                    "code": "auth_failed",
                    "detail": self._redact(f"Authentication failed: {exc}"),
                    "recoverable": False,
                })
                return None, EXIT_AUTH_FAILED
            self._writer.emit({
                "ev": "error",
                "code": "session_error",
                "detail": self._redact(f"Failed to load session '{self._session_name}': {exc}"),
                "recoverable": False,
            })
            return None, EXIT_SESSION_MISSING

        if session is None:
            self._writer.emit({
                "ev": "error",
                "code": "session_missing",
                "detail": f"Session '{self._session_name}' not found.",
                "recoverable": False,
            })
            return None, EXIT_SESSION_MISSING

        self._remember_session(session)
        return session, None

    def _build_runtime(self, session: Any) -> Any:
        def on_kernel_started(kid: str) -> None:
            session.kernel_id = kid
            try:
                self._backend.save_session(session)
            except Exception:
                pass

        def on_session_started(sid: str) -> None:
            session.session_id = sid
            try:
                self._backend.save_session(session)
            except Exception:
                pass

        return self._backend.create_runtime(
            session,
            on_kernel_started=on_kernel_started,
            on_session_started=on_session_started,
        )

    def _replace_runtime(self, new_runtime: Any, new_kc: Any = None) -> None:
        with self._runtime_lock:
            old_runtime = self._runtime
            self._runtime = new_runtime
            self._kernel_client = new_kc
        if old_runtime is not None and old_runtime is not new_runtime:
            _close_runtime_safely(old_runtime)

    def _close_current_runtime(self) -> None:
        self._replace_runtime(None, None)

    def _attach_kernel(self, runtime: Any) -> Any:
        kc = runtime.kernel_client
        if kc is not None:
            try:
                kc._own_kernel = False
            except Exception:
                pass
        return kc

    def _retry_connect_after_error(self, exc: BaseException, allow_refresh: bool) -> Optional[int]:
        if allow_refresh and (is_auth_exception(exc) or not is_not_found_exception(exc)):
            refreshed, err_code = self._load_session()
            if err_code is not None:
                return err_code
            rt = self._build_runtime(refreshed)
            try:
                kc = self._attach_kernel(rt)
                self._replace_runtime(rt, kc)
                return None
            except (Exception, SystemExit) as retry_exc:
                _close_runtime_safely(rt)
                exc = retry_exc

        if is_not_found_exception(exc):
            self._writer.emit({
                "ev": "error",
                "code": "session_missing",
                "detail": self._redact(f"Session '{self._session_name}' is no longer available: {exc}"),
                "recoverable": False,
            })
            return EXIT_SESSION_MISSING
        if is_auth_exception(exc):
            self._writer.emit({
                "ev": "error",
                "code": "auth_failed",
                "detail": self._redact(f"Authentication failed: {exc}"),
                "recoverable": False,
            })
            return EXIT_AUTH_FAILED
        raise exc

    def _connect_with_refresh(self, allow_refresh: bool = True) -> Optional[int]:
        session = self._session
        if session is None:
            session, err_code = self._load_session()
            if err_code is not None:
                return err_code

        existing_rt = self._runtime
        if existing_rt is not None:
            try:
                kc = self._attach_kernel(existing_rt)
                with self._runtime_lock:
                    if self._runtime is existing_rt:
                        self._kernel_client = kc
                return None
            except (Exception, SystemExit) as exc:
                self._close_current_runtime()
                return self._retry_connect_after_error(exc, allow_refresh)

        rt = self._build_runtime(session)
        try:
            kc = self._attach_kernel(rt)
            self._replace_runtime(rt, kc)
            return None
        except (Exception, SystemExit) as exc:
            _close_runtime_safely(rt)
            return self._retry_connect_after_error(exc, allow_refresh)

    def _prepare_before_send(self) -> tuple[Optional[Any], Optional[int]]:
        session = self._session
        needs_refresh = session is None or token_needs_refresh(
            getattr(session, "token_expires_at", None)
        )
        rt = self._runtime
        ws_down = rt is not None and _is_ws_disconnected(rt)

        if needs_refresh or ws_down:
            old_token = getattr(session, "token", None) if session is not None else None
            old_url = getattr(session, "url", None) if session is not None else None
            refreshed, err_code = self._load_session()
            if err_code is not None:
                return None, err_code
            token_changed = (
                getattr(refreshed, "token", None) != old_token
                or getattr(refreshed, "url", None) != old_url
            )
            if ws_down or token_changed or self._runtime is None:
                self._close_current_runtime()

        if self._runtime is None:
            err_code = self._connect_with_refresh(allow_refresh=not needs_refresh)
            if err_code is not None:
                return None, err_code

        return self._runtime, None

    def connect(self) -> int:
        session, err_code = self._load_session()
        if err_code is not None:
            return err_code
        try:
            err_code = self._connect_with_refresh(allow_refresh=True)
        except (Exception, SystemExit) as exc:
            self._writer.emit({
                "ev": "error",
                "code": "connect_failed",
                "detail": self._redact(str(exc)),
                "recoverable": False,
            })
            return EXIT_SESSION_MISSING

        if err_code is not None:
            return err_code

        session = self._session
        rt = self._runtime
        self._writer.emit({
            "ev": "ready",
            "protocol": PROTOCOL_VERSION,
            "session": self._session_name,
            "kernel_id": getattr(rt, "kernel_id", None) or getattr(session, "kernel_id", None),
            "session_id": getattr(rt, "session_id", None) or getattr(session, "session_id", None),
            "variant": getattr(session, "variant", "DEFAULT"),
            "accelerator": getattr(session, "accelerator", "NONE"),
            "machine_shape": getattr(session, "machine_shape", "STANDARD"),
        })
        return EXIT_OK

    def _handle_execute(self, cmd: ExecuteCmd) -> None:
        self._writer.emit({"ev": "status", "state": "busy"})
        try:
            rt, fatal_code = self._prepare_before_send()
        except (Exception, SystemExit) as exc:
            self._writer.emit({
                "ev": "job_done",
                "job_id": cmd.job_id,
                "status": "error",
                "execution_count": None,
                "error": self._redact(str(exc)),
            })
            self._writer.emit({"ev": "status", "state": "idle"})
            return

        if fatal_code is not None or rt is None:
            self._writer.emit({
                "ev": "job_done",
                "job_id": cmd.job_id,
                "status": "error",
                "execution_count": None,
                "error": "Session unavailable.",
            })
            self._exit_code = fatal_code or EXIT_SESSION_MISSING
            self._fatal.set()
            return

        saw_error_output = False

        def on_iopub(msg: dict[str, Any]) -> None:
            nonlocal saw_error_output
            translated = translate_iopub_message(cmd.job_id, msg)
            if translated is None:
                return
            if (
                translated.get("ev") == "output"
                and (translated.get("output") or {}).get("output_type") == "error"
            ):
                saw_error_output = True
            self._writer.emit(translated)

        try:
            reply = rt._execute_streaming(cmd.code, on_iopub, cmd.timeout_sec)
        except (Exception, SystemExit) as exc:
            if _is_ws_disconnected(rt) or "connection was lost" in str(exc).lower() or "kernel dead" in str(exc).lower():
                self._close_current_runtime()
            self._writer.emit({
                "ev": "job_done",
                "job_id": cmd.job_id,
                "status": "error",
                "execution_count": None,
                "error": self._redact(str(exc)),
            })
            self._writer.emit({"ev": "status", "state": "idle"})
            return

        reply_content = reply.get("content", {}) if isinstance(reply, dict) else {}
        raw_status = reply_content.get("status", "ok")
        status = raw_status if raw_status in ("ok", "error", "aborted") else "error"
        execution_count = reply_content.get("execution_count")
        error_text: Optional[str] = None

        if status == "error":
            ename = reply_content.get("ename", "Error")
            evalue = reply_content.get("evalue", "")
            if not saw_error_output:
                self._writer.emit({
                    "ev": "output",
                    "job_id": cmd.job_id,
                    "output": {
                        "output_type": "error",
                        "ename": ename,
                        "evalue": evalue,
                        "traceback": reply_content.get("traceback") or [],
                    },
                })
            error_text = self._redact(f"{ename}: {evalue}" if evalue else str(ename))
        elif status == "aborted":
            error_text = "Execution aborted."

        self._writer.emit({
            "ev": "job_done",
            "job_id": cmd.job_id,
            "status": status,
            "execution_count": execution_count,
            "error": error_text,
        })
        self._writer.emit({"ev": "status", "state": "idle"})

    def _handle_restart(self, cmd: RestartCmd) -> None:
        self._writer.emit({"ev": "status", "state": "restarting"})
        ok = False
        detail: Optional[str] = None
        is_fatal = False
        try:
            rt, fatal_code = self._prepare_before_send()
            if fatal_code is not None or rt is None:
                detail = "Session unavailable."
                self._exit_code = fatal_code or EXIT_SESSION_MISSING
                self._fatal.set()
                is_fatal = True
            else:
                try:
                    rt.restart()
                    kc = self._attach_kernel(rt)
                    with self._runtime_lock:
                        if self._runtime is rt:
                            self._kernel_client = kc
                    ok = True
                except (Exception, SystemExit) as exc:
                    if is_auth_exception(exc):
                        self._close_current_runtime()
                        rt2, fatal2 = self._prepare_before_send()
                        if fatal2 is None and rt2 is not None:
                            rt2.restart()
                            kc2 = self._attach_kernel(rt2)
                            with self._runtime_lock:
                                if self._runtime is rt2:
                                    self._kernel_client = kc2
                            ok = True
                        else:
                            detail = self._redact(str(exc))
                            self._exit_code = fatal2 or EXIT_AUTH_FAILED
                            self._fatal.set()
                            is_fatal = True
                    else:
                        detail = self._redact(str(exc))
        except (Exception, SystemExit) as exc:
            detail = self._redact(str(exc))

        resp: dict[str, Any] = {"ev": "op_done", "req_id": cmd.req_id, "ok": ok}
        if detail is not None:
            resp["detail"] = detail
        self._writer.emit(resp)
        if not is_fatal:
            self._writer.emit({"ev": "status", "state": "idle"})

    def _handle_interrupt(self, req_id: Optional[str]) -> None:
        with self._runtime_lock:
            kc = self._kernel_client
        if kc is None:
            self._writer.emit({
                "ev": "op_done",
                "req_id": req_id,
                "ok": False,
                "detail": "Runtime is not connected.",
            })
            return
        try:
            kc.interrupt()
            self._writer.emit({"ev": "op_done", "req_id": req_id, "ok": True})
        except (Exception, SystemExit) as exc:
            self._writer.emit({
                "ev": "op_done",
                "req_id": req_id,
                "ok": False,
                "detail": self._redact(str(exc)),
            })

    def _drain_pending_on_fatal(self) -> None:
        while True:
            try:
                pending = self._work_queue.get_nowait()
            except queue.Empty:
                return
            try:
                if isinstance(pending, ExecuteCmd):
                    self._writer.emit({
                        "ev": "job_done",
                        "job_id": pending.job_id,
                        "status": "error",
                        "execution_count": None,
                        "error": "Session unavailable.",
                    })
                elif isinstance(pending, RestartCmd):
                    self._writer.emit({
                        "ev": "op_done",
                        "req_id": pending.req_id,
                        "ok": False,
                        "detail": "Session unavailable.",
                    })
                elif isinstance(pending, ShutdownCmd) and pending.req_id is not None:
                    self._writer.emit({"ev": "op_done", "req_id": pending.req_id, "ok": True})
            finally:
                self._work_queue.task_done()

    def _worker_loop(self) -> None:
        while True:
            cmd = self._work_queue.get()
            try:
                if isinstance(cmd, ShutdownCmd):
                    self._close_current_runtime()
                    if cmd.req_id is not None:
                        self._writer.emit({"ev": "op_done", "req_id": cmd.req_id, "ok": True})
                    self._done_event.set()
                    return
                if self._pipe_broken.is_set():
                    self._close_current_runtime()
                    self._done_event.set()
                    return
                if self._fatal.is_set():
                    if isinstance(cmd, ExecuteCmd):
                        self._writer.emit({
                            "ev": "job_done",
                            "job_id": cmd.job_id,
                            "status": "error",
                            "execution_count": None,
                            "error": "Session unavailable.",
                        })
                    elif isinstance(cmd, RestartCmd):
                        self._writer.emit({
                            "ev": "op_done",
                            "req_id": cmd.req_id,
                            "ok": False,
                            "detail": "Session unavailable.",
                        })
                    self._drain_pending_on_fatal()
                    self._close_current_runtime()
                    self._done_event.set()
                    return
                if isinstance(cmd, ExecuteCmd):
                    self._handle_execute(cmd)
                elif isinstance(cmd, RestartCmd):
                    self._handle_restart(cmd)
                if self._fatal.is_set() or self._pipe_broken.is_set():
                    if self._fatal.is_set():
                        self._drain_pending_on_fatal()
                    self._close_current_runtime()
                    self._done_event.set()
                    return
            finally:
                self._work_queue.task_done()

    def _stdin_loop(self, proto_in: TextIO) -> None:
        shutdown_enqueued = False
        try:
            for raw_line in proto_in:
                if self._fatal.is_set() or self._pipe_broken.is_set():
                    break
                line = raw_line.strip()
                if not line:
                    continue
                try:
                    req = json.loads(line)
                except json.JSONDecodeError as exc:
                    self._writer.emit({
                        "ev": "error",
                        "code": "bad_request",
                        "detail": f"Invalid JSON: {exc}",
                        "recoverable": True,
                    })
                    continue

                if not isinstance(req, dict):
                    self._writer.emit({
                        "ev": "error",
                        "code": "bad_request",
                        "detail": "Command must be a JSON object.",
                        "recoverable": True,
                    })
                    continue

                op = req.get("op")
                req_id = req.get("req_id")

                if op == "ping":
                    self._writer.emit({"ev": "op_done", "req_id": req_id, "ok": True})
                elif op == "interrupt":
                    self._handle_interrupt(req_id)
                elif op == "execute":
                    job_id = req.get("job_id")
                    code = req.get("code")
                    timeout_raw = req.get("timeout_sec")
                    if not isinstance(job_id, str) or not job_id or not isinstance(code, str):
                        self._writer.emit({
                            "ev": "error",
                            "code": "bad_request",
                            "detail": "execute requires string job_id and code.",
                            "recoverable": True,
                        })
                        continue
                    timeout_sec: Optional[float]
                    if timeout_raw is None:
                        timeout_sec = None
                    elif isinstance(timeout_raw, bool):
                        self._writer.emit({
                            "ev": "job_done",
                            "job_id": job_id,
                            "status": "error",
                            "execution_count": None,
                            "error": "Invalid timeout_sec.",
                        })
                        continue
                    else:
                        try:
                            timeout_val = float(timeout_raw)
                        except (TypeError, ValueError):
                            self._writer.emit({
                                "ev": "job_done",
                                "job_id": job_id,
                                "status": "error",
                                "execution_count": None,
                                "error": "Invalid timeout_sec.",
                            })
                            continue
                        if not math.isfinite(timeout_val):
                            self._writer.emit({
                                "ev": "job_done",
                                "job_id": job_id,
                                "status": "error",
                                "execution_count": None,
                                "error": "Invalid timeout_sec.",
                            })
                            continue
                        timeout_sec = timeout_val if timeout_val > 0 else None
                    self._work_queue.put(ExecuteCmd(job_id=job_id, code=code, timeout_sec=timeout_sec))
                elif op == "restart":
                    self._work_queue.put(RestartCmd(req_id=req_id))
                elif op == "shutdown":
                    self._work_queue.put(ShutdownCmd(req_id=req_id))
                    shutdown_enqueued = True
                    break
                else:
                    if req_id is not None:
                        self._writer.emit({
                            "ev": "op_done",
                            "req_id": req_id,
                            "ok": False,
                            "detail": f"Unknown op: {op!r}",
                        })
                    else:
                        self._writer.emit({
                            "ev": "error",
                            "code": "unknown_op",
                            "detail": f"Unknown op: {op!r}",
                            "recoverable": True,
                        })
        except (BrokenPipeError, OSError):
            pass
        finally:
            if not shutdown_enqueued and not self._fatal.is_set() and not self._pipe_broken.is_set():
                self._work_queue.put(ShutdownCmd(req_id=None))

    def run(self, proto_in: TextIO) -> int:
        worker = threading.Thread(target=self._worker_loop, name="colab-bridge-worker", daemon=True)
        reader = threading.Thread(
            target=self._stdin_loop,
            args=(proto_in,),
            name="colab-bridge-stdin",
            daemon=True,
        )
        worker.start()
        reader.start()

        try:
            self._done_event.wait()
        finally:
            if worker.is_alive():
                if not self._fatal.is_set():
                    self._work_queue.put(ShutdownCmd(req_id=None))
                worker.join(timeout=5.0)
                if worker.is_alive():
                    self._close_current_runtime()
                    worker.join(timeout=2.0)

        return self._exit_code


def _build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="colab_bridge.py",
        description="Persistent streaming NDJSON bridge for google-colab-cli.",
    )
    parser.add_argument("--check", action="store_true", help="Read-only compatibility check.")
    parser.add_argument("--session", type=str, default=None, help="Existing Colab session name.")
    return parser


def run_check(writer: ProtocolWriter) -> int:
    try:
        ColabBackend.load()
    except (ImportError, AttributeError) as exc:
        writer.emit({
            "ok": False,
            "code": "import_error",
            "detail": redact_text(str(exc)),
        })
        return EXIT_IMPORT_ERROR

    writer.emit({
        "ok": True,
        "protocol": PROTOCOL_VERSION,
        "colab_cli_version": ColabBackend.package_version(),
        "python_version": platform.python_version(),
    })
    return EXIT_OK


def _reconfigure_utf8(stream: TextIO) -> None:
    reconf = getattr(stream, "reconfigure", None)
    if callable(reconf):
        try:
            reconf(encoding="utf-8", errors="replace")
        except Exception:
            pass


def main(
    argv: Optional[list[str]] = None,
    proto_in: Optional[TextIO] = None,
    proto_out: Optional[TextIO] = None,
) -> int:
    orig_stdout = sys.stdout
    orig_stdin = sys.stdin
    real_out = proto_out if proto_out is not None else orig_stdout
    real_in = proto_in if proto_in is not None else orig_stdin
    _reconfigure_utf8(real_out)
    _reconfigure_utf8(real_in)
    _reconfigure_utf8(sys.stderr)

    # Isolate protocol stdio before importing colab_cli so banners or input() cannot corrupt it.
    sys.stdout = sys.stderr
    sys.stdin = io.StringIO("")

    writer = ProtocolWriter(real_out)
    try:
        parser = _build_arg_parser()
        args = parser.parse_args(argv)

        if args.check:
            return run_check(writer)

        if not args.session:
            writer.emit({
                "ev": "error",
                "code": "bad_args",
                "detail": "Either --check or --session <NAME> is required.",
                "recoverable": False,
            })
            return EXIT_IMPORT_ERROR

        try:
            backend = ColabBackend.load()
        except (ImportError, AttributeError) as exc:
            writer.emit({
                "ev": "error",
                "code": "import_error",
                "detail": redact_text(str(exc)),
                "recoverable": False,
            })
            return EXIT_IMPORT_ERROR

        bridge = BridgeSession(backend=backend, writer=writer, session_name=args.session)
        connect_code = bridge.connect()
        if connect_code != EXIT_OK:
            return connect_code

        return bridge.run(real_in)
    finally:
        sys.stdout = orig_stdout
        sys.stdin = orig_stdin


if __name__ == "__main__":
    raise SystemExit(main())
