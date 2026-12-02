"""SQLite persistence: conversations, messages, attachments, change proposals."""
import json
import sqlite3
import time
from pathlib import Path

SCHEMA = """
CREATE TABLE IF NOT EXISTS conversations(
  id INTEGER PRIMARY KEY, title TEXT NOT NULL, workspace TEXT,
  created REAL NOT NULL, updated REAL NOT NULL);
CREATE TABLE IF NOT EXISTS messages(
  id INTEGER PRIMARY KEY, conv_id INTEGER NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
  role TEXT NOT NULL, content TEXT NOT NULL, meta TEXT, created REAL NOT NULL);
CREATE TABLE IF NOT EXISTS attachments(
  id INTEGER PRIMARY KEY, conv_id INTEGER NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
  name TEXT NOT NULL, text TEXT NOT NULL, size INTEGER NOT NULL, created REAL NOT NULL);
CREATE TABLE IF NOT EXISTS changes(
  id INTEGER PRIMARY KEY, conv_id INTEGER, workspace TEXT NOT NULL, path TEXT NOT NULL,
  old_hash TEXT, new_content TEXT NOT NULL, diff TEXT NOT NULL, explanation TEXT,
  status TEXT NOT NULL DEFAULT 'pending', created REAL NOT NULL);
CREATE INDEX IF NOT EXISTS idx_msg_conv ON messages(conv_id);
"""


class DB:
    def __init__(self, path: Path):
        path.parent.mkdir(parents=True, exist_ok=True)
        self.c = sqlite3.connect(path, check_same_thread=False, isolation_level=None)
        self.c.row_factory = sqlite3.Row
        self.c.execute("PRAGMA foreign_keys=ON")
        self.c.execute("PRAGMA journal_mode=WAL")
        self.c.executescript(SCHEMA)

    def q(self, sql, *args):
        return [dict(r) for r in self.c.execute(sql, args).fetchall()]

    def one(self, sql, *args):
        r = self.c.execute(sql, args).fetchone()
        return dict(r) if r else None

    # conversations
    def new_conv(self, title="New chat", workspace=None):
        now = time.time()
        cur = self.c.execute("INSERT INTO conversations(title,workspace,created,updated) VALUES(?,?,?,?)",
                             (title, workspace, now, now))
        return self.conv(cur.lastrowid)

    def conv(self, cid):
        return self.one("SELECT * FROM conversations WHERE id=?", cid)

    def list_convs(self, search=""):
        if not search:
            return self.q("SELECT * FROM conversations ORDER BY updated DESC")
        like = f"%{search}%"
        return self.q("""SELECT DISTINCT c.* FROM conversations c LEFT JOIN messages m ON m.conv_id=c.id
                         WHERE c.title LIKE ? OR m.content LIKE ? ORDER BY c.updated DESC""", like, like)

    def update_conv(self, cid, **kw):
        for k in ("title", "workspace"):
            if k in kw:
                self.c.execute(f"UPDATE conversations SET {k}=? WHERE id=?", (kw[k], cid))
        self.touch(cid)

    def touch(self, cid):
        self.c.execute("UPDATE conversations SET updated=? WHERE id=?", (time.time(), cid))

    def delete_conv(self, cid):
        self.c.execute("DELETE FROM conversations WHERE id=?", (cid,))

    # messages
    def add_msg(self, cid, role, content, meta=None):
        cur = self.c.execute("INSERT INTO messages(conv_id,role,content,meta,created) VALUES(?,?,?,?,?)",
                             (cid, role, content, json.dumps(meta) if meta else None, time.time()))
        self.touch(cid)
        return cur.lastrowid

    def msgs(self, cid):
        rows = self.q("SELECT * FROM messages WHERE conv_id=? ORDER BY id", cid)
        for r in rows:
            r["meta"] = json.loads(r["meta"]) if r["meta"] else None
        return rows

    # attachments
    def add_att(self, cid, name, text, size):
        cur = self.c.execute("INSERT INTO attachments(conv_id,name,text,size,created) VALUES(?,?,?,?,?)",
                             (cid, name, text, size, time.time()))
        return cur.lastrowid

    def atts(self, cid):
        return self.q("SELECT * FROM attachments WHERE conv_id=? ORDER BY id", cid)

    # changes
    def add_change(self, **kw):
        kw["created"] = time.time()
        cols = ",".join(kw)
        cur = self.c.execute(f"INSERT INTO changes({cols}) VALUES({','.join('?' * len(kw))})", tuple(kw.values()))
        return self.change(cur.lastrowid)

    def change(self, chid):
        return self.one("SELECT * FROM changes WHERE id=?", chid)

    def list_changes(self, status=None):
        if status:
            return self.q("SELECT * FROM changes WHERE status=? ORDER BY id DESC", status)
        return self.q("SELECT * FROM changes ORDER BY id DESC LIMIT 200")

    def set_change_status(self, chid, status):
        self.c.execute("UPDATE changes SET status=? WHERE id=?", (status, chid))
