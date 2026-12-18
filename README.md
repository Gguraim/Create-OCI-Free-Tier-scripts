# Oracle Cloud 무료 서버(A1) 생성·확장 도우미

Oracle Cloud **Always Free**의 ARM 서버(`VM.Standard.A1.Flex`)를 질문에 답하는 것만으로 만들고 키워 주는 스크립트예요.
무료 서버는 자리가 부족해서(`Out of host capacity`) 생성이 자주 실패해요. 이 스크립트는 **자리가 날 때까지 알아서 재시도**하고, Discord·텔레그램·Slack으로 진행 상황을 알려 줘요.

## 하는 일

- **처음 쓰는 사람용 설정 마법사**: API 키를 어디서 받는지 안내하고, 서브넷(네트워크)·SSH 키·가용 영역을 자동으로 만들거나 찾아요.
- **무료 한도 보호**: 최대 4 OCPU / 24GB RAM / 부트 볼륨 200GB를 넘는 값은 거절해요.
- **추천 사양 제시**: 빨리 만들려면 2 OCPU / 12GB / 부트 50 또는 100GB를 추천해요.
- **생성 후 자동 확장(선택)**: 먼저 작게 만든 뒤 최대치(4 / 24GB / 200GB)로 키울지 미리 물어봐요.
- **다시 실행하면**: 같은 이름의 서버가 있으면 새로 만들지 않고, 현재 사양을 보여 준 뒤 키울지 한 번 물어봐요.
- **이미 있는 인스턴스 관리**: 콘솔에서 먼저 만든 A1 서버가 있으면 목록에서 골라 바로 키울 수 있어요.
- **이름 기본값**: 마지막으로 쓴 서버 이름을 기억해요. 저장된 이름이 없으면 계정의 A1 서버를 찾아서, 하나뿐이면 그 이름을 기본값으로 보여 줘요.
- 질문이 끝나면 **백그라운드**로 돌아가요. 알림(Discord / 텔레그램 / Slack)은 선택이에요. 메시지 한 개를 계속 고쳐서 보여 줘요([알림 설정](#알림-설정-discord--텔레그램--slack)).
  알림 메시지 예시 (생성 완료 후):
  ```
  서버: pz-server (2 OCPU / 12GB / 볼륨 100GB)
  시도: 26회 | 경과: 1h 12m
  마지막 결과:
  | 상태 RUNNING
  | 공인 IP 203.0.113.10
  | ssh -i oracle_pz ubuntu@203.0.113.10
  갱신: 12-16 15:58:55 KST
  ```

## 준비물

1. 오라클 클라우드 계정(무료 가입) — <https://cloud.oracle.com>
2. OCI CLI (`oci` 명령). 없으면 마법사가 설치 방법을 알려 줘요.
3. `python3`와 `curl` (Linux / macOS)

## 사용법

### Linux / macOS

```bash
git clone https://github.com/Gguraim/Create-OCI-Free-Tier-scripts.git
cd Create-OCI-Free-Tier-scripts
chmod +x oracle.sh
./oracle.sh
```

- macOS는 `python3`가 없으면 `xcode-select --install` 또는 `brew install python`이 필요해요. OCI CLI는 `brew install oci-cli`로 설치할 수 있어요.
- 로그 보기: `tail -f oracle.log` (키우기는 `resize.log`, 저장소 폴더에서 실행)
- 중단: `pkill -f oracle.sh`

### Windows (PowerShell)

```powershell
git clone https://github.com/Gguraim/Create-OCI-Free-Tier-scripts.git
cd Create-OCI-Free-Tier-scripts
powershell -ExecutionPolicy Bypass -File .\oracle.ps1
```

- **Windows Terminal + PowerShell 5.1 이상**을 권장해요. SSH 키 생성에 Windows 기본 OpenSSH 클라이언트가 필요해요.
- 백그라운드로 도는 동안 PC를 켜 두세요(절전/종료되면 멈춰요).
- 로그 보기: `Get-Content .\oracle.log -Encoding UTF8 -Wait -Tail 20` (`-Encoding UTF8`이 없으면 한글이 깨져요)
- 중단: 실행할 때 화면에 나온 `Stop-Process -Id <PID>` 명령을 쓰세요.
- ⚠️ Windows 버전은 아직 실제 환경에서 충분히 테스트되지 않았어요. 문제가 생기면 이슈로 알려 주세요.
- WSL을 쓰면 Linux용 `oracle.sh`를 그대로 쓸 수 있어요.

## 처음 실행하면

1. "처음 오라클 프리티어를 만드시나요?"에서 **1**을 고르면 마법사가 시작돼요.
   - **3) 이미 인스턴스가 있어요**: 계정의 A1 인스턴스 목록을 조회해서 고를 수 있어요. 고른 인스턴스의 현재 사양을 보여 주고 최대치로 키울지 물어봐요. 고른 인스턴스는 `.env`의 `INSTANCE_NAME`에 저장돼서, 다음 실행부터 이름 질문의 기본값이 돼요.
     - 설정이 아직 없으면 아래 2~3단계(API 키)를 먼저 거쳐요. 가용 영역과 서브넷은 고른 인스턴스 것을 써서 네트워크를 새로 만들지 않아요.
     - 이미 설정했다면 `./oracle.sh setup`(Windows는 `.\oracle.ps1 setup`)에서 3번을 고르면 키 입력 없이 바로 조회해요.
     - A1이 아닌 인스턴스(예: AMD 마이크로)는 이 스크립트로 키울 수 없어서 목록에서 빠져요. 루트 구획(compartment)의 인스턴스만 조회해요.
2. 오라클 콘솔의 **내 프로필 → API 키 → API 키 추가 → API 키 쌍 생성 → 개인 키 다운로드 → 추가**를 누르면 **구성 파일 미리보기**가 나와요. 그 내용 전체를 붙여 넣으세요.
3. 다운로드한 개인 키(`.pem`) 내용을 붙여 넣으세요.
4. 서브넷이 없으면 인터넷 연결이 포함된 네트워크를 자동으로 만들어요(SSH 22번 포트는 열려요).
5. 설정은 **이 저장소 폴더 안**에 저장돼요. `.env`(CID, 서브넷, 알림 등)는 폴더 바로 아래에, OCI 인증 정보(`config`, `oci.pem`)는 `.oracle/` 폴더에 들어가요. 이름이 점(.)으로 시작해서 macOS/Linux에서는 숨김 파일로 보여요(`ls -a`로 확인). 서버 접속용 SSH 키만 `~/.ssh/oracle_pz`(Windows는 `%USERPROFILE%\.ssh\oracle_pz`)에 따로 저장돼요. 저장소 폴더를 지워도 서버에 접속할 수 있게 하려는 거예요.
   - 이전 버전을 쓰던 분은 처음 실행할 때 `~/oracle/`의 설정이 자동으로 복사돼요. 잘 동작하면 `~/oracle/` 폴더는 지워도 돼요.

설정을 다시 하려면 `./oracle.sh setup` (Windows는 `.\oracle.ps1 setup`). 다시 설정해도 알림 설정은 그대로 남아요(Enter=그대로).

## 알림 설정 (Discord / 텔레그램 / Slack)

설정 마법사 마지막에 물어봐요. 알림만 따로 설정하거나 바꾸려면:

```bash
./oracle.sh notify
```

(Windows는 `.\oracle.ps1 notify`) 각 질문에서 **Enter는 그대로 두기(처음이면 건너뛰기)**, **`-`는 지우기**예요. 여러 곳을 같이 써도 되고, 설정이 끝나면 테스트 메시지를 보내서 잘 연결됐는지 알려 줘요.

| 서비스 | 준비할 것 | 동작 |
| --- | --- | --- |
| Discord | 채널 설정 → 연동 → 웹후크 → 새 웹후크 → **웹후크 URL 복사** | 메시지 한 개를 계속 고쳐요 |
| 텔레그램 | 텔레그램에서 **@BotFather** → `/newbot` → 받은 **봇 토큰**(`123456:ABC...`). 그 봇에게 아무 메시지나 보내 두면 채팅 ID는 자동으로 찾아요 | 메시지 한 개를 계속 고쳐요 |
| Slack (간단) | Slack 앱 만들기 → **Incoming Webhooks** 켜기 → 채널 고르기 → `https://hooks.slack.com/...` 주소 | 메시지를 고칠 수 없어서 **시작·완료·중단 소식만** 새 메시지로 보내요 |
| Slack (봇 토큰) | Slack 앱 만들기 → OAuth 권한 `chat:write` 추가 → 설치 → **Bot User OAuth Token**(`xoxb-...`). 보낼 채널에서 `/invite @앱이름`으로 봇을 초대하고, 채널 ID(채널 정보 맨 아래 `C...`) 또는 `#채널이름`을 입력 | 메시지 한 개를 계속 고쳐요 |

값은 `.env`에 저장돼요: `HOOK`(Discord), `TG_TOKEN`·`TG_CHAT`(텔레그램), `SLACK_WEBHOOK` 또는 `SLACK_TOKEN`·`SLACK_CHANNEL`(Slack).

## 알아 둘 점

- **부트 볼륨은 OCI 쪽만 늘어나요.** 확장 후 서버 안에서 `growpart`, `resize2fs`를 직접 실행해야 실제 용량이 커져요(실행할 명령은 로그에 나오고, 알림으로도 알려 줘요).
- 사양을 바꾸면 서버가 **재부팅**돼요.
- 부트 볼륨은 **줄일 수 없어요**. 무료 한도(200GB)는 부트 볼륨만으로 모두 찰 수 있어요.
- **무료 200GB는 계정 전체 합계예요.** 다른 서버(예: AMD 마이크로 인스턴스)의 부트 볼륨이나 블록 볼륨이 이미 있으면, 이 서버를 200GB로 키울 때 한도를 넘어 과금될 수 있어요. 키우기 전에 콘솔의 **스토리지 → 블록 볼륨 / 부트 볼륨**에서 사용량을 확인하세요.
- 사양 입력 시 RAM은 OCPU 1개당 최소 1GB가 필요해요(예: 4 OCPU면 RAM 4GB 이상).
- 한도를 넘으면 과금될 수 있어요(특히 유료 전환한 계정). 사용량은 직접 확인하세요.
- **오라클 콘솔의 "부트 볼륨 바꾸기"에서 기존 볼륨을 삭제하면 데이터가 사라져요.** 이 스크립트는 그 기능을 쓰지 않아요.
- **"OCI 인증 설정 파일(config)이 없어요" / "API 키 파일이 없어요"** 가 나오면 `./oracle.sh setup`(Windows: `.\oracle.ps1 setup`)으로 API 키를 다시 등록하세요. 이미 만든 서버가 있으면 3번을 고르면 돼요.

## 보안

- `.env` 파일과 `.oracle/` 폴더(`config`, `oci.pem`)에는 **비밀 정보**가 들어 있어요. 절대 공유하거나 깃허브에 올리지 마세요(`.gitignore`에 이미 제외돼 있어요).
- **저장소 폴더를 zip으로 압축해서 공유하면 키도 같이 나가요.** `.gitignore`는 git에 올라가는 것만 막아 줘요. 공유할 때는 `.env`와 `.oracle/`을 빼거나 깃허브 주소를 알려 주세요.
- 저장소 폴더를 지우거나 `git clean -x`를 실행하면 설정도 지워져요. 그때는 `./oracle.sh setup`으로 다시 설정하세요.
- 개인 키, 웹훅 주소(Discord·Slack), 봇 토큰(텔레그램·Slack)은 터미널에만 붙여 넣고 채팅·이슈에 올리지 마세요. 노출되면 콘솔에서 API 키를 삭제하고, 웹훅은 다시 만들고, 봇 토큰은 새로 발급하세요(텔레그램은 @BotFather의 `/revoke`, Slack은 앱 설정에서 토큰 재발급).

## 파일

| 파일 | 설명 |
| --- | --- |
| `oracle.sh` | Linux / macOS용 (macOS 기본 bash 3.2를 고려해 작성) |
| `oracle.ps1` | Windows PowerShell용 |

> 이 스크립트는 비공식 도구이며 Oracle과 무관해요. 사용으로 생기는 비용과 문제는 사용자 책임이에요.
