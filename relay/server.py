#!/usr/bin/env python3
"""MuseBridge 中继服务（契约 v1，见 ../API-CONTRACT.md）。

Python 标准库 only：http.server.ThreadingHTTPServer + sqlite3。
监听 127.0.0.1，端口/DB 路径/admin token 从环境变量读：
  MUSE_RELAY_PORT         默认 8790
  MUSE_RELAY_DB           默认 ./muse-relay.db（相对 WorkingDirectory）
  MUSE_RELAY_ADMIN_TOKEN  管理令牌（必填；缺失时管理端点一律 503，fail closed）

安全约定：
- device_token / claim_secret 只存 SHA256 哈希，比较用 hmac.compare_digest；
  device_token 在配对批准后的 /pair/status 时生成并发放，中继不落明文；
  设备从未成功鉴权前可重复领取（每次轮换新令牌，防客户端没存住就卡死），
  首次成功鉴权后 status 不再发放。
- 限流：单 IP 120 次/分钟；/pair/start 10 次/小时。经 Caddy 反代时
  以 X-Forwarded-For 最后一跳为真实 IP（仅当直连来源是回环时才信任该头，
  最后一跳是 Caddy 追加的真实客户端 IP，客户端伪造的前缀不生效）。
- body 上限 64KB，text 上限 8000 字符。
- 日志只记方法/路径（不带 query）/状态码/IP，以及消息 id 与长度；
  不记令牌、不记正文、不记配对码。
"""

import hashlib
import hmac
import json
import os
import secrets
import sqlite3
import sys
import threading
import time
import uuid
from collections import defaultdict, deque
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

HOST = "127.0.0.1"
PORT = int(os.environ.get("MUSE_RELAY_PORT", "8790"))
DB_PATH = os.environ.get("MUSE_RELAY_DB", "muse-relay.db")
ADMIN_TOKEN = os.environ.get("MUSE_RELAY_ADMIN_TOKEN", "")
ADMIN_TOKEN_HASH = hashlib.sha256(ADMIN_TOKEN.encode()).hexdigest() if ADMIN_TOKEN else ""

BODY_LIMIT = 64 * 1024
TEXT_LIMIT = 8000
PAIR_TTL = 600            # 配对码 10 分钟过期
WAKE_WINDOW = 90          # heartbeat 后 90 秒内 wake=true
POLL_LIMIT_MAX = 30       # 长轮询上限秒
GLOBAL_RATE = (120, 60)   # 单 IP 120/分钟
PAIR_RATE = (10, 3600)    # /pair/start 单 IP 10/小时


def log(msg):
    print(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] {msg}", file=sys.stderr, flush=True)


def sha256_hex(s):
    return hashlib.sha256(s.encode()).hexdigest()


class ApiError(Exception):
    def __init__(self, status, code, message):
        super().__init__(message)
        self.status = status
        self.code = code
        self.message = message


def bad(message, code="bad_request"):
    return ApiError(400, code, message)


class Store:
    """sqlite 存储 + 消息版本号条件变量（长轮询唤醒用）。

    所有 DB 操作都在同一把 RLock 下；cond 与 lock 绑定，
    poll/pending 等待时 cond.wait() 会释放锁，消息创建或状态变化时
    bump_version() 递增版本号并 notify_all，等待者立即醒来重查。
    """

    def __init__(self, path):
        self.lock = threading.RLock()
        self.cond = threading.Condition(self.lock)
        self.version = 0
        parent = os.path.dirname(os.path.abspath(path))
        os.makedirs(parent, exist_ok=True)
        self.db = sqlite3.connect(path, check_same_thread=False)
        self.db.row_factory = sqlite3.Row
        with self.lock:
            self.db.execute("PRAGMA journal_mode=WAL")
            self.db.execute("PRAGMA synchronous=NORMAL")
            self.db.execute("PRAGMA foreign_keys=ON")
            self.db.executescript(
                """
                CREATE TABLE IF NOT EXISTS devices (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    name TEXT NOT NULL,
                    token_hash TEXT,
                    created_at REAL NOT NULL,
                    last_seen_at REAL,
                    first_auth_at REAL,
                    revoked INTEGER NOT NULL DEFAULT 0
                );
                CREATE TABLE IF NOT EXISTS pairings (
                    pair_id TEXT PRIMARY KEY,
                    code TEXT NOT NULL,
                    claim_secret_hash TEXT NOT NULL,
                    device_name TEXT NOT NULL,
                    status TEXT NOT NULL DEFAULT 'pending',
                    device_id INTEGER REFERENCES devices(id),
                    token_issued INTEGER NOT NULL DEFAULT 0,
                    created_at REAL NOT NULL,
                    expires_at REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS messages (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    client_id TEXT UNIQUE,
                    device_id INTEGER REFERENCES devices(id),
                    role TEXT NOT NULL,
                    type TEXT NOT NULL DEFAULT 'text',
                    text TEXT NOT NULL,
                    status TEXT NOT NULL,
                    in_reply_to INTEGER REFERENCES messages(id),
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_messages_status
                    ON messages(role, status, id);
                CREATE TABLE IF NOT EXISTS meta (
                    key TEXT PRIMARY KEY,
                    value TEXT NOT NULL
                );
                """
            )
            # 旧库迁移：补 first_auth_at（区分「令牌已发放但客户端没存住」与已正常使用）
            cols = [r[1] for r in self.db.execute("PRAGMA table_info(devices)")]
            if "first_auth_at" not in cols:
                self.db.execute("ALTER TABLE devices ADD COLUMN first_auth_at REAL")
            self.db.commit()

    # ---------- meta ----------
    def meta_get(self, key, default=None):
        with self.lock:
            row = self.db.execute("SELECT value FROM meta WHERE key=?", (key,)).fetchone()
            return row["value"] if row else default

    def meta_set(self, key, value):
        with self.lock:
            self.db.execute(
                "INSERT INTO meta(key,value) VALUES(?,?) "
                "ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                (key, str(value)),
            )
            self.db.commit()

    def bump_version(self):
        """消息创建/状态变化后调用（调用方须已持锁并完成 commit）。"""
        with self.lock:
            self.version += 1
            self.cond.notify_all()


STORE = None  # main() 里初始化


def msg_dict(row):
    return {
        "id": row["id"],
        "client_id": row["client_id"],
        "role": row["role"],
        "type": row["type"],
        "text": row["text"],
        "status": row["status"],
        "in_reply_to": row["in_reply_to"],
        "created_at": row["created_at"],
        "updated_at": row["updated_at"],
    }


class RateLimiter:
    def __init__(self):
        self.lock = threading.Lock()
        self.hits = defaultdict(deque)

    def allow(self, key, limit, window):
        now = time.time()
        with self.lock:
            dq = self.hits[key]
            while dq and dq[0] <= now - window:
                dq.popleft()
            if len(dq) >= limit:
                return False
            dq.append(now)
            # 顺手清理空队列，避免字典无限长
            if len(self.hits) > 10000:
                for k in [k for k, v in self.hits.items() if not v]:
                    del self.hits[k]
            return True


LIMITER = RateLimiter()


def validate_text(body):
    text = body.get("text")
    if not isinstance(text, str) or not (1 <= len(text) <= TEXT_LIMIT) or not text.strip():
        raise bad(f"text 须为 1..{TEXT_LIMIT} 字符的非空字符串")
    return text


def parse_int(value, default, name):
    if value is None or value == "":
        return default
    try:
        return int(value)
    except (TypeError, ValueError):
        raise bad(f"{name} 须为整数")


def parse_timeout(value, default):
    if value is None or value == "":
        return default
    try:
        t = float(value)
    except (TypeError, ValueError):
        raise bad("timeout 须为数字")
    return max(0.0, min(float(POLL_LIMIT_MAX), t))


class Handler(BaseHTTPRequestHandler):
    server_version = "muse-relay/1"
    protocol_version = "HTTP/1.1"

    # ---- 基础 ----
    def log_message(self, fmt, *args):
        pass  # 关掉默认日志（会带 query，里面有 claim_secret）；改走 send_json 的安全日志

    def client_ip(self):
        remote = self.client_address[0]
        if remote in ("127.0.0.1", "::1"):
            xff = self.headers.get("X-Forwarded-For", "")
            parts = [p.strip() for p in xff.split(",") if p.strip()]
            if parts:
                return parts[-1]  # Caddy 追加的真实客户端 IP 在最后一跳
        return remote

    def send_json(self, status, obj, note=""):
        data = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        try:
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            pass
        path = urlparse(self.path).path
        log(f"{self.client_ip()} {self.command} {path} -> {status}" + (f" {note}" if note else ""))

    def send_error_json(self, err):
        self.send_json(err.status, {"error": err.code, "message": err.message})

    def read_body(self):
        length = self.headers.get("Content-Length")
        if length is None:
            return {}
        try:
            n = int(length)
        except ValueError:
            raise bad("Content-Length 不合法")
        if n < 0:
            raise bad("Content-Length 不合法")
        if n > BODY_LIMIT:
            # 读掉已声明的 body 再回 413，避免连接复用时错位；超大则直接断开
            if n <= BODY_LIMIT * 16:
                self.rfile.read(n)
            else:
                self.close_connection = True
            raise ApiError(413, "body_too_large", f"请求体超过 {BODY_LIMIT // 1024}KB 上限")
        if n == 0:
            return {}
        raw = self.rfile.read(n)
        try:
            obj = json.loads(raw.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            raise bad("请求体不是合法 JSON")
        if not isinstance(obj, dict):
            raise bad("请求体须为 JSON 对象")
        return obj

    def bearer(self):
        auth = self.headers.get("Authorization", "")
        if auth.startswith("Bearer "):
            return auth[7:].strip()
        return ""

    def require_admin(self):
        if not ADMIN_TOKEN_HASH:
            raise ApiError(503, "admin_not_configured", "中继未配置管理令牌")
        token = self.bearer()
        if not token or not hmac.compare_digest(sha256_hex(token), ADMIN_TOKEN_HASH):
            raise ApiError(401, "unauthorized", "管理令牌无效")

    def require_device(self):
        token = self.bearer()
        if not token:
            raise ApiError(401, "unauthorized", "缺少设备令牌")
        token_hash = sha256_hex(token)
        with STORE.lock:
            row = STORE.db.execute(
                "SELECT * FROM devices WHERE token_hash=?", (token_hash,)
            ).fetchone()
            if row is None or not hmac.compare_digest(row["token_hash"] or "", token_hash):
                raise ApiError(401, "unauthorized", "设备令牌无效")
            if row["revoked"]:
                raise ApiError(401, "unauthorized", "设备已被撤销")
            now = time.time()
            STORE.db.execute(
                "UPDATE devices SET last_seen_at=?, "
                "first_auth_at=COALESCE(first_auth_at, ?) WHERE id=?",
                (now, now, row["id"]))
            STORE.db.commit()
            return dict(row)

    # ---- 路由 ----
    def do_GET(self):
        self.dispatch("GET")

    def do_POST(self):
        self.dispatch("POST")

    def dispatch(self, method):
        parsed = urlparse(self.path)
        path = parsed.path.rstrip("/") or "/"
        query = {k: v[0] for k, v in parse_qs(parsed.query).items()}
        routes = {
            ("GET", "/health"): lambda: self.h_health(),
            ("POST", "/pair/start"): lambda: self.h_pair_start(),
            ("GET", "/pair/status"): lambda: self.h_pair_status(query),
            ("POST", "/admin/pair/approve"): lambda: self.h_admin_approve(),
            ("POST", "/admin/pair/revoke"): lambda: self.h_admin_revoke(),
            ("GET", "/admin/devices"): lambda: self.h_admin_devices(),
            ("POST", "/messages"): lambda: self.h_post_message(),
            ("GET", "/messages"): lambda: self.h_get_messages(query),
            ("GET", "/poll"): lambda: self.h_poll(query),
            ("POST", "/heartbeat"): lambda: self.h_heartbeat(),
            ("GET", "/admin/state"): lambda: self.h_admin_state(),
            ("POST", "/admin/wake/ack"): lambda: self.h_admin_wake_ack(),
            ("GET", "/admin/pending"): lambda: self.h_admin_pending(query),
            ("POST", "/admin/claim"): lambda: self.h_admin_claim(),
            ("POST", "/admin/reply"): lambda: self.h_admin_reply(),
            ("POST", "/admin/progress"): lambda: self.h_admin_progress(),
        }
        try:
            if not LIMITER.allow(("global", self.client_ip()), *GLOBAL_RATE):
                raise ApiError(429, "rate_limited", "请求过于频繁，请稍后再试")
            handler = routes.get((method, path))
            if handler is None:
                if any(p == path for _, p in routes):
                    raise ApiError(405, "method_not_allowed", "方法不允许")
                raise ApiError(404, "not_found", "路径不存在")
            handler()
        except ApiError as e:
            self.send_error_json(e)
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as e:  # 不把内部细节回给客户端
            log(f"internal error {method} {path}: {type(e).__name__}: {e}")
            try:
                self.send_error_json(ApiError(500, "internal", "中继内部错误"))
            except Exception:
                pass

    # ---- 端点：健康与配对 ----
    def h_health(self):
        self.send_json(200, {"ok": True, "service": "muse-relay", "ts": time.time()})

    def h_pair_start(self):
        if not LIMITER.allow(("pair", self.client_ip()), *PAIR_RATE):
            raise ApiError(429, "rate_limited", "配对尝试过于频繁，请一小时后再试")
        body = self.read_body()
        name = body.get("device_name") or "未命名设备"
        if not isinstance(name, str) or len(name) > 100:
            raise bad("device_name 须为不超过 100 字符的字符串")
        now = time.time()
        pair_id = uuid.uuid4().hex
        code = f"{secrets.randbelow(1000000):06d}"
        claim_secret = secrets.token_urlsafe(32)
        with STORE.lock:
            # 新 start 使旧的待批准配对失效（已批准未领 token 的不受影响）
            STORE.db.execute(
                "UPDATE pairings SET status='superseded' WHERE status='pending'"
            )
            STORE.db.execute(
                "INSERT INTO pairings(pair_id,code,claim_secret_hash,device_name,"
                "status,created_at,expires_at) VALUES(?,?,?,?, 'pending',?,?)",
                (pair_id, code, sha256_hex(claim_secret), name, now, now + PAIR_TTL),
            )
            STORE.db.commit()
        self.send_json(200, {
            "pair_id": pair_id,
            "code": code,
            "claim_secret": claim_secret,
            "expires_at": now + PAIR_TTL,
        }, note=f"pair_id={pair_id[:8]}")

    def h_pair_status(self, query):
        pair_id = query.get("pair_id", "")
        claim_secret = query.get("claim_secret", "")
        if not pair_id or not claim_secret:
            raise bad("缺少 pair_id 或 claim_secret")
        now = time.time()
        with STORE.lock:
            row = STORE.db.execute(
                "SELECT * FROM pairings WHERE pair_id=?", (pair_id,)
            ).fetchone()
            # pair_id 不存在与 claim_secret 不对都回 404，不泄漏哪部分错了
            if row is None or not hmac.compare_digest(
                row["claim_secret_hash"], sha256_hex(claim_secret)
            ):
                raise ApiError(404, "not_found", "配对不存在")
            status = row["status"]
            if status in ("superseded",) or (status == "pending" and now > row["expires_at"]):
                if status == "pending":
                    STORE.db.execute(
                        "UPDATE pairings SET status='expired' WHERE pair_id=?", (pair_id,)
                    )
                    STORE.db.commit()
                self.send_json(200, {"status": "expired"})
                return
            if status == "pending":
                self.send_json(200, {"status": "pending"})
                return
            if status == "approved":
                device = STORE.db.execute(
                    "SELECT * FROM devices WHERE id=?", (row["device_id"],)
                ).fetchone()
                if device is None or device["revoked"]:
                    self.send_json(200, {"status": "revoked"})
                    return
                resp = {"status": "approved", "device_id": row["device_id"]}
                if device["first_auth_at"] is None:
                    # 设备从未成功鉴权：每次 status 都轮换并发放新令牌。
                    # 客户端解码失败/没存住/崩溃后可重新领取，不会永久卡死；
                    # 旧令牌随轮换立即失效。中继从不落明文，只存哈希。
                    device_token = secrets.token_urlsafe(32)
                    STORE.db.execute(
                        "UPDATE devices SET token_hash=? WHERE id=?",
                        (sha256_hex(device_token), row["device_id"]),
                    )
                    STORE.db.execute(
                        "UPDATE pairings SET token_issued=1 WHERE pair_id=?", (pair_id,)
                    )
                    STORE.db.commit()
                    resp["device_token"] = device_token
                # 已成功鉴权过的设备不再发放令牌（防 claim_secret 泄漏后劫持）
                self.send_json(200, resp, note=f"device_id={row['device_id']}")
                return
            self.send_json(200, {"status": "expired"})

    def h_admin_approve(self):
        self.require_admin()
        body = self.read_body()
        code = body.get("code")
        if not isinstance(code, str) or not code:
            raise bad("缺少 code")
        now = time.time()
        with STORE.lock:
            row = STORE.db.execute(
                "SELECT * FROM pairings WHERE status='pending' AND expires_at>=? "
                "ORDER BY created_at DESC LIMIT 1", (now,),
            ).fetchone()
            if row is None or not hmac.compare_digest(row["code"], code):
                raise ApiError(404, "pair_not_found", "配对码不对或已过期")
            cur = STORE.db.execute(
                "INSERT INTO devices(name,created_at,last_seen_at) VALUES(?,?,?)",
                (row["device_name"], now, now),
            )
            device_id = cur.lastrowid
            STORE.db.execute(
                "UPDATE pairings SET status='approved', device_id=? WHERE pair_id=?",
                (device_id, row["pair_id"]),
            )
            STORE.db.commit()
        self.send_json(200, {"ok": True, "device_id": device_id,
                             "device_name": row["device_name"]},
                       note=f"device_id={device_id}")

    def h_admin_revoke(self):
        self.require_admin()
        body = self.read_body()
        device_id = body.get("device_id")
        if not isinstance(device_id, int):
            raise bad("device_id 须为整数")
        with STORE.lock:
            row = STORE.db.execute("SELECT id FROM devices WHERE id=?", (device_id,)).fetchone()
            if row is None:
                raise ApiError(404, "not_found", "设备不存在")
            STORE.db.execute("UPDATE devices SET revoked=1 WHERE id=?", (device_id,))
            STORE.db.commit()
        self.send_json(200, {"ok": True}, note=f"device_id={device_id}")

    def h_admin_devices(self):
        self.require_admin()
        with STORE.lock:
            rows = STORE.db.execute("SELECT * FROM devices ORDER BY id").fetchall()
        self.send_json(200, {"devices": [{
            "id": r["id"], "name": r["name"], "created_at": r["created_at"],
            "last_seen_at": r["last_seen_at"], "revoked": bool(r["revoked"]),
        } for r in rows]})


    # ---- 端点：消息 ----
    def _fetch_messages(self, after_id, limit, updated_since=None):
        """after_id 之后的消息；updated_since 非空时并入该时刻后状态变化过的旧消息
        （poll 被状态变化唤醒时，App 靠 id 合并能看到 processing/replied）。"""
        with STORE.lock:
            if updated_since is None:
                rows = STORE.db.execute(
                    "SELECT * FROM messages WHERE id>? ORDER BY id ASC LIMIT ?",
                    (after_id, limit),
                ).fetchall()
            else:
                rows = STORE.db.execute(
                    "SELECT * FROM messages WHERE id>? OR updated_at>? "
                    "ORDER BY id ASC LIMIT ?",
                    (after_id, updated_since, limit),
                ).fetchall()
        messages = [msg_dict(r) for r in rows]
        # latest_id 只推进到本批最后一条，避免 limit 截断时跳过未返回的消息；
        # 空批时保持 after_id（此时 after_id 之后确实没有新消息）。
        latest_id = messages[-1]["id"] if messages else after_id
        return {"messages": messages, "latest_id": latest_id}

    def h_post_message(self):
        device = self.require_device()
        body = self.read_body()
        client_id = body.get("client_id")
        if not isinstance(client_id, str) or not (1 <= len(client_id) <= 128):
            raise bad("client_id 须为 1..128 字符字符串")
        mtype = body.get("type", "text")
        if mtype != "text":
            raise bad("v1 只支持 type=text")
        text = validate_text(body)
        now = time.time()
        with STORE.lock:
            existing = STORE.db.execute(
                "SELECT * FROM messages WHERE client_id=?", (client_id,)
            ).fetchone()
            if existing is not None:
                self.send_json(200, {"message": msg_dict(existing)},
                               note=f"id={existing['id']} dup")
                return
            cur = STORE.db.execute(
                "INSERT INTO messages(client_id,device_id,role,type,text,status,"
                "in_reply_to,created_at,updated_at) VALUES(?,?,'user','text',?,"
                "'delivered',NULL,?,?)",
                (client_id, device["id"], text, now, now),
            )
            msg_id = cur.lastrowid
            STORE.db.commit()
            row = STORE.db.execute("SELECT * FROM messages WHERE id=?", (msg_id,)).fetchone()
            STORE.bump_version()
        self.send_json(200, {"message": msg_dict(row)},
                       note=f"id={msg_id} len={len(text)}")

    def h_get_messages(self, query):
        self.require_device()
        after_id = parse_int(query.get("after_id"), 0, "after_id")
        if after_id < 0:
            raise bad("after_id 不能为负")
        limit = parse_int(query.get("limit"), 100, "limit")
        limit = max(1, min(200, limit))
        self.send_json(200, self._fetch_messages(after_id, limit))

    def h_poll(self, query):
        self.require_device()
        after_id = parse_int(query.get("after_id"), 0, "after_id")
        if after_id < 0:
            raise bad("after_id 不能为负")
        timeout = parse_timeout(query.get("timeout"), 25)
        result = self._fetch_messages(after_id, 200)
        if result["messages"] or timeout <= 0:
            self.send_json(200, result)
            return
        wait_start = time.time()
        deadline = wait_start + timeout
        with STORE.cond:
            seen_version = STORE.version
            while STORE.version == seen_version:
                remaining = deadline - time.time()
                if remaining <= 0:
                    break
                STORE.cond.wait(remaining)
        # 被新消息或状态变化唤醒：带上 after_id 之后全部消息，
        # 并并入等待期间状态变化过的旧消息（id 合并）。
        result = self._fetch_messages(after_id, 200, updated_since=wait_start)
        self.send_json(200, result, note=f"poll n={len(result['messages'])}")

    def h_heartbeat(self):
        self.require_device()
        self.read_body()  # 允许 {} 或空 body；超限/坏 JSON 照常报错
        now = time.time()
        with STORE.lock:
            prev_raw = STORE.meta_get("last_heartbeat_at")
            prev = float(prev_raw) if prev_raw else None
            # 只有「新的一次打开」（距上次 heartbeat 超过唤醒窗口）才置 wake，
            # App 前台周期 heartbeat 不会在 worker ack 后反复唤醒。
            if prev is None or now - prev > WAKE_WINDOW:
                STORE.meta_set("wake_pending", "1")
            STORE.meta_set("last_heartbeat_at", repr(now))
        self.send_json(200, {"ok": True, "ts": now})

    # ---- 端点：管理 ----
    def h_admin_state(self):
        self.require_admin()
        now = time.time()
        with STORE.lock:
            pending = STORE.db.execute(
                "SELECT COUNT(*) AS c FROM messages WHERE role='user' AND status='delivered'"
            ).fetchone()["c"]
            processing = STORE.db.execute(
                "SELECT COUNT(*) AS c FROM messages WHERE role='user' AND status='processing'"
            ).fetchone()["c"]
            hb_raw = STORE.meta_get("last_heartbeat_at")
            wake_pending = STORE.meta_get("wake_pending", "0") == "1"
        last_hb = float(hb_raw) if hb_raw else None
        wake = bool(wake_pending and last_hb is not None and now - last_hb <= WAKE_WINDOW)
        self.send_json(200, {
            "pending": pending,
            "processing": processing,
            "last_heartbeat_at": last_hb,
            "wake": wake,
        })

    def h_admin_wake_ack(self):
        self.require_admin()
        self.read_body()
        STORE.meta_set("wake_pending", "0")
        self.send_json(200, {"ok": True})

    def _pending_messages(self):
        with STORE.lock:
            rows = STORE.db.execute(
                "SELECT * FROM messages WHERE role='user' AND status='delivered' "
                "ORDER BY id ASC"
            ).fetchall()
        return [msg_dict(r) for r in rows]

    def h_admin_pending(self, query):
        self.require_admin()
        timeout = parse_timeout(query.get("timeout"), 0)
        messages = self._pending_messages()
        if messages or timeout <= 0:
            self.send_json(200, {"messages": messages})
            return
        deadline = time.time() + timeout
        with STORE.cond:
            seen_version = STORE.version
            while STORE.version == seen_version:
                remaining = deadline - time.time()
                if remaining <= 0:
                    break
                STORE.cond.wait(remaining)
        self.send_json(200, {"messages": self._pending_messages()})

    def h_admin_claim(self):
        self.require_admin()
        body = self.read_body()
        ids = body.get("ids")
        if not isinstance(ids, list) or not all(isinstance(i, int) for i in ids):
            raise bad("ids 须为整数数组")
        now = time.time()
        claimed = []
        with STORE.lock:
            for msg_id in ids:
                cur = STORE.db.execute(
                    "UPDATE messages SET status='processing', updated_at=? "
                    "WHERE id=? AND role='user' AND status='delivered'",
                    (now, msg_id),
                )
                if cur.rowcount:
                    claimed.append(msg_id)
            STORE.db.commit()
            if claimed:
                STORE.bump_version()
        self.send_json(200, {"claimed": claimed}, note=f"claimed={claimed}")

    def _admin_create_assistant(self, mtype):
        body = self.read_body()
        text = validate_text(body)
        in_reply_to = body.get("in_reply_to")
        if in_reply_to is not None and not isinstance(in_reply_to, int):
            raise bad("in_reply_to 须为整数或 null")
        now = time.time()
        with STORE.lock:
            if in_reply_to is not None:
                orig = STORE.db.execute(
                    "SELECT id FROM messages WHERE id=?", (in_reply_to,)
                ).fetchone()
                if orig is None:
                    raise ApiError(404, "not_found", "in_reply_to 指向的消息不存在")
            cur = STORE.db.execute(
                "INSERT INTO messages(client_id,device_id,role,type,text,status,"
                "in_reply_to,created_at,updated_at) VALUES(NULL,NULL,'assistant',?,"
                "?,'sent',?,?,?)",
                (mtype, text, in_reply_to, now, now),
            )
            msg_id = cur.lastrowid
            if mtype == "text" and in_reply_to is not None:
                STORE.db.execute(
                    "UPDATE messages SET status='replied', updated_at=? "
                    "WHERE id=? AND role='user'",
                    (now, in_reply_to),
                )
            STORE.db.commit()
            row = STORE.db.execute("SELECT * FROM messages WHERE id=?", (msg_id,)).fetchone()
            STORE.bump_version()
        self.send_json(200, {"message": msg_dict(row)},
                       note=f"id={msg_id} type={mtype} len={len(text)}")

    def h_admin_reply(self):
        self.require_admin()
        self._admin_create_assistant("text")

    def h_admin_progress(self):
        self.require_admin()
        self._admin_create_assistant("progress")


def main():
    global STORE
    if not ADMIN_TOKEN:
        log("WARNING: MUSE_RELAY_ADMIN_TOKEN 未设置，管理端点将返回 503")
    STORE = Store(DB_PATH)
    server = ThreadingHTTPServer((HOST, PORT), Handler)
    server.daemon_threads = True
    log(f"muse-relay listening on {HOST}:{PORT} db={DB_PATH}")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
