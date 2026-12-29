"""Isolated E2E stack for the Galaxy Flutter UI.

Starts an isolated C++ Hub on 18193, an isolated QQ Bridge on 18195 (its own
home with fake cached installers; read-only QQ process detection, no QQ actions)
and an isolated standalone gateway on 18196 (serving galaxy_ui/build/web at
/ui/) without touching the production stack on 18093-18096 or production QQ
bridge 18095. Phone Runtime (18094) is reused read-only for status views.

Usage (run from repo root I:\\AI-new-Fram):
    python galaxy_ui/tool/e2e_stack.py start [--seed]
    python galaxy_ui/tool/e2e_stack.py seed
    python galaxy_ui/tool/e2e_stack.py status
    python galaxy_ui/tool/e2e_stack.py stop
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
UI_BUILD = ROOT / "galaxy_ui" / "build" / "web"
HUB_EXE_SRC = ROOT / "galaxy_plugin" / "build" / "galaxy_person.exe"
TMP = Path(r"I:\AI-myfish-2\tmp\ui-e2e")
HOME = TMP / "home"
STATE = TMP / "stack.json"
HUB_PORT = 18193
QQ_PORT = 18195
GATEWAY_PORT = 18196
GATEWAY_URL = f"http://127.0.0.1:{GATEWAY_PORT}"
HUB_URL = f"http://127.0.0.1:{HUB_PORT}"
QQ_URL = f"http://127.0.0.1:{QQ_PORT}"
QQ_HOME = TMP / "qq-home"

DETACHED = 0x00000008 | 0x00000200  # DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP


def _get(url: str, timeout: float = 2.0):
    with urllib.request.urlopen(url, timeout=timeout) as r:
        return json.loads(r.read().decode("utf-8"))


def _post(url: str, body: dict | None = None, timeout: float = 30.0, admin: bool = True):
    data = json.dumps(body or {}, ensure_ascii=False).encode("utf-8")
    headers = {"Content-Type": "application/json; charset=utf-8"}
    if admin:
        headers["X-Galaxy-Admin"] = "1"
    req = urllib.request.Request(url, data=data, headers=headers, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return json.loads(r.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        return {"_http_error": e.code, "body": e.read().decode("utf-8", "replace")}


def _wait(url: str, seconds: float = 20.0) -> bool:
    deadline = time.time() + seconds
    while time.time() < deadline:
        try:
            _get(url, timeout=1.0)
            return True
        except Exception:
            time.sleep(0.25)
    return False


def _write_config() -> None:
    sys.path.insert(0, str(ROOT))
    from galaxy_standalone import config as sc

    cfg = json.loads(json.dumps(sc.DEFAULT_CONFIG))
    cfg["hub"].update({"url": HUB_URL, "port": HUB_PORT, "exe": str(HUB_EXE_SRC)})
    # Reuse production phone runtime read-only for status views; QQ bridge is
    # the isolated instance on 18195 (never production 18095).
    cfg["phone_runtime"].update({"enabled": True, "url": "http://127.0.0.1:18094", "port": 18094})
    cfg["qq_bridge"].update({"enabled": True, "url": QQ_URL, "port": QQ_PORT})
    cfg["gateway"].update({"host": "127.0.0.1", "port": GATEWAY_PORT, "api_key_env": "GALAXY_STANDALONE_GATEWAY_KEY"})
    cfg["ui"].update({"enabled": True, "dir": str(UI_BUILD)})
    HOME.mkdir(parents=True, exist_ok=True)
    (HOME / "config.json").write_text(json.dumps(cfg, ensure_ascii=False, indent=2), encoding="utf-8")


def _seed_qq_home() -> None:
    """Create an isolated QQ bridge home with two fake cached installer files.

    The files are small zero-filled placeholders so the installer list/UI can be
    exercised without downloading or installing real QQ. Real QQ is running on
    this machine, so any actual install attempt returns pending_install and never
    runs an installer.
    """
    import hashlib

    dl = QQ_HOME / "downloads"
    state = QQ_HOME / "state"
    dl.mkdir(parents=True, exist_ok=True)
    state.mkdir(parents=True, exist_ok=True)
    now = time.time()

    def make(name: str, size: int, mtime: float) -> tuple[Path, str]:
        f = dl / name
        data = b"\0" * size
        f.write_bytes(data)
        os.utime(f, (mtime, mtime))
        return f, hashlib.sha256(data).hexdigest()

    f1, sha1 = make("QQ_9.9.33_260813_x64_01.exe", 2 * 1024 * 1024, now - 600)
    make("QQ_9.9.38_260901_x64_01.exe", 3 * 1024 * 1024, now - 7200)
    (state / "qq_download.json").write_text(json.dumps({
        "ok": True, "source": "github_mirror", "download_source": "github_mirror",
        "version": "9.9.33", "selected_version": "9.9.33", "official_version": "9.9.38",
        "official_download_unavailable": True,
        "filename": f1.name, "file": f1.name, "path": str(f1), "bytes": f1.stat().st_size,
        "sha256": sha1, "downloaded_at": now - 600, "reused": False,
        "authenticode": {"ok": True, "verified": True, "status": "Valid", "subject": "Tencent"},
    }, ensure_ascii=False, indent=2), encoding="utf-8")

    # Dedicated isolated-QQ flow: a tiny fake "official QQ" source so prepare /
    # update / launch can be exercised in the E2E stack WITHOUT copying or
    # starting the real QQ install (and without ever touching personal QQ).
    # auto_bridge is off in E2E; production keeps it on.
    fake_src = TMP / "fake-qq-source"
    (fake_src / "versions" / "9.9.38-55539").mkdir(parents=True, exist_ok=True)
    shutil.copy2(r"C:\Windows\System32\ping.exe", fake_src / "QQ.exe")
    (fake_src / "versions" / "9.9.38-55539" / "QQNT.dll").write_bytes(b"fake-dll")
    (fake_src / "versions" / "config.json").write_text(json.dumps({"curVersion": "9.9.38-55539"}), encoding="utf-8")
    (QQ_HOME / "config.json").write_text(json.dumps({
        "isolated_qq": {
            "enabled": True,
            "auto_bridge": False,
            "source_qq_path": str(fake_src / "QQ.exe"),
            "dir": str(QQ_HOME / "isolated"),
            "launch_wait_sec": 0.2,
        }
    }, ensure_ascii=False, indent=2), encoding="utf-8")


def start(seed: bool = False) -> None:
    if not HUB_EXE_SRC.exists():
        raise SystemExit(f"missing hub exe: {HUB_EXE_SRC}")
    if not (UI_BUILD / "index.html").exists():
        raise SystemExit(f"missing web build: {UI_BUILD} (run flutter build web first)")
    TMP.mkdir(parents=True, exist_ok=True)
    if STATE.exists():
        print("stack state exists; stopping previous first")
        stop()
    if HOME.exists():
        shutil.rmtree(HOME, ignore_errors=True)
    (HOME / "data" / "hub").mkdir(parents=True, exist_ok=True)
    (HOME / "logs").mkdir(parents=True, exist_ok=True)
    bin_dir = HOME / "bin"
    bin_dir.mkdir(parents=True, exist_ok=True)
    hub_exe = bin_dir / "galaxy_person.exe"
    shutil.copy2(HUB_EXE_SRC, hub_exe)
    _seed_qq_home()
    _write_config()

    env = dict(os.environ)
    env.update({
        "GALAXY_PLUGIN_HOST": "127.0.0.1",
        "GALAXY_PLUGIN_PORT": str(HUB_PORT),
        "GALAXY_WEATHER_ENABLED": "0",
        "GALAXY_MEMORY_MAINTENANCE": "1",
        "GALAXY_CONTEXT_TIERS": "1",
        "GALAXY_MIND_STATE": "1",
    })
    hub_log = open(HOME / "logs" / "hub.log", "wb")
    hub = subprocess.Popen(
        [str(hub_exe), "--home", str(HOME / "data" / "hub"), "--host", "127.0.0.1", "--port", str(HUB_PORT)],
        env=env, cwd=str(HOME), stdin=subprocess.DEVNULL, stdout=hub_log, stderr=subprocess.STDOUT,
        creationflags=DETACHED,
    )
    if not _wait(HUB_URL + "/health", 25):
        raise SystemExit(f"hub failed to start; log: {(HOME / 'logs' / 'hub.log').read_text(errors='replace')[-2000:]}")

    qq_log = open(HOME / "logs" / "qq.log", "wb")
    qq = subprocess.Popen(
        [sys.executable, "-m", "galaxy_qq_bridge", "--home", str(QQ_HOME), "serve",
         "--port", str(QQ_PORT), "--ingest-url", "http://127.0.0.1:18199/qq/onebot", "--hub-url", HUB_URL],
        env=env, cwd=str(ROOT), stdin=subprocess.DEVNULL, stdout=qq_log, stderr=subprocess.STDOUT,
        creationflags=DETACHED,
    )
    if not _wait(QQ_URL + "/health", 25):
        raise SystemExit(f"qq bridge failed to start; log: {(HOME / 'logs' / 'qq.log').read_text(errors='replace')[-2000:]}")
    # Warm the bridge's version/status caches once so the page's first poll is fast
    # (the isolated bridge has no cached pcConfig yet).
    try:
        _get(QQ_URL + "/status", timeout=40)
    except Exception:  # noqa: BLE001
        pass

    gw_log = open(HOME / "logs" / "gateway.log", "wb")
    gw = subprocess.Popen(
        [sys.executable, "-m", "galaxy_standalone", "--home", str(HOME), "serve", "--host", "127.0.0.1", "--port", str(GATEWAY_PORT)],
        env=env, cwd=str(ROOT), stdin=subprocess.DEVNULL, stdout=gw_log, stderr=subprocess.STDOUT,
        creationflags=DETACHED,
    )
    if not _wait(GATEWAY_URL + "/health", 25):
        raise SystemExit(f"gateway failed to start; log: {(HOME / 'logs' / 'gateway.log').read_text(errors='replace')[-2000:]}")

    state = {"hub_pid": hub.pid, "gateway_pid": gw.pid, "qq_pid": qq.pid, "home": str(HOME),
             "hub_port": HUB_PORT, "qq_port": QQ_PORT, "gateway_port": GATEWAY_PORT}
    STATE.write_text(json.dumps(state, indent=2), encoding="utf-8")
    print(json.dumps({"started": True, **state}, ensure_ascii=False))
    if seed:
        seed_data()


def stop() -> None:
    if not STATE.exists():
        print("no stack state")
        return
    state = json.loads(STATE.read_text(encoding="utf-8"))
    for key in ("gateway_pid", "qq_pid", "hub_pid"):
        pid = state.get(key)
        if not pid:
            continue
        try:
            subprocess.run(["taskkill", "/PID", str(pid), "/T", "/F"], capture_output=True, timeout=10)
        except Exception as e:  # noqa: BLE001
            print("kill failed", key, e)
    STATE.unlink(missing_ok=True)
    print("stopped")


def seed_data() -> None:
    # 1) QQ private + group ingress (lands on phone inbox, auto-discovered by /api/users).
    samples = [
        {"user_id": "888001", "sender": "小林", "channel": "888001", "text": "晚上一起吃饭吗？我发现一家超好吃的拉面店", "message_id": "e2e_priv_1", "meta": {"kind": "private"}},
        {"user_id": "888001", "sender": "小林", "channel": "888001", "text": "对了，周末的展要一起去吗", "message_id": "e2e_priv_2", "meta": {"kind": "private"}},
        {"user_id": "777001", "sender": "阿哲", "channel": "123456", "text": "群公告：周六早上八点集合去爬山，记得带水", "message_id": "e2e_grp_1", "meta": {"kind": "group", "group_id": "123456", "chat_name": "周末爬山小队"}},
        {"user_id": "777002", "sender": "小满", "channel": "123456", "text": "我可以带登山杖和急救包！", "message_id": "e2e_grp_2", "meta": {"kind": "group", "group_id": "123456", "chat_name": "周末爬山小队"}},
        {"user_id": "666001", "sender": "林老师", "channel": "666001", "text": "论文修改意见已经发你邮箱了，记得看", "message_id": "e2e_priv_3", "meta": {"kind": "private"}},
        {"user_id": "555001", "sender": "阿茶", "channel": "555001", "text": "新到的龙井要不要来尝尝？", "message_id": "e2e_priv_4", "meta": {"kind": "private"}},
    ]
    for s in samples:
        print("ingress", s["message_id"], _post(HUB_URL + "/api/ingress/qq", s).get("ok"))

    # 2) Manual user profiles with tags / groups / notes / relationship values.
    profiles = [
        {"profile_key": "qq:private:888001", "platform": "qq", "external_id": "888001", "chat_key": "private:888001",
         "display_name": "小林（密友）", "group_label": "密友", "tags": ["游戏搭子", "拉面同好"], "notes": "大学室友，喜欢探店和独立游戏；最近在准备作品集。",
         "closeness": 0.86, "trust": 0.92, "priority": "high", "pinned": True, "starred": True},
        {"profile_key": "qq:group:123456", "platform": "qq", "external_id": "123456", "chat_key": "group:123456",
         "display_name": "周末爬山小队", "group_label": "群聊", "tags": ["户外", "周末活动"], "notes": "6 人小群，每周组织一次户外活动；集合信息看群公告。",
         "closeness": 0.62, "trust": 0.7, "pinned": False, "starred": False},
        {"profile_key": "qq:private:666001", "platform": "qq", "external_id": "666001", "chat_key": "private:666001",
         "display_name": "林老师", "group_label": "同事", "tags": ["学术", "导师"], "notes": "论文指导老师，沟通请简洁、提前准备材料。",
         "closeness": 0.48, "trust": 0.8, "priority": "normal", "pinned": False, "starred": True},
        {"profile_key": "custom:teammate_chen", "platform": "custom", "external_id": "teammate_chen",
         "display_name": "陈工（协作）", "group_label": "同事", "tags": ["项目", "前端"], "notes": "前端协作伙伴，负责 UI 与动效；偏好异步沟通。",
         "closeness": 0.55, "trust": 0.66},
        {"profile_key": "custom:family_mom", "platform": "custom", "external_id": "family_mom",
         "display_name": "妈妈", "group_label": "家人", "tags": ["家人", "每周电话"], "notes": "周日晚上固定视频通话；记得报平安。",
         "closeness": 0.95, "trust": 0.98, "priority": "high", "pinned": True, "starred": True},
    ]
    for p in profiles:
        r = _post(HUB_URL + "/api/users", p)
        print("profile", p["display_name"], r.get("ok"), (r.get("user") or {}).get("group_label"))

    # 3) Memories (some linked to users by QQ number / name).
    memories = [
        {"gist": "小林（QQ 888001）是大学室友，喜欢独立游戏和拉面", "kind": "preference", "cues": ["小林", "拉面", "独立游戏"]},
        {"gist": "周末爬山小队周六早上八点集合，小林和阿哲都会去", "kind": "episode", "cues": ["爬山", "周末", "集合"]},
        {"gist": "林老师负责论文指导，喜欢先看提纲再看正文", "kind": "preference", "cues": ["论文", "林老师"]},
        {"gist": "阿茶最近在喝龙井，周末常去茶室", "kind": "episode", "cues": ["龙井", "茶"]},
        {"gist": "妈妈周日晚上有空，适合视频通话", "kind": "preference", "cues": ["妈妈", "周日", "电话"]},
    ]
    for m in memories:
        r = _post(HUB_URL + "/api/memory", m)
        print("memory", m["cues"][0], r.get("ok"))

    # 4) Knowledge cards.
    cards = [
        {"kind": "knowledge", "canonical": "爬山装备清单", "cues": ["爬山", "装备", "集合"], "sensitivity": "normal", "roleplay": False, "content": "周六爬山：运动鞋、1.5L 水、防晒、登山杖、急救包；八点在南门集合。"},
        {"kind": "knowledge", "canonical": "拉面店偏好", "cues": ["小林", "拉面"], "sensitivity": "normal", "roleplay": False, "content": "小林喜欢豚骨汤底、加溏心蛋，不吃香菜。"},
        {"kind": "knowledge", "canonical": "论文沟通规范", "cues": ["林老师", "论文"], "sensitivity": "normal", "roleplay": False, "content": "给林老师发消息：先结论、再提纲、最后问题清单，避免长语音。"},
    ]
    for c in cards:
        r = _post(HUB_URL + "/api/knowledge/cards", c)
        print("kb", c["canonical"], r.get("ok"), r.get("error", ""))

    # 5) Enqueue one outbox message for 小林 (QQ offline in isolated env -> stays pending).
    r = _post(HUB_URL + "/api/users/qq:private:888001/message", {"content": "好呀，周六爬山结束一起去吃拉面！", "idempotency_key": "e2e_outbox_1"})
    print("outbox", r.get("ok"), (r.get("outbox") or {}).get("id"))
    r2 = _post(HUB_URL + "/api/users/qq:group:123456/message", {"content": "收到，周六八点南门见！", "idempotency_key": "e2e_outbox_2"})
    print("outbox2", r2.get("ok"), (r2.get("outbox") or {}).get("id"))

    # 6) Set mind state a bit more alive.
    print("mind", _post(HUB_URL + "/api/maintenance/mind/set", {"energy": 74, "focus": 68, "irritability": 18, "intoxication": 0}).get("ok"))

    # 7) Direct provider catalog for the models UI. The base_url points at a
    # throwaway local mock started by e2e_improvements.py (models scan); the key
    # is a clearly fake E2E value stored write-only in the isolated Hub.
    r = _post(HUB_URL + "/api/model-providers", {"providers": {"opendesign": {
        "display_name": "OpenDesign (E2E)",
        "base_url": "http://127.0.0.1:18199/v1",
        "api_key": "sk-e2e-stored-key-1234567890",
        "models": ["deepseek-v4-flash", "deepseek-v4-pro"],
    }}})
    print("provider", r.get("ok"), [x.get("id") for x in r.get("providers", [])],
          [x.get("api_key_masked") for x in r.get("providers", [])])


def status() -> None:
    out = {"hub": None, "qq": None, "gateway": None}
    try:
        out["hub"] = _get(HUB_URL + "/health")
    except Exception as e:  # noqa: BLE001
        out["hub"] = {"error": str(e)}
    try:
        out["qq"] = _get(QQ_URL + "/health")
    except Exception as e:  # noqa: BLE001
        out["qq"] = {"error": str(e)}
    try:
        out["gateway"] = _get(GATEWAY_URL + "/api/standalone/status")
    except Exception as e:  # noqa: BLE001
        out["gateway"] = {"error": str(e)}
    print(json.dumps(out, ensure_ascii=False)[:1200])


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["start", "stop", "seed", "status"])
    ap.add_argument("--seed", action="store_true")
    args = ap.parse_args()
    if args.cmd == "start":
        start(seed=args.seed)
    elif args.cmd == "stop":
        stop()
    elif args.cmd == "seed":
        seed_data()
    else:
        status()


if __name__ == "__main__":
    main()
