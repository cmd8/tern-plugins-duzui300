from __future__ import annotations

import base64
from datetime import datetime, timedelta, timezone
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import types
import unittest
from unittest import mock


SCRIPTS_DIR = Path(__file__).resolve().parents[1] / "scripts"
NB_AGENT_PATH = SCRIPTS_DIR / "nb_agent.py"

_SPEC = importlib.util.spec_from_file_location("nb_agent", NB_AGENT_PATH)
assert _SPEC is not None and _SPEC.loader is not None
nb_agent = importlib.util.module_from_spec(_SPEC)
sys.modules["nb_agent"] = nb_agent
_SPEC.loader.exec_module(nb_agent)

TINY_PNG_BYTES = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2dIAAAAASUVORK5CYII="
)
TINY_PNG_B64 = base64.b64encode(TINY_PNG_BYTES).decode("ascii")


def make_sample_notebook() -> dict:
    return {
        "nbformat": 4,
        "nbformat_minor": 5,
        "custom_top_key": {"keep": True},
        "metadata": {
            "kernelspec": {"name": "python3", "display_name": "Python 3"},
            "colab": {"name": "sample.ipynb"},
        },
        "cells": [
            {
                "id": "md-intro",
                "cell_type": "markdown",
                "metadata": {"collapsed": False},
                "source": ["# Title\n", "Details"],
                "custom_cell_key": "preserve-me",
            },
            {
                "id": "code-1",
                "cell_type": "code",
                "metadata": {"tags": ["init"]},
                "execution_count": 2,
                "source": ["x = 1\n", "print(x)"],
                "outputs": [
                    {"output_type": "stream", "name": "stdout", "text": "1\n"},
                    {
                        "output_type": "display_data",
                        "data": {
                            "text/plain": "<Figure size 640x480>",
                            "image/png": TINY_PNG_B64,
                        },
                        "metadata": {},
                    },
                ],
            },
            {
                "id": "code-str",
                "cell_type": "code",
                "metadata": {},
                "execution_count": None,
                "source": "y = x + 2\ny",
                "outputs": [],
            },
        ],
    }


def write_nb(path: Path, doc: dict) -> Path:
    path.write_text(json.dumps(doc, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    return path


class FakeSession:
    def __init__(self, name: str = "demo", token: str = "secret-proxy-tok-999") -> None:
        self.name = name
        self.token = token
        self.url = "https://example.colab.proxy"
        self.endpoint = "ep-1"
        self.token_expires_at = datetime.now(timezone.utc) + timedelta(hours=1)
        self.variant = "GPU"
        self.accelerator = "T4"
        self.machine_shape = "STANDARD"
        self.kernel_id = "k-1"
        self.session_id = "s-1"


class FakeWsClient:
    def __init__(self) -> None:
        self.connection_ready = threading.Event()
        self.connection_ready.set()


class FakeManager:
    def __init__(self) -> None:
        self.client = FakeWsClient()


class FakeKernelClient:
    def __init__(self) -> None:
        self._own_kernel = True
        self._manager = FakeManager()

    def interrupt(self, timeout: float = 10.0) -> None:
        return None


def build_fake_colab_modules(
    *,
    sessions: dict[str, FakeSession],
    execute_fn,
    emit_stray_prints: bool = False,
):
    created_runtimes: list = []

    class FakeColabRuntime:
        def __init__(
            self,
            url,
            token,
            session_name=None,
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
            self._kernel_client = None
            self.execute_calls: list[tuple[str, float | None]] = []
            self.stop_calls: list[bool] = []
            created_runtimes.append(self)
            if emit_stray_prints:
                print("[colab] banner during runtime init")

        @property
        def kernel_client(self):
            if self._kernel_client is None:
                self._kernel_client = FakeKernelClient()
            return self._kernel_client

        def _execute_streaming(self, code, output_hook, timeout):
            self.execute_calls.append((code, timeout))
            if emit_stray_prints:
                print("[colab] banner during execute")
            return execute_fn(self, code, output_hook, timeout)

        def restart(self, timeout=None):
            return None

        def stop(self, shutdown_kernel=False):
            self.stop_calls.append(bool(shutdown_kernel))

    class FakeStore:
        def add(self, _session):
            return None

    class FakeState:
        def __init__(self) -> None:
            self.store = FakeStore()

        def get_session(self, name: str, ignore_missing_session: bool = False):
            if emit_stray_prints:
                print("[colab] banner during get_session")
            return sessions.get(name)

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
    return modules, created_runtimes


def encode_content_length(payload: dict) -> bytes:
    body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    return f"Content-Length: {len(body)}\r\n\r\n".encode("ascii") + body


def parse_content_length_stream(raw: bytes) -> list[dict]:
    messages: list[dict] = []
    pos = 0
    while pos < len(raw):
        header_end = raw.find(b"\r\n\r\n", pos)
        if header_end == -1:
            raise AssertionError(f"Missing header terminator in {raw[pos:]!r}")
        header_text = raw[pos:header_end].decode("ascii")
        length = None
        for line in header_text.split("\r\n"):
            if line.lower().startswith("content-length:"):
                length = int(line.split(":", 1)[1].strip())
        if length is None:
            raise AssertionError(f"Missing Content-Length in {header_text!r}")
        body_start = header_end + 4
        body_end = body_start + length
        body = raw[body_start:body_end]
        if len(body) != length:
            raise AssertionError(f"Truncated body: expected {length}, got {len(body)}")
        messages.append(json.loads(body.decode("utf-8")))
        pos = body_end
    return messages


class ReadAndOutputsTest(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp_dir = Path(self._tmp.name)
        self.nb_path = write_nb(self.tmp_dir / "sample.ipynb", make_sample_notebook())

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_read_all_and_single_cell_with_png_export(self) -> None:
        img_dir = self.tmp_dir / "exported_plots"
        all_res = nb_agent.op_read(self.nb_path, export_images_dir=img_dir)

        self.assertTrue(all_res["ok"])
        self.assertEqual(all_res["cell_count"], 3)
        self.assertEqual(len(all_res["cells"]), 3)
        self.assertEqual(all_res["cells"][0]["id"], "md-intro")
        self.assertEqual(all_res["cells"][0]["source"], "# Title\nDetails")

        code_cell = all_res["cells"][1]
        self.assertEqual(code_cell["index"], 2)
        self.assertEqual(code_cell["execution_count"], 2)
        self.assertEqual(len(code_cell["outputs_summary"]), 2)
        self.assertEqual(code_cell["outputs_summary"][0]["text"], "1\n")

        plot_out = code_cell["outputs_summary"][1]
        self.assertEqual(plot_out["image_mime"], "image/png")
        exported_path = Path(plot_out["exported_image"])
        self.assertEqual(exported_path.name, "cell-2-out-2.png")
        self.assertTrue(exported_path.is_file())
        self.assertEqual(exported_path.read_bytes(), TINY_PNG_BYTES)

        by_id = nb_agent.op_read(self.nb_path, cell="code-str")
        self.assertTrue(by_id["ok"])
        self.assertEqual(by_id["cell"]["index"], 3)
        self.assertEqual(by_id["cell"]["source"], "y = x + 2\ny")

        by_idx_str = nb_agent.op_read(self.nb_path, cell="2")
        self.assertEqual(by_idx_str["cell"]["id"], "code-1")

        by_idx_int = nb_agent.op_read(self.nb_path, cell=1)
        self.assertEqual(by_idx_int["cell"]["id"], "md-intro")

    def test_outputs_truncation_and_oversized_image_skipped(self) -> None:
        doc = make_sample_notebook()
        huge_b64 = "A" * (((16 * 1024 * 1024) * 4 // 3) + 64)
        doc["cells"][1]["outputs"].append({
            "output_type": "display_data",
            "data": {"image/png": huge_b64},
            "metadata": {},
        })
        doc["cells"][1]["outputs"][0]["text"] = "abcdefghij" * 20
        write_nb(self.nb_path, doc)

        img_dir = self.tmp_dir / "img_limit"
        res = nb_agent.op_get_outputs(
            self.nb_path,
            cell="code-1",
            max_output_chars=30,
            export_images_dir=img_dir,
        )
        self.assertTrue(res["ok"])
        self.assertEqual(res["index"], 2)
        self.assertEqual(res["id"], "code-1")
        self.assertEqual(res["execution_count"], 2)
        self.assertTrue(res["outputs"][0].get("truncated"))
        self.assertLessEqual(len(res["outputs"][0]["text"]), 30)
        self.assertIn("exported_image", res["outputs"][1])
        self.assertNotIn("exported_image", res["outputs"][2])
        self.assertFalse((img_dir / "cell-2-out-3.png").exists())

    def test_invalid_cell_selectors_raise_value_error(self) -> None:
        for bad in ("nonexistent", "0", "99", -1, True):
            with self.assertRaises(ValueError):
                nb_agent.op_read(self.nb_path, cell=bad)


class EditAddDeleteTest(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp_dir = Path(self._tmp.name)
        self.nb_path = write_nb(self.tmp_dir / "edit.ipynb", make_sample_notebook())

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_edit_preserves_unknown_keys_source_shapes_atomic_replace_and_clear_outputs(self) -> None:
        replace_calls: list[tuple[str, str]] = []
        real_replace = os.replace

        def spy_replace(src: str, dst: str) -> None:
            self.assertEqual(Path(src).parent, Path(dst).parent)
            replace_calls.append((src, dst))
            real_replace(src, dst)

        with mock.patch.object(nb_agent.os, "replace", side_effect=spy_replace):
            res_lines = nb_agent.op_edit_cell(
                self.nb_path,
                cell="code-1",
                source="a = 10\nb = 20\nprint(a + b)",
                clear_outputs=True,
            )
            res_str = nb_agent.op_edit_cell(
                self.nb_path,
                cell=3,
                source="z = 99",
                clear_outputs=False,
            )

        self.assertTrue(res_lines["ok"])
        self.assertEqual(res_lines["index"], 2)
        self.assertEqual(res_lines["id"], "code-1")
        self.assertEqual(res_lines["source_len"], len("a = 10\nb = 20\nprint(a + b)"))
        self.assertTrue(res_str["ok"])
        self.assertEqual(len(replace_calls), 2)

        raw = json.loads(self.nb_path.read_text(encoding="utf-8"))
        self.assertEqual(raw["custom_top_key"], {"keep": True})
        self.assertEqual(raw["nbformat"], 4)
        self.assertEqual(raw["nbformat_minor"], 5)
        self.assertEqual(raw["cells"][0]["custom_cell_key"], "preserve-me")
        self.assertEqual(raw["cells"][1]["source"], ["a = 10\n", "b = 20\n", "print(a + b)"])
        self.assertEqual(raw["cells"][1]["outputs"], [])
        self.assertIsNone(raw["cells"][1]["execution_count"])
        self.assertEqual(raw["cells"][1]["metadata"], {"tags": ["init"]})
        self.assertEqual(raw["cells"][2]["source"], "z = 99")

    def test_atomic_write_cleans_up_temp_file_on_replace_failure(self) -> None:
        before_files = set(self.tmp_dir.iterdir())
        with mock.patch.object(nb_agent.os, "replace", side_effect=OSError("disk full")):
            with self.assertRaises(OSError):
                nb_agent.op_edit_cell(self.nb_path, cell="code-1", source="x = 2")
        self.assertEqual(set(self.tmp_dir.iterdir()), before_files)

    def test_add_cell_after_before_append_and_delete_cell(self) -> None:
        added_after = nb_agent.op_add_cell(
            self.nb_path,
            source="print('after 1')",
            cell_type="code",
            after="md-intro",
        )
        self.assertTrue(added_after["ok"])
        self.assertEqual(added_after["index"], 2)
        self.assertEqual(added_after["cell_count"], 4)
        self.assertEqual(len(added_after["id"]), 8)

        added_before = nb_agent.op_add_cell(
            self.nb_path,
            source="## Note",
            cell_type="markdown",
            before=1,
        )
        self.assertTrue(added_before["ok"])
        self.assertEqual(added_before["index"], 1)
        self.assertEqual(added_before["cell_count"], 5)
        self.assertNotEqual(added_before["id"], added_after["id"])

        added_append = nb_agent.op_add_cell(
            self.nb_path,
            source="raw block",
            cell_type="raw",
        )
        self.assertTrue(added_append["ok"])
        self.assertEqual(added_append["index"], 6)
        self.assertEqual(added_append["cell_count"], 6)

        doc = json.loads(self.nb_path.read_text(encoding="utf-8"))
        self.assertEqual(doc["cells"][0]["cell_type"], "markdown")
        self.assertNotIn("outputs", doc["cells"][0])
        self.assertEqual(doc["cells"][2]["cell_type"], "code")
        self.assertEqual(doc["cells"][2]["outputs"], [])
        self.assertIsNone(doc["cells"][2]["execution_count"])
        self.assertEqual(doc["cells"][5]["cell_type"], "raw")

        deleted = nb_agent.op_delete_cell(self.nb_path, cell=added_after["id"])
        self.assertTrue(deleted["ok"])
        self.assertEqual(deleted["deleted_id"], added_after["id"])
        self.assertEqual(deleted["deleted_index"], 3)
        self.assertEqual(deleted["cell_count"], 5)

        doc_after = json.loads(self.nb_path.read_text(encoding="utf-8"))
        ids = [c["id"] for c in doc_after["cells"]]
        self.assertNotIn(added_after["id"], ids)


class PatchCellTest(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp_dir = Path(self._tmp.name)
        self.nb_path = write_nb(self.tmp_dir / "patch.ipynb", make_sample_notebook())

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_patch_preserves_wire_shapes_metadata_and_clears_outputs_when_requested(self) -> None:
        replace_calls: list[tuple[str, str]] = []
        real_replace = os.replace

        def spy_replace(src: str, dst: str) -> None:
            self.assertEqual(Path(src).parent, Path(dst).parent)
            replace_calls.append((src, dst))
            real_replace(src, dst)

        with mock.patch.object(nb_agent.os, "replace", side_effect=spy_replace):
            res_lines = nb_agent.op_patch_cell(
                self.nb_path,
                cell="code-1",
                old_text="x = 1",
                new_text="x = 42",
                clear_outputs=False,
            )
            res_str = nb_agent.op_patch_cell(
                self.nb_path,
                cell=3,
                old_text="y = x + 2",
                new_text="y = x * 3",
                clear_outputs=True,
            )

        self.assertEqual(len(replace_calls), 2)
        self.assertEqual(
            res_lines,
            {
                "ok": True,
                "notebook": str(self.nb_path),
                "index": 2,
                "id": "code-1",
                "cell_type": "code",
                "replacements": 1,
                "source_len": len("x = 42\nprint(x)"),
            },
        )
        self.assertEqual(res_str["replacements"], 1)
        self.assertEqual(res_str["index"], 3)

        raw = json.loads(self.nb_path.read_text(encoding="utf-8"))
        self.assertEqual(raw["custom_top_key"], {"keep": True})
        self.assertEqual(raw["cells"][1]["source"], ["x = 42\n", "print(x)"])
        self.assertEqual(raw["cells"][1]["execution_count"], 2)
        self.assertEqual(len(raw["cells"][1]["outputs"]), 2)
        self.assertEqual(raw["cells"][2]["source"], "y = x * 3\ny")

        res_clear = nb_agent.op_patch_cell(
            self.nb_path,
            cell="code-1",
            old_text="print(x)",
            new_text="",
            clear_outputs=True,
        )
        self.assertTrue(res_clear["ok"])
        raw_after = json.loads(self.nb_path.read_text(encoding="utf-8"))
        self.assertEqual(raw_after["cells"][1]["source"], ["x = 42\n"])
        self.assertEqual(raw_after["cells"][1]["outputs"], [])
        self.assertIsNone(raw_after["cells"][1]["execution_count"])

    def test_patch_validation_errors_and_replace_all(self) -> None:
        with self.assertRaisesRegex(ValueError, "non-empty"):
            nb_agent.op_patch_cell(self.nb_path, cell="code-1", old_text="", new_text="z")

        with self.assertRaisesRegex(ValueError, "not found"):
            nb_agent.op_patch_cell(self.nb_path, cell="code-1", old_text="missing_token", new_text="z")

        with self.assertRaisesRegex(ValueError, "matched 2 times"):
            nb_agent.op_patch_cell(self.nb_path, cell="code-1", old_text="x", new_text="val")

        res_all = nb_agent.op_patch_cell(
            self.nb_path,
            cell="code-1",
            old_text="x",
            new_text="val",
            replace_all=True,
        )
        self.assertTrue(res_all["ok"])
        self.assertEqual(res_all["replacements"], 2)
        raw = json.loads(self.nb_path.read_text(encoding="utf-8"))
        self.assertEqual(raw["cells"][1]["source"], ["val = 1\n", "print(val)"])

    def test_patch_crlf_consistency_across_files_stdin_and_cell_source(self) -> None:
        nb = {
            "nbformat": 4,
            "nbformat_minor": 5,
            "metadata": {},
            "cells": [
                {
                    "id": "c1",
                    "cell_type": "code",
                    "metadata": {},
                    "execution_count": None,
                    "outputs": [],
                    "source": ["x = 1\n", "y = 2\n"],
                }
            ],
        }
        nb_path = write_nb(self.tmp_dir / "lf.ipynb", nb)
        old_file = self.tmp_dir / "old_crlf.py"
        old_file.write_bytes(b"x = 1\r\ny = 2\r\n")

        out_file = io.BytesIO()
        rc_file = nb_agent.main(
            ["patch", "--notebook", str(nb_path), "--cell", "c1", "--old-file", str(old_file), "--new", "x = 10\ny = 20\n"],
            proto_in=io.BytesIO(b""),
            proto_out=out_file,
        )
        self.assertEqual(rc_file, 0)

        write_nb(nb_path, nb)
        out_stdin = io.BytesIO()
        rc_stdin = nb_agent.main(
            ["patch", "--notebook", str(nb_path), "--cell", "c1", "--old-file", "-", "--new", "x = 10\ny = 20\n"],
            proto_in=io.BytesIO(b"x = 1\r\ny = 2\r\n"),
            proto_out=out_stdin,
        )
        self.assertEqual(rc_stdin, 0)

        write_nb(nb_path, nb)
        out_new_stdin = io.BytesIO()
        rc_new_stdin = nb_agent.main(
            ["patch", "--notebook", str(nb_path), "--cell", "c1", "--old", "x = 1\ny = 2\n", "--new-file", "-"],
            proto_in=io.BytesIO(b"x = 10\r\ny = 20\r\n"),
            proto_out=out_new_stdin,
        )
        self.assertEqual(rc_new_stdin, 0)
        saved_lf = json.loads(nb_path.read_text(encoding="utf-8"))
        self.assertEqual(saved_lf["cells"][0]["source"], ["x = 10\n", "y = 20\n"])

        nb_crlf = json.loads(json.dumps(nb))
        nb_crlf["cells"][0]["source"] = ["x = 1\r\n", "y = 2\r\n"]
        nb_crlf_path = write_nb(self.tmp_dir / "crlf.ipynb", nb_crlf)
        out_crlf = io.BytesIO()
        rc_crlf = nb_agent.main(
            ["patch", "--notebook", str(nb_crlf_path), "--cell", "c1", "--old-file", str(old_file), "--new", "x = 9\r\n"],
            proto_in=io.BytesIO(b""),
            proto_out=out_crlf,
        )
        self.assertEqual(rc_crlf, 0)
        saved_from_crlf = json.loads(nb_crlf_path.read_text(encoding="utf-8"))
        self.assertEqual(saved_from_crlf["cells"][0]["source"], ["x = 9\n"])


class RunExecutionTest(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp_dir = Path(self._tmp.name)
        self.nb_path = write_nb(self.tmp_dir / "run.ipynb", make_sample_notebook())

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_bridge_run_single_cell_clear_output_update_display_and_own_kernel_false(self) -> None:
        session = FakeSession(name="gpu-1", token="tok-secret-bridge-42")

        def exec_fn(rt, code, on_iopub, timeout):
            on_iopub({
                "header": {"msg_type": "stream"},
                "content": {"name": "stdout", "text": "stale\n"},
            })
            on_iopub({
                "header": {"msg_type": "clear_output"},
                "content": {"wait": True},
            })
            on_iopub({
                "header": {"msg_type": "stream"},
                "content": {"name": "stdout", "text": "part1 "},
            })
            on_iopub({
                "header": {"msg_type": "stream"},
                "content": {"name": "stdout", "text": "part2\n"},
            })
            on_iopub({
                "header": {"msg_type": "display_data"},
                "content": {
                    "data": {"text/plain": "v1", "image/png": TINY_PNG_B64},
                    "metadata": {},
                    "transient": {"display_id": "d-1"},
                },
            })
            on_iopub({
                "header": {"msg_type": "update_display_data"},
                "content": {
                    "data": {"text/plain": "v2", "image/png": TINY_PNG_B64},
                    "metadata": {"updated": True},
                    "transient": {"display_id": "d-1"},
                },
            })
            return {"content": {"status": "ok", "execution_count": 5}}

        modules, runtimes = build_fake_colab_modules(
            sessions={"gpu-1": session},
            execute_fn=exec_fn,
        )
        export_dir = self.tmp_dir / "run_plots"
        with mock.patch.dict(sys.modules, modules):
            res = nb_agent.op_run(
                self.nb_path,
                session="gpu-1",
                cell="code-1",
                export_images_dir=export_dir,
            )

        self.assertTrue(res["ok"])
        self.assertEqual(res["mode"], "bridge")
        self.assertEqual(len(res["results"]), 1)
        cell_res = res["results"][0]
        self.assertEqual(cell_res["status"], "ok")
        self.assertEqual(cell_res["execution_count"], 5)
        self.assertFalse(cell_res["has_error"])
        self.assertEqual(cell_res["outputs_summary"][0]["text"], "part1 part2\n")
        self.assertEqual(cell_res["outputs_summary"][1]["text"], "v2")
        self.assertTrue(Path(cell_res["outputs_summary"][1]["exported_image"]).is_file())

        saved = json.loads(self.nb_path.read_text(encoding="utf-8"))
        self.assertEqual(saved["cells"][1]["execution_count"], 5)
        self.assertEqual(len(saved["cells"][1]["outputs"]), 2)
        self.assertEqual(saved["cells"][1]["outputs"][0]["text"], "part1 part2\n")
        self.assertEqual(saved["cells"][1]["outputs"][1]["data"]["text/plain"], "v2")

        self.assertEqual(len(runtimes), 1)
        self.assertFalse(runtimes[0]._kernel_client._own_kernel)
        self.assertEqual(runtimes[0].stop_calls, [False])

    def test_bridge_run_all_stop_on_error_and_continue_on_error(self) -> None:
        session = FakeSession(name="gpu-1", token="tok-never-leak-777")
        executed_codes: list[str] = []

        def exec_fn(rt, code, on_iopub, timeout):
            executed_codes.append(code)
            if "x = 1" in code:
                on_iopub({
                    "header": {"msg_type": "error"},
                    "content": {
                        "ename": "RuntimeError",
                        "evalue": f"boom with token={rt.token}",
                        "traceback": [f"RuntimeError: boom with token={rt.token}"],
                    },
                })
                return {
                    "content": {
                        "status": "error",
                        "execution_count": 1,
                        "ename": "RuntimeError",
                        "evalue": f"boom with token={rt.token}",
                        "traceback": [f"RuntimeError: boom with token={rt.token}"],
                    }
                }
            on_iopub({
                "header": {"msg_type": "execute_result"},
                "content": {"execution_count": 2, "data": {"text/plain": "3"}, "metadata": {}},
            })
            return {"content": {"status": "ok", "execution_count": 2}}

        modules, _ = build_fake_colab_modules(sessions={"gpu-1": session}, execute_fn=exec_fn)
        with mock.patch.dict(sys.modules, modules):
            stopped = nb_agent.op_run(
                self.nb_path,
                session="gpu-1",
                run_all=True,
                stop_on_error=True,
            )

        self.assertFalse(stopped["ok"])
        self.assertEqual(len(stopped["results"]), 1)
        self.assertEqual(stopped["results"][0]["id"], "code-1")
        self.assertEqual(stopped["results"][0]["execution_count"], 3)
        self.assertTrue(stopped["results"][0]["has_error"])
        self.assertNotIn("tok-never-leak-777", json.dumps(stopped))

        executed_codes.clear()
        with mock.patch.dict(sys.modules, modules):
            continued = nb_agent.op_run(
                self.nb_path,
                session="gpu-1",
                run_all=True,
                stop_on_error=False,
            )

        self.assertFalse(continued["ok"])
        self.assertEqual(len(continued["results"]), 2)
        self.assertEqual(continued["results"][0]["execution_count"], 4)
        self.assertEqual(continued["results"][1]["execution_count"], 5)
        self.assertEqual(continued["results"][1]["status"], "ok")
        saved = json.loads(self.nb_path.read_text(encoding="utf-8"))
        self.assertEqual(saved["cells"][2]["execution_count"], 5)

    def test_run_rejects_non_code_cell_and_invalid_session_name(self) -> None:
        with self.assertRaises(ValueError):
            nb_agent.op_run(self.nb_path, session="demo", cell="md-intro")
        for bad_session in ("", "../evil", "-leading-dash", "has space", "demo\n", "demo\r\n", "a" * 65):
            with self.assertRaises(ValueError):
                nb_agent.op_run(self.nb_path, session=bad_session, cell="code-1")

    def test_bare_proxy_token_redacted_in_bridge_outputs_and_errors(self) -> None:
        raw_token = "tok_raw_secret_xyz123456"
        session = FakeSession(name="gpu-1", token=raw_token)

        def exec_fn(rt, code, on_iopub, timeout):
            on_iopub({
                "header": {"msg_type": "stream"},
                "content": {"name": "stdout", "text": f"stdout leaked: {raw_token}\n"},
            })
            on_iopub({
                "header": {"msg_type": "error"},
                "content": {
                    "ename": "RuntimeError",
                    "evalue": f"bare {raw_token}",
                    "traceback": [f"RuntimeError: bare {raw_token}"],
                },
            })
            return {
                "content": {
                    "status": "error",
                    "execution_count": 1,
                    "ename": "RuntimeError",
                    "evalue": f"bare {raw_token}",
                    "traceback": [f"RuntimeError: bare {raw_token}"],
                }
            }

        modules, _ = build_fake_colab_modules(sessions={"gpu-1": session}, execute_fn=exec_fn)
        with mock.patch.dict(sys.modules, modules):
            res = nb_agent.op_run(self.nb_path, session="gpu-1", cell="code-1")

        self.assertFalse(res["ok"])
        serialized = json.dumps(res)
        self.assertNotIn(raw_token, serialized)
        self.assertIn("REDACTED", res["results"][0]["error"])
        self.assertIn("REDACTED", res["results"][0]["outputs_summary"][0]["text"])

    def test_bridge_runner_short_circuits_after_fatal_session_error(self) -> None:
        class ExpSession:
            name = "demo"
            token = "tok-fatal-1"
            url = "https://example.invalid"
            kernel_id = "k1"
            session_id = "s1"
            token_expires_at = None

        class ExpBackend:
            def __init__(self) -> None:
                self.get_calls = 0

            def get_session(self, name: str):
                self.get_calls += 1
                if self.get_calls == 1:
                    return ExpSession()
                return None

            def create_runtime(self, *args, **kwargs):
                rt = types.SimpleNamespace(
                    _kernel_client=types.SimpleNamespace(_own_kernel=True),
                    stop=lambda shutdown_kernel=False: None,
                )
                rt.kernel_client = rt._kernel_client
                return rt

        backend = ExpBackend()
        runner = nb_agent.BridgeCellRunner(backend, "demo")
        try:
            res = nb_agent.op_run(
                self.nb_path,
                session="demo",
                run_all=True,
                stop_on_error=False,
                runner=runner,
            )
        finally:
            runner.close()

        self.assertFalse(res["ok"])
        self.assertEqual(len(res["results"]), 2)
        self.assertEqual(backend.get_calls, 2)
        self.assertTrue(runner._bridge._fatal.is_set())
        self.assertTrue(all(r["has_error"] for r in res["results"]))

    def test_cli_fallback_rounds_subsecond_positive_timeout_up_to_one(self) -> None:
        captured: dict = {}

        def fake_run(argv, **kwargs):
            captured["argv"] = argv
            captured["timeout"] = kwargs.get("timeout")
            return subprocess.CompletedProcess(argv, 0, stdout="", stderr="")

        runner = nb_agent.CliFallbackRunner("demo", colab_bin="colab", run_cmd=fake_run)
        runner.execute("print(1)", 0.5)
        self.assertEqual(captured["argv"][-2:], ["--timeout", "1"])
        self.assertEqual(captured["timeout"], 30.5)

    def test_cli_fallback_when_colab_cli_import_fails(self) -> None:
        observed_calls: list[dict] = []
        staged_dirs: list[Path] = []

        def fake_subprocess_run(argv, **kwargs):
            observed_calls.append({"argv": argv, "env": kwargs.get("env", {})})
            in_path = Path(argv[argv.index("-f") + 1])
            staged_dirs.append(in_path.parent)
            staged = json.loads(in_path.read_text(encoding="utf-8"))
            self.assertEqual(len(staged["cells"]), 1)
            out_path = in_path.with_name(in_path.stem + "_output.ipynb")
            staged["cells"][0]["execution_count"] = 9
            staged["cells"][0]["outputs"] = [
                {"output_type": "stream", "name": "stdout", "text": "fallback ok\n"}
            ]
            out_path.write_text(json.dumps(staged), encoding="utf-8")
            return subprocess.CompletedProcess(argv, 0, stdout="", stderr="")

        with (
            mock.patch.object(
                nb_agent.colab_bridge.ColabBackend,
                "load",
                side_effect=ImportError("no colab_cli"),
            ),
            mock.patch.object(nb_agent.subprocess, "run", side_effect=fake_subprocess_run),
        ):
            res = nb_agent.op_run(
                self.nb_path,
                session="fallback-sess",
                cell="code-str",
                timeout_sec=45,
            )

        self.assertTrue(res["ok"])
        self.assertEqual(res["mode"], "cli_fallback")
        self.assertEqual(len(observed_calls), 1)
        argv = observed_calls[0]["argv"]
        self.assertEqual(argv[1:4], ["exec", "-s", "fallback-sess"])
        self.assertEqual(argv[-2:], ["--timeout", "45"])
        self.assertEqual(observed_calls[0]["env"].get("PYTHONUTF8"), "1")
        self.assertEqual(observed_calls[0]["env"].get("NO_COLOR"), "1")
        self.assertFalse(staged_dirs[0].exists())

        self.assertEqual(res["results"][0]["execution_count"], 9)
        self.assertEqual(res["results"][0]["outputs_summary"][0]["text"], "fallback ok\n")
        saved = json.loads(self.nb_path.read_text(encoding="utf-8"))
        self.assertEqual(saved["cells"][2]["execution_count"], 9)


class SessionsTest(unittest.TestCase):
    def test_sessions_parsing_strips_update_banner_and_redacts_errors(self) -> None:
        raw_stdout = (
            "[colab] A new version of Colab CLI is available (0.9.0).\n"
            "[colab] You can run 'colab update --install' to update.\n"
            '[colab] To silence this check set "enable_update_check": false\n'
            "\n"
            "[train-a100] m-s-abc123 | Hardware: A100 | Shape: HIGHMEM | Variant: GPU | Status: Running\n"
            "[?] m-s-orphan99 | Hardware: T4 | Shape: STANDARD | Variant: GPU\n"
        )

        def fake_run(argv, **kwargs):
            self.assertEqual(argv[1:], ["sessions"])
            self.assertEqual(kwargs["env"]["PYTHONUTF8"], "1")
            self.assertEqual(kwargs["env"]["NO_COLOR"], "1")
            return subprocess.CompletedProcess(argv, 0, stdout=raw_stdout, stderr="")

        res = nb_agent.op_list_sessions(colab_bin="colab", run_cmd=fake_run)
        self.assertTrue(res["ok"])
        self.assertEqual(len(res["sessions"]), 2)
        self.assertEqual(
            res["sessions"][0],
            {
                "name": "train-a100",
                "endpoint": "m-s-abc123",
                "hardware": "A100",
                "shape": "HIGHMEM",
                "variant": "GPU",
                "orphaned": False,
            },
        )
        self.assertTrue(res["sessions"][1]["orphaned"])
        self.assertNotIn("token", json.dumps(res).lower())

        def fake_err(argv, **kwargs):
            return subprocess.CompletedProcess(
                argv,
                1,
                stdout="",
                stderr="401 Unauthorized X-Colab-Runtime-Proxy-Token: supersecret999\n",
            )

        err_res = nb_agent.op_list_sessions(colab_bin="colab", run_cmd=fake_err)
        self.assertFalse(err_res["ok"])
        self.assertNotIn("supersecret999", err_res["error"])
        self.assertIn("REDACTED", err_res["error"])


class McpServerTest(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp_dir = Path(self._tmp.name)
        self.nb_path = write_nb(self.tmp_dir / "mcp.ipynb", make_sample_notebook())

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_mcp_ndjson_lifecycle_tools_and_stray_print_isolation(self) -> None:
        requests = [
            {
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": {"protocolVersion": "2025-03-26"},
            },
            {"jsonrpc": "2.0", "method": "notifications/initialized"},
            {"jsonrpc": "2.0", "id": 2, "method": "ping"},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/list"},
            {
                "jsonrpc": "2.0",
                "id": 4,
                "method": "tools/call",
                "params": {"name": "notebook_read", "arguments": {"notebook": str(self.nb_path)}},
            },
            {
                "jsonrpc": "2.0",
                "id": 5,
                "method": "tools/call",
                "params": {
                    "name": "notebook_edit_cell",
                    "arguments": {
                        "notebook": str(self.nb_path),
                        "cell": "code-1",
                        "source": "print('edited via mcp')",
                    },
                },
            },
            {
                "jsonrpc": "2.0",
                "id": 6,
                "method": "tools/call",
                "params": {
                    "name": "notebook_add_cell",
                    "arguments": {
                        "notebook": str(self.nb_path),
                        "source": "added = 1",
                        "after": "code-1",
                    },
                },
            },
            {
                "jsonrpc": "2.0",
                "id": 7,
                "method": "tools/call",
                "params": {
                    "name": "notebook_delete_cell",
                    "arguments": {"notebook": str(self.nb_path), "cell": 3},
                },
            },
            {
                "jsonrpc": "2.0",
                "id": 8,
                "method": "tools/call",
                "params": {"name": "no_such_tool", "arguments": {}},
            },
            {"jsonrpc": "2.0", "id": 9, "method": "unknown/method"},
        ]

        raw_in = b"".join(
            (json.dumps(req, ensure_ascii=False) + "\n").encode("utf-8") for req in requests
        )
        out_buf = io.BytesIO()
        err_buf = io.StringIO()

        real_read = nb_agent.op_read

        def noisy_read(*args, **kwargs):
            print("[stray] stdout noise during tool call")
            return real_read(*args, **kwargs)

        with (
            mock.patch.object(nb_agent, "op_read", side_effect=noisy_read),
            mock.patch.object(sys, "stderr", err_buf),
        ):
            rc = nb_agent.main(["--mcp"], proto_in=io.BytesIO(raw_in), proto_out=out_buf)

        self.assertEqual(rc, 0)
        self.assertIn("[stray] stdout noise", err_buf.getvalue())

        lines = [ln for ln in out_buf.getvalue().decode("utf-8").splitlines() if ln.strip()]
        self.assertEqual(len(lines), 9)
        responses = [json.loads(ln) for ln in lines]
        by_id = {r["id"]: r for r in responses}

        self.assertEqual(by_id[1]["result"]["protocolVersion"], "2025-03-26")
        self.assertEqual(by_id[1]["result"]["serverInfo"]["name"], "notebook-colab")
        self.assertEqual(by_id[1]["result"]["serverInfo"]["version"], "0.3.0")
        self.assertEqual(by_id[2]["result"], {})

        tool_names = [t["name"] for t in by_id[3]["result"]["tools"]]
        self.assertEqual(
            tool_names,
            [
                "notebook_read",
                "notebook_get_outputs",
                "notebook_edit_cell",
                "notebook_patch_cell",
                "notebook_add_cell",
                "notebook_delete_cell",
                "notebook_run",
                "colab_list_sessions",
            ],
        )

        read_payload = json.loads(by_id[4]["result"]["content"][0]["text"])
        self.assertFalse(by_id[4]["result"]["isError"])
        self.assertEqual(read_payload["cell_count"], 3)

        edit_payload = json.loads(by_id[5]["result"]["content"][0]["text"])
        self.assertFalse(by_id[5]["result"]["isError"])
        self.assertTrue(edit_payload["ok"])

        add_payload = json.loads(by_id[6]["result"]["content"][0]["text"])
        self.assertFalse(by_id[6]["result"]["isError"])
        self.assertEqual(add_payload["cell_count"], 4)

        del_payload = json.loads(by_id[7]["result"]["content"][0]["text"])
        self.assertFalse(by_id[7]["result"]["isError"])
        self.assertEqual(del_payload["cell_count"], 3)

        self.assertTrue(by_id[8]["result"]["isError"])
        unknown_payload = json.loads(by_id[8]["result"]["content"][0]["text"])
        self.assertFalse(unknown_payload["ok"])
        self.assertIn("Unknown tool", unknown_payload["error"])

        self.assertEqual(by_id[9]["error"]["code"], -32601)

    def test_mcp_content_length_framing_with_utf8(self) -> None:
        raw_in = b"".join([
            encode_content_length({"jsonrpc": "2.0", "id": 10, "method": "initialize", "params": {}}),
            encode_content_length({"jsonrpc": "2.0", "method": "notifications/initialized"}),
            encode_content_length({
                "jsonrpc": "2.0",
                "id": 11,
                "method": "tools/call",
                "params": {
                    "name": "notebook_edit_cell",
                    "arguments": {
                        "notebook": str(self.nb_path),
                        "cell": "md-intro",
                        "source": "# 你好世界 🚀",
                    },
                },
            }),
            encode_content_length({
                "jsonrpc": "2.0",
                "id": 12,
                "method": "tools/call",
                "params": {
                    "name": "notebook_read",
                    "arguments": {"notebook": str(self.nb_path), "cell": "md-intro"},
                },
            }),
        ])
        out_buf = io.BytesIO()
        rc = nb_agent.main(["--mcp"], proto_in=io.BytesIO(raw_in), proto_out=out_buf)

        self.assertEqual(rc, 0)
        responses = parse_content_length_stream(out_buf.getvalue())
        self.assertEqual([r["id"] for r in responses], [10, 11, 12])
        self.assertEqual(responses[0]["result"]["protocolVersion"], "2024-11-05")
        read_res = json.loads(responses[2]["result"]["content"][0]["text"])
        self.assertEqual(read_res["cell"]["source"], "# 你好世界 🚀")

    def test_mcp_rejects_non_boolean_flags(self) -> None:
        edit_res = nb_agent._dispatch_mcp_tool(
            "notebook_edit_cell",
            {
                "notebook": str(self.nb_path),
                "cell": "code-1",
                "source": "x = 2",
                "clear_outputs": "false",
            },
        )
        self.assertFalse(edit_res["ok"])
        self.assertIn("boolean", edit_res["error"])
        doc = json.loads(self.nb_path.read_text(encoding="utf-8"))
        self.assertEqual(len(doc["cells"][1]["outputs"]), 2)

        run_res = nb_agent._dispatch_mcp_tool(
            "notebook_run",
            {
                "notebook": str(self.nb_path),
                "session": "demo",
                "cell": "code-1",
                "stop_on_error": "false",
            },
        )
        self.assertFalse(run_res["ok"])
        self.assertIn("boolean", run_res["error"])

        patch_bad_replace = nb_agent._dispatch_mcp_tool(
            "notebook_patch_cell",
            {
                "notebook": str(self.nb_path),
                "cell": "code-1",
                "old_text": "x",
                "new_text": "y",
                "replace_all": "true",
            },
        )
        self.assertFalse(patch_bad_replace["ok"])
        self.assertIn("boolean", patch_bad_replace["error"])

        patch_bad_clear = nb_agent._dispatch_mcp_tool(
            "notebook_patch_cell",
            {
                "notebook": str(self.nb_path),
                "cell": "code-1",
                "old_text": "x = 1",
                "new_text": "x = 2",
                "clear_outputs": "false",
            },
        )
        self.assertFalse(patch_bad_clear["ok"])
        self.assertIn("boolean", patch_bad_clear["error"])

    def test_mcp_patch_cell_success_and_error(self) -> None:
        ok_res = nb_agent._dispatch_mcp_tool(
            "notebook_patch_cell",
            {
                "notebook": str(self.nb_path),
                "cell": "code-1",
                "old_text": "x",
                "new_text": "count",
                "replace_all": True,
                "clear_outputs": True,
            },
        )
        self.assertTrue(ok_res["ok"])
        self.assertEqual(ok_res["replacements"], 2)
        doc = json.loads(self.nb_path.read_text(encoding="utf-8"))
        self.assertEqual(doc["cells"][1]["source"], ["count = 1\n", "print(count)"])
        self.assertEqual(doc["cells"][1]["outputs"], [])
        self.assertIsNone(doc["cells"][1]["execution_count"])

        err_res = nb_agent._dispatch_mcp_tool(
            "notebook_patch_cell",
            {
                "notebook": str(self.nb_path),
                "cell": "code-1",
                "old_text": "absent",
                "new_text": "noop",
            },
        )
        self.assertFalse(err_res["ok"])
        self.assertIn("not found", err_res["error"])

    def test_serve_mcp_exits_cleanly_on_broken_pipe_during_parse_error(self) -> None:
        class BrokenWriteStream:
            def write(self, _data: bytes) -> None:
                raise BrokenPipeError("client closed pipe")

            def flush(self) -> None:
                return None

        rc = nb_agent.serve_mcp(io.BytesIO(b"not valid json\n"), BrokenWriteStream())
        self.assertEqual(rc, 0)


class CliSubprocessTest(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp_dir = Path(self._tmp.name)
        self.nb_path = write_nb(self.tmp_dir / "cli.ipynb", make_sample_notebook())

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _run_cli(self, *args: str) -> tuple[int, dict]:
        proc = subprocess.run(
            [sys.executable, "-B", str(NB_AGENT_PATH), *args],
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=False,
        )
        return proc.returncode, json.loads(proc.stdout)

    def test_cli_read_edit_add_delete_and_error_exit_code(self) -> None:
        rc, data = self._run_cli("read", "--notebook", str(self.nb_path))
        self.assertEqual(rc, 0)
        self.assertTrue(data["ok"])
        self.assertEqual(data["cell_count"], 3)

        src_file = self.tmp_dir / "snippet.py"
        src_file.write_text("value = 42\nprint(value)", encoding="utf-8")
        rc, edited = self._run_cli(
            "edit",
            "--notebook",
            str(self.nb_path),
            "--cell",
            "code-1",
            "--source-file",
            str(src_file),
            "--clear-outputs",
        )
        self.assertEqual(rc, 0)
        self.assertTrue(edited["ok"])

        rc, added = self._run_cli(
            "add-cell",
            "--notebook",
            str(self.nb_path),
            "--append",
            "--type",
            "code",
            "--source",
            "print('end')",
        )
        self.assertEqual(rc, 0)
        self.assertEqual(added["cell_count"], 4)

        rc, deleted = self._run_cli(
            "delete-cell",
            "--notebook",
            str(self.nb_path),
            "--cell",
            added["id"],
        )
        self.assertEqual(rc, 0)
        self.assertEqual(deleted["cell_count"], 3)

        rc, err = self._run_cli(
            "read",
            "--notebook",
            str(self.nb_path),
            "--cell",
            "missing-id",
        )
        self.assertEqual(rc, 1)
        self.assertFalse(err["ok"])
        self.assertIn("missing-id", err["error"])

        img_dir = self.tmp_dir / "cli_plots"
        rc, outs = self._run_cli(
            "outputs",
            "--notebook",
            str(self.nb_path),
            "--cell",
            "code-1",
            "--export-images",
            str(img_dir),
        )
        self.assertEqual(rc, 0)
        self.assertTrue(outs["ok"])
        self.assertEqual(outs["outputs"], [])

    def test_cli_patch_inline_files_replace_all_and_errors(self) -> None:
        rc, patched = self._run_cli(
            "patch",
            "--notebook",
            str(self.nb_path),
            "--cell",
            "code-1",
            "--old",
            "x",
            "--new",
            "total",
            "--replace-all",
            "--clear-outputs",
        )
        self.assertEqual(rc, 0)
        self.assertTrue(patched["ok"])
        self.assertEqual(patched["replacements"], 2)

        old_f = self.tmp_dir / "old.txt"
        new_f = self.tmp_dir / "new.txt"
        old_f.write_text("total = 1", encoding="utf-8")
        new_f.write_text("total = 99", encoding="utf-8")
        rc, patched_file = self._run_cli(
            "patch",
            "--notebook",
            str(self.nb_path),
            "--cell",
            "code-1",
            "--old-file",
            str(old_f),
            "--new-file",
            str(new_f),
        )
        self.assertEqual(rc, 0)
        self.assertTrue(patched_file["ok"])
        self.assertEqual(patched_file["replacements"], 1)

        doc = json.loads(self.nb_path.read_text(encoding="utf-8"))
        self.assertEqual(doc["cells"][1]["source"], ["total = 99\n", "print(total)"])
        self.assertEqual(doc["cells"][1]["outputs"], [])

        rc, miss = self._run_cli(
            "patch",
            "--notebook",
            str(self.nb_path),
            "--cell",
            "code-1",
            "--old",
            "not-there",
            "--new",
            "nope",
        )
        self.assertEqual(rc, 1)
        self.assertFalse(miss["ok"])
        self.assertIn("not found", miss["error"])

        rc, dual_stdin = self._run_cli(
            "patch",
            "--notebook",
            str(self.nb_path),
            "--cell",
            "code-1",
            "--old-file",
            "-",
            "--new-file",
            "-",
        )
        self.assertEqual(rc, 1)
        self.assertFalse(dual_stdin["ok"])
        self.assertIn("stdin", dual_stdin["error"])

    def test_mcp_real_subprocess_pipes_ndjson_and_content_length(self) -> None:
        ndjson_in = b"".join([
            (json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}}) + "\n").encode("utf-8"),
            (json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/list"}) + "\n").encode("utf-8"),
        ])
        proc_nd = subprocess.run(
            [sys.executable, "-B", str(NB_AGENT_PATH), "--mcp"],
            input=ndjson_in,
            capture_output=True,
            check=False,
        )
        self.assertEqual(proc_nd.returncode, 0)
        nd_lines = [json.loads(line) for line in proc_nd.stdout.decode("utf-8").splitlines() if line.strip()]
        self.assertEqual([r["id"] for r in nd_lines], [1, 2])
        self.assertEqual(len(nd_lines[1]["result"]["tools"]), 8)

        cl_in = b"".join([
            encode_content_length({"jsonrpc": "2.0", "id": 3, "method": "ping"}),
            encode_content_length({
                "jsonrpc": "2.0",
                "id": 4,
                "method": "tools/call",
                "params": {"name": "notebook_read", "arguments": {"notebook": str(self.nb_path)}},
            }),
        ])
        proc_cl = subprocess.run(
            [sys.executable, "-B", str(NB_AGENT_PATH), "--mcp"],
            input=cl_in,
            capture_output=True,
            check=False,
        )
        self.assertEqual(proc_cl.returncode, 0)
        cl_resps = parse_content_length_stream(proc_cl.stdout)
        self.assertEqual([r["id"] for r in cl_resps], [3, 4])
        self.assertEqual(cl_resps[0]["result"], {})
        self.assertFalse(cl_resps[1]["result"]["isError"])


if __name__ == "__main__":
    unittest.main()
