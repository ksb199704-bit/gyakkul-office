#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""갸꿀 릴레이 서버 (Termux 전용, 표준 라이브러리만 사용)

안드로이드 기기 안에서 Termux로 돌아가며, 같은 기기에 대한 무선 디버깅(ADB)을
이용해 화면 캡처와 터치/키 입력을 대신 넣어 주는 작은 HTTP 서버입니다.
Cloudflare 퀵 터널로 바깥에 노출되므로 /health 를 뺀 모든 요청에
`Authorization: Bearer <token>` 헤더가 필요합니다.

실행:  python3 ~/.gyakkul_relay/server.py
환경변수:
  RELAY_PORT   듣는 포트 (기본 8765)
  RELAY_BIND   바인딩 주소 (기본 127.0.0.1)
  RELAY_HOME   토큰이 있는 폴더 (기본 ~/.gyakkul_relay)

엔드포인트
  GET  /health                      상태 확인 (토큰 불필요)
  GET  /screen                      현재 화면 PNG
  POST /tap                         {"x":int,"y":int}
  POST /swipe                       {"x1":int,"y1":int,"x2":int,"y2":int,"ms":int}
  POST /key                         {"keycode":int|str}
  POST /clipboard                   {"text":str}
  POST /text                        {"text":str,"paste":bool}
  POST /open_url                    {"url":str}
  POST /launch                      {"package":str}
  POST /adb                         {"action":"pair"|"connect"|"devices","port":int,"code":str}
"""

import json
import os
import re
import secrets
import shutil
import string
import subprocess
import sys
import threading
import time
import traceback
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

BUILD = "1.0 (2026-12-05)"
PNG_SIG = b"\x89PNG\r\n\x1a\n"
MAX_BODY = 4 * 1024 * 1024
MAX_TEXT = 200000


def _base_dir():
    home = os.environ.get("RELAY_HOME") or "~/.gyakkul_relay"
    return os.path.abspath(os.path.expanduser(home))


BASE_DIR = _base_dir()
TOKEN_PATH = os.path.join(BASE_DIR, "token")
PORT_PATH = os.path.join(BASE_DIR, "adb_port")
BIND = os.environ.get("RELAY_BIND", "127.0.0.1").strip() or "127.0.0.1"
PORT = int(os.environ.get("RELAY_PORT", "8765"))

ADB = shutil.which("adb") or os.path.join(os.environ.get("PREFIX", ""), "bin", "adb")
TOKEN = ""
ADB_LOCK = threading.Lock()
STARTED = time.time()


# --------------------------------------------------------------------------
# helpers
# --------------------------------------------------------------------------

class ApiError(Exception):
    def __init__(self, code, message):
        Exception.__init__(self, message)
        self.code = code
        self.message = message


def read_token_file():
    try:
        with open(TOKEN_PATH, "r", encoding="utf-8") as fp:
            return fp.read().strip()
    except OSError:
        return ""


def run(args, timeout=20, data=None):
    """외부 명령 실행 -> (returncode, stdout bytes, stderr bytes)."""
    try:
        proc = subprocess.run(
            args,
            input=data,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=timeout,
        )
        return proc.returncode, proc.stdout or b"", proc.stderr or b""
    except FileNotFoundError:
        return 127, b"", ("command not found: %s" % args[0]).encode("utf-8")
    except subprocess.TimeoutExpired:
        return 124, b"", ("timeout(%ss): %s" % (timeout, " ".join(args))).encode("utf-8")
    except OSError as exc:
        return 126, b"", str(exc).encode("utf-8", "replace")


def dev_detail():
    """adb devices -> [{'serial':..,'state':..}]"""
    with ADB_LOCK:
        code, out, err = run([ADB, "devices"], timeout=20)
    detail = []
    text = out.decode("utf-8", "replace")
    for line in text.splitlines()[1:]:
        line = line.strip()
        if not line or line.startswith("*"):
            continue
        parts = line.split()
        if len(parts) >= 2:
            detail.append({"serial": parts[0], "state": parts[1]})
    return detail, text, err.decode("utf-8", "replace")


def target_serial():
    detail, _text, _err = dev_detail()
    ready = [d["serial"] for d in detail if d["state"] == "device"]
    if not ready:
        return ""
    for serial in ready:
        if serial.startswith("127.0.0.1:") or serial.startswith("localhost:"):
            return serial
    return ready[0]


def adb(args, timeout=20, data=None):
    """대상 기기에 대한 adb 명령. 여러 대가 붙어 있으면 -s 로 고른다."""
    serial = target_serial()
    cmd = [ADB]
    if serial:
        cmd += ["-s", serial]
    cmd += list(args)
    with ADB_LOCK:
        return run(cmd, timeout=timeout, data=data)


def sh_quote(text):
    """원격 셸에 넘길 한 덩어리 인용."""
    return "'" + text.replace("'", "'\\''") + "'"


def input_text_arg(text):
    """adb shell input text 용 인자 (공백은 %s)."""
    safe = set(string.ascii_letters + string.digits + "-_.,:/@+=")
    out = []
    for ch in text:
        if ch == " ":
            out.append("%s")
        elif ch in safe:
            out.append(ch)
        else:
            out.append("\\" + ch)
    return "'" + "".join(out).replace("'", "'\\''") + "'"


def is_printable_ascii(text):
    for ch in text:
        if not (32 <= ord(ch) < 127):
            return False
    return True


def clip_set(text):
    """termux-clipboard-set 으로 UTF-8 텍스트를 클립보드에 넣는다."""
    exe = shutil.which("termux-clipboard-set")
    if not exe:
        return False, "termux-clipboard-set 없음 (Termux:API 앱과 termux-api 패키지 확인)"
    code, out, err = run([exe], timeout=20, data=text.encode("utf-8"))
    if code != 0:
        msg = (err or out).decode("utf-8", "replace").strip()
        return False, msg[:400] or "클립보드 저장 실패(종료 코드 %s)" % code
    return True, ""


def have_termux_api():
    for name in ("termux-clipboard-set", "termux-toast", "termux-api"):
        if shutil.which(name):
            return True
    return False


def key_event(keycode):
    return adb(["shell", "input", "keyevent", str(keycode)], timeout=20)


def screencap_png():
    """PNG 바이트 또는 (None, 오류 메시지)."""
    code, out, err = adb(["exec-out", "screencap", "-p"], timeout=45)
    if out.startswith(PNG_SIG):
        return out, ""

    # 두 번째: 기기 안에 파일로 저장한 뒤 그대로 받아 온다.
    tmp = "/data/local/tmp/gyakkul_screen.png"
    adb(["shell", "screencap", "-p", tmp], timeout=45)
    _code, data, _err = adb(["exec-out", "cat", tmp], timeout=45)
    adb(["shell", "rm", "-f", tmp], timeout=15)
    if data.startswith(PNG_SIG):
        return data, ""

    # 세 번째: adb shell screencap -p (pty 출력의 CR 중복을 보정)
    _code, raw, err2 = adb(["shell", "screencap", "-p"], timeout=45)
    fixed = raw.replace(b"\r\n", b"\n")
    if fixed.startswith(PNG_SIG):
        return fixed, ""

    msg = (err or err2 or b"").decode("utf-8", "replace").strip()
    return None, msg[:400] or "화면 캡처 실패(adb 연결 상태를 확인하세요)"


def _to_int(payload, key, default=None, lo=None, hi=None):
    if key not in payload:
        if default is None:
            raise ApiError(400, "필수 항목이 없습니다: %s" % key)
        return default
    value = payload[key]
    if isinstance(value, bool):
        raise ApiError(400, "%s 값이 올바르지 않습니다" % key)
    try:
        value = int(value)
    except (TypeError, ValueError):
        raise ApiError(400, "%s 는 숫자여야 합니다" % key)
    if lo is not None and value < lo:
        raise ApiError(400, "%s 는 %s 이상이어야 합니다" % (key, lo))
    if hi is not None and value > hi:
        raise ApiError(400, "%s 는 %s 이하여야 합니다" % (key, hi))
    return value


def _to_text(payload, key, required=True):
    value = payload.get(key)
    if value is None:
        if required:
            raise ApiError(400, "필수 항목이 없습니다: %s" % key)
        return None
    if not isinstance(value, str):
        raise ApiError(400, "%s 는 문자열이어야 합니다" % key)
    if len(value) > MAX_TEXT:
        raise ApiError(413, "%s 가 너무 깁니다(최대 %s자)" % (key, MAX_TEXT))
    return value


# --------------------------------------------------------------------------
# endpoint logic
# --------------------------------------------------------------------------

def ep_health(_payload):
    detail, _text, err = dev_detail()
    serials = [d["serial"] for d in detail]
    return {
        "ok": True,
        "adb_devices": serials,
        "termux_api": have_termux_api(),
        "adb_ready": any(d["state"] == "device" for d in detail),
        "build": BUILD,
        "uptime_s": int(time.time() - STARTED),
        "error": err.strip()[:200] if (err.strip() and not detail) else "",
    }


def ep_screen(_payload):
    png, err = screencap_png()
    if png is None:
        raise ApiError(502, err)
    return ("png", png)


def ep_tap(payload):
    x = _to_int(payload, "x", lo=-10000, hi=100000)
    y = _to_int(payload, "y", lo=-10000, hi=100000)
    code, out, err = adb(["shell", "input", "tap", str(x), str(y)], timeout=25)
    return {"ok": code == 0, "x": x, "y": y,
            "output": (out or err).decode("utf-8", "replace").strip()[:400]}


def ep_swipe(payload):
    x1 = _to_int(payload, "x1", lo=-10000, hi=100000)
    y1 = _to_int(payload, "y1", lo=-10000, hi=100000)
    x2 = _to_int(payload, "x2", lo=-10000, hi=100000)
    y2 = _to_int(payload, "y2", lo=-10000, hi=100000)
    ms = _to_int(payload, "ms", default=300, lo=50, hi=10000)
    code, out, err = adb(
        ["shell", "input", "swipe", str(x1), str(y1), str(x2), str(y2), str(ms)],
        timeout=30,
    )
    return {"ok": code == 0, "ms": ms,
            "output": (out or err).decode("utf-8", "replace").strip()[:400]}


def ep_key(payload):
    raw = payload.get("keycode")
    if isinstance(raw, bool) or raw is None:
        raise ApiError(400, "keycode 가 필요합니다")
    if isinstance(raw, int):
        key = str(raw)
    else:
        key = str(raw).strip()
        if not re.match(r"^[A-Za-z0-9_]+$", key):
            raise ApiError(400, "keycode 는 숫자 또는 KEYCODE_이름이어야 합니다")
        if key.isdigit():
            pass
        elif not key.upper().startswith("KEYCODE_"):
            key = "KEYCODE_" + key.upper()
    code, out, err = key_event(key)
    return {"ok": code == 0, "keycode": key,
            "output": (out or err).decode("utf-8", "replace").strip()[:400]}


def ep_clipboard(payload):
    text = _to_text(payload, "text")
    ok, err = clip_set(text)
    if not ok:
        raise ApiError(502, err)
    return {"ok": True, "chars": len(text)}


def ep_text(payload):
    text = _to_text(payload, "text")
    if text == "":
        raise ApiError(400, "text 가 비어 있습니다")
    paste = payload.get("paste", True)
    if not isinstance(paste, bool):
        raise ApiError(400, "paste 는 true/false 여야 합니다")

    have_clip = bool(shutil.which("termux-clipboard-set"))
    ascii_ok = is_printable_ascii(text)

    if (not paste) and ascii_ok:
        code, out, err = adb(
            ["shell", "input", "text", input_text_arg(text)], timeout=30
        )
        return {"ok": code == 0, "method": "input_text", "chars": len(text),
                "output": (out or err).decode("utf-8", "replace").strip()[:400]}

    if have_clip:
        ok, err = clip_set(text)
        if ok:
            code, out, err2 = key_event(279)  # KEYCODE_PASTE
            return {"ok": code == 0, "method": "paste", "chars": len(text),
                    "output": (out or err2).decode("utf-8", "replace").strip()[:400]}
        if ascii_ok:
            code, out, err2 = adb(
                ["shell", "input", "text", input_text_arg(text)], timeout=30
            )
            return {"ok": code == 0, "method": "input_text(클립보드 실패)",
                    "chars": len(text), "clipboard_error": err,
                    "output": (out or err2).decode("utf-8", "replace").strip()[:400]}
        raise ApiError(502, "클립보드에 저장하지 못했습니다: %s" % err)

    if ascii_ok:
        code, out, err = adb(
            ["shell", "input", "text", input_text_arg(text)], timeout=30
        )
        return {"ok": code == 0, "method": "input_text", "chars": len(text),
                "output": (out or err).decode("utf-8", "replace").strip()[:400]}

    raise ApiError(501, "한글/특수문자 입력에는 Termux:API(termux-clipboard-set)가 필요합니다")


def ep_open_url(payload):
    url = _to_text(payload, "url")
    url = url.strip()
    if not re.match(r"^https?://[^\s'\"`<>]+$", url):
        raise ApiError(400, "http(s) 주소만 보낼 수 있습니다")
    code, out, err = adb(
        ["shell", "am", "start", "-a", "android.intent.action.VIEW", "-d", sh_quote(url)],
        timeout=30,
    )
    return {"ok": code == 0, "url": url,
            "output": (out or err).decode("utf-8", "replace").strip()[:400]}


def ep_launch(payload):
    package = _to_text(payload, "package").strip()
    if not re.match(r"^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$", package):
        raise ApiError(400, "패키지 이름이 올바르지 않습니다 (예: com.android.chrome)")
    code, out, err = adb(
        ["shell", "monkey", "-p", package, "-c", "android.intent.category.LAUNCHER", "1"],
        timeout=30,
    )
    return {"ok": code == 0, "package": package,
            "output": (out or err).decode("utf-8", "replace").strip()[:400]}


def ep_adb(payload):
    action = payload.get("action")
    if action == "devices":
        detail, text, err = dev_detail()
        return {"ok": True, "action": "devices", "devices": detail,
                "raw": text.strip()[:800], "error": err.strip()[:200]}

    if action not in ("pair", "connect"):
        raise ApiError(400, "action 은 pair, connect, devices 중 하나여야 합니다")

    port = _to_int(payload, "port", lo=1, hi=65535)
    address = "127.0.0.1:%d" % port

    if action == "pair":
        code_text = str(payload.get("code", "")).strip()
        if not re.match(r"^\d{4,8}$", code_text):
            raise ApiError(400, "code 는 4~8자리 숫자여야 합니다")
        rc, out, err = run([ADB, "pair", address, code_text], timeout=45)
        ok = rc == 0 and "Successfully paired" in (out + err).decode("utf-8", "replace")
    else:
        rc, out, err = run([ADB, "connect", address], timeout=45)
        message = (out + err).decode("utf-8", "replace")
        ok = "connected to" in message and "failed" not in message.lower()
        if ok:
            try:
                with open(PORT_PATH, "w", encoding="utf-8") as fp:
                    fp.write(str(port))
            except OSError:
                pass

    message = (out + err).decode("utf-8", "replace").strip()
    return {"ok": bool(ok), "action": action, "address": address,
            "output": message[:800]}


ROUTES = {
    ("GET", "/health"): ep_health,
    ("GET", "/screen"): ep_screen,
    ("POST", "/tap"): ep_tap,
    ("POST", "/swipe"): ep_swipe,
    ("POST", "/key"): ep_key,
    ("POST", "/clipboard"): ep_clipboard,
    ("POST", "/text"): ep_text,
    ("POST", "/open_url"): ep_open_url,
    ("POST", "/launch"): ep_launch,
    ("POST", "/adb"): ep_adb,
}


# --------------------------------------------------------------------------
# HTTP handler
# --------------------------------------------------------------------------

class Handler(BaseHTTPRequestHandler):
    server_version = "gyakkul-relay/" + BUILD.split()[0]
    sys_version = ""
    protocol_version = "HTTP/1.0"
    timeout = 120

    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (time.strftime("%H:%M:%S"), fmt % args))
        sys.stderr.flush()

    # --- responses ---
    def _send(self, code, body, content_type):
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        if self.command != "HEAD":
            try:
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass

    def _json(self, code, obj):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self._send(code, body, "application/json; charset=utf-8")

    def _error(self, code, message, extra=None):
        obj = {"ok": False, "error": message}
        if extra:
            obj.update(extra)
        self._json(code, obj)

    # --- auth ---
    def _authorized(self):
        if not TOKEN:
            return False
        header = self.headers.get("Authorization", "") or ""
        if not header.startswith("Bearer "):
            return False
        given = header[7:].strip().encode("utf-8")
        return secrets.compare_digest(given, TOKEN.encode("utf-8"))

    # --- body ---
    def _body(self):
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = 0
        if length <= 0:
            return {}
        if length > MAX_BODY:
            raise ApiError(413, "요청 본문이 너무 큽니다")
        raw = self.rfile.read(length)
        try:
            data = json.loads(raw.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            raise ApiError(400, "JSON 파싱 실패")
        if not isinstance(data, dict):
            raise ApiError(400, "JSON 객체가 필요합니다")
        return data

    # --- dispatch ---
    def _dispatch(self):
        path = urlsplit(self.path).path or "/"
        if len(path) > 1:
            path = path.rstrip("/") or "/"

        if path == "/" and self.command in ("GET", "HEAD"):
            self._error(401, "unauthorized")
            return

        handler = ROUTES.get((self.command, path))
        if handler is None:
            known = [p for (m, p) in ROUTES if p == path]
            if known:
                self._error(405, "허용되지 않는 메서드입니다")
            else:
                self._error(404, "없는 주소입니다: %s" % path)
            return

        if path != "/health" and not self._authorized():
            self._error(401, "unauthorized")
            return

        payload = self._body() if self.command == "POST" else {}
        result = handler(payload)
        if isinstance(result, tuple) and len(result) == 2 and result[0] == "png":
            self._send(200, result[1], "image/png")
        else:
            self._json(200, result)

    def _safe_dispatch(self):
        try:
            self._dispatch()
        except ApiError as exc:
            self._error(exc.code, exc.message)
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as exc:  # noqa: BLE001 - 어떤 오류든 JSON으로 돌려준다
            traceback.print_exc()
            self._error(500, "서버 내부 오류: %s" % str(exc)[:200])

    def do_GET(self):
        self._safe_dispatch()

    def do_POST(self):
        self._safe_dispatch()

    def do_HEAD(self):
        self._safe_dispatch()

    def do_PUT(self):
        self._error(405, "허용되지 않는 메서드입니다")

    do_DELETE = do_PUT
    do_PATCH = do_PUT


def main():
    global TOKEN
    os.makedirs(BASE_DIR, exist_ok=True)
    TOKEN = read_token_file()
    if not TOKEN:
        sys.stderr.write(
            "토큰 파일이 없습니다: %s\n먼저 setup.sh 를 실행해 주세요.\n" % TOKEN_PATH
        )
        return 2

    try:
        httpd = ThreadingHTTPServer((BIND, PORT), Handler)
    except OSError as exc:
        sys.stderr.write("포트 %s 를 열 수 없습니다: %s\n" % (PORT, exc))
        return 3
    httpd.daemon_threads = True

    print("갸꿀 릴레이 서버 %s" % BUILD)
    print("듣는 주소: http://%s:%s" % (BIND, PORT))
    print("토큰 파일: %s" % TOKEN_PATH)
    print("adb: %s" % ADB)
    sys.stdout.flush()

    try:
        httpd.serve_forever(poll_interval=0.5)
    except KeyboardInterrupt:
        pass
    finally:
        httpd.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
