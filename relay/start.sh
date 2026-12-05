#!/data/data/com.termux/files/usr/bin/bash
# ============================================================
#  갸꿀 릴레이 실행 스크립트 (Y700 태블릿 Termux용)
#  실행:  bash ~/start_relay.sh
#  하는 일: 무선 디버깅 연결 → 릴레이 서버 → 외부 터널
#  마지막에 [접속 주소 / 비밀 토큰] 두 줄을 크게 보여 줍니다.
# ============================================================
set -u

DIR="$HOME/.gyakkul_relay"
SERVER="$DIR/server.py"
TOKENFILE="$DIR/token"
PORTFILE="$DIR/adb_port"
LOG_CF="$DIR/cloudflared.log"
LOG_SRV="$DIR/server.log"
PID_SRV="$DIR/server.pid"
PID_CF="$DIR/cloudflared.pid"
PORT="${RELAY_PORT:-8765}"

ADB="$(command -v adb || true)"
CF_BIN="$(command -v cloudflared || true)"
URL=""
CF_PID=""
SRV_PID=""

say() { printf '%s\n' "$*"; }
bar() { printf '============================================\n'; }

run_to() {
  # timeout 이 있으면 걸어서 실행
  local seconds="$1"; shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "$seconds" "$@"
  else
    "$@"
  fi
}

device_state() {
  local out serial state rest
  out="$("$ADB" devices 2>/dev/null)" || return 0
  while read -r serial state rest; do
    if [ "$state" = "device" ]; then
      printf '%s' "$serial"
      return 0
    fi
  done <<< "$out"
}

unauthorized_count() {
  local out serial state rest n=0
  out="$("$ADB" devices 2>/dev/null)" || { printf '0'; return 0; }
  while read -r serial state rest; do
    [ "$state" = "unauthorized" ] && n=$((n + 1))
  done <<< "$out"
  printf '%s' "$n"
}

stop_old() {
  local f pid
  for f in "$PID_SRV" "$PID_CF"; do
    if [ -s "$f" ]; then
      pid="$(cat "$f" 2>/dev/null)"
      if [ -n "$pid" ]; then kill "$pid" >/dev/null 2>&1; fi
      rm -f "$f"
    fi
  done
  pkill -f "gyakkul_relay/server.py" >/dev/null 2>&1
  pkill -f "cloudflared tunnel --url" >/dev/null 2>&1
  sleep 1
}

cleanup() {
  say ""
  say "· 릴레이를 정리하고 종료합니다."
  stop_old
  exit 0
}
trap cleanup INT TERM

show_banner() {
  local token
  token="$(cat "$TOKENFILE" 2>/dev/null)"
  say ""
  bar
  say "  접속 주소: $URL"
  say "  비밀 토큰: $token"
  bar
  say ""
  say "  ↑ 이 두 줄을 피클 채팅에 그대로 붙여넣어 주세요!"
  say "     (태블릿은 이 화면을 그대로 두세요. Ctrl+C 를 누르면 꺼집니다.)"
  say ""
}

wait_url() {
  local i
  for i in $(seq 1 60); do
    URL="$(grep -Eo 'https://[a-z0-9-]+\.trycloudflare\.com' "$LOG_CF" 2>/dev/null | head -n1)"
    if [ -n "$URL" ]; then
      return 0
    fi
    if [ -n "$CF_PID" ] && ! kill -0 "$CF_PID" 2>/dev/null; then
      return 1
    fi
    sleep 1
  done
  return 1
}

start_cf() {
  : > "$LOG_CF"
  # 퀵 터널. http2 가 Termux에서 더 안정적인 경우가 많아 먼저 시도한다.
  nohup "$CF_BIN" tunnel --url "http://127.0.0.1:$PORT" --no-autoupdate "$@" \
    >>"$LOG_CF" 2>&1 &
  CF_PID=$!
  printf '%s' "$CF_PID" > "$PID_CF" 2>/dev/null || true
}

open_tunnel() {
  start_cf --protocol http2
  if wait_url; then
    show_banner
    return 0
  fi
  say "· 첫 시도가 느려서 다시 엽니다..."
  kill "$CF_PID" 2>/dev/null
  sleep 1
  start_cf
  if wait_url; then
    show_banner
    return 0
  fi
  say "✘ 터널 주소를 받지 못했습니다. 아래 로그 마지막 부분을 확인해 주세요:"
  tail -n 15 "$LOG_CF" 2>/dev/null | sed 's/^/    /'
  return 1
}

# ---------------------------------------------------------------
# 0. 준비 확인
# ---------------------------------------------------------------
if [ -z "${PREFIX:-}" ]; then
  say "⚠️  Termux 앱 안에서 실행해 주세요."
  exit 1
fi
if [ ! -f "$SERVER" ] || [ ! -s "$TOKENFILE" ]; then
  say "⚠️  설치 파일이 없습니다. 먼저 아래를 실행해 주세요:"
  say "    bash ~/setup.sh"
  exit 1
fi
if [ -z "$ADB" ]; then
  say "⚠️  adb 가 없습니다. 먼저 아래를 실행해 주세요:"
  say "    bash ~/setup.sh"
  exit 1
fi
if [ -z "$CF_BIN" ]; then
  say "⚠️  cloudflared 가 없습니다. 먼저 아래를 실행해 주세요:"
  say "    bash ~/setup.sh"
  exit 1
fi

bar
say " 갸꿀 릴레이를 시작합니다."
bar

# ---------------------------------------------------------------
# 1. 화면 꺼짐 방지
# ---------------------------------------------------------------
if command -v termux-wake-lock >/dev/null 2>&1; then
  termux-wake-lock >/dev/null 2>&1 \
    && say "· 화면이 꺼져도 꺼지지 않도록 wake-lock 을 켰습니다."
fi

# 이전에 돌던 프로세스 정리
stop_old

# ---------------------------------------------------------------
# 2. 무선 디버깅 연결
# ---------------------------------------------------------------
say "· adb 를 준비합니다..."
"$ADB" start-server >/dev/null 2>&1

try_connect() {
  local p="$1"
  [ -z "$p" ] && return 1
  say "· 127.0.0.1:$p 로 연결을 시도합니다..."
  run_to 25 "$ADB" connect "127.0.0.1:$p" 2>&1 | sed 's/^/    /'
  sleep 1
  [ -n "$(device_state)" ]
}

discover_port() {
  "$ADB" mdns services 2>/dev/null \
    | grep '_adb-tls-connect' \
    | sed -n 's/.*:\([0-9][0-9]*\)[[:space:]]*$/\1/p' \
    | head -n1
}

if [ -z "$(device_state)" ] && [ -s "$PORTFILE" ]; then
  try_connect "$(cat "$PORTFILE")" >/dev/null 2>&1 || true
fi

if [ -z "$(device_state)" ]; then
  say ""
  say "무선 디버깅에 연결합니다."
  say "설정 → 개발자 옵션 → 무선 디버깅 화면의 [IP 주소 및 포트] 에서"
  say "맨 뒤 숫자(포트)만 입력해 주세요.  예) 192.168.0.5:37123 → 37123"
  read -r -p "연결 포트: " P || P=""
  if try_connect "$P"; then
    printf '%s' "$P" > "$PORTFILE"
  fi
fi

if [ -z "$(device_state)" ]; then
  say ""
  say "처음 한 번은 '페어링'이 필요합니다."
  say "'무선 디버깅' 안의 [페어링 코드로 기기 페어링] 창에 있는"
  say "포트 번호와 6자리 코드를 입력해 주세요. (창은 닫지 마세요)"
  read -r -p "페어링 포트: " PP || PP=""
  read -r -p "페어링 코드(6자리): " PC || PC=""
  if [ -n "$PP" ] && [ -n "$PC" ]; then
    run_to 40 "$ADB" pair "127.0.0.1:$PP" "$PC" 2>&1 | sed 's/^/    /'
    say "· 연결 포트를 자동으로 찾아봅니다..."
    for _i in 1 2 3; do
      sleep 2
      DP="$(discover_port)"
      [ -n "$DP" ] && break
    done
    if [ -n "${DP:-}" ] && try_connect "$DP"; then
      printf '%s' "$DP" > "$PORTFILE"
    else
      say "· 자동으로 찾지 못했습니다. 무선 디버깅 화면의 [IP 주소 및 포트] 숫자를 입력해 주세요."
      read -r -p "연결 포트: " P2 || P2=""
      if try_connect "$P2"; then
        printf '%s' "$P2" > "$PORTFILE"
      fi
    fi
  fi
fi

if [ -n "$(device_state)" ]; then
  say "· 연결됨: $(device_state)"
  # 안드로이드가 Termux 백그라운드 프로세스를 죽이지 않게 (되돌리기 쉬운 설정)
  run_to 20 "$ADB" shell settings put global settings_enable_monitor_phantom_procs false \
    >/dev/null 2>&1 && say "· 백그라운드 종료 방지 설정을 적용했습니다."
else
  say ""
  if [ "$(unauthorized_count)" -gt 0 ]; then
    say "⚠️  태블릿에 [USB 디버깅을 허용하시겠습니까?] 창이 떠 있을 수 있습니다."
    say "    '허용'(또는 '항상 허용')을 눌러 주세요."
  fi
  say "⚠️  기기 연결 없이 계속 진행합니다. (화면 캡처가 실패할 수 있습니다)"
  say "    나중에 연결되면 자동으로 다시 붙습니다."
fi

# ---------------------------------------------------------------
# 3. 릴레이 서버
# ---------------------------------------------------------------
say "· 릴레이 서버를 켭니다..."
: > "$LOG_SRV"
nohup python "$SERVER" >>"$LOG_SRV" 2>&1 &
SRV_PID=$!
printf '%s' "$SRV_PID" > "$PID_SRV" 2>/dev/null || true

HEALTH_OK=0
for _i in $(seq 1 20); do
  if command -v curl >/dev/null 2>&1 \
     && curl -fsS "http://127.0.0.1:$PORT/health" >/dev/null 2>&1; then
    HEALTH_OK=1
    break
  fi
  sleep 0.5
done
if [ "$HEALTH_OK" -eq 1 ]; then
  say "  ✔ 서버 준비 완료 (127.0.0.1:$PORT)"
else
  say "  ✘ 서버가 응답하지 않습니다. 로그:"
  tail -n 15 "$LOG_SRV" 2>/dev/null | sed 's/^/    /'
  exit 1
fi

# ---------------------------------------------------------------
# 4. 외부 접속 터널
# ---------------------------------------------------------------
say "· 외부 접속 주소를 여는 중... (10~30초)"
if ! open_tunnel; then
  say ""
  say "터널을 열지 못했습니다. Wi-Fi 연결을 확인하고 다시 실행해 주세요."
  say "    bash ~/start_relay.sh"
  exit 1
fi

# ---------------------------------------------------------------
# 5. 계속 지켜보기 (끊기면 다시 연결)
# ---------------------------------------------------------------
say "· 이제부터 연결을 계속 지켜봅니다. (끄려면 Ctrl+C)"
while true; do
  sleep 20

  if [ -z "$(device_state)" ] && [ -s "$PORTFILE" ]; then
    run_to 20 "$ADB" connect "127.0.0.1:$(cat "$PORTFILE")" >/dev/null 2>&1 || true
  fi

  if [ -n "$SRV_PID" ] && ! kill -0 "$SRV_PID" 2>/dev/null; then
    say "· 서버가 멈춰 다시 켭니다..."
    nohup python "$SERVER" >>"$LOG_SRV" 2>&1 &
    SRV_PID=$!
    printf '%s' "$SRV_PID" > "$PID_SRV" 2>/dev/null || true
  fi

  if [ -n "$CF_PID" ] && ! kill -0 "$CF_PID" 2>/dev/null; then
    say "· 터널이 끊겨 다시 엽니다... (주소가 바뀝니다)"
    if open_tunnel; then
      say "· 새 주소를 위에서 확인해 피클 채팅에 다시 붙여넣어 주세요."
    else
      sleep 10
    fi
  fi
done
