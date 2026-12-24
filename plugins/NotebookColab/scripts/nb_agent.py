from __future__ import annotations

import argparse
import base64
from dataclasses import dataclass
import importlib.util
import io
import json
import math
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from typing import Any, Callable, Iterable, Optional, Protocol
import uuid


def _load_colab_bridge() -> Any:
    existing = sys.modules.get("colab_bridge")
    if existing is not None:
        return existing
    bridge_path = Path(__file__).resolve().parent / "colab_bridge.py"
    spec = importlib.util.spec_from_file_location("colab_bridge", bridge_path)
    if spec is None or spec.loader is None:
        raise ImportError(f"Unable to locate colab_bridge at {bridge_path}")
    mod = importlib.util.module_from_spec(spec)
    sys.modules["colab_bridge"] = mod
    spec.loader.exec_module(mod)
    return mod


colab_bridge = _load_colab_bridge()

SERVER_NAME = "notebook-colab"
SERVER_VERSION = "0.3.0"
DEFAULT_MCP_PROTOCOL_VERSION = "2024-11-05"

MAX_IMAGE_BYTES = 16 * 1024 * 1024
IMAGE_MIME_PRIORITY: tuple[tuple[str, str], ...] = (
    ("image/png", "png"),
    ("image/jpeg", "jpg"),
    ("image/webp", "webp"),
    ("image/gif", "gif"),
)

SESSION_NAME_RE = re.compile(r"\A[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\Z")
ANSI_ESCAPE_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
SESSION_LINE_RE = re.compile(
    r"^\[([^\]]+)\]\s+(\S+?)\s*\|\s*Hardware:\s*([^|]+)\s*\|\s*Shape:\s*([^|]+)\s*\|\s*Variant:\s*(.+)$"
)
VARIANT_STATUS_RE = re.compile(r"^([^|]+)\s*\|\s*Status:\s*(.+)$")


class _CliArgError(Exception):
    pass


class _SilentArgParser(argparse.ArgumentParser):
    def error(self, message: str) -> None:
        raise _CliArgError(message)


@dataclass
class CellExecResult:
    status: str
    outputs: list[dict[str, Any]]
    execution_count: Optional[int]
    has_error: bool
    error: Optional[str]


class CellRunner(Protocol):
    mode: str

    def execute(self, code: str, timeout_sec: float) -> CellExecResult: ...

    def close(self) -> None: ...


class OutputAccumulator:
    def __init__(self) -> None:
        self.outputs: list[dict[str, Any]] = []
        self._pending_clear = False

    def clear(self, wait: bool = False) -> None:
        if wait:
            self._pending_clear = True
        else:
            self.outputs.clear()
            self._pending_clear = False

    def add_output(self, item: dict[str, Any]) -> None:
        if self._pending_clear:
            self.outputs.clear()
            self._pending_clear = False
        copied = _clone_json(item)
        if (
            copied.get("output_type") == "stream"
            and self.outputs
            and self.outputs[-1].get("output_type") == "stream"
            and self.outputs[-1].get("name") == copied.get("name")
        ):
            prev_text = _coerce_text(self.outputs[-1].get("text"))
            cur_text = _coerce_text(copied.get("text"))
            self.outputs[-1]["text"] = prev_text + cur_text
            return
        self.outputs.append(copied)

    def update_display(
        self,
        data: dict[str, Any],
        metadata: dict[str, Any],
        transient: dict[str, Any],
    ) -> None:
        display_id = transient.get("display_id") if isinstance(transient, dict) else None
        if not isinstance(display_id, str) or not display_id:
            return
        for existing in self.outputs:
            if existing.get("output_type") not in ("display_data", "execute_result"):
                continue
            ex_transient = existing.get("transient")
            ex_id = ex_transient.get("display_id") if isinstance(ex_transient, dict) else None
            if ex_id == display_id:
                existing["data"] = _clone_json(data)
                existing["metadata"] = _clone_json(metadata)


def _clone_json(value: Any) -> Any:
    return json.loads(json.dumps(value, ensure_ascii=False))


def _coerce_text(value: Any) -> str:
    if value is None:
        return ""
    if isinstance(value, str):
        return value
    if isinstance(value, list):
        return "".join("" if part is None else str(part) for part in value)
    return str(value)


def _normalize_newlines(text: str) -> str:
    return text.replace("\r\n", "\n").replace("\r", "\n")


def split_source_lines(text: str) -> list[str]:
    normalized = _normalize_newlines(text)
    if not normalized:
        return []
    parts = normalized.split("\n")
    lines = [part + "\n" for part in parts[:-1]]
    if parts[-1]:
        lines.append(parts[-1])
    return lines


def format_source_like(new_text: str, existing_source: Any) -> str | list[str]:
    normalized = _normalize_newlines(new_text)
    if isinstance(existing_source, str):
        return normalized
    return split_source_lines(normalized)


def validate_session_name(session: Any) -> str:
    if not isinstance(session, str) or SESSION_NAME_RE.fullmatch(session) is None:
        raise ValueError(
            f"Invalid session name: {session!r}. Must match {SESSION_NAME_RE.pattern}"
        )
    return session


def _resolve_notebook_path(notebook: str | Path) -> Path:
    if not isinstance(notebook, (str, Path)) or not str(notebook).strip():
        raise ValueError("Notebook path is required.")
    return Path(os.path.abspath(os.path.expanduser(str(notebook))))


def load_notebook(notebook: str | Path) -> tuple[Path, dict[str, Any]]:
    nb_path = _resolve_notebook_path(notebook)
    if not nb_path.exists():
        raise FileNotFoundError(f"Notebook not found: {nb_path}")
    raw_text = nb_path.read_text(encoding="utf-8")
    doc = json.loads(raw_text)
    if not isinstance(doc, dict):
        raise ValueError(f"Invalid notebook JSON (expected object): {nb_path}")
    if not isinstance(doc.get("cells"), list):
        raise ValueError(f"Invalid notebook JSON (missing 'cells' list): {nb_path}")
    return nb_path, doc


def atomic_write_notebook(nb_path: Path, doc: dict[str, Any]) -> None:
    payload = json.dumps(doc, indent=2, ensure_ascii=False) + "\n"
    parent = nb_path.parent
    parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(
        prefix=f".{nb_path.name}.",
        suffix=".tmp",
        dir=str(parent),
    )
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as handle:
            handle.write(payload)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp_name, str(nb_path))
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def resolve_cell(
    cells: list[dict[str, Any]],
    selector: str | int,
) -> tuple[int, dict[str, Any]]:
    if isinstance(selector, bool):
        raise ValueError("Cell selector cannot be a boolean.")
    if isinstance(selector, str):
        if not selector:
            raise ValueError("Cell selector cannot be empty.")
        for idx, cell in enumerate(cells):
            if isinstance(cell, dict) and cell.get("id") == selector:
                return idx, cell
        stripped = selector.strip()
        if re.fullmatch(r"-?[0-9]+", stripped):
            one_based = int(stripped)
            if 1 <= one_based <= len(cells):
                return one_based - 1, cells[one_based - 1]
            raise ValueError(
                f"Cell index {one_based} out of range (1..{len(cells)})."
            )
        raise ValueError(f"Cell not found: {selector!r}")
    if isinstance(selector, int):
        if 1 <= selector <= len(cells):
            return selector - 1, cells[selector - 1]
        raise ValueError(f"Cell index {selector} out of range (1..{len(cells)}).")
    raise ValueError(f"Unsupported cell selector type: {type(selector).__name__}")


def _truncate_text(text: str, budget: int) -> tuple[str, bool, int]:
    if budget <= 0:
        return ("", len(text) > 0, 0)
    if len(text) <= budget:
        return (text, False, budget - len(text))
    marker = "... [truncated]"
    keep = max(0, budget - len(marker))
    return (text[:keep] + marker, True, 0)


def _decode_base64_image(raw_value: Any) -> Optional[bytes]:
    if isinstance(raw_value, list):
        raw_str = "".join(str(x) for x in raw_value)
    elif isinstance(raw_value, str):
        raw_str = raw_value
    else:
        return None
    compact = re.sub(r"\s+", "", raw_str)
    if not compact:
        return None
    if (len(compact) * 3) // 4 > MAX_IMAGE_BYTES + 4:
        return None
    try:
        decoded = base64.b64decode(compact, validate=True)
    except Exception:
        return None
    if not decoded or len(decoded) > MAX_IMAGE_BYTES:
        return None
    return decoded


def export_cell_images(
    outputs: list[dict[str, Any]],
    cell_index_1based: int,
    export_images_dir: str | Path,
) -> dict[int, str]:
    export_dir = Path(os.path.abspath(os.path.expanduser(str(export_images_dir))))
    exported: dict[int, str] = {}
    dir_created = False

    for out_idx, out in enumerate(outputs, start=1):
        if not isinstance(out, dict):
            continue
        if out.get("output_type") not in ("display_data", "execute_result"):
            continue
        data = out.get("data")
        if not isinstance(data, dict):
            continue
        for mime, ext in IMAGE_MIME_PRIORITY:
            if mime not in data:
                continue
            raw_bytes = _decode_base64_image(data[mime])
            if raw_bytes is None:
                continue
            if not dir_created:
                export_dir.mkdir(parents=True, exist_ok=True)
                dir_created = True
            target = export_dir / f"cell-{cell_index_1based}-out-{out_idx}.{ext}"
            target.write_bytes(raw_bytes)
            exported[out_idx] = str(target)
            break
    return exported


def summarize_outputs(
    outputs: list[dict[str, Any]],
    cell_index_1based: int,
    max_output_chars: int = 4000,
    export_images_dir: Optional[str | Path] = None,
    secrets: Iterable[str] = (),
) -> list[dict[str, Any]]:
    if isinstance(max_output_chars, bool):
        raise ValueError("max_output_chars must be an integer, not a boolean.")
    secret_tuple = tuple(secrets)
    exported_map: dict[int, str] = {}
    if export_images_dir is not None:
        exported_map = export_cell_images(outputs, cell_index_1based, export_images_dir)

    remaining = max(0, int(max_output_chars))
    summarized: list[dict[str, Any]] = []

    for out_idx, out in enumerate(outputs, start=1):
        if not isinstance(out, dict):
            continue
        out_type = str(out.get("output_type") or "")

        if out_type == "stream":
            raw_text = colab_bridge.redact_text(_coerce_text(out.get("text")), secret_tuple)
            text, truncated, remaining = _truncate_text(raw_text, remaining)
            entry: dict[str, Any] = {
                "output_type": "stream",
                "name": str(out.get("name") or "stdout"),
                "text": text,
            }
            if truncated:
                entry["truncated"] = True
            summarized.append(entry)
            continue

        if out_type in ("display_data", "execute_result"):
            data = out.get("data") if isinstance(out.get("data"), dict) else {}
            mime_types = [str(k) for k in data.keys()]
            entry = {
                "output_type": out_type,
                "mime_types": mime_types,
            }
            if out_type == "execute_result":
                entry["execution_count"] = out.get("execution_count")

            text_val: Optional[str] = None
            for text_mime in ("text/plain", "text/markdown", "text/html"):
                if text_mime in data:
                    text_val = colab_bridge.redact_text(_coerce_text(data[text_mime]), secret_tuple)
                    break
            if text_val is not None:
                text, truncated, remaining = _truncate_text(text_val, remaining)
                entry["text"] = text
                if truncated:
                    entry["truncated"] = True

            for mime, _ in IMAGE_MIME_PRIORITY:
                if mime in data:
                    entry["image_mime"] = mime
                    break
            if out_idx in exported_map:
                entry["exported_image"] = exported_map[out_idx]
            summarized.append(entry)
            continue

        if out_type == "error":
            ename = colab_bridge.redact_text(str(out.get("ename") or "Error"), secret_tuple)
            evalue = colab_bridge.redact_text(str(out.get("evalue") or ""), secret_tuple)
            raw_tb = out.get("traceback")
            if isinstance(raw_tb, list):
                tb_text = "\n".join(
                    ANSI_ESCAPE_RE.sub("", colab_bridge.redact_text(str(line), secret_tuple))
                    for line in raw_tb
                )
            else:
                tb_text = ANSI_ESCAPE_RE.sub(
                    "", colab_bridge.redact_text(_coerce_text(raw_tb), secret_tuple)
                )
            tb_clipped, truncated, remaining = _truncate_text(tb_text, remaining)
            entry = {
                "output_type": "error",
                "ename": ename,
                "evalue": evalue,
                "traceback": tb_clipped.splitlines() if tb_clipped else [],
            }
            if truncated:
                entry["truncated"] = True
            summarized.append(entry)
            continue

        summarized.append({"output_type": out_type or "unknown"})

    return summarized


def _cell_summary(
    cell: dict[str, Any],
    index_1based: int,
    max_output_chars: int,
    export_images_dir: Optional[str | Path],
) -> dict[str, Any]:
    cell_type = str(cell.get("cell_type") or "code")
    outputs = cell.get("outputs") if cell_type == "code" and isinstance(cell.get("outputs"), list) else []
    return {
        "index": index_1based,
        "id": cell.get("id"),
        "cell_type": cell_type,
        "execution_count": cell.get("execution_count") if cell_type == "code" else None,
        "source": _coerce_text(cell.get("source")),
        "outputs_summary": summarize_outputs(
            outputs,
            index_1based,
            max_output_chars=max_output_chars,
            export_images_dir=export_images_dir,
        ),
    }


def op_read(
    notebook: str | Path,
    cell: Optional[str | int] = None,
    max_output_chars: int = 4000,
    export_images_dir: Optional[str | Path] = None,
) -> dict[str, Any]:
    nb_path, doc = load_notebook(notebook)
    cells = doc["cells"]
    if cell is not None:
        idx0, target = resolve_cell(cells, cell)
        summary = _cell_summary(target, idx0 + 1, max_output_chars, export_images_dir)
        return {
            "ok": True,
            "notebook": str(nb_path),
            "cell_count": len(cells),
            "cell": summary,
            "cells": [summary],
        }
    summaries = [
        _cell_summary(c, idx0 + 1, max_output_chars, export_images_dir)
        for idx0, c in enumerate(cells)
        if isinstance(c, dict)
    ]
    return {
        "ok": True,
        "notebook": str(nb_path),
        "cell_count": len(cells),
        "cells": summaries,
    }


def op_get_outputs(
    notebook: str | Path,
    cell: str | int,
    max_output_chars: int = 16000,
    export_images_dir: Optional[str | Path] = None,
) -> dict[str, Any]:
    nb_path, doc = load_notebook(notebook)
    idx0, target = resolve_cell(doc["cells"], cell)
    cell_type = str(target.get("cell_type") or "code")
    raw_outputs = (
        target.get("outputs")
        if cell_type == "code" and isinstance(target.get("outputs"), list)
        else []
    )
    return {
        "ok": True,
        "notebook": str(nb_path),
        "index": idx0 + 1,
        "id": target.get("id"),
        "execution_count": target.get("execution_count") if cell_type == "code" else None,
        "outputs": summarize_outputs(
            raw_outputs,
            idx0 + 1,
            max_output_chars=max_output_chars,
            export_images_dir=export_images_dir,
        ),
    }


def op_edit_cell(
    notebook: str | Path,
    cell: str | int,
    source: str,
    clear_outputs: bool = False,
) -> dict[str, Any]:
    if not isinstance(source, str):
        raise ValueError("source must be a string.")
    normalized_source = _normalize_newlines(source)
    nb_path, doc = load_notebook(notebook)
    idx0, target = resolve_cell(doc["cells"], cell)
    target["source"] = format_source_like(normalized_source, target.get("source"))
    if clear_outputs and target.get("cell_type") == "code":
        target["outputs"] = []
        target["execution_count"] = None
    atomic_write_notebook(nb_path, doc)
    return {
        "ok": True,
        "notebook": str(nb_path),
        "index": idx0 + 1,
        "id": target.get("id"),
        "cell_type": str(target.get("cell_type") or "code"),
        "source_len": len(normalized_source),
    }


def op_patch_cell(
    notebook: str | Path,
    cell: Any,
    old_text: str,
    new_text: str,
    replace_all: bool = False,
    clear_outputs: bool = False,
) -> dict[str, Any]:
    if not isinstance(old_text, str):
        raise ValueError("old_text must be a string.")
    if not isinstance(new_text, str):
        raise ValueError("new_text must be a string.")
    norm_old = _normalize_newlines(old_text)
    norm_new = _normalize_newlines(new_text)
    if norm_old == "":
        raise ValueError("old_text must be non-empty.")
    if not isinstance(replace_all, bool):
        raise ValueError("replace_all must be a boolean.")
    if not isinstance(clear_outputs, bool):
        raise ValueError("clear_outputs must be a boolean.")

    nb_path, doc = load_notebook(notebook)
    idx0, target = resolve_cell(doc["cells"], cell)
    current_source = _normalize_newlines(_coerce_text(target.get("source")))
    count = current_source.count(norm_old)
    if count == 0:
        raise ValueError("old_text not found in target cell.")
    if count > 1 and not replace_all:
        raise ValueError(
            f"old_text matched {count} times; pass replace_all=true or include more surrounding context."
        )

    if replace_all:
        updated_source = current_source.replace(norm_old, norm_new)
        replacements = count
    else:
        updated_source = current_source.replace(norm_old, norm_new, 1)
        replacements = 1

    target["source"] = format_source_like(updated_source, target.get("source"))
    if clear_outputs and target.get("cell_type") == "code":
        target["outputs"] = []
        target["execution_count"] = None
    atomic_write_notebook(nb_path, doc)
    return {
        "ok": True,
        "notebook": str(nb_path),
        "index": idx0 + 1,
        "id": target.get("id"),
        "cell_type": str(target.get("cell_type") or "code"),
        "replacements": replacements,
        "source_len": len(updated_source),
    }


def _generate_unique_cell_id(cells: list[dict[str, Any]]) -> str:
    used = {c.get("id") for c in cells if isinstance(c, dict) and isinstance(c.get("id"), str)}
    while True:
        candidate = uuid.uuid4().hex[:8]
        if candidate not in used:
            return candidate


def op_add_cell(
    notebook: str | Path,
    source: str,
    cell_type: str = "code",
    after: Optional[str | int] = None,
    before: Optional[str | int] = None,
) -> dict[str, Any]:
    if not isinstance(source, str):
        raise ValueError("source must be a string.")
    if cell_type not in ("code", "markdown", "raw"):
        raise ValueError(f"Invalid cell_type: {cell_type!r}. Expected 'code', 'markdown', or 'raw'.")
    if after is not None and before is not None:
        raise ValueError("Specify at most one of 'after' or 'before'.")

    nb_path, doc = load_notebook(notebook)
    cells = doc["cells"]
    if after is not None:
        idx0, _ = resolve_cell(cells, after)
        insert_idx = idx0 + 1
    elif before is not None:
        idx0, _ = resolve_cell(cells, before)
        insert_idx = idx0
    else:
        insert_idx = len(cells)

    new_id = _generate_unique_cell_id(cells)
    new_cell: dict[str, Any] = {
        "id": new_id,
        "cell_type": cell_type,
        "metadata": {},
        "source": split_source_lines(source),
    }
    if cell_type == "code":
        new_cell["execution_count"] = None
        new_cell["outputs"] = []

    cells.insert(insert_idx, new_cell)
    atomic_write_notebook(nb_path, doc)
    return {
        "ok": True,
        "notebook": str(nb_path),
        "index": insert_idx + 1,
        "id": new_id,
        "cell_type": cell_type,
        "cell_count": len(cells),
    }


def op_delete_cell(
    notebook: str | Path,
    cell: str | int,
) -> dict[str, Any]:
    nb_path, doc = load_notebook(notebook)
    cells = doc["cells"]
    idx0, target = resolve_cell(cells, cell)
    deleted_id = target.get("id")
    cells.pop(idx0)
    atomic_write_notebook(nb_path, doc)
    return {
        "ok": True,
        "notebook": str(nb_path),
        "deleted_id": deleted_id,
        "deleted_index": idx0 + 1,
        "cell_count": len(cells),
    }


def _utf8_subprocess_env() -> dict[str, str]:
    env = dict(os.environ)
    env.update({
        "PYTHONUTF8": "1",
        "PYTHONIOENCODING": "utf-8",
        "PYTHONUNBUFFERED": "1",
        "NO_COLOR": "1",
        "CLICOLOR": "0",
    })
    return env


def _find_colab_binary(override: Optional[str] = None) -> str:
    candidates: list[str] = []
    if override:
        candidates.append(override)
    env_bin = os.environ.get("TERN_COLAB_BIN")
    if env_bin:
        candidates.append(env_bin)
    which_bin = shutil.which("colab")
    if which_bin:
        candidates.append(which_bin)
    userprofile = os.environ.get("USERPROFILE")
    if userprofile:
        candidates.append(os.path.join(userprofile, ".local", "bin", "colab.exe"))
        candidates.append(os.path.join(userprofile, ".local", "bin", "colab"))
    home = os.environ.get("HOME")
    if home:
        candidates.append(os.path.join(home, ".local", "bin", "colab"))
        candidates.append(os.path.join(home, ".cargo", "bin", "colab"))

    for cand in candidates:
        if os.path.isabs(cand) and os.path.isfile(cand):
            return cand
        found = shutil.which(cand)
        if found:
            return found
    return candidates[0] if candidates else "colab"


def _is_banner_continuation(trimmed: str) -> bool:
    return (
        "colab update --install" in trimmed
        or ("Run '" in trimmed and "to update" in trimmed)
        or '"enable_update_check": false' in trimmed
        or trimmed.startswith("[colab] You can run ")
        or trimmed.startswith("[colab] To silence this check")
    )


def strip_update_banner(text: str) -> str:
    if "[colab] A new version of Colab CLI is available" not in text:
        return text
    kept: list[str] = []
    in_banner = False
    for raw_line in text.splitlines():
        trimmed = raw_line.strip()
        if trimmed.startswith("[colab] A new version of Colab CLI is available"):
            in_banner = True
        elif in_banner:
            if not trimmed:
                in_banner = False
            elif not _is_banner_continuation(trimmed):
                in_banner = False
                kept.append(raw_line)
        else:
            kept.append(raw_line)
    return "\n".join(kept)


def parse_sessions_output(stdout: str) -> list[dict[str, Any]]:
    clean = strip_update_banner(stdout)
    sessions: list[dict[str, Any]] = []
    for raw_line in clean.splitlines():
        line = raw_line.strip()
        match = SESSION_LINE_RE.match(line)
        if not match:
            continue
        name = match.group(1).strip()
        endpoint = match.group(2).strip()
        hardware = match.group(3).strip()
        shape = match.group(4).strip()
        variant_rest = match.group(5).strip()
        v_match = VARIANT_STATUS_RE.match(variant_rest)
        variant = v_match.group(1).strip() if v_match else variant_rest
        sessions.append({
            "name": name,
            "endpoint": endpoint,
            "hardware": hardware,
            "shape": shape,
            "variant": variant,
            "orphaned": name == "?",
        })
    return sessions


def op_list_sessions(
    colab_bin: Optional[str] = None,
    run_cmd: Optional[Callable[..., Any]] = None,
) -> dict[str, Any]:
    binary = _find_colab_binary(colab_bin)
    exec_fn = run_cmd or subprocess.run
    try:
        proc = exec_fn(
            [binary, "sessions"],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            env=_utf8_subprocess_env(),
            timeout=30,
        )
    except FileNotFoundError:
        return {"ok": False, "error": f"colab CLI binary not found: {binary}", "sessions": []}
    except Exception as exc:
        return {"ok": False, "error": colab_bridge.redact_text(str(exc)), "sessions": []}

    stdout = proc.stdout or ""
    stderr = proc.stderr or ""
    if proc.returncode != 0:
        detail = strip_update_banner(stderr).strip() or strip_update_banner(stdout).strip()
        detail = colab_bridge.redact_text(detail or f"colab sessions exited with status {proc.returncode}")
        return {"ok": False, "error": detail, "sessions": []}

    return {
        "ok": True,
        "sessions": parse_sessions_output(stdout),
    }


class _BridgeEventCollector:
    def __init__(self) -> None:
        self.accumulator = OutputAccumulator()
        self.job_done: Optional[dict[str, Any]] = None
        self.errors: list[dict[str, Any]] = []

    def set_on_broken_pipe(self, _callback: Optional[Callable[[], None]]) -> None:
        return None

    def reset_job(self) -> None:
        self.accumulator = OutputAccumulator()
        self.job_done = None
        self.errors.clear()

    def emit(self, payload: dict[str, Any]) -> bool:
        ev = payload.get("ev")
        if ev == "output":
            output = payload.get("output")
            if isinstance(output, dict):
                self.accumulator.add_output(output)
        elif ev == "clear_output":
            self.accumulator.clear(wait=bool(payload.get("wait", False)))
        elif ev == "update_display":
            self.accumulator.update_display(
                payload.get("data") or {},
                payload.get("metadata") or {},
                payload.get("transient") or {},
            )
        elif ev == "job_done":
            self.job_done = payload
        elif ev == "error":
            self.errors.append(payload)
        return True


class BridgeCellRunner:
    mode = "bridge"

    def __init__(self, backend: Any, session: str) -> None:
        self._collector = _BridgeEventCollector()
        self._bridge = colab_bridge.BridgeSession(
            backend=backend,
            writer=self._collector,
            session_name=session,
        )
        self._job_seq = 0
        self._fatal_error: Optional[str] = None
        code = self._bridge.connect()
        if code != colab_bridge.EXIT_OK:
            detail = (
                self._collector.errors[-1].get("detail")
                if self._collector.errors
                else f"Failed to connect to Colab session {session!r} (code {code})."
            )
            secrets = self.get_secrets()
            self._bridge._close_current_runtime()
            raise RuntimeError(colab_bridge.redact_text(str(detail), secrets))

    def get_secrets(self) -> tuple[str, ...]:
        with self._bridge._secrets_lock:
            return tuple(self._bridge._secrets)

    def execute(self, code: str, timeout_sec: float) -> CellExecResult:
        if self._bridge._fatal.is_set():
            return CellExecResult(
                status="error",
                outputs=[],
                execution_count=None,
                has_error=True,
                error=self._fatal_error or "Session unavailable.",
            )
        self._job_seq += 1
        self._collector.reset_job()
        timeout_arg = float(timeout_sec) if timeout_sec > 0 else None
        cmd = colab_bridge.ExecuteCmd(
            job_id=f"nb-agent-{self._job_seq}",
            code=code,
            timeout_sec=timeout_arg,
        )
        self._bridge._handle_execute(cmd)

        secrets = self.get_secrets()
        outputs = self._collector.accumulator.outputs
        done = self._collector.job_done or {}
        status = str(done.get("status") or "error")
        exec_count = done.get("execution_count")
        error = done.get("error")
        if self._collector.errors and (not error or error == "Session unavailable."):
            error = str(self._collector.errors[-1].get("detail") or error)
        has_error = status != "ok" or any(
            isinstance(o, dict) and o.get("output_type") == "error" for o in outputs
        )
        if has_error and not error:
            for o in outputs:
                if isinstance(o, dict) and o.get("output_type") == "error":
                    ename = str(o.get("ename") or "Error")
                    evalue = str(o.get("evalue") or "")
                    error = f"{ename}: {evalue}" if evalue else ename
                    break
        if isinstance(error, str):
            error = colab_bridge.redact_text(error, secrets)
        if self._bridge._fatal.is_set():
            self._fatal_error = error or "Session unavailable."
        return CellExecResult(
            status=status,
            outputs=outputs,
            execution_count=exec_count if isinstance(exec_count, int) else None,
            has_error=has_error,
            error=error,
        )

    def close(self) -> None:
        self._bridge._close_current_runtime()


class CliFallbackRunner:
    mode = "cli_fallback"

    def __init__(
        self,
        session: str,
        colab_bin: Optional[str] = None,
        run_cmd: Optional[Callable[..., Any]] = None,
    ) -> None:
        self._session = session
        self._colab_bin = _find_colab_binary(colab_bin)
        self._run_cmd = run_cmd or subprocess.run

    def execute(self, code: str, timeout_sec: float) -> CellExecResult:
        tmp_dir = tempfile.mkdtemp(prefix="nb_agent_exec_")
        tmp_in = Path(tmp_dir) / "cell.ipynb"
        tmp_out = Path(tmp_dir) / "cell_output.ipynb"
        staged_nb = {
            "nbformat": 4,
            "nbformat_minor": 5,
            "metadata": {},
            "cells": [
                {
                    "id": "nb-agent-cell",
                    "cell_type": "code",
                    "metadata": {},
                    "execution_count": None,
                    "outputs": [],
                    "source": split_source_lines(code),
                }
            ],
        }
        try:
            tmp_in.write_text(json.dumps(staged_nb, indent=2, ensure_ascii=False), encoding="utf-8")
            timeout_arg = str(max(1, math.ceil(timeout_sec))) if timeout_sec > 0 else "0"
            sub_timeout = (float(timeout_sec) + 30.0) if timeout_sec > 0 else None
            proc = self._run_cmd(
                [
                    self._colab_bin,
                    "exec",
                    "-s",
                    self._session,
                    "-f",
                    str(tmp_in),
                    "--timeout",
                    timeout_arg,
                ],
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                env=_utf8_subprocess_env(),
                timeout=sub_timeout,
            )

            outputs: list[dict[str, Any]] = []
            exec_count: Optional[int] = None
            if tmp_out.exists():
                out_doc = json.loads(tmp_out.read_text(encoding="utf-8"))
                out_cells = out_doc.get("cells") if isinstance(out_doc, dict) else None
                if isinstance(out_cells, list) and out_cells and isinstance(out_cells[0], dict):
                    raw_outs = out_cells[0].get("outputs")
                    if isinstance(raw_outs, list):
                        outputs = raw_outs
                    ec = out_cells[0].get("execution_count")
                    if isinstance(ec, int):
                        exec_count = ec

            err_out = next(
                (o for o in outputs if isinstance(o, dict) and o.get("output_type") == "error"),
                None,
            )
            if proc.returncode != 0 or err_out is not None:
                if err_out is not None:
                    ename = str(err_out.get("ename") or "Error")
                    evalue = str(err_out.get("evalue") or "")
                    detail = f"{ename}: {evalue}" if evalue else ename
                else:
                    detail = (
                        strip_update_banner(proc.stderr or "").strip()
                        or strip_update_banner(proc.stdout or "").strip()
                        or f"colab exec exited with status {proc.returncode}"
                    )
                return CellExecResult(
                    status="error",
                    outputs=outputs,
                    execution_count=exec_count,
                    has_error=True,
                    error=colab_bridge.redact_text(detail),
                )

            return CellExecResult(
                status="ok",
                outputs=outputs,
                execution_count=exec_count,
                has_error=False,
                error=None,
            )
        finally:
            for p in (tmp_in, tmp_out):
                try:
                    if p.exists():
                        p.unlink()
                except OSError:
                    pass
            try:
                os.rmdir(tmp_dir)
            except OSError:
                pass

    def close(self) -> None:
        return None


def _build_default_runner(session: str) -> CellRunner:
    try:
        backend = colab_bridge.ColabBackend.load()
    except (ImportError, AttributeError):
        return CliFallbackRunner(session)
    return BridgeCellRunner(backend, session)


def _normalize_timeout(timeout_sec: Any) -> float:
    if timeout_sec is None:
        return 0.0
    if isinstance(timeout_sec, bool):
        raise ValueError("timeout_sec cannot be a boolean.")
    val = float(timeout_sec)
    if not math.isfinite(val) or val < 0:
        raise ValueError(f"Invalid timeout_sec: {timeout_sec!r}")
    return val


def op_run(
    notebook: str | Path,
    session: str,
    cell: Optional[str | int] = None,
    run_all: bool = False,
    timeout_sec: float = 0,
    stop_on_error: bool = True,
    export_images_dir: Optional[str | Path] = None,
    runner: Optional[CellRunner] = None,
) -> dict[str, Any]:
    safe_session = validate_session_name(session)
    safe_timeout = _normalize_timeout(timeout_sec)

    if cell is None and not run_all:
        raise ValueError("Specify either 'cell' or 'run_all=True'.")
    if cell is not None and run_all:
        raise ValueError("Cannot specify both 'cell' and 'run_all=True'.")

    nb_path, doc = load_notebook(notebook)
    cells = doc["cells"]

    if cell is not None:
        idx0, target = resolve_cell(cells, cell)
        if target.get("cell_type") != "code":
            raise ValueError(
                f"Cell {idx0 + 1} has type {target.get('cell_type')!r}; only code cells can be executed."
            )
        targets = [(idx0, target)]
    else:
        targets = [
            (idx0, c)
            for idx0, c in enumerate(cells)
            if isinstance(c, dict) and c.get("cell_type") == "code"
        ]

    if not targets:
        mode = getattr(runner, "mode", "bridge") if runner is not None else "bridge"
        return {
            "ok": True,
            "notebook": str(nb_path),
            "session": safe_session,
            "mode": mode,
            "results": [],
        }

    max_exec = max(
        (
            c["execution_count"]
            for c in cells
            if isinstance(c, dict)
            and c.get("cell_type") == "code"
            and isinstance(c.get("execution_count"), int)
        ),
        default=0,
    )

    owned_runner = runner is None
    active_runner = runner if runner is not None else _build_default_runner(safe_session)
    results: list[dict[str, Any]] = []

    try:
        for idx0, target in targets:
            source_code = _coerce_text(target.get("source"))
            exec_res = active_runner.execute(source_code, safe_timeout)

            if isinstance(exec_res.execution_count, int) and exec_res.execution_count > max_exec:
                next_count = exec_res.execution_count
            else:
                next_count = max_exec + 1
            max_exec = next_count

            target["outputs"] = exec_res.outputs
            target["execution_count"] = next_count
            atomic_write_notebook(nb_path, doc)

            get_secrets = getattr(active_runner, "get_secrets", None)
            runner_secrets = get_secrets() if callable(get_secrets) else ()
            summary = summarize_outputs(
                exec_res.outputs,
                idx0 + 1,
                max_output_chars=4000,
                export_images_dir=export_images_dir,
                secrets=runner_secrets,
            )
            redacted_error = (
                colab_bridge.redact_text(exec_res.error, runner_secrets)
                if isinstance(exec_res.error, str)
                else exec_res.error
            )
            results.append({
                "index": idx0 + 1,
                "id": target.get("id"),
                "status": exec_res.status,
                "execution_count": next_count,
                "has_error": exec_res.has_error,
                "error": redacted_error,
                "outputs_summary": summary,
            })

            if exec_res.has_error and stop_on_error:
                break
    finally:
        if owned_runner and hasattr(active_runner, "close"):
            active_runner.close()

    all_ok = not any(r["has_error"] for r in results)
    return {
        "ok": all_ok,
        "notebook": str(nb_path),
        "session": safe_session,
        "mode": getattr(active_runner, "mode", "bridge"),
        "results": results,
    }


_CELL_SELECTOR_SCHEMA: dict[str, Any] = {
    "anyOf": [{"type": "string"}, {"type": "integer"}],
    "description": "Cell ID string or 1-based cell index.",
}

MCP_TOOLS: list[dict[str, Any]] = [
    {
        "name": "notebook_read",
        "description": "Read all cells or a single cell from a Jupyter .ipynb notebook.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "notebook": {"type": "string", "description": "Path to the .ipynb file."},
                "cell": _CELL_SELECTOR_SCHEMA,
                "max_output_chars": {"type": "integer", "minimum": 0, "default": 4000},
                "export_images_dir": {
                    "type": "string",
                    "description": "Optional directory to export base64 image outputs as files.",
                },
            },
            "required": ["notebook"],
        },
    },
    {
        "name": "notebook_get_outputs",
        "description": "Get detailed outputs for a single cell and optionally export plot images.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "notebook": {"type": "string", "description": "Path to the .ipynb file."},
                "cell": _CELL_SELECTOR_SCHEMA,
                "max_output_chars": {"type": "integer", "minimum": 0, "default": 16000},
                "export_images_dir": {
                    "type": "string",
                    "description": "Optional directory to export base64 image outputs as files.",
                },
            },
            "required": ["notebook", "cell"],
        },
    },
    {
        "name": "notebook_edit_cell",
        "description": "Atomically replace a cell's source in a .ipynb file while preserving nbformat fidelity.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "notebook": {"type": "string", "description": "Path to the .ipynb file."},
                "cell": _CELL_SELECTOR_SCHEMA,
                "source": {"type": "string", "description": "New cell source text."},
                "clear_outputs": {"type": "boolean", "default": False},
            },
            "required": ["notebook", "cell", "source"],
        },
    },
    {
        "name": "notebook_patch_cell",
        "description": "Atomically replace an exact substring within a cell's source in a .ipynb file while preserving nbformat fidelity.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "notebook": {"type": "string", "description": "Path to the .ipynb file."},
                "cell": _CELL_SELECTOR_SCHEMA,
                "old_text": {"type": "string", "description": "Exact non-empty substring to replace."},
                "new_text": {"type": "string", "description": "Replacement text."},
                "replace_all": {"type": "boolean", "default": False},
                "clear_outputs": {"type": "boolean", "default": False},
            },
            "required": ["notebook", "cell", "old_text", "new_text"],
        },
    },
    {
        "name": "notebook_add_cell",
        "description": "Atomically insert a new code, markdown, or raw cell into a .ipynb file.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "notebook": {"type": "string", "description": "Path to the .ipynb file."},
                "source": {"type": "string", "description": "Source text for the new cell."},
                "cell_type": {
                    "type": "string",
                    "enum": ["code", "markdown", "raw"],
                    "default": "code",
                },
                "after": _CELL_SELECTOR_SCHEMA,
                "before": _CELL_SELECTOR_SCHEMA,
            },
            "required": ["notebook", "source"],
        },
    },
    {
        "name": "notebook_delete_cell",
        "description": "Atomically delete a cell from a .ipynb file.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "notebook": {"type": "string", "description": "Path to the .ipynb file."},
                "cell": _CELL_SELECTOR_SCHEMA,
            },
            "required": ["notebook", "cell"],
        },
    },
    {
        "name": "notebook_run",
        "description": "Run one code cell or all code cells against an existing Google Colab session and persist outputs atomically.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "notebook": {"type": "string", "description": "Path to the .ipynb file."},
                "session": {
                    "type": "string",
                    "description": "Existing Colab session name (never creates or stops VMs).",
                },
                "cell": _CELL_SELECTOR_SCHEMA,
                "run_all": {"type": "boolean", "default": False},
                "timeout_sec": {"type": "number", "minimum": 0, "default": 0},
                "stop_on_error": {"type": "boolean", "default": True},
                "export_images_dir": {
                    "type": "string",
                    "description": "Optional directory to export base64 image outputs as files.",
                },
            },
            "required": ["notebook", "session"],
        },
    },
    {
        "name": "colab_list_sessions",
        "description": "List active Google Colab sessions (read-only; never exposes tokens).",
        "inputSchema": {
            "type": "object",
            "properties": {},
        },
    },
]


def _expect_bool(args: dict[str, Any], key: str, default: bool) -> bool:
    val = args.get(key, default)
    if not isinstance(val, bool):
        raise ValueError(f"Argument {key!r} must be a boolean, got {type(val).__name__}.")
    return val


def _dispatch_mcp_tool(name: str, args: dict[str, Any]) -> dict[str, Any]:
    if not isinstance(args, dict):
        return {"ok": False, "error": "Tool arguments must be a JSON object."}
    handlers: dict[str, Callable[[dict[str, Any]], dict[str, Any]]] = {
        "notebook_read": lambda a: op_read(
            notebook=a["notebook"],
            cell=a.get("cell"),
            max_output_chars=a.get("max_output_chars", 4000),
            export_images_dir=a.get("export_images_dir"),
        ),
        "notebook_get_outputs": lambda a: op_get_outputs(
            notebook=a["notebook"],
            cell=a["cell"],
            max_output_chars=a.get("max_output_chars", 16000),
            export_images_dir=a.get("export_images_dir"),
        ),
        "notebook_edit_cell": lambda a: op_edit_cell(
            notebook=a["notebook"],
            cell=a["cell"],
            source=a["source"],
            clear_outputs=_expect_bool(a, "clear_outputs", False),
        ),
        "notebook_patch_cell": lambda a: op_patch_cell(
            notebook=a["notebook"],
            cell=a["cell"],
            old_text=a["old_text"],
            new_text=a["new_text"],
            replace_all=_expect_bool(a, "replace_all", False),
            clear_outputs=_expect_bool(a, "clear_outputs", False),
        ),
        "notebook_add_cell": lambda a: op_add_cell(
            notebook=a["notebook"],
            source=a["source"],
            cell_type=a.get("cell_type", "code"),
            after=a.get("after"),
            before=a.get("before"),
        ),
        "notebook_delete_cell": lambda a: op_delete_cell(
            notebook=a["notebook"],
            cell=a["cell"],
        ),
        "notebook_run": lambda a: op_run(
            notebook=a["notebook"],
            session=a["session"],
            cell=a.get("cell"),
            run_all=_expect_bool(a, "run_all", False),
            timeout_sec=a.get("timeout_sec", 0),
            stop_on_error=_expect_bool(a, "stop_on_error", True),
            export_images_dir=a.get("export_images_dir"),
        ),
        "colab_list_sessions": lambda _a: op_list_sessions(),
    }
    handler = handlers.get(name)
    if handler is None:
        return {"ok": False, "error": f"Unknown tool: {name}"}
    try:
        return handler(args)
    except KeyError as exc:
        return {"ok": False, "error": f"Missing required argument: {exc.args[0]}"}
    except Exception as exc:
        return {"ok": False, "error": colab_bridge.redact_text(str(exc))}


def _read_exact_bytes(stream: Any, length: int) -> bytes:
    chunks: list[bytes] = []
    remaining = length
    while remaining > 0:
        chunk = stream.read(remaining)
        if not chunk:
            break
        chunks.append(chunk)
        remaining -= len(chunk)
    return b"".join(chunks)


def _read_mcp_message(in_stream: Any) -> tuple[Optional[Any], str, Optional[str]]:
    while True:
        raw_line = in_stream.readline()
        if not raw_line:
            return None, "ndjson", None
        stripped = raw_line.strip()
        if not stripped:
            continue
        if stripped.startswith(b"{") or stripped.startswith(b"["):
            try:
                return json.loads(stripped.decode("utf-8")), "ndjson", None
            except Exception as exc:
                return None, "ndjson", f"Parse error: {exc}"
        if b":" in stripped:
            headers: dict[str, str] = {}
            line = raw_line
            while line and line.strip():
                decoded = line.decode("ascii", errors="replace")
                if ":" in decoded:
                    key, val = decoded.split(":", 1)
                    headers[key.strip().lower()] = val.strip()
                line = in_stream.readline()
            cl_raw = headers.get("content-length")
            if cl_raw is None:
                return None, "content-length", "Missing Content-Length header."
            try:
                length = int(cl_raw)
            except ValueError:
                return None, "content-length", f"Invalid Content-Length: {cl_raw!r}"
            if length < 0:
                return None, "content-length", f"Invalid Content-Length: {length}"
            body = _read_exact_bytes(in_stream, length)
            if len(body) < length:
                return None, "content-length", "Unexpected EOF reading Content-Length body."
            try:
                return json.loads(body.decode("utf-8")), "content-length", None
            except Exception as exc:
                return None, "content-length", f"Parse error: {exc}"
        return None, "ndjson", "Invalid JSON-RPC frame."


def _write_mcp_message(out_stream: Any, payload: dict[str, Any], framing: str) -> None:
    body = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if framing == "content-length":
        header = f"Content-Length: {len(body)}\r\n\r\n".encode("ascii")
        out_stream.write(header + body)
    else:
        out_stream.write(body + b"\n")
    out_stream.flush()


def handle_mcp_request(req: Any) -> Optional[dict[str, Any]]:
    if not isinstance(req, dict):
        return {
            "jsonrpc": "2.0",
            "id": None,
            "error": {"code": -32600, "message": "Invalid Request: expected JSON object."},
        }
    has_id = "id" in req
    req_id = req.get("id")
    method = req.get("method")
    params = req.get("params")

    if not has_id:
        return None

    if not isinstance(method, str):
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "error": {"code": -32600, "message": "Invalid Request: missing method."},
        }

    if method == "initialize":
        req_ver = None
        if isinstance(params, dict) and isinstance(params.get("protocolVersion"), str):
            req_ver = params["protocolVersion"] or None
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "protocolVersion": req_ver or DEFAULT_MCP_PROTOCOL_VERSION,
                "capabilities": {"tools": {}},
                "serverInfo": {
                    "name": SERVER_NAME,
                    "version": SERVER_VERSION,
                },
            },
        }

    if method == "ping":
        return {"jsonrpc": "2.0", "id": req_id, "result": {}}

    if method == "tools/list":
        return {"jsonrpc": "2.0", "id": req_id, "result": {"tools": MCP_TOOLS}}

    if method == "tools/call":
        if not isinstance(params, dict) or not isinstance(params.get("name"), str):
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32602, "message": "Invalid params: expected tool 'name'."},
            }
        tool_name = params["name"]
        tool_args = params.get("arguments")
        if tool_args is None:
            tool_args = {}
        res = _dispatch_mcp_tool(tool_name, tool_args)
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "content": [
                    {
                        "type": "text",
                        "text": json.dumps(res, ensure_ascii=False, indent=2),
                    }
                ],
                "isError": not bool(res.get("ok", False)),
            },
        }

    return {
        "jsonrpc": "2.0",
        "id": req_id,
        "error": {"code": -32601, "message": f"Method not found: {method}"},
    }


def serve_mcp(in_stream: Any, out_stream: Any) -> int:
    while True:
        msg, framing, parse_err = _read_mcp_message(in_stream)
        if parse_err is not None:
            try:
                _write_mcp_message(
                    out_stream,
                    {
                        "jsonrpc": "2.0",
                        "id": None,
                        "error": {"code": -32700, "message": parse_err},
                    },
                    framing,
                )
            except (BrokenPipeError, OSError):
                return 0
            continue
        if msg is None:
            return 0
        resp = handle_mcp_request(msg)
        if resp is not None:
            try:
                _write_mcp_message(out_stream, resp, framing)
            except (BrokenPipeError, OSError):
                return 0


def _build_cli_parser() -> _SilentArgParser:
    parser = _SilentArgParser(
        prog="nb_agent.py",
        description="Closed-loop Jupyter notebook CLI and stdio MCP server for Google Colab.",
    )
    parser.add_argument(
        "--mcp",
        action="store_true",
        help="Run as a stdio MCP JSON-RPC server.",
    )
    sub = parser.add_subparsers(dest="command")

    p_read = sub.add_parser("read", help="Read notebook cells and summarized outputs.")
    p_read.add_argument("--notebook", required=True)
    p_read.add_argument("--cell", default=None)
    p_read.add_argument("--max-output-chars", type=int, default=4000)
    p_read.add_argument("--export-images", default=None)

    p_out = sub.add_parser("outputs", help="Read detailed outputs for one cell.")
    p_out.add_argument("--notebook", required=True)
    p_out.add_argument("--cell", required=True)
    p_out.add_argument("--max-output-chars", type=int, default=16000)
    p_out.add_argument("--export-images", default=None)

    p_edit = sub.add_parser("edit", help="Edit an existing cell's source atomically.")
    p_edit.add_argument("--notebook", required=True)
    p_edit.add_argument("--cell", required=True)
    src_edit = p_edit.add_mutually_exclusive_group(required=True)
    src_edit.add_argument("--source", default=None)
    src_edit.add_argument("--source-file", default=None)
    p_edit.add_argument("--clear-outputs", action="store_true")

    p_patch = sub.add_parser("patch", help="Patch a substring in an existing cell's source atomically.")
    p_patch.add_argument("--notebook", required=True)
    p_patch.add_argument("--cell", required=True)
    old_group = p_patch.add_mutually_exclusive_group(required=True)
    old_group.add_argument("--old", dest="old_text", default=None)
    old_group.add_argument("--old-file", dest="old_file", default=None)
    new_group = p_patch.add_mutually_exclusive_group(required=True)
    new_group.add_argument("--new", dest="new_text", default=None)
    new_group.add_argument("--new-file", dest="new_file", default=None)
    p_patch.add_argument("--replace-all", action="store_true")
    p_patch.add_argument("--clear-outputs", action="store_true")

    p_add = sub.add_parser("add-cell", help="Add a new cell atomically.")
    p_add.add_argument("--notebook", required=True)
    pos_group = p_add.add_mutually_exclusive_group(required=False)
    pos_group.add_argument("--after", default=None)
    pos_group.add_argument("--before", default=None)
    pos_group.add_argument("--append", action="store_true")
    p_add.add_argument("--type", dest="cell_type", choices=["code", "markdown", "raw"], default="code")
    src_add = p_add.add_mutually_exclusive_group(required=True)
    src_add.add_argument("--source", default=None)
    src_add.add_argument("--source-file", default=None)

    p_del = sub.add_parser("delete-cell", help="Delete a cell atomically.")
    p_del.add_argument("--notebook", required=True)
    p_del.add_argument("--cell", required=True)

    p_run = sub.add_parser("run", help="Run code cell(s) on an existing Colab session.")
    p_run.add_argument("--notebook", required=True)
    p_run.add_argument("--session", required=True)
    run_target = p_run.add_mutually_exclusive_group(required=True)
    run_target.add_argument("--cell", default=None)
    run_target.add_argument("--all", dest="run_all", action="store_true")
    p_run.add_argument("--timeout", type=float, default=0.0)
    p_run.add_argument("--continue-on-error", action="store_true")
    p_run.add_argument("--export-images", default=None)

    sub.add_parser("sessions", help="List active Google Colab sessions (read-only).")
    return parser


def _read_source_arg(source: Optional[str], source_file: Optional[str], real_in_bytes: Any) -> str:
    if source is not None:
        return _normalize_newlines(source)
    if source_file == "-":
        raw = real_in_bytes.read()
        decoded = raw.decode("utf-8") if isinstance(raw, (bytes, bytearray)) else str(raw)
        return _normalize_newlines(decoded)
    assert source_file is not None
    return _normalize_newlines(
        Path(os.path.abspath(os.path.expanduser(source_file))).read_text(encoding="utf-8")
    )


def _write_cli_json(out_stream: Any, payload: dict[str, Any]) -> None:
    text = json.dumps(payload, ensure_ascii=False, indent=2) + "\n"
    if hasattr(out_stream, "write"):
        try:
            out_stream.write(text.encode("utf-8"))
        except TypeError:
            out_stream.write(text)
        out_stream.flush()


def main(
    argv: Optional[list[str]] = None,
    proto_in: Optional[Any] = None,
    proto_out: Optional[Any] = None,
) -> int:
    orig_stdout = sys.stdout
    orig_stdin = sys.stdin

    real_out = proto_out if proto_out is not None else getattr(orig_stdout, "buffer", orig_stdout)
    real_in = proto_in if proto_in is not None else getattr(orig_stdin, "buffer", orig_stdin)

    # Isolate protocol stdout before any colab_cli import or user code can print banners.
    sys.stdout = sys.stderr
    sys.stdin = io.StringIO("")

    try:
        parser = _build_cli_parser()
        try:
            args = parser.parse_args(argv)
        except SystemExit as exc:
            return int(exc.code) if isinstance(exc.code, int) else 0
        except _CliArgError as exc:
            _write_cli_json(real_out, {"ok": False, "error": str(exc)})
            return 1

        if args.mcp:
            return serve_mcp(real_in, real_out)

        if not args.command:
            _write_cli_json(
                real_out,
                {"ok": False, "error": "Specify a subcommand or --mcp."},
            )
            return 1

        try:
            if args.command == "read":
                res = op_read(
                    notebook=args.notebook,
                    cell=args.cell,
                    max_output_chars=args.max_output_chars,
                    export_images_dir=args.export_images,
                )
            elif args.command == "outputs":
                res = op_get_outputs(
                    notebook=args.notebook,
                    cell=args.cell,
                    max_output_chars=args.max_output_chars,
                    export_images_dir=args.export_images,
                )
            elif args.command == "edit":
                src = _read_source_arg(args.source, args.source_file, real_in)
                res = op_edit_cell(
                    notebook=args.notebook,
                    cell=args.cell,
                    source=src,
                    clear_outputs=args.clear_outputs,
                )
            elif args.command == "patch":
                if args.old_file == "-" and args.new_file == "-":
                    raise ValueError("Cannot read both --old-file and --new-file from stdin ('-').")
                old_val = _read_source_arg(args.old_text, args.old_file, real_in)
                new_val = _read_source_arg(args.new_text, args.new_file, real_in)
                res = op_patch_cell(
                    notebook=args.notebook,
                    cell=args.cell,
                    old_text=old_val,
                    new_text=new_val,
                    replace_all=args.replace_all,
                    clear_outputs=args.clear_outputs,
                )
            elif args.command == "add-cell":
                src = _read_source_arg(args.source, args.source_file, real_in)
                res = op_add_cell(
                    notebook=args.notebook,
                    source=src,
                    cell_type=args.cell_type,
                    after=args.after,
                    before=args.before,
                )
            elif args.command == "delete-cell":
                res = op_delete_cell(notebook=args.notebook, cell=args.cell)
            elif args.command == "run":
                res = op_run(
                    notebook=args.notebook,
                    session=args.session,
                    cell=args.cell,
                    run_all=args.run_all,
                    timeout_sec=args.timeout,
                    stop_on_error=not args.continue_on_error,
                    export_images_dir=args.export_images,
                )
            elif args.command == "sessions":
                res = op_list_sessions()
            else:
                res = {"ok": False, "error": f"Unknown command: {args.command}"}
        except Exception as exc:
            res = {"ok": False, "error": colab_bridge.redact_text(str(exc))}

        _write_cli_json(real_out, res)
        return 0 if res.get("ok") else 1
    finally:
        sys.stdout = orig_stdout
        sys.stdin = orig_stdin


if __name__ == "__main__":
    raise SystemExit(main())
