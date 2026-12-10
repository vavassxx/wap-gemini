#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
WAP-клиент чата Gemini.

Мини-сервер (только стандартная библиотека Python 3.8+), который отдаёт
старым телефонам WML 1.1 (WAP 1.x), а остальным браузерам XHTML Mobile Profile,
и проксирует запросы к Gemini API. Телефону не нужны ни HTTPS, ни JavaScript,
ни cookies — сессия передаётся в URL.

Запуск:
    set GEMINI_API_KEY=ваш_ключ
    python server.py

Переменные окружения:
    GEMINI_API_KEY   ключ Gemini API (обязательно)
    GEMINI_MODEL     модель, по умолчанию gemini-2.5-flash
    GEMINI_THINKING  бюджет "размышлений" (0 = выкл., быстрее). Пусто = не передавать
    GEMINI_MAX_TOKENS  максимум токенов ответа (по умолчанию 1024)
    WAP_PASSWORD     пароль на вход (рекомендуется, если сервер доступен из интернета)
    HOST / PORT      адрес и порт (по умолчанию 0.0.0.0:8080)
    PAGE_CHARS       символов на страницу ответа (по умолчанию 700)
    HTTPS_PROXY      прокси для доступа к API (учитывается автоматически)
"""
import html
import json
import os
import re
import secrets
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, quote, urlparse

API_KEY = os.environ.get("GEMINI_API_KEY", "").strip()
MODEL = os.environ.get("GEMINI_MODEL", "gemini-2.5-flash").strip()
THINKING = os.environ.get("GEMINI_THINKING", "0").strip()
MAX_TOKENS = int(os.environ.get("GEMINI_MAX_TOKENS", "1024"))
PASSWORD = os.environ.get("WAP_PASSWORD", "")
HOST = os.environ.get("HOST", "0.0.0.0")
PORT = int(os.environ.get("PORT", "8080"))
PAGE_CHARS = int(os.environ.get("PAGE_CHARS", "700"))
MAX_TURNS = 20            # сколько последних пар вопрос/ответ отправлять как контекст
SESSION_TTL = 24 * 3600   # время жизни сессии, сек
HIST_PER_PAGE = 8

SYSTEM_PROMPT = (
    "Ты помощник, с которым общаются через старый мобильный телефон (WAP-браузер). "
    "Отвечай кратко и по делу, обычным текстом без Markdown, таблиц и эмодзи. "
    "Отвечай на языке пользователя."
)

API_URL = "https://generativelanguage.googleapis.com/v1beta/models/%s:generateContent"

# ---------------------------------------------------------------- сессии

sessions = {}
lock = threading.Lock()


def new_session():
    sid = secrets.token_hex(5)
    now = time.time()
    with lock:
        for k in [k for k, v in sessions.items() if now - v["t"] > SESSION_TTL]:
            del sessions[k]
        sessions[sid] = {"h": [], "t": now, "auth": not PASSWORD, "err": ""}
    return sid


def get_session(sid):
    with lock:
        s = sessions.get(sid or "")
        if s:
            s["t"] = time.time()
        return s

# ---------------------------------------------------------------- Gemini


def ask_gemini(history, question):
    contents = []
    for pair in history[-MAX_TURNS:]:
        contents.append({"role": "user", "parts": [{"text": pair["q"]}]})
        contents.append({"role": "model", "parts": [{"text": pair["a"]}]})
    contents.append({"role": "user", "parts": [{"text": question}]})
    gen = {"maxOutputTokens": MAX_TOKENS}
    if THINKING != "":
        gen["thinkingConfig"] = {"thinkingBudget": int(THINKING)}
    body = {
        "systemInstruction": {"parts": [{"text": SYSTEM_PROMPT}]},
        "contents": contents,
        "generationConfig": gen,
    }
    req = urllib.request.Request(
        API_URL % quote(MODEL),
        data=json.dumps(body).encode("utf-8"),
        headers={"Content-Type": "application/json", "x-goog-api-key": API_KEY},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=90) as r:
            data = json.loads(r.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        try:
            msg = json.loads(e.read().decode("utf-8"))["error"]["message"]
        except Exception:
            msg = str(e)
        raise RuntimeError("API %s: %s" % (e.code, msg))
    except Exception as e:
        raise RuntimeError("Сеть: %s" % e)

    cands = data.get("candidates") or []
    if not cands:
        reason = (data.get("promptFeedback") or {}).get("blockReason", "нет ответа")
        raise RuntimeError("Запрос отклонён: %s" % reason)
    parts = (cands[0].get("content") or {}).get("parts") or []
    text = "".join(p.get("text", "") for p in parts if not p.get("thought")).strip()
    if not text:
        raise RuntimeError("Пустой ответ (%s)" % cands[0].get("finishReason", "?"))
    return text

# ---------------------------------------------------------------- текст


def plain(s):
    """Убирает Markdown и недопустимые в XML символы."""
    s = re.sub(r"[\x00-\x08\x0b\x0c\x0e-\x1f\ufffe\uffff]", "", s)
    s = re.sub(r"```[\w+-]*\n?", "", s)
    s = re.sub(r"\*\*(.+?)\*\*", r"\1", s, flags=re.S)
    s = re.sub(r"__(.+?)__", r"\1", s, flags=re.S)
    s = re.sub(r"(?m)^#{1,6}\s*", "", s)
    s = re.sub(r"(?m)^(\s*)[*+]\s+", r"\1- ", s)
    s = s.replace("`", "")
    s = re.sub(r"\n{3,}", "\n\n", s)
    return s.strip()


def paginate(text, n):
    pages = []
    while len(text) > n:
        cut = text.rfind("\n", 0, n)
        if cut < n // 2:
            cut = text.rfind(" ", 0, n)
        if cut < n // 2:
            cut = n
        pages.append(text[:cut].rstrip())
        text = text[cut:].lstrip()
    pages.append(text)
    return pages


def short(s, n):
    s = " ".join(s.split())
    return s if len(s) <= n else s[: n - 1] + "…"

# ---------------------------------------------------------------- разметка


class Page:
    """Строит страницу в WML (fmt='w') или XHTML-MP (fmt='x')."""

    def __init__(self, fmt, title, sid=""):
        self.fmt, self.title, self.sid, self.parts = fmt, title, sid, []

    @property
    def wml(self):
        return self.fmt == "w"

    def esc(self, s):
        s = html.escape(plain(s) if s else "", quote=True)
        return s.replace("$", "$$") if self.wml else s

    def text(self, s):
        return "<br/>".join(self.esc(line) for line in s.split("\n"))

    def url(self, path, **kw):
        kw.setdefault("s", self.sid)
        kw["f"] = self.fmt
        q = "&".join("%s=%s" % (k, quote(str(v))) for k, v in kw.items() if v != "")
        return html.escape(path + "?" + q, quote=True)

    def a(self, label, path, **kw):
        return '<a href="%s">%s</a>' % (self.url(path, **kw), self.esc(label))

    def p(self, *inline):
        self.parts.append("<p>%s</p>" % "".join(inline))

    def form(self, action, fields, submit, hidden=None):
        """fields: [(name, label, type)], type = text | password | area."""
        hidden = dict(hidden or {}, s=self.sid, f=self.fmt)
        out = []
        if self.wml:
            for name, label, typ in fields:
                t = "password" if typ == "password" else "text"
                out.append('%s<br/><input name="%s" type="%s" maxlength="2000" value=""/><br/>'
                           % (self.esc(label), name, t))
            post = "".join('<postfield name="%s" value="%s"/>' % (k, self.esc(v))
                           for k, v in hidden.items())
            post += "".join('<postfield name="%s" value="$(%s)"/>' % (n, n) for n, _, _ in fields)
            out.append('<anchor>%s<go href="%s" method="post" accept-charset="utf-8">%s</go></anchor>'
                       % (self.esc(submit), action, post))
            self.p("".join(out))
        else:
            out.append('<form action="%s" method="post" accept-charset="utf-8"><div>' % action)
            out += ['<input type="hidden" name="%s" value="%s"/>' % (k, self.esc(v))
                    for k, v in hidden.items()]
            for name, label, typ in fields:
                if typ == "area":
                    out.append('%s<br/><textarea name="%s" rows="3" cols="20"></textarea><br/>'
                               % (self.esc(label), name))
                else:
                    out.append('%s<br/><input type="%s" name="%s"/><br/>'
                               % (self.esc(label), typ, name))
            out.append('<input type="submit" value="%s"/></div></form>' % self.esc(submit))
            self.parts.append("".join(out))

    def render(self, accept=""):
        body = "\n".join(self.parts)
        t = self.esc(self.title)
        if self.wml:
            doc = ('<?xml version="1.0" encoding="utf-8"?>\n'
                   '<!DOCTYPE wml PUBLIC "-//WAPFORUM//DTD WML 1.1//EN" '
                   '"http://www.wapforum.org/DTD/wml_1.1.xml">\n'
                   '<wml><head><meta http-equiv="Cache-Control" content="max-age=0" forua="true"/></head>\n'
                   '<card id="c" title="%s" newcontext="true">\n%s\n</card></wml>' % (t, body))
            ctype = "text/vnd.wap.wml; charset=utf-8"
        else:
            doc = ('<?xml version="1.0" encoding="utf-8"?>\n'
                   '<!DOCTYPE html PUBLIC "-//WAPFORUM//DTD XHTML Mobile 1.0//EN" '
                   '"http://www.wapforum.org/DTD/xhtml-mobile10.dtd">\n'
                   '<html xmlns="http://www.w3.org/1999/xhtml"><head><title>%s</title>'
                   '<meta name="viewport" content="width=device-width"/>'
                   '<style type="text/css">body{font-family:sans-serif;max-width:40em;margin:4px}'
                   'p{margin:4px 0}.u{color:#555}.e{color:#c00}textarea{width:100%%}</style>'
                   '</head><body>\n%s\n</body></html>' % (t, body))
            ctype = ("application/vnd.wap.xhtml+xml" if "vnd.wap.xhtml" in accept
                     else "text/html") + "; charset=utf-8"
        return ctype, doc.encode("utf-8")

# ---------------------------------------------------------------- страницы


def page_login(pg, wrong=False):
    pg.title = "Вход"
    if wrong:
        pg.p('<b>Неверный пароль</b>')
    pg.form("/login", [("pw", "Пароль:", "password")], "Войти")


def page_pair(pg, sess, i, p, path):
    """Показывает пару вопрос/ответ i, страницу ответа p."""
    h = sess["h"]
    pair = h[i]
    pages = paginate(plain(pair["a"]), PAGE_CHARS)
    p = max(0, min(p, len(pages) - 1))
    if p == 0:
        pg.p("<b>Вы:</b> ", pg.text(short(pair["q"], 300)))
    pg.p("<b>Gemini:</b><br/>", pg.text(pages[p]))
    if len(pages) > 1:
        nav = []
        if p > 0:
            nav.append(pg.a("<< Назад", path, i=i, p=p - 1))
        nav.append(" %d/%d " % (p + 1, len(pages)))
        if p < len(pages) - 1:
            nav.append(pg.a("Далее >>", path, i=i, p=p + 1))
        pg.p(*nav)
    return p == len(pages) - 1


def page_chat(pg, sess, p=0):
    pg.title = "Gemini"
    if sess["err"]:
        pg.p("<b>Ошибка:</b> ", pg.text(sess["err"]))
        sess["err"] = ""
    if sess["h"]:
        page_pair(pg, sess, len(sess["h"]) - 1, p, "/c")
    else:
        pg.p(pg.text("Чат с Gemini (%s). Задайте вопрос." % MODEL))
    pg.form("/send", [("q", "Вопрос:", "area")], "Отправить")
    pg.p(pg.a("История", "/h"), " | ", pg.a("Новый чат", "/new"))


def page_history(pg, sess, p=0):
    pg.title = "История"
    h = sess["h"]
    if not h:
        pg.p(pg.text("История пуста."))
    idx = list(range(len(h)))[::-1]
    pages = max(1, (len(idx) + HIST_PER_PAGE - 1) // HIST_PER_PAGE)
    p = max(0, min(p, pages - 1))
    for i in idx[p * HIST_PER_PAGE:(p + 1) * HIST_PER_PAGE]:
        pg.p("%d. " % (i + 1), pg.a(short(h[i]["q"], 60), "/m", i=i))
    if pages > 1:
        nav = []
        if p > 0:
            nav.append(pg.a("<<", "/h", p=p - 1))
        nav.append(" %d/%d " % (p + 1, pages))
        if p < pages - 1:
            nav.append(pg.a(">>", "/h", p=p + 1))
        pg.p(*nav)
    pg.p(pg.a("К чату", "/c"))


def page_message(pg, sess, i, p):
    pg.title = "Сообщение %d" % (i + 1)
    page_pair(pg, sess, i, p, "/m")
    pg.p(pg.a("История", "/h"), " | ", pg.a("К чату", "/c"))

# ---------------------------------------------------------------- HTTP


def detect_fmt(accept, ua):
    a = accept.lower()
    if "text/vnd.wap.wml" in a and "xhtml" not in a and "text/html" not in a:
        return "w"
    return "x"


def to_int(v, d=0):
    try:
        return int(v)
    except (TypeError, ValueError):
        return d


class Handler(BaseHTTPRequestHandler):
    server_version = "WapGemini/1.0"

    def do_GET(self):
        u = urlparse(self.path)
        self.route(u.path, parse_qs(u.query, encoding="utf-8", errors="replace"))

    def do_POST(self):
        u = urlparse(self.path)
        n = to_int(self.headers.get("Content-Length"), 0)
        raw = self.rfile.read(min(n, 65536)).decode("utf-8", "replace") if n else ""
        params = parse_qs(u.query, encoding="utf-8", errors="replace")
        params.update(parse_qs(raw, encoding="utf-8", errors="replace"))
        self.route(u.path, params)

    def send(self, code, ctype, data, extra=None):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-cache, no-store")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def route(self, path, q):
        g = lambda k, d="": (q.get(k) or [d])[0]
        accept = self.headers.get("Accept", "")
        fmt = g("f") if g("f") in ("w", "x") else detect_fmt(accept, self.headers.get("User-Agent", ""))

        if path in ("/", "/index.wml", "/wml", "/x"):
            if path == "/wml":
                fmt = "w"
            elif path == "/x":
                fmt = "x"
            sid = new_session()
            loc = "/c?s=%s&f=%s" % (sid, fmt)
            body = ("Перейти: %s" % loc).encode("utf-8")
            return self.send(302, "text/plain; charset=utf-8", body, {"Location": loc})

        if path == "/health":
            return self.send(200, "text/plain", b"ok")

        if path == "/favicon.ico":
            return self.send(404, "text/plain", b"")

        sess = get_session(g("s"))
        if not sess:
            sid = new_session()
            sess = get_session(sid)
        else:
            sid = g("s")
        pg = Page(fmt, "Gemini", sid)

        if path == "/login":
            ok = PASSWORD and secrets.compare_digest(g("pw").encode(), PASSWORD.encode())
            if ok:
                sess["auth"] = True
                page_chat(pg, sess)
            else:
                page_login(pg, wrong=True)
        elif not sess["auth"]:
            page_login(pg)
        elif path == "/send":
            question = g("q").strip()
            if question:
                if not API_KEY:
                    sess["err"] = "На сервере не задан GEMINI_API_KEY"
                else:
                    try:
                        answer = ask_gemini(sess["h"], question)
                        with lock:
                            sess["h"].append({"q": question, "a": answer})
                    except RuntimeError as e:
                        sess["err"] = str(e)
            page_chat(pg, sess)
        elif path == "/new":
            sess["h"] = []
            page_chat(pg, sess)
        elif path == "/h":
            page_history(pg, sess, to_int(g("p")))
        elif path == "/m":
            i = to_int(g("i"), -1)
            if 0 <= i < len(sess["h"]):
                page_message(pg, sess, i, to_int(g("p")))
            else:
                page_history(pg, sess)
        else:  # "/c" и всё остальное
            page_chat(pg, sess, to_int(g("p")))

        ctype, data = pg.render(accept)
        self.send(200, ctype, data)

    def log_message(self, fmt, *args):
        print("[%s] %s" % (self.address_string(), fmt % args))


def main():
    if not API_KEY:
        print("ВНИМАНИЕ: переменная GEMINI_API_KEY не задана!")
    print("WAP Gemini: http://%s:%d/  (модель %s, WML: /wml, XHTML: /x)" % (HOST, PORT, MODEL))
    ThreadingHTTPServer((HOST, PORT), Handler).serve_forever()


if __name__ == "__main__":
    main()
