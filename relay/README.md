# 📱 갸꿀 릴레이 (Y700 태블릿 원격 제어)

안드로이드 태블릿(레노버 Y700 4세대, Android 15) **혼자서** 화면을 보내고 터치·입력을 받는 중계 서버입니다.
PC 없이 Termux + 무선 디버깅(ADB, 127.0.0.1) + Cloudflare 퀵 터널로 동작합니다.

## 설치 (태블릿 Termux에서 한 줄)

```bash
curl -fsSL https://ksb199704-bit.github.io/gyakkul-office/relay/setup.sh -o ~/setup.sh && bash ~/setup.sh
```

먼저 Termux 본체와 Termux:API 앱을 GitHub Releases에서 설치해 두어야 합니다.
(플레이스토어 버전 Termux는 더 이상 업데이트되지 않습니다.)

- Termux: https://github.com/termux/termux-app/releases/latest
- Termux:API: https://github.com/termux/termux-api/releases/latest

## 실행

```bash
bash ~/start_relay.sh
```
무선 디버깅 포트(처음 한 번은 페어링 코드)를 물어보고, 마지막에 두 줄을 보여 줍니다.

```
접속 주소: https://xxxx.trycloudflare.com
비밀 토큰: xxxxxxxxxxxxxxxxxxxxxxxx
```

## 파일

| 파일 | 하는 일 |
| --- | --- |
| `setup.sh` | 패키지 설치, `server.py`·`start.sh` 내려받기, 토큰 생성, `~/start_relay.sh` 만들기 |
| `start.sh` | adb 연결 → 서버 실행 → 터널 열기, 끊기면 자동 재연결 |
| `server.py` | 127.0.0.1:8765 HTTP 서버 (표준 라이브러리만 사용) |

## API

`/health` 를 뺀 모든 요청에 `Authorization: Bearer <토큰>` 헤더가 필요합니다.

| 메서드 | 경로 | 본문 |
| --- | --- | --- |
| GET | `/health` | – (토큰 불필요) |
| GET | `/screen` | – (PNG) |
| POST | `/tap` | `{"x":120,"y":800}` |
| POST | `/swipe` | `{"x1":..,"y1":..,"x2":..,"y2":..,"ms":300}` |
| POST | `/key` | `{"keycode":"HOME"}` 또는 `{"keycode":4}` |
| POST | `/clipboard` | `{"text":"..."}` |
| POST | `/text` | `{"text":"...","paste":true}` |
| POST | `/open_url` | `{"url":"https://..."}` |
| POST | `/launch` | `{"package":"com.android.chrome"}` |
| POST | `/adb` | `{"action":"connect","port":37123}` / `pair` + `code` / `devices` |

## 운영 팁

- 태블릿은 충전기를 꽂고 화면 꺼짐 시간을 길게 두세요.
- `설정 → 앱 → Termux → 배터리 → 제한 없음` 으로 두면 벤더 절전 기능이 Termux를 죽이지 않습니다.
- Termux를 최근 앱 목록에서 밀어 지우면 원격 제어가 끊깁니다.
- 재부팅 뒤에는 무선 디버깅을 다시 켜고 `bash ~/start_relay.sh` 를 다시 실행해야 합니다 (포트가 바뀝니다).
- 한글 붙여넣기가 안 되는 앱이 있으면 같은 자리를 길게 눌러(`/swipe` x1=x2, ms=800) 나오는 '붙여넣기'를 누르면 됩니다.

## 보안
- 서버는 `127.0.0.1` 에서만 열리고, 바깥에는 Cloudflare 터널로만 나갑니다.
- 퀵 터널 주소는 임의 문자열이지만 공개 주소이므로 **비밀 토큰을 아는 사람만** 조작할 수 있습니다.
- 토큰은 `~/.gyakkul_relay/token` (권한 600)에 있습니다. 바꾸려면 그 파일을 지우고 `setup.sh`를 다시 실행하세요.
- 기기에서 무선 디버깅을 끄면 즉시 접근이 끊깁니다.
