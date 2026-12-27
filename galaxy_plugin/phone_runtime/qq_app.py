"""QQ app model, OneBot v11 ingress, badges/popups, and Hub Outbox delivery."""
from __future__ import annotations

import collections
import concurrent.futures
import hashlib
import hmac
import json
import os
import re
import secrets
import threading
import time
from pathlib import Path
from typing import Any, Deque, Dict, List, Optional, Tuple

from .compat import BadgeBook, HubClient, PopupQueue, clip, redact_text

CQ_SIMPLE_RE = re.compile(r"\[CQ:([a-zA-Z0-9_]+)(?:,([^\]]*))?\]")


def _fmt_hhmm(ts: float) -> str:
    return time.strftime("%H:%M", time.localtime(ts))


def extract_message(event: Dict[str, Any], self_id: str) -> Tuple[str, bool]:
    msg = event.get("message")
    raw = str(event.get("raw_message") or "")
    parts: List[str] = []
    at_me = False
    self_qq_re = re.compile(r"\[CQ:at,[^\]]*qq=" + re.escape(str(self_id)) + r"(?:\]|[,&])")

    if isinstance(msg, list):
        for seg in msg:
            if not isinstance(seg, dict):
                continue
            t = str(seg.get("type") or "")
            data = seg.get("data") if isinstance(seg.get("data"), dict) else {}
            if t == "text":
                parts.append(str(data.get("text") or ""))
            elif t == "at":
                qq = str(data.get("qq") or "")
                if str(self_id) and qq == str(self_id):
                    at_me = True
                label = data.get("name") or qq or "成员"
                parts.append(f"@{label} ")
            elif t == "image":
                parts.append("[图片]")
            elif t == "face":
                parts.append("[表情]")
            elif t == "record":
                parts.append("[语音]")
            elif t == "video":
                parts.append("[视频]")
            elif t == "reply":
                parts.append("[回复]")
            elif t == "json":
                parts.append("[卡片]")
            elif t == "poke":
                parts.append("[戳一戳]")
            else:
                parts.append("[消息]")
    else:
        text_src = raw or str(msg or "")

        def _repl(m: re.Match) -> str:
            typ = m.group(1)
            args = m.group(2) or ""
            if typ == "at":
                qq_m = re.search(r"qq=(\d+)", args)
                qq = qq_m.group(1) if qq_m else ""
                if qq and qq == str(self_id):
                    nonlocal_at[0] = True
                return f"@{qq} " if qq else "@成员 "
            if typ == "image":
                return "[图片]"
            if typ == "face":
                return "[表情]"
            if typ == "reply":
                return ""
            return f"[{typ}]"

        nonlocal_at = [False]
        text_src = CQ_SIMPLE_RE.sub(_repl, text_src)
        parts.append(text_src)
        at_me = at_me or nonlocal_at[0]

    if self_qq_re.search(raw):
        at_me = True
    text = re.sub(r"\s+", " ", "".join(parts)).strip()
    return text[:500], at_me


class QQApp:
    def __init__(
        self,
        data_dir: os.PathLike | str,
        hub: HubClient,
        neronet: Any,
        popups: Optional[PopupQueue] = None,
        badges: Optional[BadgeBook] = None,
        self_id: str = "10001",
        forward_groups: bool = True,
        self_nickname: str = "",
    ):
        self.data_dir = Path(data_dir)
        self.data_dir.mkdir(parents=True, exist_ok=True)
        self.event_log = self.data_dir / "qq_events.jsonl"
        self.hub = hub
        self.neronet = neronet
        self.popups = popups or PopupQueue()
        self.badges = badges or BadgeBook(["qq"])
        self.self_id = str(self_id or "10001")
        self.self_nickname = self_nickname
        self.forward_groups = forward_groups
        self.chats: Dict[str, Dict[str, Any]] = {}
        self.announcements: List[Dict[str, Any]] = []
        self._view = "chat_list"
        self._active_chat: str = ""
        self._lock = threading.RLock()
        self._forwarded_order: Deque[str] = collections.deque(maxlen=2000)
        self._forwarded_set: set[str] = set()
        self._exec = concurrent.futures.ThreadPoolExecutor(max_workers=2, thread_name_prefix="qq-ingress")
        self._stop = threading.Event()
        self._worker: Optional[threading.Thread] = None
        self._last_send_ts = 0.0
        self._send_times: Deque[float] = collections.deque()
        self._fail_cooldown: Dict[str, float] = {}
        self.stats = {"received_messages": 0, "forwarded_to_hub": 0, "sent_via_outbox": 0, "deliver_failed": 0, "last_event_ts": 0.0}
        self.last_notice: Dict[str, Any] = {}

    # ------------------------------------------------------------- ingress
    def _verify_signature(self, headers: Optional[Dict[str, Any]], raw_body: bytes) -> bool:
        if getattr(self.neronet, "is_bridge_proxy", False):
            # Delegated mode: the bridge already validated its optional post token and
            # forwards the original raw event/headers on loopback. Embedded mode keeps
            # the original onebot-post-token HMAC behavior below unchanged.
            return True
        candidates = [
            Path(getattr(self.neronet, "config_dir", self.data_dir)) / "onebot-post-token",
            self.data_dir / "onebot-post-token",
        ]
        token = ""
        for token_file in candidates:
            try:
                if token_file.is_file():
                    token = token_file.read_text(encoding="utf-8").strip()
                    break
            except OSError:
                continue
        if not token:
            return True
        hdrs = {str(k).lower(): str(v) for k, v in (headers or {}).items()}
        sig = hdrs.get("x-signature", "")
        expected = "sha1=" + hmac.new(token.encode("utf-8"), raw_body or b"", hashlib.sha1).hexdigest()
        return hmac.compare_digest(sig, expected)

    def _touch_chat(self, key: str, kind: str, peer_id: str, name_hint: str = "") -> Dict[str, Any]:
        c = self.chats.get(key)
        if c is None:
            name = name_hint or (f"群 {peer_id}" if kind == "group" else peer_id)
            c = {
                "chat_key": key,
                "kind": kind,
                "peer_id": str(peer_id),
                "group_id": str(peer_id) if kind == "group" else None,
                "user_id": str(peer_id) if kind == "private" else None,
                "name": clip(name, 30),
                "avatar_text": clip(name[:1] or "Q", 2),
                "last_message": "",
                "last_ts": 0.0,
                "unread": 0,
                "at_me_count": 0,
                "messages": collections.deque(maxlen=80),
                "has_announcement": False,
            }
            self.chats[key] = c
        elif name_hint and (c["name"].startswith("群 ") or c["name"] == c["peer_id"]):
            c["name"] = clip(name_hint, 30)
            c["avatar_text"] = clip(c["name"][:1], 2)
        return c

    def handle_onebot_event(
        self,
        event: Dict[str, Any],
        headers: Optional[Dict[str, Any]] = None,
        raw_body: bytes = b"",
    ) -> Dict[str, Any]:
        if not isinstance(event, dict):
            return {"status": "failed", "retcode": 1400, "wording": "invalid json object"}
        if not self._verify_signature(headers, raw_body):
            return {"status": "failed", "retcode": 1403, "wording": "bad X-Signature"}
        hdrs = {str(k).lower(): str(v) for k, v in (headers or {}).items()}
        hdr_self = hdrs.get("x-self-id")
        post_type = event.get("post_type")

        with self._lock:
            if post_type == "message":
                self.self_id = str(event.get("self_id") or hdr_self or self.self_id)
                self_id = self.self_id
                message_type = event.get("message_type")
                user_id = str(event.get("user_id") or "")
                if message_type == "group":
                    group_id = str(event.get("group_id") or "")
                    if not group_id or not user_id:
                        return {"status": "failed", "retcode": 1400, "wording": "missing group_id/user_id"}
                    key = f"group:{group_id}"
                    kind = "group"
                    gname = str(event.get("group_name") or "")
                    peer_id = group_id
                elif message_type == "private":
                    if not user_id:
                        return {"status": "failed", "retcode": 1400, "wording": "missing user_id"}
                    key = f"private:{user_id}"
                    kind = "private"
                    group_id = ""
                    peer_id = user_id
                else:
                    return {"status": "ok", "retcode": 0, "ignored": message_type}

                sender_info = event.get("sender") if isinstance(event.get("sender"), dict) else {}
                sender_name = clip(sender_info.get("card") or sender_info.get("nickname") or user_id, 24)
                chat = self._touch_chat(key, kind, peer_id, gname if kind == "group" else sender_name)
                if kind == "private" and sender_name:
                    chat["name"] = sender_name
                    chat["avatar_text"] = sender_name[:1]
                text, at_me = extract_message(event, self_id)
                is_self = str(user_id) == str(self_id)
                if self.self_nickname and f"@{self.self_nickname}" in text and kind == "group":
                    at_me = True
                at_me = bool(at_me and kind == "group" and not is_self)
                ts = float(event.get("time") or time.time())
                msg_id = str(event.get("message_id") if event.get("message_id") is not None else f"m_{int(ts*1000)}_{user_id}")
                item = {
                    "message_id": msg_id,
                    "sender": sender_name,
                    "user_id": user_id,
                    "text": text or "[空消息]",
                    "ts": ts,
                    "self": is_self,
                    "at_me": at_me,
                }
                chat["messages"].append(item)
                chat["last_message"] = clip(item["text"], 80)
                chat["last_ts"] = ts
                if not is_self:
                    chat["unread"] = int(chat.get("unread", 0)) + 1
                    if at_me:
                        chat["at_me_count"] = int(chat.get("at_me_count", 0)) + 1
                        self.popups.push(
                            "qq",
                            "at_me",
                            "群里有人@我",
                            f"{chat['name']} · {sender_name}: {item['text'][:50]}",
                            priority=3,
                            merge_key=f"at_me:{key}",
                            extra={"chat_key": key, "group_id": group_id},
                        )
                    elif kind == "private":
                        self.popups.push(
                            "qq",
                            "message",
                            f"私聊 · {sender_name}",
                            item["text"][:80],
                            priority=1,
                            merge_key=f"msg:{key}",
                            extra={"chat_key": key},
                        )
                self._sync_badges_locked()
                self.stats["received_messages"] += 1
                self.stats["last_event_ts"] = time.time()
                try:
                    with self.event_log.open("a", encoding="utf-8") as f:
                        f.write(json.dumps({"ts": ts, "chat_key": key, "message_id": msg_id, "at_me": at_me, "self": is_self, "preview": item["text"][:60]}, ensure_ascii=False) + "\n")
                except OSError:
                    pass

                # Bridge to Hub native phone-gated QQ inbox (non-self to prevent loops).
                should_forward = (not is_self) and (kind == "private" or self.forward_groups)
                if should_forward and msg_id not in self._forwarded_set:
                    self._remember_forwarded(msg_id)
                    payload = {
                        "text": item["text"][:500],
                        "user_id": user_id,
                        "sender": sender_name,
                        "channel": str(group_id or user_id),
                        "message_id": msg_id,
                        "meta": {"source": "neronet", "group_id": group_id, "kind": kind},
                    }
                    self._exec.submit(self._forward_ingress, payload)
                return {"status": "ok", "retcode": 0, "at_me": at_me, "chat_key": key}

            if post_type == "notice":
                return self._handle_notice_locked(event, hdr_self)
            if post_type == "meta_event" and hdr_self:
                self.self_id = str(hdr_self)
            return {"status": "ok", "retcode": 0}

    def _remember_forwarded(self, msg_id: str) -> None:
        if len(self._forwarded_order) >= self._forwarded_order.maxlen:
            oldest = self._forwarded_order.popleft()
            self._forwarded_set.discard(oldest)
        self._forwarded_order.append(msg_id)
        self._forwarded_set.add(msg_id)

    def _forward_ingress(self, payload: Dict[str, Any]) -> None:
        ok = self.hub.ingress_qq(payload)
        if ok:
            with self._lock:
                self.stats["forwarded_to_hub"] += 1

    def _handle_notice_locked(self, event: Dict[str, Any], hdr_self: Optional[str]) -> Dict[str, Any]:
        if hdr_self:
            self.self_id = str(hdr_self)
        notice_type = str(event.get("notice_type") or "")
        group_id = str(event.get("group_id") or "")
        raw_dump = json.dumps(event, ensure_ascii=False)
        content_obj = event.get("content", event.get("message", event.get("text", event.get("announcement", ""))))
        if isinstance(content_obj, dict):
            content = str(content_obj.get("text") or content_obj.get("content") or content_obj.get("title") or "")
            title_field = str(content_obj.get("title") or event.get("title") or "")
        else:
            content = str(content_obj or "")
            title_field = str(event.get("title") or "")
        is_announcement = (
            notice_type in ("group_notice", "group_announce", "group_announcement")
            or (notice_type == "notify" and ("公告" in title_field or "公告" in raw_dump or "announcement" in raw_dump.lower()) and bool(content))
        )
        if is_announcement and group_id:
            chat = self.chats.get(f"group:{group_id}")
            gname = str(event.get("group_name") or (chat["name"] if chat else f"群 {group_id}"))
            ann = {
                "id": str(event.get("notice_id") or f"ann_{int(time.time()*1000)}_{secrets.token_hex(3)}"),
                "group_id": group_id,
                "group_name": clip(gname, 30),
                "title": clip(title_field or "群公告", 50),
                "content": clip(content or title_field or "群公告更新", 200),
                "ts": time.time(),
            }
            self.announcements.insert(0, ann)
            self.announcements = self.announcements[:100]
            if chat:
                chat["has_announcement"] = True
            self.popups.push(
                "qq",
                "announcement",
                "群公告",
                f"{gname}: {ann['content'][:80]}",
                priority=2,
                merge_key=f"announcement:{group_id}",
                extra={"group_id": group_id, "chat_key": f"group:{group_id}"},
            )
            self._sync_badges_locked()
            return {"status": "ok", "retcode": 0, "announcement": True}
        self.last_notice = {"notice_type": notice_type, "group_id": group_id, "ts": time.time()}
        return {"status": "ok", "retcode": 0}

    def _sync_badges_locked(self) -> None:
        unread = sum(int(c.get("unread", 0)) for c in self.chats.values())
        at_me = sum(int(c.get("at_me_count", 0)) for c in self.chats.values() if c.get("unread", 0) > 0)
        self.badges.set("qq", unread=unread, at_me=at_me)

    # --------------------------------------------------------------- actions
    def list_chats(self) -> Dict[str, Any]:
        return {"ok": True, "view": "chat_list", "total": len(self.chats), "lines": [c["name"] for c in self._sorted_chats()[:10]] or ["暂无 QQ 会话"]}

    def open_chat(self, chat_key: str = "", key: str = "") -> Dict[str, Any]:
        ck = chat_key or key
        with self._lock:
            if not ck and self.chats:
                ck = self._sorted_chats()[0]["chat_key"]
            chat = self.chats.get(ck)
            if not chat and (":" not in ck and ck):
                # allow raw group/user number when unambiguous or default private
                for k, c in self.chats.items():
                    if c["peer_id"] == str(ck):
                        chat = c
                        ck = k
                        break
            if not chat:
                return {"ok": False, "code": "chat_not_found", "error": f"未找到会话 {ck}", "view": "chat_list"}
            chat["unread"] = 0
            chat["at_me_count"] = 0
            self._view = "chat"
            self._active_chat = ck
            self._sync_badges_locked()
            vm = self.view_model()
            return {"ok": True, "chat_key": ck, "view": "chat", "name": chat["name"], "messages": vm["messages"], "lines": vm["lines"], "unread": 0}

    def close_chat(self) -> Dict[str, Any]:
        with self._lock:
            if self._active_chat and self._active_chat in self.chats:
                self.chats[self._active_chat]["unread"] = 0
                self.chats[self._active_chat]["at_me_count"] = 0
                self._sync_badges_locked()
            self._view = "chat_list"
            self._active_chat = ""
            return self.list_chats()

    def back(self) -> Dict[str, Any]:
        return self.close_chat()

    def mark_read(self, chat_key: str = "") -> None:
        with self._lock:
            if chat_key in self.chats:
                self.chats[chat_key]["unread"] = 0
                self.chats[chat_key]["at_me_count"] = 0
                self._sync_badges_locked()

    def send_message(
        self,
        content: str = "",
        chat_key: str = "",
        to: Optional[str] = None,
        kind: Optional[str] = None,
        thread_id: Optional[str] = None,
        idempotency_key: Optional[str] = None,
    ) -> Dict[str, Any]:
        content = str(content or "").strip()
        if not content:
            return {"ok": False, "code": "empty_message", "error": "发送内容不能为空"}
        peer_id = str(to or "").strip()
        if chat_key:
            if ":" in chat_key:
                k, pid = chat_key.split(":", 1)
                if k in ("group", "private"):
                    kind = kind or k
                    peer_id = peer_id or pid
            elif not peer_id:
                peer_id = chat_key
        if not peer_id:
            return {"ok": False, "code": "bad_target", "error": "需要 chat_key 或 to 指定接收对象"}
        kind = kind if kind in ("group", "private") else "group" if str(chat_key).startswith("group:") else "private"
        target: Dict[str, Any] = {"channel": "qq", "to": str(peer_id), "kind": kind}
        if kind == "group":
            target["group_id"] = str(peer_id)
        else:
            target["user_id"] = str(peer_id)
        try:
            resp = self.hub.post_outbox(
                target=target,
                content=content[:4500],
                kind="reply",
                thread_id=thread_id,
                idempotency_key=idempotency_key,
            )
        except Exception as e:
            return {"ok": False, "code": "hub_outbox_unavailable", "error": f"Hub Outbox 入队失败：{type(e).__name__}"}
        if not resp.get("ok", True) and not resp.get("item"):
            return {"ok": False, "code": "outbox_rejected", "error": redact_text(resp, 160), "hub_response": {"ok": False}}
        item = resp.get("item") if isinstance(resp.get("item"), dict) else {}
        outbox_id = str(item.get("id") or resp.get("id") or "")
        key = f"{kind}:{peer_id}"
        with self._lock:
            chat = self._touch_chat(key, kind, str(peer_id), f"群 {peer_id}" if kind == "group" else str(peer_id))
            bubble = {
                "sender": "我",
                "user_id": self.self_id,
                "text": clip(content, 200),
                "ts": time.time(),
                "self": True,
                "at_me": False,
                "delivery": "queued",
                "outbox_id": outbox_id,
            }
            chat["messages"].append(bubble)
            chat["last_message"] = clip(content, 80)
            chat["last_ts"] = bubble["ts"]
        return {
            "ok": True,
            "outbox_id": outbox_id,
            "status": "pending",
            "target": target,
            "delivery": "queued",
            "message": "已进入 Hub Outbox，由 OneBot 投递适配器发送并回写回执",
        }

    # --------------------------------------------------------- outbox worker
    def start_background(self) -> None:
        if self._worker and self._worker.is_alive():
            return
        self._stop.clear()
        self._worker = threading.Thread(target=self._worker_loop, name="qq-outbox-deliverer", daemon=True)
        self._worker.start()

    def stop_background(self) -> None:
        self._stop.set()
        try:
            self._exec.shutdown(wait=False)
        except Exception:
            pass

    def _worker_loop(self) -> None:
        while not self._stop.is_set():
            try:
                self.outbox_tick_once()
            except Exception:
                pass
            self._stop.wait(2.5)

    def outbox_tick_once(self, force: bool = False) -> Dict[str, Any]:
        now = time.time()
        gs = self.neronet.onebot_call("get_status", {}, timeout=2.0)
        online = gs.get("status") == "ok" and gs.get("retcode", 0) == 0
        if online and isinstance(gs.get("data"), dict) and gs["data"].get("online") is False:
            online = False
        if online:
            try:
                li = self.neronet.onebot_call("get_login_info", {}, timeout=2.0)
                if li.get("status") == "ok" and (li.get("data") or {}).get("user_id"):
                    with self._lock:
                        self.self_id = str(li["data"]["user_id"])
            except Exception:
                pass
        if not online:
            # OneBot unreachable: leave Hub Outbox pending untouched, zero state churn.
            return {"onebot_online": False, "sent": 0, "pending_untouched": True}
        try:
            items = self.hub.get_outbox(status="pending", limit=20)
        except Exception:
            return {"onebot_online": True, "sent": 0, "error": "hub_outbox_list_failed"}
        sent = 0
        for item in items:
            target = item.get("target") if isinstance(item.get("target"), dict) else {}
            if target.get("channel") != "qq":
                continue
            oid = str(item.get("id") or "")
            if not oid:
                continue
            now = time.time()
            if self._fail_cooldown.get(oid, 0.0) > now:
                continue
            # Rate limits: >= 2s between sends and <= 12 messages / minute
            if not force and now - self._last_send_ts < 2.0:
                break
            self._send_times = collections.deque(t for t in self._send_times if now - t < 60.0)
            if len(self._send_times) >= 12:
                break
            text = str(item.get("content") or "")
            if not text:
                self.hub.deliver_outbox(oid, False, error="empty content")
                continue
            peer = str(target.get("to") or "")
            t_kind = str(target.get("kind") or ("group" if target.get("group_id") else "private"))
            if t_kind == "group" or target.get("group_id"):
                gid = int(str(target.get("group_id") or peer))
                action = "send_group_msg"
                params = {"group_id": gid, "message": [{"type": "text", "data": {"text": text[:4500]}}]}
            else:
                uid = int(str(target.get("user_id") or peer))
                action = "send_private_msg"
                params = {"user_id": uid, "message": [{"type": "text", "data": {"text": text[:4500]}}]}
            resp = self.neronet.onebot_call(action, params, timeout=12.0)
            self._last_send_ts = time.time()
            self._send_times.append(self._last_send_ts)
            if resp.get("status") == "ok" and resp.get("retcode", 0) == 0:
                mid = (resp.get("data") or {}).get("message_id")
                self.hub.deliver_outbox(oid, True, receipt={"message_id": mid, "via": "neronet-onebot"})
                self.stats["sent_via_outbox"] += 1
                sent += 1
                self._mark_delivery(oid, "sent")
            else:
                wording = str(resp.get("wording") or resp.get("message") or resp.get("_error") or "onebot send failed")
                self.hub.deliver_outbox(oid, False, error=wording[:150])
                self._fail_cooldown[oid] = time.time() + 60.0
                self.stats["deliver_failed"] += 1
                self._mark_delivery(oid, "failed")
        return {"onebot_online": True, "sent": sent, "scanned": len(items)}

    def _mark_delivery(self, outbox_id: str, state: str) -> None:
        with self._lock:
            for c in self.chats.values():
                for m in c["messages"]:
                    if m.get("outbox_id") == outbox_id:
                        m["delivery"] = state

    # --------------------------------------------------------------- models
    def _sorted_chats(self) -> List[Dict[str, Any]]:
        return sorted(self.chats.values(), key=lambda c: float(c.get("last_ts", 0)), reverse=True)

    def view_model(self) -> Dict[str, Any]:
        with self._lock:
            badge = self.badges.get("qq")
            if self._view == "chat" and self._active_chat in self.chats:
                c = self.chats[self._active_chat]
                bubbles = []
                for m in list(c["messages"])[-8:]:
                    b = {
                        "sender": clip(m.get("sender"), 20),
                        "text": clip(m.get("text"), 80),
                        "self": bool(m.get("self")),
                        "at_me": bool(m.get("at_me")),
                        "ts_str": _fmt_hhmm(float(m.get("ts") or time.time())),
                    }
                    if m.get("delivery"):
                        b["delivery"] = m["delivery"]
                    bubbles.append(b)
                lines = [f"{c['name']}（{c['peer_id']}）"] + [f"{'我' if b['self'] else b['sender']}: {b['text']}" for b in bubbles]
                return {
                    "view": "chat",
                    "chat_key": c["chat_key"],
                    "name": c["name"],
                    "avatar_text": c["avatar_text"],
                    "peer_id": c["peer_id"],
                    "kind": c["kind"],
                    "messages": bubbles,
                    "input_hint": "输入消息…（发送统一进入 Hub Outbox，限速投递）",
                    "lines": lines[:10],
                    "badge": badge,
                    "announcements": [a for a in self.announcements if a["group_id"] == c.get("group_id")][:3],
                }
            items = []
            for c in self._sorted_chats()[:12]:
                items.append({
                    "chat_key": c["chat_key"],
                    "name": c["name"],
                    "avatar_text": c["avatar_text"],
                    "last_preview": clip(c["last_message"], 36),
                    "time_str": _fmt_hhmm(float(c["last_ts"])) if c["last_ts"] else "",
                    "unread": int(c["unread"]),
                    "at_me": bool(c.get("at_me_count", 0) > 0 and c.get("unread", 0) > 0),
                    "has_announcement": bool(c.get("has_announcement")),
                    "kind": c["kind"],
                })
            lines = [f"{it['name']}：{it['last_preview']}" + (f" [{it['unread']}未读]" if it["unread"] else "") for it in items[:10]]
            return {
                "view": "chat_list",
                "chats": items,
                "total": len(self.chats),
                "lines": lines or ["暂无 QQ 会话", "收到 OneBot 消息后会显示在这里"],
                "badge": badge,
                "announcements": self.announcements[:5],
            }

    def screen_model(self) -> Dict[str, Any]:
        vm = self.view_model()
        return {
            "app": "qq",
            "view": vm["view"],
            "title": vm.get("name") if vm["view"] == "chat" else "QQ",
            "lines": vm.get("lines", [])[:10],
            "data": vm,
        }

    def status(self) -> Dict[str, Any]:
        with self._lock:
            return {
                "ok": True,
                "self_id": self.self_id,
                "badges": self.badges.get("qq"),
                "chat_count": len(self.chats),
                "unread_total": sum(c["unread"] for c in self.chats.values()),
                "at_me_total": sum(c["at_me_count"] for c in self.chats.values()),
                "announcement_count": len(self.announcements),
                "stats": dict(self.stats),
                "view": self._view,
            }
