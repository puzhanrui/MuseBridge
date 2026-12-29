#!/usr/bin/env python3
"""MuseBridge 中继服务（契约 v4，见 ../API-CONTRACT.md）。

Python 标准库 only：http.server.ThreadingHTTPServer + sqlite3。
监听 127.0.0.1，端口/DB 路径/admin token 从环境变量读：
  MUSE_RELAY_PORT         默认 8790
  MUSE_RELAY_DB           默认 ./muse-relay.db（相对 WorkingDirectory）
  MUSE_RELAY_ADMIN_TOKEN  管理令牌（必填；缺失时管理端点一律 503，fail closed）
  MUSE_RELAY_ATTACH_DIR   附件文件目录，默认 DB 文件同目录下 attachments/

v2 新增：图片/文件附件双向收发（raw body 上传、按 id 下载、消息带
attachments 数组），以及设备可见范围收紧（GET /messages、GET /poll
只返回 device_id 为空或等于当前设备的消息）。v3 新增：多话题
（topics 表、messages.topic_id、旧消息全归 id=1「主对话」）、
GET /search 关键词搜索、GET /device/status 设备状态、附件占用统计与
手动清理旧附件（GET/POST /device/storage[/cleanup]，消息保留、附件
标记 deleted、下载 410）；并入 App 远程
日志（app_logs 表、POST /logs、GET /admin/logs，原在 app/relay 副本
部署、relay 副本缺失，合并防部署回退）。v4 新增：任务看板（tasks 表，
管理端建/更新任务，设备端 GET /tasks 拉看板；话题列表带 work_state/
work_detail/work_since，由进行中任务、待处理消息、等确认任务自动算出，
App 话题列表状态行与聊天页顶部状态条共用）。v5 新增：用量快照
（meta 表 usage_json，管理端 POST /admin/usage 写入 Muse 查到的真实
每周用量/重置时间/不过期额度，设备端 GET /usage 只读显示；不存任何
账号凭证）。迁移只增表/增列，现有配对
与历史原样保留。

安全约定：
- device_token / claim_secret 只存 SHA256 哈希，比较用 hmac.compare_digest；
  device_token 在配对批准后的 /pair/status 时生成并发放，中继不落明文；
  设备从未成功鉴权前可重复领取（每次轮换新令牌，防客户端没存住就卡死），
  首次成功鉴权后 status 不再发放。
- 限流：单 IP 120 次/分钟；/pair/start 10 次/小时。经 Caddy 反代时
  以 X-Forwarded-For 最后一跳为真实 IP（仅当直连来源是回环时才信任该头，
  最后一跳是 Caddy 追加的真实客户端 IP，客户端伪造的前缀不生效）。
- JSON body 上限 64KB，text 上限 8000 字符；附件 raw body 上限 20MB，
  磁盘文件名只用附件 id（防路径穿越），原始文件名只存清洗后的展示名。
- 日志只记方法/路径（不带 query）/状态码/IP，以及消息/附件 id 与长度；
  不记令牌、不记正文、不记配对码、不记附件文件名。
"""

import hashlib
import hmac
import json
import os
import re
import secrets
import sqlite3
import sys
import threading
import time
import uuid
from collections import defaultdict, deque
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, quote, unquote, urlparse

HOST = "127.0.0.1"
PORT = int(os.environ.get("MUSE_RELAY_PORT", "8790"))
DB_PATH = os.environ.get("MUSE_RELAY_DB", "muse-relay.db")
ADMIN_TOKEN = os.environ.get("MUSE_RELAY_ADMIN_TOKEN", "")
ADMIN_TOKEN_HASH = hashlib.sha256(ADMIN_TOKEN.encode()).hexdigest() if ADMIN_TOKEN else ""

BODY_LIMIT = 64 * 1024
TEXT_LIMIT = 8000
ATTACH_LIMIT = 20 * 1024 * 1024   # 附件 raw body 上限 20MB
ATTACH_MAX_PER_MESSAGE = 4
ORPHAN_TTL = 24 * 3600            # 未挂消息的附件超过 24 小时在上传时顺手清理
PAIR_TTL = 600            # 配对码 10 分钟过期
WAKE_WINDOW = 90          # heartbeat 后 90 秒内 wake=true
PROCESSING_TTL = 15 * 60  # processing 超过 15 分钟且无 progress 心跳则回收为 delivered
POLL_LIMIT_MAX = 30       # 长轮询上限秒
DEFAULT_TOPIC_ID = 1      # 主对话话题 id，禁止删除
TOPIC_NAME_LIMIT = 30     # 话题名清洗后截断到 30 字符
TOPIC_MAX = 50            # 话题数上限（含主对话）
SEARCH_Q_LIMIT = 100      # 搜索关键词清洗后截断到 100 字符
SEARCH_LIMIT = 100        # 搜索结果上限条数
STORAGE_OLD_DAYS = 30     # storage 统计里 old 指超过 30 天的附件
TASK_TITLE_LIMIT = 80     # 任务标题清洗后截断
TASK_DETAIL_LIMIT = 200   # 任务详情清洗后截断
TASK_STATUSES = ("doing", "waiting", "done")  # 进行中/等你确认/已完成
TASK_STALE_SECONDS = 3600  # doing 任务超 1 小时没更新自动转 waiting（dong 2026-12-28 定）
TASK_STALE_NOTE = "（超过1小时未更新，已自动转为等你确认，请核对）"
TASK_AUTO_DONE_NOTE = "（已回复交付，自动完成）"
TASK_STALE_DONE_NOTE = "（等确认超过1小时仍无更新，已自动完成）"
TASK_DONE_SHOW_SECONDS = 24 * 3600  # done 任务 24 小时内话题状态显示「干完了」
CLEANUP_MIN_DAYS = 7      # 手动清理 days 下限（防误删近期附件）
GLOBAL_RATE = (int(os.environ.get("MUSE_RELAY_GLOBAL_RATE", "120")), 60)  # 单 IP 120/分钟（自测可放宽）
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
        self.attach_dir = os.environ.get("MUSE_RELAY_ATTACH_DIR") or os.path.join(
            parent, "attachments")
        os.makedirs(self.attach_dir, exist_ok=True)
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
                CREATE TABLE IF NOT EXISTS topics (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    name TEXT NOT NULL,
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS messages (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    client_id TEXT UNIQUE,
                    device_id INTEGER REFERENCES devices(id),
                    topic_id INTEGER NOT NULL DEFAULT 1 REFERENCES topics(id),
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
                CREATE TABLE IF NOT EXISTS attachments (
                    id TEXT PRIMARY KEY,
                    message_id INTEGER REFERENCES messages(id),
                    uploader TEXT NOT NULL,
                    device_id INTEGER REFERENCES devices(id),
                    filename TEXT NOT NULL,
                    mime TEXT NOT NULL,
                    size INTEGER NOT NULL,
                    sha256 TEXT NOT NULL,
                    created_at REAL NOT NULL,
                    deleted INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX IF NOT EXISTS idx_attachments_message
                    ON attachments(message_id);
                CREATE TABLE IF NOT EXISTS app_logs (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    device_id INTEGER REFERENCES devices(id),
                    level TEXT NOT NULL DEFAULT 'info',
                    event TEXT NOT NULL,
                    message TEXT NOT NULL DEFAULT '',
                    created_at REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS tasks (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    topic_id INTEGER NOT NULL DEFAULT 1 REFERENCES topics(id),
                    title TEXT NOT NULL,
                    detail TEXT NOT NULL DEFAULT '',
                    status TEXT NOT NULL DEFAULT 'doing',
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_tasks_topic_status
                    ON tasks(topic_id, status, updated_at);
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
            # v3 旧库迁移：messages 补 topic_id（旧消息全归主对话 id=1），
            # topics 为空时插入主对话；主对话缺失时补建（防孤儿 topic_id）。
            mcols = [r[1] for r in self.db.execute("PRAGMA table_info(messages)")]
            if "topic_id" not in mcols:
                self.db.execute(
                    "ALTER TABLE messages ADD COLUMN topic_id "
                    "INTEGER NOT NULL DEFAULT 1")
            now = time.time()
            self.db.execute(
                "INSERT OR IGNORE INTO topics(id,name,created_at,updated_at) "
                "VALUES(1,'主对话',?,?)", (now, now))
            self.db.execute(
                "CREATE INDEX IF NOT EXISTS idx_messages_topic "
                "ON messages(topic_id, id)")
            # 附件清理标记：旧库补 deleted 列（文件已手动清理、消息保留）
            # 自动取名标记：新建话题用默认名时为 1，首条消息自动取名后清 0；
            # 手动改名也清 0，永不覆盖手动名。旧话题默认 0 不自动改。
            tcols = [r[1] for r in self.db.execute("PRAGMA table_info(topics)")]
            if "auto_name_pending" not in tcols:
                self.db.execute(
                    "ALTER TABLE topics ADD COLUMN auto_name_pending "
                    "INTEGER NOT NULL DEFAULT 0")
            acols = [r[1] for r in self.db.execute("PRAGMA table_info(attachments)")]
            if "deleted" not in acols:
                self.db.execute(
                    "ALTER TABLE attachments ADD COLUMN deleted "
                    "INTEGER NOT NULL DEFAULT 0")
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

    def reclaim_stale_processing(self, now=None):
        """回收卡死的 processing 消息：认领后超过 PROCESSING_TTL 且期间
        没有 progress 心跳（progress 会刷新原消息 updated_at），视为
        worker 已死，退回 delivered 等重新认领。长任务只要每 15 分钟内
        发一次 progress 就不会被误回收。返回回收条数。"""
        now = time.time() if now is None else now
        with self.lock:
            # 已有正式回复（progress 不算）的用户消息永不回收、永不重投：
            # 状态若还停在 delivered/processing（长任务被回收后另一 worker
            # 已回复等竞态），直接治愈为 replied。
            healed = self.db.execute(
                "UPDATE messages SET status='replied', updated_at=? "
                "WHERE role='user' AND status IN ('delivered','processing') "
                "AND EXISTS (SELECT 1 FROM messages r WHERE r.in_reply_to=messages.id "
                "AND r.role='assistant' AND r.type!='progress')",
                (now,),
            )
            if healed.rowcount:
                log(f"healed {healed.rowcount} already-replied message(s)")
            cur = self.db.execute(
                "UPDATE messages SET status='delivered', updated_at=? "
                "WHERE role='user' AND status='processing' AND updated_at < ? "
                "AND NOT EXISTS (SELECT 1 FROM messages r "
                "WHERE r.in_reply_to=messages.id AND r.role='assistant' "
                "AND r.type!='progress')",
                (now, now - PROCESSING_TTL),
            )
            self.db.commit()
            if cur.rowcount:
                log(f"reclaimed {cur.rowcount} stale processing message(s)")
            if cur.rowcount or healed.rowcount:
                self.bump_version()
            return cur.rowcount


STORE = None  # main() 里初始化


def attachment_dict(row):
    return {
        "id": row["id"],
        "filename": row["filename"],
        "mime": row["mime"],
        "size": row["size"],
        # 文件已被手动清理时 true（消息与附件记录保留，下载返回 410）
        "deleted": bool(row["deleted"]) if "deleted" in row.keys() else False,
    }


def attachments_for(message_ids):
    """批量查一批消息的附件（一次 IN 查询，避免 N+1），返回 {message_id: [附件...]}。

    调用方须已持 STORE.lock。顺序按上传时间（同一消息多附件保持挂载前上传序）。
    """
    result = {mid: [] for mid in message_ids}
    if not message_ids:
        return result
    placeholders = ",".join("?" * len(message_ids))
    rows = STORE.db.execute(
        f"SELECT * FROM attachments WHERE message_id IN ({placeholders}) "
        "ORDER BY created_at ASC, id ASC",
        list(message_ids),
    ).fetchall()
    for row in rows:
        result[row["message_id"]].append(attachment_dict(row))
    return result


def msg_dict(row, attachments=None):
    keys = row.keys()
    result = {
        "id": row["id"],
        "client_id": row["client_id"],
        "role": row["role"],
        "type": row["type"],
        "text": row["text"],
        "status": row["status"],
        "in_reply_to": row["in_reply_to"],
        "created_at": row["created_at"],
        "updated_at": row["updated_at"],
        # v2：无附件时为空数组；旧版 App 忽略未知字段
        "attachments": attachments if attachments is not None else [],
        # v3：话题归属；旧库迁移后恒有值，缺列时按主对话
        "topic_id": row["topic_id"] if "topic_id" in keys else DEFAULT_TOPIC_ID,
    }
    if "topic_name" in keys:  # 仅 admin/pending 查询带此列
        result["topic_name"] = row["topic_name"] or (
            "主对话" if result["topic_id"] == DEFAULT_TOPIC_ID else "")
    return result


def msg_dicts(rows):
    """一批消息行 → 带 attachments 的 dict 列表。调用方须已持 STORE.lock。"""
    by_message = attachments_for([r["id"] for r in rows])
    return [msg_dict(r, by_message[r["id"]]) for r in rows]


def msg_dict_one(row):
    """单条消息行 → 带 attachments 的 dict。调用方须已持 STORE.lock。"""
    return msg_dicts([row])[0]


def clean_filename(raw_header):
    """X-Filename（percent-encoded UTF-8）→ 安全展示名。

    取 basename、去路径分隔符与控制字符、截 120 字符、空则 'file'；
    中文等非 ASCII 字符保留。磁盘文件名只用附件 id，此名仅供展示。
    """
    name = unquote(raw_header or "", encoding="utf-8", errors="replace")
    name = name.replace("\\", "/").split("/")[-1]
    name = "".join(ch for ch in name if ord(ch) >= 32 and ord(ch) != 127)
    name = name.strip()[:120].strip()
    if not name or set(name) <= {"."}:
        return "file"
    return name


_MIME_RE = re.compile(
    r"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+/[!#$%&'*+\-.^_`|~0-9A-Za-z]+$")


def clean_mime(raw_header):
    """Content-Type → token/token 形状（参数丢弃），不合法回落 octet-stream。"""
    mime = (raw_header or "").split(";")[0].strip().lower()
    if _MIME_RE.match(mime):
        return mime
    return "application/octet-stream"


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


def validate_text_optional(body):
    """image/file 消息的随附文字：可为空字符串或省略（null 也按空处理），上限仍 8000。"""
    text = body.get("text", "")
    if text is None:
        text = ""
    if not isinstance(text, str) or len(text) > TEXT_LIMIT:
        raise bad(f"text 须为不超过 {TEXT_LIMIT} 字符的字符串")
    return text


def parse_message_type_and_text(body):
    """解析 type（text|image|file，缺省 text）与随附 text，返回 (type, text)。"""
    mtype = body.get("type", "text")
    if mtype not in ("text", "image", "file"):
        raise bad("type 须为 text|image|file")
    if mtype == "text":
        return mtype, validate_text(body)
    return mtype, validate_text_optional(body)


def parse_attachment_ids(body, mtype):
    """解析 attachment_ids 形状（归属校验在挂载事务里做），返回 id 列表。"""
    ids = body.get("attachment_ids")
    if ids is None:
        ids = []
    if (not isinstance(ids, list) or len(ids) > ATTACH_MAX_PER_MESSAGE
            or not all(isinstance(i, str) and i for i in ids)
            or len(set(ids)) != len(ids)):
        raise bad(f"attachment_ids 须为最多 {ATTACH_MAX_PER_MESSAGE} 个不重复字符串的数组")
    if mtype in ("image", "file") and not ids:
        raise bad(f"type={mtype} 须带至少 1 个 attachment_id")
    return ids


def validate_and_mount_attachments(ids, uploader, device_id, message_id):
    """校验附件归属并挂到消息上。调用方须已持锁、已插入消息行、尚未 commit；
    校验失败抛 400，调用方回滚整个事务（消息与挂载同生共死）。

    uploader='device' 时附件 device_id 须与当前设备一致；uploader='admin'
    时附件 device_id 为空（管理上传不绑设备）。message_id 须为空（未被挂过）。
    """
    if not ids:
        return
    placeholders = ",".join("?" * len(ids))
    rows = STORE.db.execute(
        f"SELECT * FROM attachments WHERE id IN ({placeholders})", list(ids)
    ).fetchall()
    by_id = {r["id"]: r for r in rows}
    for att_id in ids:
        row = by_id.get(att_id)
        if (row is None or row["uploader"] != uploader
                or row["message_id"] is not None
                or ("deleted" in row.keys() and row["deleted"])
                or (uploader == "device" and row["device_id"] != device_id)):
            raise bad("attachment_ids 里有不存在、已被使用或不属于当前上传者的附件")
    cur = STORE.db.execute(
        f"UPDATE attachments SET message_id=? WHERE id IN ({placeholders}) "
        "AND message_id IS NULL",
        [message_id, *ids],
    )
    if cur.rowcount != len(ids):  # 持锁下不应发生；发生了就整事务回滚
        raise bad("attachment_ids 里有已被使用的附件")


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


def clean_topic_name(body):
    """话题名清洗：须为字符串，去控制字符、首尾空白，截 30 字符，非空。"""
    name = body.get("name")
    if not isinstance(name, str):
        raise bad("name 须为字符串")
    name = "".join(ch for ch in name if ord(ch) >= 32 and ord(ch) != 127)
    name = name.strip()[:TOPIC_NAME_LIMIT].strip()
    if not name:
        raise bad("话题名不能为空")
    return name


def parse_topic_id_value(value):
    """JSON body 里的 topic_id：缺省/null → 主对话；须为整数（bool 不算）。"""
    if value is None:
        return DEFAULT_TOPIC_ID
    if type(value) is not int or value < 1:
        raise bad("topic_id 须为正整数")
    return value


def topic_dict(row, work=None):
    result = {
        "id": row["id"],
        "name": row["name"],
        "created_at": row["created_at"],
        "updated_at": row["updated_at"],
        "message_count": row["message_count"],
        "last_message_at": row["last_message_at"],
    }
    if work is not None:
        result["work_state"] = work["state"]
        result["work_detail"] = work["detail"]
        result["work_since"] = work["since"]
    return result


def _short_detail(text, limit=90):
    line = (text or "").strip().splitlines()[0].strip() if (text or "").strip() else ""
    return line[:limit]


def expire_stale_tasks(now=None):
    """doing 任务超 1 小时没更新自动转 waiting 并注明，防看板挂旧卡。

    调用方须持锁。updated_at 刷新为当前时间防反复触发，注明不重复追加。
    返回转了几条。
    """
    now = time.time() if now is None else now
    rows = STORE.db.execute(
        "SELECT id, detail FROM tasks WHERE status='doing' "
        "AND updated_at<?", (now - TASK_STALE_SECONDS,)).fetchall()
    for row in rows:
        detail = row["detail"] or ""
        if TASK_STALE_NOTE not in detail:
            detail = (detail[:TASK_DETAIL_LIMIT - len(TASK_STALE_NOTE)]
                      + TASK_STALE_NOTE)
        STORE.db.execute(
            "UPDATE tasks SET status='waiting', detail=?, updated_at=? "
            "WHERE id=? AND status='doing'", (detail, now, row["id"]))
    # 第二阶段：已被自动转 waiting 的卡再过 1 小时仍无更新，
    # 说明多半已交付只是没人关卡，自动 done 防挂旧卡（dong 2026-12-29）。
    # 人工设的 waiting（无过期注明）永不自动关，真等确认不误关。
    stale_waiting = STORE.db.execute(
        "SELECT id, detail FROM tasks WHERE status='waiting' "
        "AND updated_at<? AND instr(detail,?)>0",
        (now - TASK_STALE_SECONDS, TASK_STALE_NOTE)).fetchall()
    for row in stale_waiting:
        detail = row["detail"] or ""
        if TASK_STALE_DONE_NOTE not in detail:
            detail = (detail[:TASK_DETAIL_LIMIT - len(TASK_STALE_DONE_NOTE)]
                      + TASK_STALE_DONE_NOTE)
        STORE.db.execute(
            "UPDATE tasks SET status='done', detail=?, updated_at=? "
            "WHERE id=? AND status='waiting'", (detail, now, row["id"]))
    if rows or stale_waiting:
        STORE.db.commit()
        STORE.bump_version()
    return len(rows) + len(stale_waiting)


def close_tasks_on_reply(topic_id, now):
    """正式回复发出后自动关该话题任务卡（dong 2026-12-29 治本）。

    口径（防误关真等确认）：doing 全关；waiting 只关带自动过期注明的
    （多半已交付没人关）；人工设的 waiting（回复是提问等 dong 确认的
    场景，worker 应先把卡设 waiting 再回复）保留。progress 不调用。
    调用方须持锁且在同一事务内，不单独 commit。返回关了几张。
    """
    rows = STORE.db.execute(
        "SELECT id, detail FROM tasks WHERE topic_id=? AND "
        "(status='doing' OR (status='waiting' AND instr(detail,?)>0))",
        (topic_id, TASK_STALE_NOTE)).fetchall()
    for row in rows:
        detail = row["detail"] or ""
        if TASK_AUTO_DONE_NOTE not in detail:
            detail = (detail[:TASK_DETAIL_LIMIT - len(TASK_AUTO_DONE_NOTE)]
                      + TASK_AUTO_DONE_NOTE)
        STORE.db.execute(
            "UPDATE tasks SET status='done', detail=?, updated_at=? "
            "WHERE id=?", (detail, now, row["id"]))
    return len(rows)


def work_state_for_topic(topic_id, device_id):
    """话题实时干活状态（v4）：doing/waiting/done/idle + 一句详情 + 起始时间。

    优先级：进行中任务 > 待处理用户消息（delivered/processing，详情取
    最新 progress）> 等确认任务 > 24 小时内刚完成的任务 > 空闲。
    doing 任务超 2 小时没更新不再报「干活中」，改报等确认并说明可能卡住，
    免得 worker 死了界面还一直显示在干活。调用方须持锁（RLock 可重入）。
    """
    now = time.time()
    expire_stale_tasks(now)
    db = STORE.db
    doing = db.execute(
        "SELECT * FROM tasks WHERE topic_id=? AND status='doing' "
        "ORDER BY updated_at DESC LIMIT 1", (topic_id,)).fetchone()
    if doing is not None:
        if now - doing["updated_at"] <= TASK_STALE_SECONDS:
            return {"state": "doing",
                    "detail": _short_detail(doing["detail"]) or doing["title"],
                    "since": doing["created_at"]}
        return {"state": "waiting",
                "detail": f"任务长时间没更新，可能卡住了：{doing['title']}",
                "since": doing["created_at"]}
    pending = db.execute(
        "SELECT * FROM messages WHERE topic_id=? AND role='user' "
        "AND status IN ('delivered','processing') "
        "AND (device_id IS NULL OR device_id=?) "
        "ORDER BY id DESC LIMIT 1", (topic_id, device_id)).fetchone()
    if pending is not None:
        progress = db.execute(
            "SELECT text FROM messages WHERE in_reply_to=? "
            "AND role='assistant' AND type='progress' "
            "ORDER BY id DESC LIMIT 1", (pending["id"],)).fetchone()
        if progress is not None and progress["text"].strip():
            detail = _short_detail(progress["text"])
        elif pending["status"] == "processing":
            detail = "正在处理你的消息"
        else:
            detail = "消息已送达，排队等处理"
        return {"state": "doing", "detail": detail,
                "since": pending["created_at"]}
    waiting = db.execute(
        "SELECT * FROM tasks WHERE topic_id=? AND status='waiting' "
        "ORDER BY updated_at DESC LIMIT 1", (topic_id,)).fetchone()
    if waiting is not None:
        return {"state": "waiting",
                "detail": _short_detail(waiting["detail"]) or waiting["title"],
                "since": waiting["created_at"]}
    done = db.execute(
        "SELECT * FROM tasks WHERE topic_id=? AND status='done' "
        "AND updated_at>=? ORDER BY updated_at DESC LIMIT 1",
        (topic_id, now - TASK_DONE_SHOW_SECONDS)).fetchone()
    if done is not None:
        return {"state": "done",
                "detail": _short_detail(done["detail"]) or done["title"],
                "since": done["created_at"]}
    return {"state": "idle", "detail": "", "since": None}


def task_dict(row):
    return {
        "id": row["id"],
        "topic_id": row["topic_id"],
        "topic_name": row["topic_name"],
        "title": row["title"],
        "detail": row["detail"],
        "status": row["status"],
        "created_at": row["created_at"],
        "updated_at": row["updated_at"],
    }


def fetch_tasks():
    """看板全量：进行中/等确认在前，已完成按最近更新，最多 100 条。须持锁。"""
    expire_stale_tasks()
    rows = STORE.db.execute(
        "SELECT tasks.*, topics.name AS topic_name FROM tasks "
        "LEFT JOIN topics ON topics.id=tasks.topic_id "
        "ORDER BY CASE tasks.status WHEN 'doing' THEN 0 "
        "WHEN 'waiting' THEN 1 ELSE 2 END, tasks.updated_at DESC "
        "LIMIT 100").fetchall()
    return [task_dict(r) for r in rows]


def clean_task_text(body, field, limit, required=False):
    value = body.get(field)
    if value is None:
        if required:
            raise bad(f"{field} 不能为空")
        return None
    if not isinstance(value, str):
        raise bad(f"{field} 须为字符串")
    value = "".join(ch for ch in value if ord(ch) >= 32 and ord(ch) != 127)
    value = value.strip()[:limit].strip()
    if required and not value:
        raise bad(f"{field} 不能为空")
    return value


USAGE_TEXT_LIMIT = 60  # 用量展示文本（重置时间/额度余量）清洗后截断


def clean_usage_percent(body, field, required=False):
    value = body.get(field)
    if value is None:
        if required:
            raise bad(f"{field} 不能为空")
        return None
    if type(value) is not int or not (0 <= value <= 100):
        raise bad(f"{field} 须为 0-100 的整数")
    return value


def clean_usage_text(body, field):
    value = body.get(field)
    if value is None:
        return ""
    if not isinstance(value, str):
        raise bad(f"{field} 须为字符串")
    value = "".join(ch for ch in value if ord(ch) >= 32 and ord(ch) != 127)
    return value.strip()[:USAGE_TEXT_LIMIT].strip()


def load_usage():
    """读 meta 里的用量快照；没写过或损坏返回 None。须持锁。"""
    raw = STORE.meta_get("usage_json")
    if not raw:
        return None
    try:
        data = json.loads(raw)
    except (ValueError, TypeError):
        return None
    return data if isinstance(data, dict) else None


# 话题列表/单个话题的统一查询：message_count 与 last_message_at 只统计
# 当前设备可见消息（与 GET /messages 可见范围一致，不泄漏他人消息量）。
_TOPIC_SELECT = (
    "SELECT t.id, t.name, t.created_at, t.updated_at, "
    "COUNT(m.id) AS message_count, MAX(m.created_at) AS last_message_at "
    "FROM topics t LEFT JOIN messages m ON m.topic_id=t.id "
    "AND (m.device_id IS NULL OR m.device_id=?) "
)


def fetch_topic(device_id, topic_id):
    """单个话题 dict（带可见消息计数），不存在返回 None。调用方须持锁。"""
    row = STORE.db.execute(
        _TOPIC_SELECT + "WHERE t.id=? GROUP BY t.id", (device_id, topic_id)
    ).fetchone()
    if row is None:
        return None
    return topic_dict(row, work_state_for_topic(topic_id, device_id))


def topic_exists(topic_id):
    """调用方须持锁。"""
    return STORE.db.execute(
        "SELECT 1 FROM topics WHERE id=?", (topic_id,)).fetchone() is not None


DEFAULT_TOPIC_NAME = "新话题"


def auto_topic_title(mtype, text):
    """首条消息生成简短话题名：取首行提炼截断；纯附件用占位名。"""
    cleaned = " ".join((text or "").split())
    cleaned = "".join(ch for ch in cleaned if ord(ch) >= 32 and ord(ch) != 127)
    cleaned = cleaned.strip(" \t，。！？、；：,.!?;:-—_~")
    if not cleaned:
        return "［图片］" if mtype == "image" else "［文件］" if mtype == "file" else DEFAULT_TOPIC_NAME
    # 长句在标点处收尾，读起来像标题；再截 16 字
    for sep in ("。", "！", "？", "；", "，", ",", ".", "!", "?"):
        idx = cleaned.find(sep)
        if 4 <= idx <= 20:
            cleaned = cleaned[:idx]
            break
    return cleaned[:16].strip() or DEFAULT_TOPIC_NAME


def maybe_auto_name_topic(topic_id, mtype, text, now):
    """首条用户消息后自动取名，只改一次。调用方须持锁、消息已 commit；
    失败静默（不拖住发送链路），保留默认名。"""
    if topic_id == DEFAULT_TOPIC_ID:
        return
    try:
        row = STORE.db.execute(
            "SELECT auto_name_pending FROM topics WHERE id=?",
            (topic_id,)).fetchone()
        if row is None or not row["auto_name_pending"]:
            return
        count = STORE.db.execute(
            "SELECT COUNT(*) AS c FROM messages "
            "WHERE topic_id=? AND role='user'", (topic_id,)).fetchone()["c"]
        if count != 1:
            # 不是首条（或已被处理）：清标记，之后不再自动改
            STORE.db.execute(
                "UPDATE topics SET auto_name_pending=0 WHERE id=?",
                (topic_id,))
            STORE.db.commit()
            return
        title = auto_topic_title(mtype, text)
        STORE.db.execute(
            "UPDATE topics SET name=?, auto_name_pending=0, updated_at=? "
            "WHERE id=? AND auto_name_pending=1", (title, now, topic_id))
        STORE.db.commit()
    except Exception:
        try:
            STORE.db.rollback()
        except Exception:
            pass


def touch_topic(topic_id, now):
    """新消息刷新话题 updated_at（列表排序用）。调用方须持锁、未 commit。"""
    STORE.db.execute(
        "UPDATE topics SET updated_at=? WHERE id=?", (now, topic_id))


class Handler(BaseHTTPRequestHandler):
    server_version = "muse-relay/4"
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

    def send_bytes(self, data, mime, filename, note=""):
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(data)))
        self.send_header(
            "Content-Disposition",
            "attachment; filename*=UTF-8''" + quote(filename, safe=""))
        self.end_headers()
        try:
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            pass
        path = urlparse(self.path).path
        log(f"{self.client_ip()} {self.command} {path} -> 200"
            + (f" {note}" if note else ""))

    def read_raw_body(self, limit):
        """附件 raw body 读取（与 64KB JSON 上限分开）：返回 bytes。

        无 Content-Length 411；空 body 400；超限 413（可承受范围内读掉已声明
        的 body 再回，避免连接复用错位；超大则断开连接）。
        """
        length = self.headers.get("Content-Length")
        if length is None:
            raise ApiError(411, "length_required", "附件上传须带 Content-Length")
        try:
            n = int(length)
        except ValueError:
            raise bad("Content-Length 不合法")
        if n < 0:
            raise bad("Content-Length 不合法")
        if n == 0:
            raise bad("附件内容为空")
        if n > limit:
            if n <= limit * 2:
                remaining = n
                while remaining > 0:
                    chunk = self.rfile.read(min(remaining, 1024 * 1024))
                    if not chunk:
                        break
                    remaining -= len(chunk)
            else:
                self.close_connection = True
            raise ApiError(413, "body_too_large",
                           f"附件超过 {limit // (1024 * 1024)}MB 上限")
        data = self.rfile.read(n)
        if len(data) != n:
            raise bad("附件内容不完整")
        return data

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

    def do_PATCH(self):
        self.dispatch("PATCH")

    def do_DELETE(self):
        self.dispatch("DELETE")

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
            ("POST", "/attachments"): lambda: self.h_upload_attachment(admin=False),
            ("POST", "/admin/attachments"): lambda: self.h_upload_attachment(admin=True),
            ("GET", "/topics"): lambda: self.h_list_topics(),
            ("POST", "/topics"): lambda: self.h_create_topic(),
            ("GET", "/search"): lambda: self.h_search(query),
            ("GET", "/device/status"): lambda: self.h_device_status(),
            ("GET", "/device/storage"): lambda: self.h_device_storage(),
            ("POST", "/device/storage/cleanup"): lambda: self.h_storage_cleanup(),
            ("GET", "/tasks"): lambda: self.h_list_tasks(admin=False),
            ("POST", "/tasks/cleanup-done"): lambda: self.h_cleanup_done_tasks(),
            ("GET", "/admin/tasks"): lambda: self.h_list_tasks(admin=True),
            ("POST", "/admin/tasks"): lambda: self.h_admin_create_task(),
            ("GET", "/usage"): lambda: self.h_get_usage(admin=False),
            ("GET", "/admin/usage"): lambda: self.h_get_usage(admin=True),
            ("POST", "/admin/usage"): lambda: self.h_admin_set_usage(),
            ("POST", "/logs"): lambda: self.h_post_log(),
            ("GET", "/admin/logs"): lambda: self.h_admin_logs(query),
        }
        # 带 id 的下载端点：/attachments/{id}、/admin/attachments/{id}
        attach_match = re.fullmatch(r"/(admin/)?attachments/([^/]+)", path)
        topic_match = re.fullmatch(r"/topics/([0-9]+)", path)
        task_match = re.fullmatch(r"/admin/tasks/([0-9]+)", path)
        device_task_match = re.fullmatch(r"/tasks/([0-9]+)", path)
        try:
            if not LIMITER.allow(("global", self.client_ip()), *GLOBAL_RATE):
                raise ApiError(429, "rate_limited", "请求过于频繁，请稍后再试")
            handler = routes.get((method, path))
            if handler is None and topic_match is not None:
                topic_id = int(topic_match.group(1))
                if method == "PATCH":
                    handler = lambda: self.h_rename_topic(topic_id)
                elif method == "DELETE":
                    handler = lambda: self.h_delete_topic(topic_id)
                else:
                    raise ApiError(405, "method_not_allowed", "方法不允许")
            if handler is None and task_match is not None:
                if method != "POST":
                    raise ApiError(405, "method_not_allowed", "方法不允许")
                task_id = int(task_match.group(1))
                handler = lambda: self.h_admin_update_task(task_id)
            if handler is None and device_task_match is not None:
                if method != "DELETE":
                    raise ApiError(405, "method_not_allowed", "方法不允许")
                task_id = int(device_task_match.group(1))
                handler = lambda: self.h_delete_task(task_id)
            if handler is None and attach_match is not None:
                if method != "GET":
                    raise ApiError(405, "method_not_allowed", "方法不允许")
                admin = attach_match.group(1) is not None
                att_id = attach_match.group(2)
                handler = lambda: self.h_download_attachment(admin, att_id)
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


    # ---- 端点：附件 ----
    def _cleanup_orphan_attachments(self):
        """上传时顺手清理超过 24 小时未挂消息的孤儿附件（删行+删文件）。

        清理失败不影响本次上传。调用方不持锁。
        """
        cutoff = time.time() - ORPHAN_TTL
        try:
            with STORE.lock:
                rows = STORE.db.execute(
                    "SELECT id FROM attachments WHERE message_id IS NULL "
                    "AND created_at<?", (cutoff,),
                ).fetchall()
                if not rows:
                    return
                ids = [r["id"] for r in rows]
                placeholders = ",".join("?" * len(ids))
                STORE.db.execute(
                    f"DELETE FROM attachments WHERE id IN ({placeholders})", ids)
                STORE.db.commit()
            for att_id in ids:
                try:
                    os.unlink(os.path.join(STORE.attach_dir, att_id))
                except OSError:
                    pass
            log(f"cleaned {len(ids)} orphan attachments")
        except Exception as e:
            log(f"orphan attachment cleanup failed: {type(e).__name__}: {e}")

    def h_upload_attachment(self, admin):
        # 鉴权在读 body 前：失败时断开连接，避免未读的 raw body 污染连接复用
        try:
            device = None if admin else self.require_device()
            if admin:
                self.require_admin()
        except ApiError:
            self.close_connection = True
            raise
        data = self.read_raw_body(ATTACH_LIMIT)
        filename = clean_filename(self.headers.get("X-Filename", ""))
        mime = clean_mime(self.headers.get("Content-Type", ""))
        self._cleanup_orphan_attachments()
        att_id = uuid.uuid4().hex
        digest = hashlib.sha256(data).hexdigest()
        now = time.time()
        os.makedirs(STORE.attach_dir, exist_ok=True)
        # 磁盘文件名只用附件 id，原始文件名永不进路径（防穿越）
        file_path = os.path.join(STORE.attach_dir, att_id)
        with open(file_path, "wb") as f:
            f.write(data)
        try:
            with STORE.lock:
                STORE.db.execute(
                    "INSERT INTO attachments(id,message_id,uploader,device_id,"
                    "filename,mime,size,sha256,created_at) "
                    "VALUES(?,NULL,?,?,?,?,?,?,?)",
                    (att_id, "admin" if admin else "device",
                     None if admin else device["id"],
                     filename, mime, len(data), digest, now),
                )
                STORE.db.commit()
        except Exception:
            try:
                os.unlink(file_path)
            except OSError:
                pass
            raise
        self.send_json(200, {"attachment": {
            "id": att_id, "filename": filename, "mime": mime,
            "size": len(data), "sha256": digest, "deleted": False,
        }}, note=f"attachment={att_id} size={len(data)}")

    def h_download_attachment(self, admin, att_id):
        if admin:
            self.require_admin()
        else:
            self.require_device()
        # id 路径段只接受 hex 形状，其余一律 404（不进文件系统路径拼接）
        if not re.fullmatch(r"[0-9a-f]+", att_id):
            raise ApiError(404, "not_found", "附件不存在")
        with STORE.lock:
            row = STORE.db.execute(
                "SELECT * FROM attachments WHERE id=?", (att_id,)
            ).fetchone()
        if row is None:
            raise ApiError(404, "not_found", "附件不存在")
        if "deleted" in row.keys() and row["deleted"]:
            raise ApiError(410, "gone", "附件文件已被清理")
        try:
            with open(os.path.join(STORE.attach_dir, att_id), "rb") as f:
                data = f.read()
        except OSError:
            raise ApiError(404, "not_found", "附件不存在")
        self.send_bytes(data, row["mime"], row["filename"],
                        note=f"attachment={att_id} size={len(data)}")

    # ---- 端点：消息 ----
    def _fetch_messages(self, after_id, limit, device_id, updated_since=None,
                        topic_id=None):
        """after_id 之后、当前设备可见的消息；updated_since 非空时并入该时刻后
        状态变化过的旧消息（poll 被状态变化唤醒时，App 靠 id 合并能看到
        processing/replied）。

        可见范围（v2 收紧）：device_id 为空（assistant 主动消息/旧历史回复）
        或等于当前设备；别的设备的消息与定向回复一律不返回。
        """
        visible = "(device_id IS NULL OR device_id=?)"
        # v3：topic_id 为空返回全部话题（旧 App 兼容）；带值按话题过滤。
        # 不存在的话题自然返回空（删话题与拉取竞态时 App 不报错）。
        topic_clause = " AND topic_id=?" if topic_id is not None else ""
        topic_args = (topic_id,) if topic_id is not None else ()
        with STORE.lock:
            if updated_since is None:
                rows = STORE.db.execute(
                    f"SELECT * FROM messages WHERE {visible}{topic_clause} AND id>? "
                    "ORDER BY id ASC LIMIT ?",
                    (device_id, *topic_args, after_id, limit),
                ).fetchall()
            else:
                rows = STORE.db.execute(
                    f"SELECT * FROM messages WHERE {visible}{topic_clause} "
                    "AND (id>? OR updated_at>?) ORDER BY id ASC LIMIT ?",
                    (device_id, *topic_args, after_id, updated_since, limit),
                ).fetchall()
            messages = msg_dicts(rows)
        # latest_id 只推进到本批最后一条可见消息，避免 limit 截断时跳过
        # 未返回的可见消息；空批保持 after_id（不可见消息不推进游标，
        # 之后有可见消息时仍能以 id>? 查到）。
        latest_id = messages[-1]["id"] if messages else after_id
        return {"messages": messages, "latest_id": latest_id}

    def _existing_by_client_id(self, client_id):
        with STORE.lock:
            existing = STORE.db.execute(
                "SELECT * FROM messages WHERE client_id=?", (client_id,)
            ).fetchone()
            if existing is None:
                return None
            return {"message": msg_dict_one(existing)}

    def _query_topic_id(self, query):
        """query 里的可选 topic_id：缺省返回 None（全部话题）。"""
        raw = query.get("topic_id")
        if raw is None or raw == "":
            return None
        topic_id = parse_int(raw, None, "topic_id")
        if topic_id is None or topic_id < 1:
            raise bad("topic_id 须为正整数")
        return topic_id

    def h_post_message(self):
        device = self.require_device()
        body = self.read_body()
        client_id = body.get("client_id")
        if not isinstance(client_id, str) or not (1 <= len(client_id) <= 128):
            raise bad("client_id 须为 1..128 字符字符串")
        # client_id 幂等优先：已有消息直接返回（带附件），不重复校验/挂载
        # （重发时 attachment_ids 已挂在原消息上，再校验必然误报 400）。
        dup = self._existing_by_client_id(client_id)
        if dup is not None:
            self.send_json(200, dup, note=f"id={dup['message']['id']} dup")
            return
        mtype, text = parse_message_type_and_text(body)
        attachment_ids = parse_attachment_ids(body, mtype)
        topic_id = parse_topic_id_value(body.get("topic_id"))
        now = time.time()
        with STORE.lock:
            # 并发重发时另一请求可能已建好：锁内再查一次，仍幂等优先
            existing = STORE.db.execute(
                "SELECT * FROM messages WHERE client_id=?", (client_id,)
            ).fetchone()
            if existing is not None:
                dup = {"message": msg_dict_one(existing)}
            else:
                dup = None
                if not topic_exists(topic_id):
                    raise bad("topic_id 指向的话题不存在")
                try:
                    cur = STORE.db.execute(
                        "INSERT INTO messages(client_id,device_id,topic_id,role,type,"
                        "text,status,in_reply_to,created_at,updated_at) "
                        "VALUES(?,?,?,'user',?,?,'delivered',NULL,?,?)",
                        (client_id, device["id"], topic_id, mtype, text, now, now),
                    )
                    touch_topic(topic_id, now)
                    msg_id = cur.lastrowid
                    # 挂载与建消息同一事务：附件校验失败整单回滚
                    validate_and_mount_attachments(
                        attachment_ids, "device", device["id"], msg_id)
                    STORE.db.commit()
                except Exception:
                    STORE.db.rollback()
                    raise
                row = STORE.db.execute(
                    "SELECT * FROM messages WHERE id=?", (msg_id,)).fetchone()
                result = {"message": msg_dict_one(row)}
                maybe_auto_name_topic(topic_id, mtype, text, now)
                STORE.bump_version()
        if dup is not None:
            self.send_json(200, dup, note=f"id={dup['message']['id']} dup")
            return
        self.send_json(200, result,
                       note=f"id={msg_id} topic={topic_id} type={mtype} "
                            f"len={len(text)} attachments={len(attachment_ids)}")

    def h_get_messages(self, query):
        device = self.require_device()
        after_id = parse_int(query.get("after_id"), 0, "after_id")
        if after_id < 0:
            raise bad("after_id 不能为负")
        limit = parse_int(query.get("limit"), 100, "limit")
        limit = max(1, min(200, limit))
        topic_id = self._query_topic_id(query)
        self.send_json(200, self._fetch_messages(
            after_id, limit, device["id"], topic_id=topic_id))

    def h_poll(self, query):
        device = self.require_device()
        after_id = parse_int(query.get("after_id"), 0, "after_id")
        if after_id < 0:
            raise bad("after_id 不能为负")
        timeout = parse_timeout(query.get("timeout"), 25)
        topic_id = self._query_topic_id(query)
        wait_start = time.time()
        deadline = wait_start + timeout
        with STORE.cond:
            seen_version = STORE.version
        first = True
        while True:
            # 首查只看 after_id 之后的新消息；被唤醒后并入等待期间状态
            # 变化过的旧消息（id 合并，能看到 processing/replied）。
            result = self._fetch_messages(
                after_id, 200, device["id"],
                updated_since=None if first else wait_start, topic_id=topic_id)
            first = False
            if result["messages"] or time.time() >= deadline:
                break
            with STORE.cond:
                while STORE.version == seen_version:
                    remaining = deadline - time.time()
                    if remaining <= 0:
                        break
                    STORE.cond.wait(remaining)
                seen_version = STORE.version
            # 被别的设备（不可见）消息唤醒时过滤结果为空：继续等到
            # 有可见消息或超时，不提前空返回让 App 忙轮询。
        self.send_json(200, result, note=f"poll n={len(result['messages'])}")

    # ---- 端点：话题 / 搜索 / 设备状态（v3） ----
    def h_list_topics(self):
        device = self.require_device()
        with STORE.lock:
            rows = STORE.db.execute(
                _TOPIC_SELECT
                + "GROUP BY t.id ORDER BY (t.id=1) DESC, "
                  "COALESCE(MAX(m.created_at), t.updated_at) DESC, t.id DESC",
                (device["id"],),
            ).fetchall()
            topics = [topic_dict(r, work_state_for_topic(r["id"], device["id"]))
                      for r in rows]
        self.send_json(200, {"topics": topics}, note=f"topics={len(topics)}")

    def h_create_topic(self):
        device = self.require_device()
        body = self.read_body()
        raw_name = body.get("name")
        if raw_name is None or (isinstance(raw_name, str)
                                and not raw_name.strip()):
            name = DEFAULT_TOPIC_NAME
        else:
            name = clean_topic_name(body)
        auto_pending = 1 if name == DEFAULT_TOPIC_NAME else 0
        now = time.time()
        with STORE.lock:
            count = STORE.db.execute(
                "SELECT COUNT(*) AS c FROM topics").fetchone()["c"]
            if count >= TOPIC_MAX:
                raise bad(f"话题数已达上限 {TOPIC_MAX}，请先删除不用的话题")
            cur = STORE.db.execute(
                "INSERT INTO topics(name,created_at,updated_at,auto_name_pending) "
                "VALUES(?,?,?,?)", (name, now, now, auto_pending))
            topic_id = cur.lastrowid
            STORE.db.commit()
            topic = fetch_topic(device["id"], topic_id)
            STORE.bump_version()
        self.send_json(200, {"topic": topic}, note=f"topic={topic_id}")

    def h_rename_topic(self, topic_id):
        device = self.require_device()
        body = self.read_body()
        name = clean_topic_name(body)
        now = time.time()
        with STORE.lock:
            if not topic_exists(topic_id):
                raise ApiError(404, "not_found", "话题不存在")
            STORE.db.execute(
                "UPDATE topics SET name=?, auto_name_pending=0, updated_at=? "
                "WHERE id=?", (name, now, topic_id))
            STORE.db.commit()
            topic = fetch_topic(device["id"], topic_id)
            STORE.bump_version()
        self.send_json(200, {"topic": topic}, note=f"topic={topic_id}")

    def h_delete_topic(self, topic_id):
        self.require_device()
        self.read_body()  # 允许空 body；坏 JSON/超限照常报错
        if topic_id == DEFAULT_TOPIC_ID:
            raise bad("主对话不能删除")
        with STORE.lock:
            if not topic_exists(topic_id):
                raise ApiError(404, "not_found", "话题不存在")
            att_ids = [r["id"] for r in STORE.db.execute(
                "SELECT a.id FROM attachments a JOIN messages m "
                "ON a.message_id=m.id WHERE m.topic_id=?", (topic_id,))]
            try:
                if att_ids:
                    placeholders = ",".join("?" * len(att_ids))
                    STORE.db.execute(
                        f"DELETE FROM attachments WHERE id IN ({placeholders})",
                        att_ids)
                # 解除引用后删消息（同话题 reply 引用、及任何跨话题残留引用）
                STORE.db.execute(
                    "UPDATE messages SET in_reply_to=NULL WHERE in_reply_to IN "
                    "(SELECT id FROM messages WHERE topic_id=?)", (topic_id,))
                STORE.db.execute(
                    "DELETE FROM tasks WHERE topic_id=?", (topic_id,))
                cur = STORE.db.execute(
                    "DELETE FROM messages WHERE topic_id=?", (topic_id,))
                deleted = cur.rowcount
                STORE.db.execute("DELETE FROM topics WHERE id=?", (topic_id,))
                STORE.db.commit()
            except Exception:
                STORE.db.rollback()
                raise
            STORE.bump_version()
        # 附件文件在 DB 提交后删；删失败只留孤儿文件，不回滚已删话题
        for att_id in att_ids:
            try:
                os.unlink(os.path.join(STORE.attach_dir, att_id))
            except OSError:
                pass
        self.send_json(200, {"ok": True},
                       note=f"topic={topic_id} deleted_messages={deleted} "
                            f"deleted_attachments={len(att_ids)}")

    # ---- 端点：任务看板（v4） ----
    def h_list_tasks(self, admin):
        if admin:
            self.require_admin()
        else:
            self.require_device()
        with STORE.lock:
            tasks = fetch_tasks()
        self.send_json(200, {"tasks": tasks}, note=f"tasks={len(tasks)}")

    def h_cleanup_done_tasks(self):
        # 设备端清理已完成卡片：只删 status='done'，doing/waiting 不动。
        self.require_device()
        with STORE.lock:
            cur = STORE.db.execute(
                "DELETE FROM tasks WHERE status='done'")
            deleted = cur.rowcount
            STORE.db.commit()
            if deleted:
                STORE.bump_version()
        self.send_json(200, {"ok": True, "deleted_count": deleted},
                       note=f"tasks_cleanup_done={deleted}")

    def h_delete_task(self, task_id):
        # 设备端左滑删除单张卡：只删指定 id，任何状态可删。
        self.require_device()
        with STORE.lock:
            cur = STORE.db.execute(
                "DELETE FROM tasks WHERE id=?", (task_id,))
            deleted = cur.rowcount
            if not deleted:
                raise ApiError(404, "not_found", "任务不存在或已被删除")
            STORE.db.commit()
            STORE.bump_version()
        self.send_json(200, {"ok": True, "deleted_id": task_id},
                       note=f"task_deleted={task_id}")

    def h_admin_create_task(self):
        self.require_admin()
        body = self.read_body()
        topic_id = parse_topic_id_value(body.get("topic_id"))
        title = clean_task_text(body, "title", TASK_TITLE_LIMIT, required=True)
        detail = clean_task_text(body, "detail", TASK_DETAIL_LIMIT) or ""
        status = body.get("status") or "doing"
        if status not in TASK_STATUSES:
            raise bad("status 须为 doing/waiting/done")
        now = time.time()
        with STORE.lock:
            if not topic_exists(topic_id):
                raise bad("topic_id 指向的话题不存在")
            # 同话题同标题未完成卡去重：更新旧卡不新建（dong 2026-12-29，
            # 防同一活建两张卡、关一张挂一张）。
            existing = STORE.db.execute(
                "SELECT id FROM tasks WHERE topic_id=? AND title=? "
                "AND status IN ('doing','waiting') "
                "ORDER BY updated_at DESC LIMIT 1",
                (topic_id, title)).fetchone()
            if existing is not None:
                task_id = existing["id"]
                STORE.db.execute(
                    "UPDATE tasks SET detail=?, status=?, updated_at=? "
                    "WHERE id=?", (detail, status, now, task_id))
            else:
                cur = STORE.db.execute(
                    "INSERT INTO tasks(topic_id,title,detail,status,"
                    "created_at,updated_at) VALUES(?,?,?,?,?,?)",
                    (topic_id, title, detail, status, now, now))
                task_id = cur.lastrowid
            STORE.db.commit()
            row = STORE.db.execute(
                "SELECT tasks.*, topics.name AS topic_name FROM tasks "
                "LEFT JOIN topics ON topics.id=tasks.topic_id "
                "WHERE tasks.id=?", (task_id,)).fetchone()
            STORE.bump_version()
        self.send_json(200, {"task": task_dict(row)},
                       note=f"task={task_id} topic={topic_id} status={status}")

    def h_admin_update_task(self, task_id):
        self.require_admin()
        body = self.read_body()
        title = clean_task_text(body, "title", TASK_TITLE_LIMIT)
        detail = clean_task_text(body, "detail", TASK_DETAIL_LIMIT)
        status = body.get("status")
        if status is not None and status not in TASK_STATUSES:
            raise bad("status 须为 doing/waiting/done")
        if title is None and detail is None and status is None:
            raise bad("title/detail/status 至少给一个")
        if title is not None and not title:
            raise bad("title 不能为空")
        now = time.time()
        with STORE.lock:
            row = STORE.db.execute(
                "SELECT * FROM tasks WHERE id=?", (task_id,)).fetchone()
            if row is None:
                raise ApiError(404, "not_found", "任务不存在")
            STORE.db.execute(
                "UPDATE tasks SET title=?, detail=?, status=?, "
                "updated_at=? WHERE id=?",
                (title if title is not None else row["title"],
                 detail if detail is not None else row["detail"],
                 status if status is not None else row["status"],
                 now, task_id))
            STORE.db.commit()
            row = STORE.db.execute(
                "SELECT tasks.*, topics.name AS topic_name FROM tasks "
                "LEFT JOIN topics ON topics.id=tasks.topic_id "
                "WHERE tasks.id=?", (task_id,)).fetchone()
            STORE.bump_version()
        self.send_json(200, {"task": task_dict(row)},
                       note=f"task={task_id} status={row['status']}")

    # ---- 端点：用量快照（v5） ----
    def h_get_usage(self, admin):
        if admin:
            self.require_admin()
        else:
            self.require_device()
        with STORE.lock:
            usage = load_usage()
        self.send_json(200, {"usage": usage},
                       note="usage=1" if usage else "usage=0")

    def h_admin_set_usage(self):
        self.require_admin()
        body = self.read_body()
        usage = {
            "weekly_used_percent": clean_usage_percent(
                body, "weekly_used_percent", required=True),
            "weekly_reset_text": clean_usage_text(body, "weekly_reset_text"),
            "extra_used_percent": clean_usage_percent(
                body, "extra_used_percent"),
            "extra_left_text": clean_usage_text(body, "extra_left_text"),
            "updated_at": time.time(),
        }
        with STORE.lock:
            STORE.meta_set("usage_json", json.dumps(usage, ensure_ascii=False))
            STORE.bump_version()
        self.send_json(200, {"usage": usage},
                       note=f"usage_weekly={usage['weekly_used_percent']}")

    def h_search(self, query):
        device = self.require_device()
        q = query.get("q", "")
        q = "".join(ch for ch in q if ord(ch) >= 32 and ord(ch) != 127)
        q = q.strip()[:SEARCH_Q_LIMIT].strip()
        if not q:
            raise bad("q 不能为空")
        # LIKE 通配符转义：用户输入的 %/_/\ 按字面匹配
        pattern = "%" + q.replace("\\", "\\\\").replace("%", "\\%") \
            .replace("_", "\\_") + "%"
        with STORE.lock:
            rows = STORE.db.execute(
                "SELECT * FROM messages WHERE (device_id IS NULL OR device_id=?) "
                "AND text LIKE ? ESCAPE '\\' ORDER BY id DESC LIMIT ?",
                (device["id"], pattern, SEARCH_LIMIT),
            ).fetchall()
            messages = msg_dicts(rows)
        # 日志只记结果数，不记关键词正文
        self.send_json(200, {"messages": messages},
                       note=f"search n={len(messages)}")

    def h_device_status(self):
        device = self.require_device()
        STORE.reclaim_stale_processing()
        now = time.time()
        with STORE.lock:
            pending = STORE.db.execute(
                "SELECT COUNT(*) AS c FROM messages WHERE role='user' "
                "AND status='delivered' AND device_id=?", (device["id"],)
            ).fetchone()["c"]
            processing = STORE.db.execute(
                "SELECT COUNT(*) AS c FROM messages WHERE role='user' "
                "AND status='processing' AND device_id=?", (device["id"],)
            ).fetchone()["c"]
            hb_raw = STORE.meta_get("last_heartbeat_at")
            wake_pending = STORE.meta_get("wake_pending", "0") == "1"
        last_hb = float(hb_raw) if hb_raw else None
        wake = bool(wake_pending and last_hb is not None
                    and now - last_hb <= WAKE_WINDOW)
        self.send_json(200, {
            "pending": pending,
            "processing": processing,
            "last_heartbeat_at": last_hb,
            "wake": wake,
            "server_time": now,
        })

    def h_device_storage(self):
        # VPS 附件占用（全局统计，不分设备）：只数文件还在的附件
        # （deleted=0）；old 指创建时间超过 30 天。只读，不触发任何清理。
        self.require_device()
        cutoff = time.time() - STORAGE_OLD_DAYS * 86400
        with STORE.lock:
            row = STORE.db.execute(
                "SELECT COUNT(*) AS c, COALESCE(SUM(size),0) AS bytes, "
                "COALESCE(SUM(created_at<?),0) AS old_c, "
                "COALESCE(SUM(CASE WHEN created_at<? THEN size ELSE 0 END),0) "
                "AS old_bytes FROM attachments WHERE deleted=0",
                (cutoff, cutoff),
            ).fetchone()
        self.send_json(200, {
            "attachment_count": row["c"],
            "total_bytes": row["bytes"],
            "old_count": row["old_c"],
            "old_bytes": row["old_bytes"],
        })

    def h_storage_cleanup(self):
        # 手动清理附件文件：消息与附件记录保留（标记 deleted，
        # 下载 410），只删磁盘文件。两种模式：{days:N} 只删超过
        # N 天的（N 下限 7 防误删近期）；{all:true} 主动清理全部
        # 附件（含刚发的，App 侧删前二次确认）。挂消息附件不自动
        # 删，清理只能由本端点触发；孤儿附件 24 小时规则不变。
        self.require_device()
        body = self.read_body()
        clean_all = body.get("all", False)
        if type(clean_all) is not bool:
            raise bad("all 须为布尔值")
        days = body.get("days", STORAGE_OLD_DAYS)
        if not clean_all and (type(days) is not int
                              or days < CLEANUP_MIN_DAYS or days > 3650):
            raise bad(f"days 须为 {CLEANUP_MIN_DAYS}..3650 的整数")
        now = time.time()
        with STORE.lock:
            if clean_all:
                rows = STORE.db.execute(
                    "SELECT id, size, message_id FROM attachments "
                    "WHERE deleted=0").fetchall()
            else:
                rows = STORE.db.execute(
                    "SELECT id, size, message_id FROM attachments "
                    "WHERE deleted=0 AND created_at<?",
                    (now - days * 86400,)).fetchall()
            att_ids = [r["id"] for r in rows]
            freed = sum(r["size"] for r in rows)
            msg_ids = sorted({r["message_id"] for r in rows
                              if r["message_id"] is not None})
            try:
                if att_ids:
                    placeholders = ",".join("?" * len(att_ids))
                    STORE.db.execute(
                        f"UPDATE attachments SET deleted=1 "
                        f"WHERE id IN ({placeholders})", att_ids)
                if msg_ids:
                    # 刷新消息 updated_at，poll 能把 deleted 标记推给 App
                    placeholders = ",".join("?" * len(msg_ids))
                    STORE.db.execute(
                        f"UPDATE messages SET updated_at=? "
                        f"WHERE id IN ({placeholders})", [now, *msg_ids])
                STORE.db.commit()
            except Exception:
                STORE.db.rollback()
                raise
            if att_ids:
                STORE.bump_version()
        for att_id in att_ids:
            try:
                os.unlink(os.path.join(STORE.attach_dir, att_id))
            except OSError:
                pass  # 文件已不在也算清理完成（记录已标记）
        self.send_json(200, {"deleted_count": len(att_ids),
                             "freed_bytes": freed},
                       note=f"storage_cleanup all={int(clean_all)} days={days} "
                            f"deleted={len(att_ids)} freed={freed}")

    # ---- 端点：App 远程日志（原 app/relay 副本功能，v3 并入） ----
    def h_post_log(self):
        device = self.require_device()
        body = self.read_body()
        level = body.get("level") or "info"
        event = body.get("event") or ""
        message = body.get("message") or ""
        if level not in ("info", "warn", "error"):
            raise bad("level 不合法")
        if not isinstance(event, str) or not event or len(event) > 100:
            raise bad("event 须为不超过 100 字符的字符串")
        if not isinstance(message, str):
            raise bad("message 须为字符串")
        message = message[:2000]
        now = time.time()
        with STORE.lock:
            STORE.db.execute(
                "INSERT INTO app_logs(device_id,level,event,message,created_at)"
                " VALUES(?,?,?,?,?)",
                (device["id"], level, event, message, now))
            STORE.db.execute(
                "DELETE FROM app_logs WHERE created_at < ?", (now - 7 * 86400,))
            STORE.db.execute(
                "DELETE FROM app_logs WHERE id NOT IN"
                " (SELECT id FROM app_logs ORDER BY id DESC LIMIT 5000)")
            STORE.db.commit()
        self.send_json(200, {"ok": True})

    def h_admin_logs(self, query):
        self.require_admin()
        limit = parse_int(query.get("limit"), 100, "limit")
        limit = max(1, min(500, limit))
        with STORE.lock:
            rows = STORE.db.execute(
                "SELECT * FROM app_logs ORDER BY id DESC LIMIT ?",
                (limit,)).fetchall()
        logs = [{
            "id": r["id"], "device_id": r["device_id"], "level": r["level"],
            "event": r["event"], "message": r["message"],
            "created_at": r["created_at"],
        } for r in reversed(rows)]
        self.send_json(200, {"logs": logs})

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
        STORE.reclaim_stale_processing()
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
        STORE.reclaim_stale_processing()
        with STORE.lock:
            rows = STORE.db.execute(
                "SELECT messages.*, topics.name AS topic_name FROM messages "
                "LEFT JOIN topics ON topics.id=messages.topic_id "
                "WHERE messages.role='user' AND messages.status='delivered' "
                "AND NOT EXISTS (SELECT 1 FROM messages r "
                "WHERE r.in_reply_to=messages.id AND r.role='assistant' "
                "AND r.type!='progress') "
                "ORDER BY messages.id ASC"
            ).fetchall()
            return msg_dicts(rows)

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
                    "WHERE id=? AND role='user' AND status='delivered' "
                    "AND NOT EXISTS (SELECT 1 FROM messages r "
                    "WHERE r.in_reply_to=messages.id AND r.role='assistant' "
                    "AND r.type!='progress')",
                    (now, msg_id),
                )
                if cur.rowcount:
                    claimed.append(msg_id)
            STORE.db.commit()
            if claimed:
                STORE.bump_version()
        self.send_json(200, {"claimed": claimed}, note=f"claimed={claimed}")

    def _admin_create_assistant(self, kind):
        """kind='reply'：type 可 text|image|file、可带附件，置原消息 replied；
        kind='progress'：纯文字进度，不改原消息状态。"""
        body = self.read_body()
        if kind == "progress":
            mtype, text, attachment_ids = "progress", validate_text(body), []
        else:
            mtype, text = parse_message_type_and_text(body)
            attachment_ids = parse_attachment_ids(body, mtype)
        in_reply_to = body.get("in_reply_to")
        if in_reply_to is not None and type(in_reply_to) is not int:
            raise bad("in_reply_to 须为整数或 null")
        # v3：主动消息可带 topic_id（缺省主对话）；回复/进度继承原消息话题，
        # 显式 topic_id 与原话题不一致时拒绝（防回错话题）。
        requested_topic_id = (parse_topic_id_value(body.get("topic_id"))
                              if body.get("topic_id") is not None else None)
        now = time.time()
        with STORE.lock:
            # 定向可见：回复/进度继承原消息 device_id，只有那台设备看得到；
            # 主动消息（in_reply_to 为空）device_id 保持空、所有设备可见。
            target_device_id = None
            if in_reply_to is not None:
                orig = STORE.db.execute(
                    "SELECT id, device_id, topic_id FROM messages WHERE id=?",
                    (in_reply_to,)
                ).fetchone()
                if orig is None:
                    raise ApiError(404, "not_found", "in_reply_to 指向的消息不存在")
                target_device_id = orig["device_id"]
                topic_id = orig["topic_id"]
                if kind == "reply" and not body.get("force"):
                    dup = STORE.db.execute(
                        "SELECT id FROM messages WHERE in_reply_to=? "
                        "AND role='assistant' AND type!='progress' "
                        "ORDER BY id ASC LIMIT 1", (in_reply_to,)).fetchone()
                    if dup is not None:
                        raise ApiError(409, "duplicate_reply",
                                       f"该消息已有回复 id={dup['id']}，"
                                       "不要重复回复；确需再发一条用 force 或主动消息")
                if requested_topic_id is not None and requested_topic_id != topic_id:
                    raise bad("topic_id 与原消息话题不一致，回复须留在原话题")
            else:
                topic_id = (requested_topic_id if requested_topic_id is not None
                            else DEFAULT_TOPIC_ID)
                if not topic_exists(topic_id):
                    raise bad("topic_id 指向的话题不存在")
            try:
                cur = STORE.db.execute(
                    "INSERT INTO messages(client_id,device_id,topic_id,role,type,"
                    "text,status,in_reply_to,created_at,updated_at) "
                    "VALUES(NULL,?,?, 'assistant',?,?,'sent',?,?,?)",
                    (target_device_id, topic_id, mtype, text, in_reply_to, now, now),
                )
                touch_topic(topic_id, now)
                msg_id = cur.lastrowid
                # 挂载与建消息同一事务：附件校验失败整单回滚
                validate_and_mount_attachments(
                    attachment_ids, "admin", None, msg_id)
                if kind == "reply" and in_reply_to is not None:
                    STORE.db.execute(
                        "UPDATE messages SET status='replied', updated_at=? "
                        "WHERE id=? AND role='user'",
                        (now, in_reply_to),
                    )
                elif kind == "progress" and in_reply_to is not None:
                    # progress 是 worker 还活着的心跳：刷新原消息 updated_at，
                    # 避免长任务被 processing 超时回收误伤。
                    STORE.db.execute(
                        "UPDATE messages SET updated_at=? "
                        "WHERE id=? AND role='user' AND status='processing'",
                        (now, in_reply_to),
                    )
                if kind == "progress":
                    # 看板同步：该话题进行中任务的详情跟最新进度走，
                    # dong 看看板就知道做到哪，不用翻聊天。
                    STORE.db.execute(
                        "UPDATE tasks SET detail=?, updated_at=? WHERE id="
                        "(SELECT id FROM tasks WHERE topic_id=? "
                        "AND status='doing' ORDER BY updated_at DESC LIMIT 1)",
                        (_short_detail(text, TASK_DETAIL_LIMIT), now, topic_id),
                    )
                if kind == "reply":
                    # 正式回复=这轮交付/答复完成，自动关该话题任务卡，
                    # 防 worker 忘了手动关、旧卡挂看板。progress 不关。
                    close_tasks_on_reply(topic_id, now)
                STORE.db.commit()
            except Exception:
                STORE.db.rollback()
                raise
            row = STORE.db.execute(
                "SELECT * FROM messages WHERE id=?", (msg_id,)).fetchone()
            result = {"message": msg_dict_one(row)}
            STORE.bump_version()
        self.send_json(200, result,
                       note=f"id={msg_id} topic={topic_id} type={mtype} "
                            f"len={len(text)} attachments={len(attachment_ids)}")

    def h_admin_reply(self):
        self.require_admin()
        self._admin_create_assistant("reply")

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
