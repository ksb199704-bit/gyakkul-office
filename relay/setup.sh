#!/data/data/com.termux/files/usr/bin/bash
# ============================================================
#  갸꿀 릴레이 설치 스크립트  (Y700 태블릿 Termux용)
#  실행:  bash ~/setup.sh
#  다시 실행해도 안전합니다.
# ============================================================
set -u

BASE_URL="${RELAY_BASE_URL:-https://ksb199704-bit.github.io/gyakkul-office/relay}"
DIR="$HOME/.gyakkul_relay"
STAMP="$(date +%s 2>/dev/null || echo 0)"
PKG_OK=1

say() { printf '%s\n' "$*"; }
bar() { printf '────────────────────────────────────────────\n'; }
have() { command -v "$1" >/dev/null 2>&1; }
ver() {
  # 버전 확인은 오래 걸리면 그냥 넘긴다.
  if command -v timeout >/dev/null 2>&1; then
    timeout 8 "$@" 2>&1 | head -n1
  else
    "$@" 2>&1 | head -n1
  fi
}

bar
say " 갸꿀 릴레이 설치를 시작합니다."
bar
say ""

# ---------- 0. Termux 확인 ----------
if [ -z "${PREFIX:-}" ] || [ ! -d "$PREFIX" ]; then
  say "⚠️  이 스크립트는 안드로이드 태블릿의 Termux 앱 안에서 실행해야 합니다."
  say "   Termux를 열고 아래 명령을 붙여넣어 주세요:"
  say "   bash ~/setup.sh"
  exit 1
fi

# ---------- 1. 기본 도구 ----------
if ! have curl; then
  say "· curl 설치 중..."
  pkg install -y curl || true
fi

# ---------- 2. 필요한 패키지 ----------
say "· 패키지 목록을 새로 고칩니다. (1~2분 걸릴 수 있어요)"
pkg update -y || say "  (패키지 목록 갱신에 실패했지만 계속 진행합니다)"

say "· python, android-tools(adb), termux-api, curl, procps 설치 중..."
pkg install -y python android-tools termux-api curl procps || PKG_OK=0

if ! have cloudflared; then
  say "· cloudflared(외부 접속 터널) 설치 중..."
  pkg install -y cloudflared || true
fi

if ! have cloudflared; then
  say "· 기본 저장소에 cloudflared가 없어 tur-repo를 추가합니다..."
  pkg install -y tur-repo || true
  pkg update -y || true
  pkg install -y cloudflared || true
fi

say ""
if have python; then say "  ✔ python: $(ver python --version)"; else say "  ✘ python 설치 실패"; PKG_OK=0; fi
if have adb; then say "  ✔ adb: $(ver adb --version)"; else say "  ✘ adb 설치 실패"; PKG_OK=0; fi
if have cloudflared; then say "  ✔ cloudflared: $(ver cloudflared --version)"; else say "  ✘ cloudflared 설치 실패"; PKG_OK=0; fi
if have termux-clipboard-set; then say "  ✔ termux-api: 준비됨"; else say "  ! termux-api 명령이 없습니다 (Termux:API 앱을 함께 설치해야 한글 붙여넣기가 됩니다)"; fi
say ""

if [ "$PKG_OK" -ne 1 ]; then
  say "⚠️  일부 도구 설치에 실패했습니다."
  say "   인터넷(Wi-Fi) 연결을 확인한 뒤 이 스크립트를 한 번 더 실행해 주세요."
  say "   계속 진행은 하되, 위에서 ✘ 표시된 항목은 나중에 꼭 다시 설치해야 합니다."
  say ""
fi

# ---------- 3. 폴더와 파일 내려받기 ----------
mkdir -p "$DIR"

fetch() {
  # $1 = 파일 이름
  curl -fsSL --retry 3 --connect-timeout 15 \
    -H "Cache-Control: no-cache" \
    "$BASE_URL/$1?v=$STAMP" -o "$DIR/$1"
}

say "· 릴레이 파일을 내려받습니다..."
if fetch server.py && fetch start.sh; then
  if head -n 5 "$DIR/server.py" | grep -q "python" && head -n 3 "$DIR/start.sh" | grep -q "bash"; then
    say "  ✔ server.py, start.sh 준비 완료"
  else
    say "  ✘ 내려받은 파일이 올바르지 않습니다. 잠시 뒤 다시 실행해 주세요."
    exit 1
  fi
else
  say "  ✘ 파일을 내려받지 못했습니다. Wi-Fi 연결을 확인해 주세요."
  exit 1
fi
chmod 700 "$DIR/start.sh" 2>/dev/null || true

# ---------- 4. 비밀 토큰 ----------
if [ ! -s "$DIR/token" ]; then
  python -c "import secrets; print(secrets.token_urlsafe(24))" > "$DIR/token" 2>/dev/null \
    || python3 -c "import secrets; print(secrets.token_urlsafe(24))" > "$DIR/token"
  say "· 새 비밀 토큰을 만들었습니다."
else
  say "· 기존 비밀 토큰을 그대로 사용합니다."
fi
chmod 600 "$DIR/token"
TOKEN_VALUE="$(cat "$DIR/token")"

# ---------- 5. 실행 명령 만들기 ----------
cat > "$HOME/start_relay.sh" <<'WRAPPER'
#!/data/data/com.termux/files/usr/bin/bash
# 갸꿀 릴레이 실행 (setup.sh 가 만든 파일)
exec bash "$HOME/.gyakkul_relay/start.sh" "$@"
WRAPPER
chmod 700 "$HOME/start_relay.sh"
say "· 실행 명령 준비 완료: bash ~/start_relay.sh"
say ""

# ---------- 6. 다음 단계 안내 ----------
bar
say " ✅ 설치가 끝났습니다!"
bar
say ""
say " 이제 태블릿에서 아래 네 단계만 해 주세요."
say ""
say " 1) 설정 → 태블릿 정보 → '소프트웨어 버전'을 7번 연속 톡톡"
say "    (화면 아래에 '개발자 모드가 켜졌습니다'가 뜹니다)"
say ""
say " 2) 설정 → 개발자 옵션 → '무선 디버깅' 켜기"
say "    ※ Wi-Fi에 연결된 상태여야 합니다. (인터넷은 없어도 됨)"
say ""
say " 3) '무선 디버깅' 안의 [페어링 코드로 기기 페어링]을 눌러 두세요."
say "    창에 포트 번호와 6자리 코드가 나옵니다. 창은 닫지 말고,"
say "    Termux와 설정을 위/아래 두 화면으로 나눠 놓으면 편합니다."
say ""
say " 4) Termux로 돌아와 아래 명령을 실행하고, 물어보는 값을 입력하세요:"
say ""
say "      bash ~/start_relay.sh"
say ""
bar
say " 실행하면 마지막에 이렇게 두 줄이 크게 나옵니다."
say ""
say "   접속 주소: https://....trycloudflare.com"
say "   비밀 토큰: ${TOKEN_VALUE}"
say ""
say " 이 두 줄을 피클 채팅에 그대로 붙여넣어 주세요!"
say ""
say " ※ 태블릿은 충전기를 꽂고, 화면이 꺼지지 않게 해 두세요."
say "    Termux 알림의 [Acquire wakelock]을 켜 두면 더 안정적입니다."
say ""
say " ※ 마지막 준비 두 가지 (한 번만 하면 됩니다)"
say "   · 설정 → 앱 → Termux → 배터리 → '제한 없음'(또는 '최적화 안 함')"
say "     태블릿이 Termux를 잠재우지 않게 하는 설정입니다."
say "   · Termux는 최근 앱 목록에서 밀어 지우지 마세요. 지우면 원격 제어가 끊깁니다."
bar
