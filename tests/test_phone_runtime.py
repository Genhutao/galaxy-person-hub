"""Self-contained tests for galaxy_plugin.phone_runtime.

Only uses temporary directories and its own mock HTTP servers; never touches the
user's real Hub, QQ, git state, or galaxy_test_servers.py.
"""
from __future__ import annotations

import base64
import contextlib
import http.server
import io
import json
import os
import re
import shutil
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile
from pathlib import Path
from types import SimpleNamespace
from typing import Any, Dict, List, Optional

import pytest
from PIL import Image

REPO_ROOT = Path(__file__).resolve().parents[1]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

import qrcode  # noqa: E402

from galaxy_plugin.phone_runtime import win_qr  # noqa: E402
from galaxy_plugin.phone_runtime.bilibili_app import BUCKET_CAP, BilibiliApp  # noqa: E402
from galaxy_plugin.phone_runtime.browser_app import BrowserApp, check_url_allowed  # noqa: E402
from galaxy_plugin.phone_runtime.compat import MAX_LINE_CHARS, MAX_SCREEN_LINES, redact_text  # noqa: E402
from galaxy_plugin.phone_runtime.neronet import NeroNetManager, verify_sha256  # noqa: E402
from galaxy_plugin.phone_runtime.server import PhoneRuntime, create_server  # noqa: E402


# --------------------------------------------------------------------- helpers


def http_request(base: str, method: str, path: str, body: Optional[Dict[str, Any]] = None, timeout: float = 30.0):
    data = json.dumps(body, ensure_ascii=False).encode("utf-8") if body is not None else None
    req = urllib.request.Request(base + path, data=data, method=method, headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        raw = resp.read()
        ctype = resp.headers.get("Content-Type", "")
        if "application/json" in ctype:
            return resp.status, json.loads(raw.decode("utf-8")), raw.decode("utf-8")
        return resp.status, raw, ""


class MockHubState:
    def __init__(self) -> None:
        self.held = False
        self.outbox: List[Dict[str, Any]] = []
        self.ingress: List[Dict[str, Any]] = []
        self.phone_states: List[Dict[str, Any]] = []
        self.lock = threading.RLock()
        self._seq = 0


class MockHubHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args: Any) -> None:
        pass

    @property
    def st(self) -> MockHubState:
        return self.server.state  # type: ignore[attr-defined]

    def _json(self, obj: Dict[str, Any], code: int = 200) -> None:
        raw = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self) -> None:  # noqa: N802
        path = urllib.parse.urlsplit(self.path).path
        with self.st.lock:
            if path == "/api/phone":
                loc = "held" if self.st.held else "desk"
                self._json({"held": self.st.held, "location": loc, "state": {}})
            elif path == "/api/world":
                loc = "held" if self.st.held else "desk"
                self._json({"objects": [{"id": "phone", "location": loc}], "phone": {"held": self.st.held, "location": loc}})
            elif path == "/api/outbox":
                qs = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query)
                status = (qs.get("status") or ["pending"])[0]
                items = [i for i in self.st.outbox if i["status"] == status]
                self._json({"items": items[:30]})
            else:
                self._json({"ok": True})

    def do_POST(self) -> None:  # noqa: N802
        n = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(n).decode("utf-8") or "{}")
        path = urllib.parse.urlsplit(self.path).path
        with self.st.lock:
            if path == "/api/outbox":
                self.st._seq += 1
                item = {"id": f"ob_{self.st._seq}", "target": body.get("target", {}), "content": body.get("content", ""), "kind": body.get("kind", "reply"), "status": "pending"}
                self.st.outbox.append(item)
                self._json({"ok": True, "item": item})
            elif path.startswith("/api/outbox/") and path.endswith("/deliver"):
                oid = path[len("/api/outbox/"):-len("/deliver")]
                for it in self.st.outbox:
                    if it["id"] == oid:
                        it["status"] = "delivered" if body.get("success") else "failed"
                        it["receipt"] = body.get("receipt")
                        it["error"] = body.get("error")
                self._json({"ok": True})
            elif path == "/api/ingress/qq":
                self.st.ingress.append(body)
                self._json({"ok": True, "queued": not self.st.held, "triggered": self.st.held})
            elif path == "/api/phone/state":
                self.st.phone_states.append(body)
                self._json({"ok": True})
            else:
                self._json({"ok": True})


@contextlib.contextmanager
def run_mock_hub(held: bool = False):
    state = MockHubState()
    state.held = held
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), MockHubHandler)
    srv.daemon_threads = True
    srv.state = state  # type: ignore[attr-defined]
    th = threading.Thread(target=srv.serve_forever, daemon=True)
    th.start()
    try:
        yield f"http://127.0.0.1:{srv.server_address[1]}", state
    finally:
        srv.shutdown()
        srv.server_close()


@contextlib.contextmanager
def run_runtime(hub_url: str, tmp_path: Path, start_workers: bool = False, neronet_dir=None, **kw):
    rt = PhoneRuntime(
        hub_url=hub_url,
        data_dir=tmp_path / "rt_data",
        neronet_dir=neronet_dir or (tmp_path / "neronet_install"),
        port=18094,
        start_workers=start_workers,
        **kw,
    )
    httpd = create_server(port=0, runtime=rt)
    port = httpd.server_address[1]
    rt.port = port
    th = threading.Thread(target=httpd.serve_forever, daemon=True)
    th.start()
    try:
        yield f"http://127.0.0.1:{port}", rt
    finally:
        httpd.shutdown()
        httpd.server_close()
        rt.close()
        rt.browser.close_browser()
        rt.bilibili._pw_executor.shutdown(wait=False)


def decode_png_data_url(data_url: str) -> Image.Image:
    assert data_url.startswith("data:image/png;base64,")
    raw = base64.b64decode(data_url.split(",", 1)[1])
    img = Image.open(io.BytesIO(raw))
    img.verify()
    img = Image.open(io.BytesIO(raw))
    return img


# ----------------------------------------------------------- 1. phone gating


def test_phone_gate_blocks_ai_and_protects_data(tmp_path: Path, monkeypatch) -> None:
    with run_mock_hub(held=False) as (hub_url, hub_st), run_runtime(hub_url, tmp_path, start_workers=False) as (base, rt):
        def forbidden(*a, **k):
            raise AssertionError("gated action must never reach app side effects")

        monkeypatch.setattr(rt.browser, "search", forbidden)
        monkeypatch.setattr(rt.bilibili, "open_video", forbidden)
        monkeypatch.setattr(rt.qq, "open_chat", forbidden)

        for action, params in [
            ("browser.search", {"query": "secret topic"}),
            ("bili.open_video", {"bvid": "BV1xx411c7mD"}),
            ("qq.open_chat", {"chat_key": "group:999"}),
        ]:
            code, d, _ = http_request(base, "POST", "/act", {"action": action, "params": params, "actor": "ai"})
            assert code == 200
            assert d["ok"] is False and d["code"] == "phone_not_held"
            assert d["executed_by"] == "maintenance.phone_runtime"
            assert "results" not in d and "subtitles" not in d and "messages" not in d
        # default actor is 'ai', maintenance also gated
        code, d, _ = http_request(base, "POST", "/act", {"action": "browser.search", "params": {"query": "x"}})
        assert d["code"] == "phone_not_held"
        code, d, _ = http_request(base, "POST", "/act", {"action": "browser.search", "params": {"query": "x"}, "actor": "maintenance"})
        assert d["code"] == "phone_not_held"

        # AI screen masked while phone not held
        _, scr, _ = http_request(base, "GET", "/ai/screen")
        assert scr["held"] is False and scr["masked"] is True
        assert scr.get("screen_lines") == [] and "badges" not in scr and "app_badges" not in scr

        # human observer bypasses gate on non-network state action
        code, hd, _ = http_request(base, "POST", "/act", {"action": "open_app", "params": {"app": "browser"}, "actor": "human"})
        assert hd["ok"] is True and hd["human_observer"] is True

        # Flip Hub held=True: AI can now execute (monkeypatch restored by setattr back)
        monkeypatch.setattr(rt.qq, "open_chat", lambda chat_key="": {"ok": True, "view": "chat", "name": "测试群", "lines": ["测试群", "消息1"]})
        hub_st.held = True
        _, ad, _ = http_request(base, "POST", "/act", {"action": "qq.open_chat", "params": {"chat_key": "group:999", "token": "supersecrettoken123456"}, "actor": "ai"})
        assert ad["ok"] is True and ad.get("code") != "phone_not_held"
        assert ad["limits"]["max_screen_lines"] == 12 and ad["limits"]["results_per_push"] == 10

        _, tr, _ = http_request(base, "GET", "/trace")
        assert tr["count"] >= 5
        assert "supersecrettoken123456" not in json.dumps(tr)
        jsonl = (rt.data_dir / "tool_runs.jsonl").read_text(encoding="utf-8")
        assert "supersecrettoken123456" not in jsonl and "phone_not_held" in jsonl

        # AI screen after held shows lines with strict line/char caps
        _, scr2, _ = http_request(base, "GET", "/ai/screen")
        assert scr2["held"] is True and len(scr2["screen_lines"]) <= MAX_SCREEN_LINES
        assert all(len(x) <= MAX_LINE_CHARS for x in scr2["screen_lines"])

    assert redact_text("SESSDATA=abcdef123456; token=zzz") .find("abcdef123456") == -1


# ------------------------------------------------------- 2. browser paging flow


class _ArticleHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args: Any) -> None:
        pass

    def do_GET(self) -> None:  # noqa: N802
        path = self.path.split("?")[0]
        idx = int(path.rstrip("/").split("/")[-1] or 0)
        paras = []
        for p in range(28):
            marker = f"段落标记P{p:02d}文章{idx}号"
            paras.append(f"<p>{marker}：" + ("这是用于验证分页阅读的填充句子，每句只应出现在对应屏幕中，不能一次吐出全文。" * 2) + "</p>")
        html = f"<!doctype html><html><head><meta charset='utf-8'><title>测试长文标题{idx}</title></head><body><article>{''.join(paras)}</article></body></html>"
        raw = html.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)


@contextlib.contextmanager
def run_article_server():
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), _ArticleHandler)
    srv.daemon_threads = True
    th = threading.Thread(target=srv.serve_forever, daemon=True)
    th.start()
    try:
        yield f"http://127.0.0.1:{srv.server_address[1]}"
    finally:
        srv.shutdown()
        srv.server_close()


def test_browser_exact_flow_and_per_screen_budget(tmp_path: Path, monkeypatch) -> None:
    with run_mock_hub(held=True) as (hub_url, _), run_article_server() as article_base, run_runtime(hub_url, tmp_path) as (base, rt):
        fake_results = [
            {"title": f"搜索结果第{i + 1}条标题：Python 测试与分页验证", "url": f"{article_base}/article/{i}", "snippet": f"摘要{i + 1}"}
            for i in range(25)
        ]
        monkeypatch.setattr(rt.browser, "_fetch_search_engine", lambda q, page=1: fake_results)

        # human actor with explicit allow_local=True for local test server
        def act(action: str, params: Optional[Dict[str, Any]] = None, actor: str = "human") -> tuple[Dict[str, Any], str]:
            _, d, raw_text = http_request(base, "POST", "/act", {"action": action, "params": params or {}, "actor": actor})
            return d, raw_text

        s1, _ = act("browser.search", {"query": "分页 测试"})
        assert s1["ok"] and len(s1["results"]) == 10 and len(s1["lines"]) == 10
        assert [r["rank"] for r in s1["results"]] == list(range(1, 11))
        assert all(len(r["title"]) <= 60 for r in s1["results"])
        assert s1["has_more_results"] is True

        s2, _ = act("browser.scroll_results")
        assert [r["rank"] for r in s2["results"]] == list(range(11, 21))
        s3, _ = act("browser.scroll_results")
        assert [r["rank"] for r in s3["results"]] == list(range(21, 26))
        assert s3["has_more_results"] is False
        up, _ = act("browser.scroll_up_results")
        assert up["cursor_offset"] == 10

        # back to first batch, open result #1
        act("browser.scroll_up_results")
        first, raw = act("browser.open_result", {"index": 1, "allow_local": True}, actor="human")
        assert first["ok"] is True and first["screen_index"] == 0
        assert first["screen_count"] >= 5
        assert len(first["lines"]) <= 10 and sum(len(x) for x in first["lines"]) <= 1200
        assert len(raw) <= 1300, f"first page response too large: {len(raw)}"
        assert "段落标记P27" not in json.dumps(first["lines"], ensure_ascii=False), "last paragraph must not appear on screen 1"

        seen = [first["screen_index"]]
        cur = first
        steps = 0
        while cur["has_more"]:
            cur, raw = act("browser.scroll_page")
            assert cur["ok"] is True
            assert len(cur["lines"]) <= 10 and sum(len(x) for x in cur["lines"]) <= 1200
            assert len(raw) <= 1300, f"scroll_page response too large: {len(raw)}"
            seen.append(cur["screen_index"])
            steps += 1
            assert steps < 100
        assert seen == list(range(first["screen_count"]))
        assert "段落标记P27" in json.dumps(cur["lines"], ensure_ascii=False)

        back, _ = act("browser.back_to_results")
        assert len(back["results"]) == 10 and back["cursor_offset"] == 0

        # SSRF: AI cannot pass allow_local=True to open loopback URL
        ssrf, _ = act("browser.open_result", {"index": 1, "allow_local": True}, actor="ai")
        assert ssrf["ok"] is False and ssrf["code"] == "ssrf_blocked"
        ok_private, _ = check_url_allowed(article_base, allow_local=False)
        assert ok_private is False


def test_browser_real_bing_smoke(monkeypatch) -> None:
    app = BrowserApp()
    try:
        res = app.search("Python 编程语言 官方", page=1)
    except Exception as e:
        pytest.xfail(f"外网搜索异常（网络环境原因）: {type(e).__name__}: {e}")
    finally:
        app.close_browser()
    if not res.get("ok") or not res.get("results"):
        pytest.xfail("Bing/DDG 返回空结果或触发反爬（外网环境原因）")
    assert 1 <= len(res["results"]) <= 10
    assert len(res["lines"]) <= 10


# ----------------------------------------------------- 3. Bilibili pacing/frames


@pytest.fixture(scope="module")
def local_test_video(tmp_path_factory) -> Path:
    out_dir = tmp_path_factory.mktemp("video_fixture")
    out = out_dir / "sample_180s.mp4"
    cmd = [
        "ffmpeg", "-hide_banner", "-loglevel", "error", "-y",
        "-f", "lavfi", "-i", "testsrc=size=320x240:rate=10",
        "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=16000",
        "-t", "180", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p",
        "-c:a", "aac", str(out),
    ]
    r = subprocess.run(cmd, capture_output=True, timeout=60)
    if r.returncode != 0 or not out.exists():
        pytest.skip(f"本地 ffmpeg 无法生成测试视频: {r.stderr.decode('utf-8', errors='ignore')[-200:]}")
    return out


def _make_manual_player(app: BilibiliApp, video_path: Path, clock_box: list[float]) -> None:
    now = clock_box[0]
    app._durl_url = str(video_path)
    app._durl_fetched_at = time.time()
    app.player = {
        "bvid": "BV_LOCAL_TEST",
        "cid": 123,
        "title": "本地时长预算测试视频",
        "duration_sec": 180.0,
        "position_sec": 0.0,
        "speed": 1.0,
        "paused": False,
        "finished": False,
        "durl_url": str(video_path),
        "budget_sec": 20.0,
        "last_budget_ts": now,
        "session_opened_wall_ts": now,
        "segments_done": [],
        "frame_count": 0,
    }


def test_bilibili_budget_pacing_clamp_and_future_subtitles(tmp_path: Path, local_test_video: Path) -> None:
    clock_box = [1_000_000.0]
    app = BilibiliApp(tmp_path / "bili_unit", clock=lambda: clock_box[0], whisper_model="tiny")
    # Subtitles span 0..180s; sentence i starts at 2*i seconds.
    subs = [{"from": float(i), "to": float(i + 2), "text": f"第{i:03d}秒专属字幕句子"} for i in range(0, 180, 2)]
    app.set_subtitles(subs)
    _make_manual_player(app, local_test_video, clock_box)

    # 1) Single-step hard clamp: 99999s cannot exceed 20s
    r = app.watch_step(seconds=99999)
    assert r["ok"] is True and r["advanced_sec"] <= 20.0 and r["position_sec"] == pytest.approx(20.0)
    assert r["frame_count"] >= 1 and len(r["frame_paths"]) <= 3
    for fp in r["frame_paths"]:
        assert Path(fp).is_file() and Path(fp).stat().st_size > 0
    for f in r["frames"]:
        assert f["t"] <= 20.01 and Path(f["path"]).is_file()
    assert r["sheet_path"] and Path(r["sheet_path"]).is_file() and Path(r["sheet_path"]).stat().st_size > 0

    # Future subtitle block: nothing starting after 20 + 0.5s window is returned
    assert all(s["from"] <= 20.5 for s in r["subtitles"])
    full_resp = json.dumps(r, ensure_ascii=False)
    assert "第050秒专属字幕句子" not in full_resp and "第180秒" not in full_resp and "第022秒" not in full_resp
    assert "第020秒" in r["current_subtitle"] or "第018秒" in r["current_subtitle"]

    # 2) Hammer 20 immediate calls with frozen clock: cumulative advance <= initial 20s buffer
    clock_box[0] = 2_000_000.0
    app2 = BilibiliApp(tmp_path / "bili_unit2", clock=lambda: clock_box[0], whisper_model="tiny")
    app2.set_subtitles(subs)
    _make_manual_player(app2, local_test_video, clock_box)
    advanced_total = 0.0
    codes = []
    for _ in range(20):
        rr = app2.watch_step(seconds=10)
        codes.append(rr.get("code"))
        if rr.get("ok") and rr.get("advanced_sec"):
            advanced_total += float(rr["advanced_sec"])
    assert advanced_total <= 20.0 + 1e-6 and advanced_total == pytest.approx(20.0)
    assert codes.count("pacing_budget") >= 17
    assert app2.player["position_sec"] <= 20.0

    # 3) Real-clock refill after fake 60s advance is capped by BUCKET_CAP and still clamped per step
    clock_box[0] += 60.0
    rr = app2.watch_step(seconds=99999)
    assert rr["ok"] is True and rr["advanced_sec"] <= 20.0
    # After step, remaining budget = min(30, 0+60*1) - 20 = 10
    assert rr["budget_sec"] <= BUCKET_CAP
    assert rr["budget_sec"] == pytest.approx(10.0)

    # SSRF helper sanity
    ok_loop, _ = check_url_allowed("http://127.0.0.1:9/x", allow_local=False)
    assert ok_loop is False


def test_bilibili_real_popular_open_extract_and_media_download(tmp_path: Path, monkeypatch) -> None:
    with run_mock_hub(held=True) as (hub_url, _), run_runtime(hub_url, tmp_path, start_workers=False) as (base, rt):
        hub_url_state = None
        # Hold phone via mock state: find MockHubState through closure isn't exposed, use human actor or set held via /api? Use human for setup and AI gate separately.
        try:
            d = rt.bilibili._api_open("https://api.bilibili.com/x/web-interface/popular?ps=20&pn=1", timeout=10)
        except Exception as e:
            pytest.xfail(f"真实 B站 popular 网络不可达: {type(e).__name__}: {e}")
        cards = [v for v in (d.get("data") or {}).get("list", []) if v.get("code", 0) in (None, 0) and 30 <= int(v.get("duration") or 0) < 600]
        if not cards:
            pytest.xfail("B站 popular 当前没有 30s..600s 的视频卡片")

        opened = None
        for v in cards[:4]:
            res = rt.bilibili.open_video(str(v["bvid"]))
            if res.get("ok"):
                opened = (v, res)
                break
        if not opened:
            pytest.xfail("前 4 个热门视频 playurl 解析均失败（可能网络/风控限制）")
        card, open_res = opened

        # Step in 1.5s slices so pos reaches >=12s without triggering slow Whisper fallback
        # (spec triggers Whisper only when window delta >= 2s and CC is absent).
        last_step = None
        collected_paths: List[str] = []
        for _ in range(9):
            last_step = rt.bilibili.watch_step(seconds=1.5)
            assert last_step["ok"] is True, last_step
            collected_paths.extend(last_step.get("frame_paths") or [])
            if last_step["position_sec"] >= 12.0:
                break
        assert last_step is not None and last_step["position_sec"] >= 10.0
        assert collected_paths, "expected at least one extracted frame from real B站 stream"
        existing = [Path(p) for p in collected_paths if Path(p).is_file() and Path(p).stat().st_size > 0]
        assert existing, "extracted frame files missing or empty"
        rel_url = "/media/" + existing[0].name
        code, raw, _ = http_request(base, "GET", rel_url)
        assert code == 200 and isinstance(raw, bytes) and len(raw) > 100 and raw[:2] == b"\xff\xd8"
        # media traversal rejected
        with pytest.raises(urllib.error.HTTPError):
            http_request(base, "GET", "/media/..%2f..%2fbili_cookies.json")
        print(f"\n[real-bili-smoke] bvid={card['bvid']} pos={last_step['position_sec']} frames={len(existing)} subtitle_mode={last_step['subtitle_mode']}")


def test_hub_phone_state_sync_and_external_app_registration(tmp_path: Path) -> None:
    with run_mock_hub(held=True) as (hub_url, hub_st), run_runtime(hub_url, tmp_path, start_workers=True) as (base, rt):
        code, reg, _ = http_request(base, "POST", "/apps/register", {
            "id": "notes_ext", "name": "便签扩展", "version": "0.2.0", "updatable": True,
            "update_kind": "external_pkg", "capabilities": ["note_list", "note_add"], "description": "演示通用 manifest 扩展",
        })
        assert code == 200 and reg["ok"] is True
        _, snap, _ = http_request(base, "GET", "/apps")
        assert any(m["id"] == "notes_ext" and m["updatable"] for m in snap["apps"])
        assert snap["limits"]["max_page_text_chars"] == 1100

        _, oa, _ = http_request(base, "POST", "/act", {"action": "open_app", "params": {"app": "notes_ext"}, "actor": "human"})
        assert oa["ok"] and "便签扩展" in oa["lines"][0]
        _, unk, _ = http_request(base, "POST", "/act", {"action": "open_app", "params": {"app": "does_not_exist"}, "actor": "human"})
        assert unk["ok"] is False and unk["code"] == "unknown_app"

        deadline = time.time() + 5.0
        while time.time() < deadline and not any(s.get("app") == "notes_ext" for s in hub_st.phone_states):
            time.sleep(0.1)
        synced = [s for s in hub_st.phone_states if s.get("app") == "notes_ext"]
        assert synced, "Hub /api/phone/state did not receive throttled phone screen sync"
        last = synced[-1]
        assert set(["screen", "app", "screen_title", "screen_lines", "app_badges", "popups"]).issubset(last.keys())
        assert len(last["screen_lines"]) <= 12 and all(len(x) <= 80 for x in last["screen_lines"])
        assert isinstance(last["app_badges"].get("qq"), int)


# ------------------------------------------------------------- 4. QQ OneBot flow


def test_qq_onebot_badges_popups_announcements_and_outbox(tmp_path: Path, monkeypatch) -> None:
    with run_mock_hub(held=True) as (hub_url, hub_st), run_runtime(hub_url, tmp_path, start_workers=False) as (base, rt):
        gid = 987654321

        def onebot(ev: Dict[str, Any]) -> Dict[str, Any]:
            code, d, _ = http_request(base, "POST", "/qq/onebot", ev)
            assert code == 200 and d.get("status") == "ok" and d.get("retcode") == 0
            return d

        # @me group message (self_id 10001)
        onebot({
            "post_type": "message", "message_type": "group", "self_id": "10001", "message_id": 1001,
            "group_id": gid, "group_name": "Galaxy 测试群", "user_id": 555001, "time": int(time.time()),
            "sender": {"user_id": 555001, "nickname": "小明", "card": "群友小明"},
            "message": [{"type": "at", "data": {"qq": "10001"}}, {"type": "text", "data": {"text": "快看群公告和链接"}}],
            "raw_message": "[CQ:at,qq=10001]快看群公告和链接",
        })
        _, snap, _ = http_request(base, "GET", "/apps")
        assert snap["badges"]["qq"]["unread"] >= 1 and snap["badges"]["qq"]["at_me"] >= 1
        pop_types = {p["type"] for p in snap["popups"]}
        assert "at_me" in pop_types
        assert snap["view_model"]["view"] == "chat_list"
        chat_row = next(c for c in snap["view_model"]["chats"] if c["chat_key"] == f"group:{gid}")
        assert chat_row["at_me"] is True and chat_row["unread"] >= 1

        # Group announcement notice -> announcement popup
        onebot({
            "post_type": "notice", "notice_type": "group_notice", "self_id": "10001",
            "group_id": gid, "group_name": "Galaxy 测试群", "user_id": 42,
            "title": "群公告", "content": "本周五晚八点进行系统维护，请大家提前保存工作。",
        })
        _, snap2, _ = http_request(base, "GET", "/apps")
        assert "announcement" in {p["type"] for p in snap2["popups"]}
        assert chat_row["chat_key"] in {c["chat_key"] for c in snap2["view_model"]["chats"]}
        row_after_ann = next(c for c in snap2["view_model"]["chats"] if c["chat_key"] == f"group:{gid}")
        assert row_after_ann["has_announcement"] is True

        # Non-announcement notice does not add announcement popup
        ann_count_before = len([p for p in snap2["popups"] if p["type"] == "announcement"])
        onebot({"post_type": "notice", "notice_type": "group_recall", "self_id": "10001", "group_id": gid, "user_id": 555001, "operator_id": 1, "message_id": 1})
        _, snap3, _ = http_request(base, "GET", "/apps")
        assert len([p for p in snap3["popups"] if p["type"] == "announcement"]) == ann_count_before

        # Fill >10 messages then open_chat -> unread cleared and only last 8 bubbles returned
        for i in range(12):
            onebot({
                "post_type": "message", "message_type": "group", "self_id": "10001", "message_id": 2000 + i,
                "group_id": gid, "group_name": "Galaxy 测试群", "user_id": 55500 + (i % 3), "time": int(time.time()) + i,
                "sender": {"nickname": f"成员{i % 3}"}, "message": f"普通群消息第{i}条" + ("[CQ:at,qq=10001]" if i == 11 else ""),
            })
        _, opened, _ = http_request(base, "POST", "/act", {"action": "qq.open_chat", "params": {"chat_key": f"group:{gid}"}, "actor": "human"})
        assert opened["ok"] is True and opened["unread"] == 0 and len(opened["messages"]) <= 8
        assert all(len(m["text"]) <= 80 for m in opened["messages"])
        _, snap4, _ = http_request(base, "GET", "/apps")
        assert snap4["badges"]["qq"]["unread"] == 0
        assert snap4["view_model"]["view"] == "chat"

        # popup dismiss works
        pop_id = rt.popups.list(10)[0]["id"]
        _, dis, _ = http_request(base, "POST", "/act", {"action": "popup_dismiss", "params": {"id": pop_id}, "actor": "human"})
        assert dis["removed"] is True

        # send_message goes through Hub Outbox, NOT direct OneBot send
        send_calls = []
        orig_call = rt.neronet.onebot_call

        def tracking_call(action, params=None, timeout=5.0):
            send_calls.append(action)
            return {"status": "failed", "retcode": -1}

        monkeypatch.setattr(rt.neronet, "onebot_call", tracking_call)
        _, sent, _ = http_request(base, "POST", "/act", {"action": "qq.send_message", "params": {"chat_key": f"group:{gid}", "content": "统一走 Outbox 的测试消息"}, "actor": "human"})
        assert sent["ok"] is True and sent["status"] == "pending" and sent["outbox_id"]
        assert all(not a.startswith("send_") for a in send_calls)
        ob_items = [i for i in hub_st.outbox if i["target"].get("channel") == "qq"]
        assert len(ob_items) == 1 and ob_items[0]["target"].get("group_id") == str(gid) and ob_items[0]["status"] == "pending"

        # OneBot offline keeps Hub Outbox pending untouched
        tick = rt.qq.outbox_tick_once(force=True)
        assert tick["onebot_online"] is False and ob_items[0]["status"] == "pending"

        # When OneBot online, deliverer sends via OneBot and posts deliver receipt to Hub
        def online_call(action, params=None, timeout=5.0):
            send_calls.append(action)
            if action == "get_status":
                return {"status": "ok", "retcode": 0, "data": {"online": True}}
            if action == "get_login_info":
                return {"status": "ok", "retcode": 0, "data": {"user_id": 10001}}
            if action == "send_group_msg":
                assert isinstance(params["message"], list) and params["message"][0]["type"] == "text"
                return {"status": "ok", "retcode": 0, "data": {"message_id": 777001}}
            return {"status": "failed", "retcode": 1}

        monkeypatch.setattr(rt.neronet, "onebot_call", online_call)
        tick2 = rt.qq.outbox_tick_once(force=True)
        assert tick2["sent"] == 1 and "send_group_msg" in send_calls
        assert ob_items[0]["status"] == "delivered" and ob_items[0]["receipt"]["via"] == "neronet-onebot"

        # Incoming non-self message bridged to Hub /api/ingress/qq asynchronously (dedupe by message_id)
        deadline = time.time() + 3.0
        while time.time() < deadline and len(hub_st.ingress) < 1:
            time.sleep(0.05)
        assert any(x.get("channel") == str(gid) for x in hub_st.ingress)
        # self messages are not re-forwarded (loop prevention)
        before = len(hub_st.ingress)
        onebot({
            "post_type": "message", "message_type": "private", "self_id": "10001", "message_id": 999999,
            "user_id": 10001, "sender": {"user_id": 10001, "nickname": "我"}, "message": "自己发的消息",
        })
        time.sleep(0.2)
        assert len(hub_st.ingress) == before


# ------------------------------------------------ 5. QR / NeroNet verified logic


def test_bilibili_qr_data_url_and_cookie_privacy(tmp_path: Path, monkeypatch) -> None:
    # Pure qrcode library output is a valid PNG data URL
    img = qrcode.make("https://passport.bilibili.com/login")
    buf = io.BytesIO()
    img.save(buf, format="PNG")
    pure_url = "data:image/png;base64," + base64.b64encode(buf.getvalue()).decode()
    assert decode_png_data_url(pure_url).format == "PNG"

    app = BilibiliApp(tmp_path / "bili_qr")
    body = json.dumps({"code": 0, "data": {"url": "https://passport.bilibili.com/h5-app/passport/login/scan?navhide=1&qrcode_key=abc123", "qrcode_key": "abc123"}}).encode()

    class FakeResp(io.BytesIO):
        headers: Dict[str, Any] = {}
        status = 200

        def __enter__(self):
            return self

        def __exit__(self, *a):
            return False

    monkeypatch.setattr(app.opener, "open", lambda req, timeout=10: FakeResp(body))
    res = app.generate_qr()
    assert res["ok"] and res["qrcode_key"] == "abc123"
    assert decode_png_data_url(res["qr_image_data_url"]).format == "PNG"

    # Seed SESSDATA cookie and confirm status/auth endpoints never leak it
    import http.cookiejar
    ck = http.cookiejar.Cookie(0, "SESSDATA", "TOPSECRETSESSDATAVALUE123", None, False, ".bilibili.com", True, True, "/", True, False, None, True, None, None, {}, False)
    app.cookiejar.set_cookie(ck)
    app.logged_in = True
    app.user_info = {"mid": "123456789", "uname": "测试账号"}
    safe_dump = json.dumps(app.auth_status(), ensure_ascii=False) + json.dumps(app.status(), ensure_ascii=False)
    assert "TOPSECRETSESSDATAVALUE123" not in safe_dump
    assert "123456789" not in app.auth_status()["mid_masked"]


def _build_fake_release_zip(base_dir: Path, version: str = "9.9.9") -> Dict[str, Path]:
    import hashlib
    dl = base_dir / "fake_release_src"
    dl.mkdir(parents=True, exist_ok=True)
    zip_name = f"NeroNet-{version}-win-x64.zip"
    zip_path = dl / zip_name
    with zipfile.ZipFile(zip_path, "w") as zf:
        zf.writestr(f"NeroNet-{version}/app/index.mjs", f"console.log('NeroNet {version}')\n")
        zf.writestr(f"NeroNet-{version}/native/native-manifest.json", "{}")
    digest = hashlib.sha256(zip_path.read_bytes()).hexdigest()
    sums = dl / "SHA256SUMS.txt"
    sums.write_text(f"{digest}  {zip_name}\n", encoding="utf-8")
    mini = dl / "SHA256SUMS.txt.minisig"
    mini.write_text("untrusted comment: test minisig placeholder\n", encoding="utf-8")
    return {"zip": zip_path, "sums": sums, "mini": mini, "sha": digest, "version": version, "zip_name": zip_name}


def test_neronet_verified_install_upgrade_and_start_safety(tmp_path: Path, monkeypatch) -> None:
    src = _build_fake_release_zip(tmp_path)
    release = {
        "tag_name": f"v{src['version']}",
        "assets": [
            {"name": src["zip_name"], "browser_download_url": "https://example.test/" + src["zip_name"]},
            {"name": "SHA256SUMS.txt", "browser_download_url": "https://example.test/SHA256SUMS.txt"},
            {"name": "SHA256SUMS.txt.minisig", "browser_download_url": "https://example.test/SHA256SUMS.txt.minisig"},
        ],
    }

    def fake_download(url: str, dest: Path, progress_cb=None, timeout: int = 60) -> Path:
        p = Path(dest)
        p.parent.mkdir(parents=True, exist_ok=True)
        if url.endswith(".zip"):
            shutil.copyfile(src["zip"], p)
        elif url.endswith("SHA256SUMS.txt"):
            shutil.copyfile(src["sums"], p)
        elif url.endswith(".minisig"):
            shutil.copyfile(src["mini"], p)
        else:
            raise AssertionError(f"unexpected URL {url}")
        if progress_cb:
            progress_cb(p.stat().st_size, p.stat().st_size)
        return p

    import galaxy_plugin.phone_runtime.neronet as nmod
    monkeypatch.setattr(nmod, "download_asset", fake_download)

    install_dir = tmp_path / "install"
    (install_dir / "data").mkdir(parents=True)
    (install_dir / "data" / "keep_user_file.txt").write_text("preserve me", encoding="utf-8")
    mgr = NeroNetManager(install_dir=install_dir, node_path="C:/fake/node24.exe", self_port=18094)
    monkeypatch.setattr(mgr, "_github_release", lambda: release)
    monkeypatch.setattr("galaxy_plugin.phone_runtime.win_qr.qq_pids", lambda: [111, 222])

    r1 = mgr.install_or_update(background=False)
    assert r1["ok"] is True and mgr.index_mjs.exists()
    assert (install_dir / "data" / "keep_user_file.txt").read_text() == "preserve me"

    # SHA256 mismatch raises and deletes corrupt zip
    bad_zip = tmp_path / "corrupt.zip"
    bad_zip.write_bytes(b"corrupted bytes")
    with pytest.raises(ValueError):
        verify_sha256(bad_zip, f"{'0' * 64}  corrupt.zip\n")
    assert not bad_zip.exists()

    # Non-first update invokes official `node app/index.mjs upgrade <zip>` (mocked subprocess.run)
    run_calls = []

    class Completed:
        returncode = 0
        stdout = "upgrade ok"
        stderr = ""

    def fake_run(args, **kwargs):
        run_calls.append((args, kwargs))
        return Completed()

    monkeypatch.setattr(nmod.subprocess, "run", fake_run)
    r2 = mgr.install_or_update(background=False)
    assert r2["ok"] is True
    assert any("upgrade" in a for a, _ in run_calls)
    upgrade_call = next((a, kw) for a, kw in run_calls if "upgrade" in a)
    assert upgrade_call[0][0] == "C:/fake/node24.exe" and upgrade_call[0][1] == "app/index.mjs"
    assert upgrade_call[1]["env"]["NERONET_NODE"] == "C:/fake/node24.exe"

    # Start bridge safety: bot_pid without confirm_inject=True never spawns and never uses -BotPid
    spawn_calls = []

    def fake_spawn(args, env):
        spawn_calls.append((args, env))
        return SimpleNamespace(pid=4242)

    monkeypatch.setattr(mgr, "_spawn", fake_spawn)
    denied = mgr.start_bridge(bot_pid=111, confirm_inject=False)
    assert denied["ok"] is False and denied["code"] == "inject_confirm_required"
    assert spawn_calls == []

    standby = mgr.start_bridge()
    assert standby["ok"] is True and standby["mode"] == "standby_admin_excluded"
    assert "-BotPid" not in standby["args"]
    assert "-AdminPid" in standby["args"] and "222" in standby["args"]
    assert spawn_calls[-1][1]["NERONET_ONEBOT_HTTP_PORT"] == "13010"

    ok_bot = mgr.start_bridge(bot_pid=333, confirm_inject=True)
    assert ok_bot["ok"] is True and "-BotPid" in ok_bot["args"] and "333" in ok_bot["args"]

    # configure_onebot returns account_not_bound until binding exists, then writes config without leaking tokens
    no_bind = mgr.configure_onebot(restart=False)
    assert no_bind["ok"] is False and no_bind["code"] == "account_not_bound"
    (install_dir / "data" / "account-binding.json").write_text(json.dumps({"uin": "12345678"}), encoding="utf-8")
    ok_cfg = mgr.configure_onebot(restart=False)
    assert ok_cfg["ok"] is True and ok_cfg["onebot_configured"] is True
    dumped_cfg_res = json.dumps(ok_cfg)
    local_tok = (install_dir / "data" / "config" / "local-token").read_text().strip()
    gal_tok = (install_dir / "data" / "config" / "galaxy-onebot-token").read_text().strip()
    assert local_tok not in dumped_cfg_res and gal_tok not in dumped_cfg_res
    assert local_tok not in json.dumps(mgr.status(), ensure_ascii=False)
    onebot_cfg = json.loads((install_dir / "data" / "config" / "onebot_12345678.json").read_text(encoding="utf-8"))
    clients = onebot_cfg["networks"]["httpClients"]
    assert any(c["name"] == "galaxy-phone" and c["url"] == "http://127.0.0.1:18094/qq/onebot" for c in clients)
    assert onebot_cfg["networks"]["httpServers"][0]["port"] == 13010


def test_http_qq_status_and_neronet_endpoints(tmp_path: Path) -> None:
    with run_mock_hub(held=False) as (hub_url, _), run_runtime(hub_url, tmp_path, neronet_dir=tmp_path / "nn_http") as (base, rt):
        (tmp_path / "nn_http" / "app").mkdir(parents=True)
        (tmp_path / "nn_http" / "app" / "index.mjs").write_text("// test", encoding="utf-8")
        for p in ["/health", "/qq/status", "/bili/status"]:
            code, d, _ = http_request(base, "GET", p)
            assert code == 200 and d.get("ok") is True
        code, qr, _ = http_request(base, "GET", "/qq/qr?hwnd=99999999")
        # Invalid/nonexistent hwnd returns structured failure, never raises 500
        assert code in (200, 500) and isinstance(qr, dict) and "mode" in qr
        # NeroNet start via HTTP without bot_pid uses safe standby and dummy spawn prevented
        with pytest.MonkeyPatch.context() as mp:
            mp.setattr(rt.neronet, "_spawn", lambda args, env: SimpleNamespace(pid=555))
            code, st, _ = http_request(base, "POST", "/qq/neronet/start", {})
            assert code == 200 and st["ok"] and "-BotPid" not in st["args"]
            code, st2, _ = http_request(base, "POST", "/qq/neronet/start", {"bot_pid": 12345})
            assert st2["ok"] is False and st2["code"] == "inject_confirm_required"


@pytest.mark.skipif(not sys.platform.startswith("win"), reason="PrintWindow 仅 Windows")
def test_win_qr_printwindow_captures_our_own_test_window() -> None:
    import tkinter as tk

    root = tk.Tk()
    try:
        root.title("QQ")  # explicit hwnd is supplied; only OUR test window is captured
        root.geometry("380x620+60+60")
        root.update_idletasks()
        root.update()
        time.sleep(0.2)
        hwnd = int(root.winfo_id())
        # Verify capture_window_png works on explicit hwnd
        data_url = win_qr.capture_window_png(hwnd)
        img = decode_png_data_url(data_url)
        assert img.format == "PNG" and img.width >= 300 and img.height >= 500
        # Query without user QQ hwnd via explicit hwnd path of get_qq_qr
        res = win_qr.get_qq_qr(hwnd=hwnd)
        assert res["ok"] is True and res["mode"] == "qq_window_capture"
        assert decode_png_data_url(res["qr_image_data_url"]).width > 0
    finally:
        root.destroy()


def test_stream_download_timeout_retries_partial_and_progress(tmp_path: Path) -> None:
    from galaxy_plugin.phone_runtime.compat import DownloadInterruptedError, stream_download

    state = {"attempts": 0, "mode": "partial"}
    payload = b"x" * (256 * 1024)

    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):
            state["attempts"] += 1
            if state["mode"] == "partial":
                # Pretend a 2MB binary but send only 3KB and close -> short read
                self.send_response(200)
                self.send_header("Content-Length", "2000000")
                self.end_headers()
                try:
                    self.wfile.write(b"a" * 3000)
                    self.wfile.flush()
                except OSError:
                    pass
            elif state["mode"] == "flaky":
                if state["attempts"] < 3:
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(payload)))
                    self.end_headers()
                    try:
                        self.wfile.write(payload[:1000])
                    except OSError:
                        pass
                else:
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)
            elif state["mode"] == "stall":
                self.send_response(200)
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(b"stub")
                self.wfile.flush()
                time.sleep(3.0)  # longer than socket_timeout=0.4s
                try:
                    self.wfile.write(b"late")
                except OSError:
                    pass

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
    srv.daemon_threads = True
    th = threading.Thread(target=srv.serve_forever, daemon=True)
    th.start()
    base = f"http://127.0.0.1:{srv.server_address[1]}"
    try:
        dest = tmp_path / "bin.exe"
        # 1) Persistent partial download: retries initial + 2 = 3 times, never writes dest, no .part left
        state["mode"] = "partial"
        state["attempts"] = 0
        with pytest.raises(DownloadInterruptedError) as ei:
            stream_download(base + "/f", dest, socket_timeout=0.6, total_timeout=5.0, retries=2)
        assert "网络代理下载超时/中断" in str(ei.value)
        assert state["attempts"] == 3
        assert not dest.exists()
        assert list(tmp_path.glob("*.part*")) == []

        # 2) Flaky proxy succeeds on 3rd attempt with monotonic byte progress
        state["mode"] = "flaky"
        state["attempts"] = 0
        prog: List[tuple[int, int]] = []
        info = stream_download(base + "/f", dest, socket_timeout=2.0, total_timeout=10.0, retries=2, min_bytes=1024, progress_cb=lambda d, t: prog.append((d, t)))
        assert info["bytes"] == len(payload) and info["attempts"] == 3
        assert dest.read_bytes() == payload and prog[-1] == (len(payload), len(payload))

        # 3) Stalled connection (proxy hang after 4 bytes): per-socket timeout fires fast
        state["mode"] = "stall"
        state["attempts"] = 0
        dest.unlink(missing_ok=True)
        t0 = time.monotonic()
        with pytest.raises(DownloadInterruptedError) as ei2:
            stream_download(base + "/f", dest, socket_timeout=0.4, total_timeout=5.0, retries=2)
        elapsed = time.monotonic() - t0
        assert "网络代理下载超时/中断" in str(ei2.value) and elapsed < 8.0
        assert not dest.exists() and list(tmp_path.glob("*.part*")) == []

        # 4) Bili yt-dlp update worker surfaces error state with proxy timeout phrase (never stuck in downloading)
        app = BilibiliApp(tmp_path / "bili_upd")
        monkeypatch_target = app

        def failing_dl(d, progress_base=10, progress_span=80):
            raise DownloadInterruptedError("网络代理下载超时/中断（尝试 3 次）：模拟代理卡死")

        app._download_yt_dlp = failing_dl  # type: ignore[method-assign]
        app._update_worker()
        ust = app.update_tools_status()
        assert ust["state"] == "error" and "网络代理下载超时/中断" in ust["message"]
    finally:
        srv.shutdown()
        srv.server_close()


def test_real_installed_neronet_status_readonly() -> None:
    from galaxy_plugin.phone_runtime.neronet import DEFAULT_NERONET_DIR

    install = Path(DEFAULT_NERONET_DIR)
    if not (install / "app" / "index.mjs").is_file():
        pytest.skip("预安装 NeroNet 目录不存在（非本机部署环境）")
    # Pure status() probes read-only HTTP endpoints; never starts bridge or writes config.
    mgr = NeroNetManager(install_dir=install)
    st = mgr.status()
    assert st["installed"] is True
    assert st["installed_version"] != ""  # expected 2.3.3 from node app/index.mjs version
    print(f"\n[neronet-installed-status] installed={st['installed']} version={st['installed_version']} bridge_running={st['bridge_running']} onebot_port={st['onebot_http']}")


# ------------------------------------------------------------ CLI entry tests


def test_cli_both_invocation_modes(tmp_path: Path) -> None:
    r_help = subprocess.run(
        [sys.executable, "-m", "galaxy_plugin.phone_runtime", "--help"],
        cwd=str(REPO_ROOT), capture_output=True, text=True, timeout=30,
    )
    assert r_help.returncode == 0 and "hub-url" in r_help.stdout

    # Direct __main__.py invocation boots and serves /health on ephemeral port
    proc = subprocess.Popen(
        [sys.executable, str(REPO_ROOT / "galaxy_plugin" / "phone_runtime" / "__main__.py"), "--port", "0", "--data-dir", str(tmp_path / "cli_data"), "--no-workers"],
        cwd=str(tmp_path), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    try:
        import queue as _q
        q: "_q.Queue[str]" = _q.Queue()

        def _reader():
            for line in proc.stdout or []:
                q.put(line)

        th = threading.Thread(target=_reader, daemon=True)
        th.start()
        line = q.get(timeout=20)
        m = re.search(r"http://127\.0\.0\.1:(\d+)", line)
        assert m, f"unexpected startup line: {line!r}"
        base = f"http://127.0.0.1:{m.group(1)}"
        deadline = time.time() + 10
        ok = False
        while time.time() < deadline:
            try:
                code, d, _ = http_request(base, "GET", "/health", timeout=2)
                if code == 200 and d.get("ok") is True and d.get("service") == "galaxy-phone-runtime":
                    ok = True
                    break
            except Exception:
                time.sleep(0.1)
        assert ok
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=8)
        except subprocess.TimeoutExpired:
            proc.kill()


def test_no_console_flash_qq_pids_no_subprocess_and_no_window_flags(monkeypatch):
    """Regression: polling /qq/status must never spawn visible tasklist/cmd console windows."""
    import subprocess as sp
    from galaxy_plugin.phone_runtime import win_qr as wq

    def forbidden_run(*args, **kwargs):
        raise AssertionError("qq_pids must use Win32 snapshot, not spawn a tasklist console process")

    monkeypatch.setattr(sp, "run", forbidden_run)
    if wq.IS_WINDOWS:
        pids = wq.qq_pids()
        assert isinstance(pids, list) and all(isinstance(x, int) for x in pids)
        assert wq._qq_pids_snapshot() == pids

    # Verify leaf subprocess calls carry CREATE_NO_WINDOW (0x08000000)
    if sp.os.name == "nt":
        for rel in ("bilibili_app.py", "neronet.py"):
            import pathlib, galaxy_plugin.phone_runtime as _pr
            src = (pathlib.Path(_pr.__file__).parent / rel).read_text(encoding="utf-8")
            assert "0x08000000" in src and "creationflags=_NO_WINDOW" in src
