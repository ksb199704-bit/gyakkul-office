#!/data/data/com.termux/files/usr/bin/bash
# ============================================================
#  갸꿀 릴레이 우회 실행 스크립트 (localhost.run SSH 터널)
#  실행: curl -fsSL https://ksb199704-bit.github.io/gyakkul-office/relay/start_alt.sh | bash
# ============================================================
set -u

DIR="$HOME/.gyakkul_relay"
SERVER="$DIR/server.py"
TOKENFILE="$DIR/token"
PORTFILE="$DIR/adb_port"
LOG_SSH="$DIR/ssh_tunnel.log"
LOG_SRV="$DIR/server.log"
PID_SRV="$DIR/server.pid"
PID_SSH="$DIR/ssh_tunnel.pid"
PORT="${RELAY_PORT:-8765}"
ADB="$(command -v adb || true)"

say() { printf '%s\n' "$*"; }
bar() { printf '============================================\n'; }

run_to() {
  local seconds="$1"; shift
  if command -v timeout >/dev/null 2>&1; then timeout "$seconds" "$@"; else "$@"; fi
}

device_state() {
  local out serial state rest
  out="$("$ADB" devices 2>/dev/null)" || return 0
  while read -r serial state rest; do
    if [ "$state" = "device" ]; then printf '%s' "$serial"; return 0; fi
  done <<< "$out"
}

stop_old() {
  local f pid
  for f in "$PID_SRV" "$PID_SSH"; do
    if [ -s "$f" ]; then
      pid="$(cat "$f" 2>/dev/null)"
      [ -n "$pid" ] && kill "$pid" >/dev/null 2>&1
      rm -f "$f"
    fi
  done
  pkill -f "gyakkul_relay/server.py" >/dev/null 2>&1 || true
  pkill -f "cloudflared tunnel" >/dev/null 2>&1 || true
  pkill -f "localhost.run" >/dev/null 2>&1 || true
  sleep 1
}

cleanup() {
  say ""
  say "· 릴레이를 정리하고 종료합니다."
  stop_old
  exit 0
}
trap cleanup INT TERM

bar
say " 갸꿀 릴레이 (우회 터널) 를 시작합니다."
bar

if ! command -v ssh >/dev/null 2>&1; then
  say "· openssh 설치 중... (처음 1회만, 10~20초 걸려요)"
  SRC_LIST="${PREFIX:-/data/data/com.termux/files/usr}/etc/apt/sources.list"
  if [ -f "$SRC_LIST" ]; then
    printf 'deb https://packages.termux.dev/apt/termux-main stable main\n' > "$SRC_LIST"
  fi
  apt-get update -y || true
  apt-get install -y -o Dpkg::Options::="--force-confold" openssh || true
fi

if ! command -v ssh >/dev/null 2>&1; then
  say "✘ ssh 설치에 실패했습니다. pkg install -y openssh 후 다시 실행해 주세요."
  exit 1
fi

if command -v termux-wake-lock >/dev/null 2>&1; then
  termux-wake-lock >/dev/null 2>&1 && say "· wake-lock 을 켰습니다."
fi

stop_old

if [ -n "$ADB" ]; then
  "$ADB" start-server >/dev/null 2>&1 || true
  if [ -z "$(device_state)" ] && [ -s "$PORTFILE" ]; then
    run_to 20 "$ADB" connect "127.0.0.1:$(cat "$PORTFILE")" >/dev/null 2>&1 || true
  fi
  if [ -n "$(device_state)" ]; then
    say "· adb 연결됨: $(device_state)"
  else
    say "⚠️ adb 기기 미연결 상태입니다."
  fi
fi

say "· 릴레이 서버를 켭니다..."
: > "$LOG_SRV"
nohup python "$SERVER" >>"$LOG_SRV" 2>&1 &
SRV_PID=$!
printf '%s' "$SRV_PID" > "$PID_SRV" 2>/dev/null || true

HEALTH_OK=0
for _i in $(seq 1 20); do
  if curl -fsS "http://127.0.0.1:$PORT/health" >/dev/null 2>&1; then
    HEALTH_OK=1; break
  fi
  sleep 0.5
done
if [ "$HEALTH_OK" -ne 1 ]; then
  say "✘ 서버가 응답하지 않습니다."
  exit 1
fi
say "  ✔ 서버 준비 완료 (127.0.0.1:$PORT)"

start_ssh() {
  : > "$LOG_SSH"
  nohup ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o ServerAliveInterval=30 -o ServerAliveCountMax=3 -o ExitOnForwardFailure=yes \
    -T -R 80:127.0.0.1:"$PORT" nokey@localhost.run >>"$LOG_SSH" 2>&1 &
  SSH_PID=$!
  printf '%s' "$SSH_PID" > "$PID_SSH" 2>/dev/null || true
}

wait_ssh_url() {
  local i
  for i in $(seq 1 30); do
    URL="$(grep -Eo 'https://[a-z0-9-]+\.lhr\.life' "$LOG_SSH" 2>/dev/null | head -n1)"
    if [ -n "$URL" ]; then return 0; fi
    if [ -n "${SSH_PID:-}" ] && ! kill -0 "$SSH_PID" 2>/dev/null; then return 1; fi
    sleep 1
  done
  return 1
}

say "· 우회 접속 주소를 여는 중... (10~20초)"
start_ssh
if ! wait_ssh_url; then
  say "✘ 우회 터널을 열지 못했습니다. 로그:"
  tail -n 15 "$LOG_SSH" 2>/dev/null | sed 's/^/    /'
  exit 1
fi

TOKEN="$(cat "$TOKENFILE" 2>/dev/null)"
say ""
bar
say "  접속 주소: $URL"
say "  비밀 토큰: $TOKEN"
bar
say ""
say "  ↑ 이 두 줄을 피클 채팅에 사진이나 글로 보내 주세요!"
say "     (태블릿은 이 화면을 그대로 두세요. Ctrl+C 를 누르면 꺼집니다.)"
say ""

while true; do
  sleep 20
  if [ -n "$ADB" ] && [ -z "$(device_state)" ] && [ -s "$PORTFILE" ]; then
    run_to 20 "$ADB" connect "127.0.0.1:$(cat "$PORTFILE")" >/dev/null 2>&1 || true
  fi
  if [ -n "$SRV_PID" ] && ! kill -0 "$SRV_PID" 2>/dev/null; then
    nohup python "$SERVER" >>"$LOG_SRV" 2>&1 &
    SRV_PID=$!
    printf '%s' "$SRV_PID" > "$PID_SRV" 2>/dev/null || true
  fi
  if [ -n "$SSH_PID" ] && ! kill -0 "$SSH_PID" 2>/dev/null; then
    say "· 우회 터널이 끊겨 다시 엽니다..."
    start_ssh
    if wait_ssh_url; then
      say "  새 접속 주소: $URL"
    fi
  fi
done
