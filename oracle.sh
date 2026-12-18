#!/usr/bin/env bash
# oracle.sh - Oracle Cloud 무료(Always Free) A1 서버 생성/확장 도우미 (Linux / macOS)
# 사용법: ./oracle.sh        (처음이면 설정 마법사가 먼저 실행돼요)
#         ./oracle.sh setup  (설정을 다시 하고 싶을 때)
#         ./oracle.sh notify (알림 Discord/텔레그램/Slack 만 설정할 때)
BASE="$(cd "$(dirname "$0")" && pwd)"
SELF="$BASE/$(basename "$0")"
export PATH="$HOME/bin:$HOME/oci-env/bin:$HOME/lib/oracle-cli/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
# .env는 스크립트 폴더에, OCI 인증 정보(config, oci.pem)는 .oracle/ 에 저장해요 (SSH 키만 ~/.ssh)
ENV_FILE="$BASE/.env"
D="$BASE/.oracle"
OLD_D="$HOME/oracle"   # 이전 버전의 저장 위치
# oci 가 화면에 안 보이는 질문(설정 파일 생성, 키 비밀번호 등)을 띄우고 멈추지 않도록 모든 호출의 입력을 막아요
oci() { command oci "$@" </dev/null; }
FREE_OC=4; FREE_MEM=24
# oci 오류 출력(JSON 여러 줄)에서 사람이 읽을 한 줄을 골라요: "message" 줄, 없으면 마지막 줄
oci_err_line() {
  local m; m=$(grep -m1 '"message"' "$1")
  [ -z "$m" ] && m=$(grep -m1 -iE '^ERROR|Could not|passphrase|Do you want' "$1")
  [ -z "$m" ] && m=$(grep -v '^[[:space:]]*$' "$1" | tail -1)
  printf '%s' "$m" | sed 's/^[[:space:]]*//' | cut -c1-300
}
# A1 인스턴스를 조회해서 고르게 해요. 고른 값은 PICK_ID / PICK_NAME / PICK_AD 에 넣어요
# 반환: 0=골랐음, 2=고를 수 있는 A1 인스턴스가 없음, 1=조회 실패
pick_instance() {
  local J ROWS SEL SKIP=0 a b c d e f i
  P_IDS=(); P_NAMES=(); P_ADS=(); P_INFO=()
  echo "인스턴스를 조회하는 중..."
  if ! J=$(oci compute instance list --compartment-id "$1" --all 2>"$D/.pick.err"); then
    echo "인스턴스 조회에 실패했어요: $(oci_err_line "$D/.pick.err")"; rm -f "$D/.pick.err"; return 1
  fi
  rm -f "$D/.pick.err"
  ROWS=$(printf '%s' "$J" | python3 -c '
import json, sys
raw = sys.stdin.read().strip()
items = json.loads(raw).get("data", []) if raw else []
live = [i for i in items if i.get("lifecycle-state") not in ("TERMINATED", "TERMINATING")]
a1 = [i for i in live if i.get("shape") == "VM.Standard.A1.Flex"]
for i in a1:
    sc = i.get("shape-config") or {}
    print("\t".join([i["id"], i.get("display-name") or "-", i.get("availability-domain") or "-",
                     "%d" % round(sc.get("ocpus") or 0), "%d" % round(sc.get("memory-in-gbs") or 0),
                     i.get("lifecycle-state") or "-"]))
print("SKIPPED\t%d" % (len(live) - len(a1)))
') || { echo "인스턴스 목록을 읽지 못했어요"; return 1; }
  while IFS=$'\t' read -r a b c d e f; do
    if [ "$a" = "SKIPPED" ]; then SKIP="$b"; continue; fi
    P_IDS+=("$a"); P_NAMES+=("$b"); P_ADS+=("$c"); P_INFO+=("$d OCPU / ${e}GB, $f")
  done <<< "$ROWS"
  if [ "${#P_IDS[@]}" -eq 0 ]; then
    echo "A1 인스턴스를 찾지 못했어요."
    [ "$SKIP" -gt 0 ] && echo " ※ A1이 아닌 인스턴스 ${SKIP}개는 이 스크립트로 키울 수 없어서 뺐어요"
    return 2
  fi
  echo "관리할 A1 인스턴스를 고르세요:"
  for i in "${!P_IDS[@]}"; do echo " $((i+1))) ${P_NAMES[$i]}  (${P_INFO[$i]})"; done
  [ "$SKIP" -gt 0 ] && echo " ※ A1이 아닌 인스턴스 ${SKIP}개는 이 스크립트로 키울 수 없어서 목록에서 뺐어요"
  while true; do
    read -r -p "선택 [1]: " SEL; SEL="${SEL:-1}"
    [[ "$SEL" =~ ^[0-9]+$ ]] && [ "$SEL" -ge 1 ] && [ "$SEL" -le "${#P_IDS[@]}" ] && break
    echo " 1~${#P_IDS[@]} 중에서 골라 주세요"
  done
  i=$((SEL-1))
  case "${P_NAMES[$i]}" in
    *[\"\$\`\\]*) echo "인스턴스 이름에 \" \$ \` \\ 문자가 있어서 쓸 수 없어요. 콘솔에서 이름을 바꾼 뒤 다시 해 주세요."; return 1 ;;
  esac
  PICK_ID="${P_IDS[$i]}"; PICK_NAME="${P_NAMES[$i]}"; PICK_AD="${P_ADS[$i]}"
  echo " ✔ 선택: $PICK_NAME"
}

# .env 의 $1 값을 $2 로 바꾸거나 없으면 추가해요
set_env_var() {
  [ -d "$D" ] || { mkdir -p "$D"; chmod 700 "$D"; }
  ( umask 177; grep -v "^$1=" "$ENV_FILE" > "$D/.env.tmp"; printf '%s="%s"\n' "$1" "$2" >> "$D/.env.tmp" ) && mv "$D/.env.tmp" "$ENV_FILE"
}

# ───────── 알림 (Discord / 텔레그램 / Slack) ─────────
# .env 값: HOOK(Discord 웹훅) / TG_TOKEN, TG_CHAT(텔레그램 봇) / SLACK_WEBHOOK 또는 SLACK_TOKEN, SLACK_CHANNEL
NOTIFY_KEYS="HOOK TG_TOKEN TG_CHAT SLACK_WEBHOOK SLACK_TOKEN SLACK_CHANNEL"
# 인자를 "키 값 키 값 ..." 로 받아 JSON 을 만들어요 (텔레그램 chat_id/message_id 숫자는 숫자로)
jbody() { python3 -c '
import json, re, sys
a = sys.argv[1:]; d = {}
for k, v in zip(a[::2], a[1::2]):
    d[k] = int(v) if k in ("chat_id", "message_id") and re.fullmatch(r"-?\d+", v) else v
print(json.dumps(d))' "$@"; }
# 표준 입력의 JSON 에서 a.b 경로의 값을 꺼내요 (없으면 빈 줄)
pyj() { python3 -c '
import json, sys
try: d = json.load(sys.stdin)
except Exception: d = None
for k in sys.argv[1].split("."):
    d = d.get(k) if isinstance(d, dict) else None
print("" if d is None else d)' "$1"; }
# HTTP 요청: creq 방식 주소 [헤더]  (본문은 표준 입력의 JSON)
# 토큰·웹훅 주소가 프로세스 목록(ps)에 보이지 않도록 curl 설정(-K)으로 넘기고, 15초 넘게 걸리면 포기해요
creq() {
  local M="$1" U="$2" H="${3:-}"
  if [ "$M" = GET ]; then
    curl -s -m 15 -K <(printf 'url = "%s"\n' "$U"; [ -n "$H" ] && printf 'header = "%s"\n' "$H")
  else
    curl -s -m 15 -X "$M" -H 'Content-Type: application/json; charset=utf-8' -d @- -K <(printf 'url = "%s"\n' "$U"; [ -n "$H" ] && printf 'header = "%s"\n' "$H")
  fi
}
# Slack 은 & < > 를 바꿔 써야 그대로 보여요
slack_esc() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }
notify_state() { if [ -n "$1" ]; then echo "설정됨"; else echo "없음"; fi; }
# .env 에 안전하게 쓸 수 없는 문자(" $ ` \)가 있으면 거절해요
safe_val() { case "$1" in *[\"\$\`\\]*) echo " ! 쓸 수 없는 문자(\" \$ \` \\)가 있어서 건너뛰어요"; return 1 ;; esac; }

# 알림 설정 (setup 마지막 단계, 또는 ./oracle.sh notify). Enter=그대로 두기(처음이면 건너뛰기), -=지우기
notify_setup() {
  local v c
  echo; echo "──── 알림 설정 (모두 선택이에요. Enter=그대로 두기/건너뛰기, -=지우기) ────"
  echo "진행 상황을 Discord, 텔레그램, Slack 으로 받을 수 있어요. 여러 곳을 같이 써도 돼요."
  read -r -p "1) Discord 웹훅 주소 (지금: $(notify_state "$HOOK")): " v
  v="${v#OCI_API_KEY}"; v="${v//[[:space:]]/}"
  case "$v" in
    "") ;;
    -) HOOK="" ;;
    https://*) safe_val "$v" && HOOK="$v" ;;
    *) echo " ! 웹훅 주소는 https:// 로 시작해야 해요. 건너뛰어요" ;;
  esac
  read -r -p "2) 텔레그램 봇 토큰 (BotFather 에서 받은 123456:ABC..., 지금: $(notify_state "$TG_TOKEN")): " v
  v="${v//[[:space:]]/}"
  case "$v" in
    "") ;;
    -) TG_TOKEN=""; TG_CHAT="" ;;
    *)
      if [[ "$v" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]]; then
        echo "   텔레그램에서 그 봇에게 아무 메시지나 보낸 뒤 Enter 를 누르세요 (채팅 ID를 자동으로 찾아요)"; read -r _
        c=$(creq GET "https://api.telegram.org/bot$v/getUpdates" | python3 -c '
import json, sys
try: r = json.load(sys.stdin).get("result") or []
except Exception: r = []
cid = ""
for u in r:
    for k in ("message", "channel_post", "my_chat_member", "edited_message"):
        ch = (u.get(k) or {}).get("chat") or {}
        if "id" in ch: cid = str(ch["id"])
print(cid)')
        if [ -n "$c" ]; then echo "   ✔ 채팅 ID: $c"
        else read -r -p "   채팅 ID를 못 찾았어요. 직접 입력하세요 (숫자 또는 @채널이름, Enter=건너뛰기): " c; c="${c//[[:space:]]/}"; fi
        if [[ "$c" =~ ^-?[0-9]+$ ]] || [[ "$c" =~ ^@[A-Za-z0-9_]+$ ]]; then TG_TOKEN="$v"; TG_CHAT="$c"
        else echo " ! 채팅 ID가 없어서 텔레그램은 건너뛰어요"; fi
      else
        echo " ! 봇 토큰 형식이 아니에요 (숫자:문자 형태). 건너뛰어요"
      fi ;;
  esac
  read -r -p "3) Slack Incoming Webhook 주소 또는 봇 토큰 xoxb-... (지금: $(notify_state "$SLACK_WEBHOOK$SLACK_TOKEN")): " v
  v="${v//[[:space:]]/}"
  case "$v" in
    "") ;;
    -) SLACK_WEBHOOK=""; SLACK_TOKEN=""; SLACK_CHANNEL="" ;;
    https://hooks.slack.com/*)
      if safe_val "$v"; then
        SLACK_WEBHOOK="$v"; SLACK_TOKEN=""; SLACK_CHANNEL=""
        echo "   (Incoming Webhook 은 메시지를 고칠 수 없어서 시작·완료·중단 소식만 새 메시지로 보내요."
        echo "    한 메시지로 진행 상황을 계속 보려면 봇 토큰 xoxb-... 를 쓰세요)"
      fi ;;
    xoxb-*|xoxp-*)
      read -r -p "   보낼 채널 ID 또는 이름 (예: C0123ABCD 또는 #alerts, 봇을 그 채널에 초대해 두세요): " c; c="${c//[[:space:]]/}"
      if [ -n "$c" ] && safe_val "$v" && safe_val "$c"; then SLACK_TOKEN="$v"; SLACK_CHANNEL="$c"; SLACK_WEBHOOK=""
      else echo " ! 채널이 없어서 Slack 은 건너뛰어요"; fi ;;
    *) echo " ! https://hooks.slack.com/... 주소나 xoxb- 로 시작하는 봇 토큰이어야 해요. 건너뛰어요" ;;
  esac
  for k in $NOTIFY_KEYS; do set_env_var "$k" "${!k}"; done
  notify_test
}

# 설정된 곳마다 테스트 메시지를 보내고 결과를 알려 줘요
notify_test() {
  local T="🔔 oracle.sh 알림 테스트예요. 서버 생성·확장 소식을 여기로 보내요." R
  if [ -z "$HOOK$TG_TOKEN$SLACK_WEBHOOK$SLACK_TOKEN" ]; then
    echo "알림 없이 진행해요. 나중에 ./oracle.sh notify 로 설정할 수 있어요."; return 0
  fi
  echo "테스트 메시지를 보내요..."
  if [ -n "$HOOK" ]; then
    R=$(jbody content "$T" | creq POST "$HOOK?wait=true")
    if [ -n "$(printf '%s' "$R" | pyj id)" ]; then echo " ✔ Discord"; else echo " ✗ Discord 실패: $(printf '%s' "$R" | pyj message | cut -c1-150)"; fi
  fi
  if [ -n "$TG_TOKEN" ] && [ -n "$TG_CHAT" ]; then
    R=$(jbody chat_id "$TG_CHAT" text "$T" | creq POST "https://api.telegram.org/bot$TG_TOKEN/sendMessage")
    if [ "$(printf '%s' "$R" | pyj ok)" = True ]; then echo " ✔ 텔레그램"; else echo " ✗ 텔레그램 실패: $(printf '%s' "$R" | pyj description | cut -c1-150)"; fi
  fi
  if [ -n "$SLACK_TOKEN" ] && [ -n "$SLACK_CHANNEL" ]; then
    R=$(jbody channel "$SLACK_CHANNEL" text "$T" | creq POST https://slack.com/api/chat.postMessage "Authorization: Bearer $SLACK_TOKEN")
    if [ "$(printf '%s' "$R" | pyj ok)" = True ]; then echo " ✔ Slack"; else echo " ✗ Slack 실패: $(printf '%s' "$R" | pyj error) (봇을 채널에 초대했는지, chat:write 권한이 있는지 확인하세요)"; fi
  elif [ -n "$SLACK_WEBHOOK" ]; then
    R=$(jbody text "$T" | creq POST "$SLACK_WEBHOOK")
    if [ "$R" = ok ]; then echo " ✔ Slack"; else echo " ✗ Slack 실패: $(printf '%s' "$R" | cut -c1-150)"; fi
  fi
}

run_setup() (
# oracle_setup.sh - 처음 쓰는 사람을 위한 설정 마법사
ENVF="$ENV_FILE"
export OCI_CLI_SUPPRESS_FILE_PERMISSIONS_WARNING=True
type -P oci >/dev/null || {
  echo "OCI CLI(oci 명령)가 설치되어 있지 않아요. 먼저 설치해 주세요:"
  if [ "$(uname -s)" = "Darwin" ]; then echo "  brew install oci-cli"; fi
  echo '  bash -c "$(curl -L https://raw.githubusercontent.com/oracle/oci-cli/master/scripts/install/install.sh)"'
  echo "설치 후 터미널을 다시 열고 oracle.sh를 실행하세요."; exit 1; }
mkdir -p "$D"; chmod 700 "$D"
echo "=== OCI 서버 만들기 ==="
echo "처음 오라클 프리티어를 만드시나요?"
echo " 1) 네, 처음이에요"
echo " 2) 아니요, 이미 설정했어요"
echo " 3) 이미 인스턴스가 있어요"
read -r -p "선택 [1]: " A; A="${A:-1}"
MODE=new; INAME=""; [ "$A" = "3" ] && MODE=existing
if [ "$A" = "2" ]; then
  [ -f "$ENVF" ] && { echo "설정이 이미 있어요: $ENVF"; exit 0; }
  if [ -f "$HOME/.oracle.env" ]; then
    ( umask 177; cat "$HOME/.oracle.env" > "$ENVF" )
    echo "기존 설정(~/.oracle.env)을 $ENVF 로 복사했어요"; exit 0
  fi
  echo "기존 설정을 찾지 못했어요. 1번(처음)으로 진행해 주세요."; exit 1
fi
# 3번 + 이미 설정이 있으면: 키를 다시 넣지 않고 바로 인스턴스를 골라요
if [ "$MODE" = existing ] && [ -f "$ENVF" ] && [ -f "$D/config" ]; then
  . "$ENVF"; export OCI_CLI_CONFIG_FILE="$D/config"
  pick_instance "$CID"; PRC=$?
  [ "$PRC" -eq 2 ] && echo "새로 만들려면 ./oracle.sh setup 에서 1번을 고르세요."
  [ "$PRC" -eq 0 ] || exit 1
  set_env_var INSTANCE_NAME "$PICK_NAME"
  echo " ✔ 관리할 인스턴스로 저장했어요: $PICK_NAME"; exit 10
fi
if [ -f "$ENVF" ]; then
  read -r -p "이미 설정이 있어요. 새로 만들까요? [y/N]: " Y
  [ "$Y" = "y" ] || [ "$Y" = "Y" ] || exit 0
fi
echo; echo "[1/3] API 키 만들기 (오라클 콘솔에서)"
echo " 1. cloud.oracle.com 로그인"
echo " 2. 오른쪽 위 사람 아이콘 → 내 프로필"
echo " 3. 왼쪽 아래 'API 키' → 'API 키 추가'"
echo " 4. 'API 키 쌍 생성' → '개인 키 다운로드' (파일은 보관만 하세요)"
echo " 5. '추가'를 누르면 나오는 '구성 파일 미리보기' 전체를 복사"
echo "※ 키와 구성 내용은 이 화면에만 붙여 넣으세요. 채팅에는 올리지 마세요."
echo; echo "[2/3] 구성 내용을 붙여 넣고, 빈 줄을 한 번 더 Enter 하세요"
CFG=""
while IFS= read -r L; do
  L="${L%$'\r'}"
  if [ -z "$L" ]; then [ -n "$CFG" ] && break; continue; fi
  CFG+="$L"$'\n'
done
getv() { printf '%s\n' "$CFG" | sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" | head -1 | tr -d ' \r'; }
USR=$(getv user); FP=$(getv fingerprint); TEN=$(getv tenancy); REG=$(getv region)
case "$USR" in ocid1.user*) ;; *) echo "user 값을 못 찾았어요. 구성 미리보기를 전체 복사했는지 확인해 주세요."; exit 1;; esac
case "$TEN" in ocid1.tenancy*) ;; *) echo "tenancy 값을 못 찾았어요."; exit 1;; esac
{ [ -n "$FP" ] && [ -n "$REG" ]; } || { echo "fingerprint 또는 region 값을 못 찾았어요."; exit 1; }
echo " ✔ 확인: 리전 $REG"
echo; echo "[3/3] 개인 키(.pem 파일 내용)를 붙여 넣으세요 (END 줄에서 자동 종료)"
KEY=""
while IFS= read -r L; do
  L="${L%$'\r'}"; [ -z "$L" ] && continue
  KEY+="$L"$'\n'
  case "$L" in -----END*PRIVATE\ KEY-----*) break;; esac
done
# 오라클에서 받은 키 파일 끝의 'OCI_API_KEY' 같은 남은 줄이 다음 질문의 답으로 들어가지 않게 비워요
if [ -t 0 ]; then while IFS= read -r -t 1 _; do :; done; fi
printf '%s' "$KEY" | head -1 | grep -q 'BEGIN' || { echo "개인 키 형식이 아니에요 (-----BEGIN ... 으로 시작해야 해요)"; exit 1; }
( umask 177; printf '%sOCI_API_KEY\n' "$KEY" > "$D/oci.pem" )   # 오라클에서 받은 형식 그대로 끝에 라벨 줄을 둬요
chmod 600 "$D/oci.pem"
printf '[DEFAULT]\nuser=%s\nfingerprint=%s\ntenancy=%s\nregion=%s\nkey_file=%s\n' "$USR" "$FP" "$TEN" "$REG" "$D/oci.pem" > "$D/config"
chmod 600 "$D/config"
export OCI_CLI_CONFIG_FILE="$D/config"
echo " ✔ 키 저장 완료. 인증 확인 중..."
ERRF="$D/.setup.err"
if ! ADJ=$(oci iam availability-domain list --compartment-id "$TEN" --query 'data[].name' 2>"$ERRF"); then
  echo "인증에 실패했어요. 구성/키가 같은 API 키의 것인지 확인해 주세요:"; tail -5 "$ERRF"; rm -f "$ERRF"; exit 1
fi
rm -f "$ERRF"
ADS=()
while IFS= read -r L; do [ -n "$L" ] && ADS+=("$L"); done < <(printf '%s' "$ADJ" | python3 -c 'import json,sys;print("\n".join(json.load(sys.stdin)))')
[ "${#ADS[@]}" -gt 0 ] || { echo "가용 영역 목록을 읽지 못했어요. oci 출력: $(printf '%s' "$ADJ" | head -3)"; exit 1; }
# 3번: 인스턴스를 고르면 가용 영역과 서브넷은 그 인스턴스 것을 써요 (네트워크를 새로 만들지 않아요)
if [ "$MODE" = existing ]; then
  pick_instance "$TEN"; PRC=$?
  if [ "$PRC" -eq 0 ]; then
    INAME="$PICK_NAME"; AD="$PICK_AD"
    SUBNET=$(oci compute vnic-attachment list --compartment-id "$TEN" --instance-id "$PICK_ID" --query 'data[0]."subnet-id"' --raw-output 2>/dev/null)
    [ "$SUBNET" = "null" ] && SUBNET=""
  elif [ "$PRC" -eq 2 ]; then
    echo "새로 만드는 쪽으로 이어서 진행할게요 (방금 넣은 키는 그대로 써요)."; MODE=new
  else
    exit 1
  fi
fi
if [ "$MODE" = new ]; then
  AD="${ADS[0]}"
  if [ "${#ADS[@]}" -gt 1 ]; then
    echo "가용 영역(서버가 놓일 데이터센터 구역)을 고르세요:"
    for i in "${!ADS[@]}"; do echo " $((i+1))) ${ADS[$i]}"; done
    read -r -p "선택 [1]: " N; N="${N:-1}"
    [[ "$N" =~ ^[0-9]+$ ]] && [ "$N" -ge 1 ] && [ "$N" -le "${#ADS[@]}" ] && AD="${ADS[$((N-1))]}"
  fi
fi
echo " ✔ 가용 영역: $AD"
mkdir -p "$HOME/.ssh"; chmod 700 "$HOME/.ssh"
[ -f "$HOME/.ssh/oracle_pz" ] || ssh-keygen -q -t rsa -b 4096 -N "" -f "$HOME/.ssh/oracle_pz" -C oracle
[ -f "$HOME/.ssh/oracle_pz.pub" ] || ssh-keygen -y -f "$HOME/.ssh/oracle_pz" > "$HOME/.ssh/oracle_pz.pub"
echo " ✔ 서버 접속용 SSH 키: ~/.ssh/oracle_pz"
if [ "$MODE" = new ]; then
  echo; echo "서버가 들어갈 네트워크(서브넷)를 찾는 중..."
  SUBNET=$(oci network subnet list --compartment-id "$TEN" --all --query 'data[?"lifecycle-state"==`AVAILABLE` && "prohibit-public-ip-on-vnic"==`false`].id | [0]' --raw-output 2>/dev/null)
  [ "$SUBNET" = "null" ] && SUBNET=""
  if [ -n "$SUBNET" ]; then
    echo " ✔ 기존 공용 서브넷을 사용해요"
  else
    echo "네트워크가 없어서 새로 만들어요 (인터넷 연결 포함)"
    read -r -p "서버에서 추가로 열 UDP 포트 (예: 16261-16262, Enter=건너뛰기): " PR
    PR="${PR#OCI_API_KEY}"; PR="${PR//[[:space:]]/}"
    VCN=$(oci network vcn create --compartment-id "$TEN" --cidr-block 10.0.0.0/16 --display-name oracle-vcn --wait-for-state AVAILABLE --query 'data.id' --raw-output) || exit 1
    IGW=$(oci network internet-gateway create --compartment-id "$TEN" --vcn-id "$VCN" --is-enabled true --display-name oracle-igw --wait-for-state AVAILABLE --query 'data.id' --raw-output) || exit 1
    RT=$(oci network vcn get --vcn-id "$VCN" --query 'data."default-route-table-id"' --raw-output)
    SL=$(oci network vcn get --vcn-id "$VCN" --query 'data."default-security-list-id"' --raw-output)
    oci network route-table update --rt-id "$RT" --force --wait-for-state AVAILABLE \
      --route-rules '[{"destination":"0.0.0.0/0","destinationType":"CIDR_BLOCK","networkEntityId":"'"$IGW"'"}]' > /dev/null || exit 1
    # SSH(22) + OCI 기본 보안 목록에 있던 ICMP 규칙(경로 MTU 탐색용)을 함께 유지해요
    RULES='[{"source":"0.0.0.0/0","protocol":"6","isStateless":false,"tcpOptions":{"destinationPortRange":{"min":22,"max":22}}}'
    RULES+=',{"source":"0.0.0.0/0","protocol":"1","isStateless":false,"icmpOptions":{"type":3,"code":4}}'
    RULES+=',{"source":"10.0.0.0/16","protocol":"1","isStateless":false,"icmpOptions":{"type":3}}'
    if [[ "$PR" =~ ^([0-9]+)(-([0-9]+))?$ ]]; then
      P1=$((10#${BASH_REMATCH[1]})); P2=$((10#${BASH_REMATCH[3]:-$P1}))
      if [ "$P1" -ge 1 ] && [ "$P1" -le "$P2" ] && [ "$P2" -le 65535 ]; then
        RULES+=',{"source":"0.0.0.0/0","protocol":"17","isStateless":false,"udpOptions":{"destinationPortRange":{"min":'"$P1"',"max":'"$P2"'}}}'
      else
        echo " ! UDP 포트 범위가 올바르지 않아 건너뛰어요: $PR"
      fi
    elif [ -n "$PR" ]; then
      echo " ! UDP 포트 형식이 올바르지 않아 건너뛰어요: $PR"
    fi
    RULES+=']'
    oci network security-list update --security-list-id "$SL" --force --wait-for-state AVAILABLE --ingress-security-rules "$RULES" > /dev/null || exit 1
    SUBNET=$(oci network subnet create --compartment-id "$TEN" --vcn-id "$VCN" --cidr-block 10.0.0.0/24 --display-name oracle-public --wait-for-state AVAILABLE --query 'data.id' --raw-output) || exit 1
    echo " ✔ 네트워크 생성 완료 (SSH 22번 포트 열림)"
  fi
fi
# 다시 setup 하는 경우 기존 알림 설정을 기억해 둬요 (아래 알림 설정에서 Enter=그대로)
OLDN=""; [ -f "$ENVF" ] && OLDN=$(grep -E "^($(echo $NOTIFY_KEYS | tr ' ' '|'))=" "$ENVF")
( umask 177; cat > "$ENVF" ) <<ENV
CID="$TEN"
AD="$AD"
SUBNET_ID="$SUBNET"
SSH_KEY_FILE="$HOME/.ssh/oracle_pz.pub"
OCI_CLI_CONFIG_FILE="$D/config"
ENV
chmod 600 "$ENVF"
[ -n "$INAME" ] && printf 'INSTANCE_NAME="%s"\n' "$INAME" >> "$ENVF"
HOOK=""; TG_TOKEN=""; TG_CHAT=""; SLACK_WEBHOOK=""; SLACK_TOKEN=""; SLACK_CHANNEL=""
eval "$OLDN"
notify_setup
echo; echo "설정 완료! $BASE 에 저장했어요:"
echo " ├ .env          (CID, 서브넷, 알림 등)"
echo " └ .oracle/"
echo "    ├ config     (OCI 인증 정보)"
echo "    └ oci.pem    (개인 키, 권한 600)"
if [ -n "$INAME" ]; then echo " ✔ 관리할 인스턴스: $INAME"; exit 10; fi
echo "이제 서버 사양을 고르세요."
)

# 이전 버전은 홈 폴더(~/oracle)에 저장했어요. 여기에 설정이 없으면 복사해 와요
# (옮기지 않고 복사: 업데이트 전에 시작한 백그라운드 작업이 예전 경로를 계속 쓸 수 있어요)
if [ ! -f "$ENV_FILE" ] && [ -f "$OLD_D/.env" ]; then
  mkdir -p "$D"; chmod 700 "$D"
  cp -p "$OLD_D/.env" "$ENV_FILE"
  for f in config oci.pem; do [ -f "$OLD_D/$f" ] && cp -p "$OLD_D/$f" "$D/$f"; done
  echo "이전 설정($OLD_D)을 이 폴더로 복사했어요. 잘 동작하면 $OLD_D 폴더는 지워도 돼요."
fi
# 폴더를 옮겨도 동작하도록 config의 키 경로를 현재 폴더 기준으로 맞춰요
if [ -f "$D/config" ] && [ -f "$D/oci.pem" ] && ! grep -qxF "key_file=$D/oci.pem" "$D/config"; then
  ( umask 177; awk -v k="key_file=$D/oci.pem" '/^key_file=/{print k; next} {print}' "$D/config" > "$D/config.tmp" ) && mv "$D/config.tmp" "$D/config"
fi
# ./oracle.sh notify : 알림(Discord/텔레그램/Slack)만 다시 설정해요
if [ "$1" = "notify" ]; then
  [ -f "$ENV_FILE" ] || { echo "설정 파일이 없어요. 먼저 ./oracle.sh 를 실행해서 설정을 마쳐 주세요."; exit 1; }
  . "$ENV_FILE"; notify_setup; exit 0
fi
PICKED=""
if [ "$1" = "setup" ] || { [ ! -f "$ENV_FILE" ] && [ -t 0 ]; }; then
  run_setup; RC=$?
  [ "$RC" -eq 10 ] && PICKED=1   # 3번에서 인스턴스를 골랐어요
  { [ "$RC" -eq 0 ] || [ "$RC" -eq 10 ]; } || exit 1
  [ "$1" = "setup" ] && exit 0
fi
[ -f "$ENV_FILE" ] && . "$ENV_FILE"
[ -n "$OCI_CLI_CONFIG_FILE" ] && export OCI_CLI_CONFIG_FILE
[ -f "$D/config" ] && { OCI_CLI_CONFIG_FILE="$D/config"; export OCI_CLI_CONFIG_FILE; }
# 인증 설정을 미리 확인해요. 없으면 oci 가 "새로 만들까요?" 같은 질문을 띄우고 그만둬요(Abort)
OCFG="${OCI_CLI_CONFIG_FILE:-$HOME/.oci/config}"; OCFG="${OCFG/#\~/$HOME}"
export OCI_CLI_CONFIG_FILE="$OCFG"
if [ ! -f "$OCFG" ]; then
  echo "OCI 인증 설정 파일(config)이 없어요: $OCFG"
  echo "./oracle.sh setup 을 실행해서 API 키를 다시 등록해 주세요. (새 설정은 $D/ 에 저장돼요)"
  exit 1
fi
OKEY=$(sed -n 's/^[[:space:]]*key_file[[:space:]]*=[[:space:]]*//p' "$OCFG" | head -1); OKEY="${OKEY/#\~/$HOME}"
if [ -z "$OKEY" ] || [ ! -f "$OKEY" ]; then
  echo "config 에 적힌 API 키 파일이 없어요: ${OKEY:-(key_file 줄이 없어요)}"
  echo "config 위치: $OCFG"
  echo "./oracle.sh setup 을 실행해서 API 키를 다시 등록해 주세요."
  exit 1
fi
if grep -q 'ENCRYPTED' "$OKEY" && ! grep -q '^[[:space:]]*pass_phrase' "$OCFG"; then
  echo "API 키 파일에 비밀번호가 걸려 있는데 config 에 pass_phrase 가 없어요: $OKEY"
  echo "오라클 콘솔에서 받은 키(비밀번호 없음)로 ./oracle.sh setup 을 다시 해 주세요."
  exit 1
fi
# oci 는 키 끝에 'OCI_API_KEY' 줄이 없으면 호출마다 경고를 띄워요.
# 이 폴더(.oracle)의 키에는 그 줄을 한 번 붙이고, 다른 곳의 키는 건드리지 않고 경고만 꺼요
if ! grep -q '^OCI_API_KEY' "$OKEY"; then
  if [ "$OKEY" = "$D/oci.pem" ]; then
    { [ -n "$(tail -c1 "$OKEY")" ] && echo; echo "OCI_API_KEY"; } >> "$OKEY"
  else
    export SUPPRESS_LABEL_WARNING=True
  fi
fi

# 알림 보내기: Discord / 텔레그램 / Slack 중 설정된 곳 모두
#  - Discord·텔레그램·Slack(봇 토큰)은 메시지 한 개를 계속 고쳐요 (MSG_ID / TG_ID / SL_TS)
#  - Slack Incoming Webhook 은 고칠 수 없어서, 재시도 중간 소식(DP_RETRY=1)은 건너뛰고 새 메시지로 보내요
dpost() {
  local R
  if [ -n "$HOOK" ]; then
    if [ -z "$MSG_ID" ]; then MSG_ID=$(jbody content "$1" | creq POST "$HOOK?wait=true" | pyj id)
    else jbody content "$1" | creq PATCH "$HOOK/messages/$MSG_ID" > /dev/null; fi
  fi
  if [ -n "$TG_TOKEN" ] && [ -n "$TG_CHAT" ]; then
    if [ -z "$TG_ID" ]; then TG_ID=$(jbody chat_id "$TG_CHAT" text "$1" | creq POST "https://api.telegram.org/bot$TG_TOKEN/sendMessage" | pyj result.message_id)
    else jbody chat_id "$TG_CHAT" message_id "$TG_ID" text "$1" | creq POST "https://api.telegram.org/bot$TG_TOKEN/editMessageText" > /dev/null; fi
  fi
  if [ -n "$SLACK_TOKEN" ] && [ -n "$SLACK_CHANNEL" ]; then
    if [ -z "$SL_TS" ]; then
      R=$(jbody channel "$SLACK_CHANNEL" text "$(slack_esc "$1")" | creq POST https://slack.com/api/chat.postMessage "Authorization: Bearer $SLACK_TOKEN")
      SL_TS=$(printf '%s' "$R" | pyj ts); SL_CH=$(printf '%s' "$R" | pyj channel)
    else
      jbody channel "$SL_CH" ts "$SL_TS" text "$(slack_esc "$1")" | creq POST https://slack.com/api/chat.update "Authorization: Bearer $SLACK_TOKEN" > /dev/null
    fi
  elif [ -n "$SLACK_WEBHOOK" ] && [ "${DP_RETRY:-0}" != 1 ]; then
    jbody text "$(slack_esc "$1")" | creq POST "$SLACK_WEBHOOK" > /dev/null
  fi
  return 0
}
# 새 상태 메시지를 시작할 때 (생성/사양 변경마다 메시지 한 개)
reset_msgs() { MSG_ID=""; TG_ID=""; SL_TS=""; SL_CH=""; }

# Discord 상태 메시지 (메시지 한 개를 계속 고쳐요)
#   서버: 이름 (사양) / 시도: N회 | 경과: 1h 12m / 마지막 결과: ... / 갱신: 12-16 15:58:55 KST
#   결과가 여러 줄이면 "마지막 결과:" 다음 줄부터 "| 항목" 으로 한 줄씩 보여 줘요
#   두 번째 인자(초)가 있으면 갱신 시각 옆에 "다음 시도: 1분 12초 뒤" 를 붙여요
dstatus() {
  local S EL R NX=""
  S=$(( $(date +%s) - T0 ))
  if [ "$S" -ge 3600 ]; then EL="$((S/3600))h $((S%3600/60))m"; else EL="$((S/60))m"; fi
  case "$1" in *$'\n'*) R=$'\n'"$1" ;; *) R=" $1" ;; esac
  DP_RETRY=0; [ -n "${2:-}" ] && { NX=" | 다음 시도: $(fmt_secs "$2") 뒤"; DP_RETRY=1; }
  dpost "서버: ${DS_TITLE}
시도: ${N}회 | 경과: ${EL}
마지막 결과:${R}
갱신: $(TZ=KST-9 date '+%m-%d %H:%M:%S') KST${NX}"
}
# 초를 "1분 12초" / "2분" / "45초" 로 바꿔요
fmt_secs() {
  if [ "$1" -lt 60 ]; then echo "${1}초"
  elif [ $(( $1 % 60 )) -eq 0 ]; then echo "$(( $1 / 60 ))분"
  else echo "$(( $1 / 60 ))분 $(( $1 % 60 ))초"; fi
}
# 접속 안내 (세 줄): | 상태 RUNNING / | 공인 IP x / | ssh -i oracle_pz ubuntu@x
conn_info() {
  printf '| 상태 %s\n| 공인 IP %s\n| ssh -i %s ubuntu@%s' "$1" "${2:-확인 못 함}" "$(basename "${SSH_KEY_FILE%.pub}")" "${2:-<공인 IP>}"
}

do_create() (
OC="$1"; MEM="$2"; BOOT="$3"; NAME="$4"
DS_TITLE="${NAME} (${OC} OCPU / ${MEM}GB / 볼륨 ${BOOT}GB)"
reset_msgs; T0=$(date +%s); N=0; WAIT=60; MAXW=300; UNK=0
for v in CID AD SUBNET_ID SSH_KEY_FILE; do
  [ -z "${!v}" ] && { echo "$v 값이 비어 있어요 ($ENV_FILE 확인)"; exit 1; }
done
IMG=$(oci compute image list --compartment-id "$CID" --operating-system "Canonical Ubuntu" --operating-system-version "22.04" --shape "VM.Standard.A1.Flex" --sort-by TIMECREATED --sort-order DESC --query 'data[0].id' --raw-output 2>/dev/null)
{ [ -z "$IMG" ] || [ "$IMG" = "null" ]; } && { echo "Ubuntu 이미지를 못 찾았어요"; exit 1; }
echo "이미지: $IMG"
dstatus "생성 시작"
while true; do
  N=$((N+1)); H=$((10#$(date +%H)))
  if [ "$H" -ge 2 ] && [ "$H" -lt 6 ]; then BASE=25; else BASE=60; fi
  [ "$WAIT" -lt "$BASE" ] && WAIT=$BASE
  echo "[$(date '+%F %T')] 시도 $N"
  RES=$(oci compute instance launch --availability-domain "$AD" --compartment-id "$CID" --shape VM.Standard.A1.Flex --shape-config "{\"ocpus\":$OC,\"memoryInGBs\":$MEM}" --display-name "$NAME" --image-id "$IMG" --subnet-id "$SUBNET_ID" --assign-public-ip true --boot-volume-size-in-gbs "$BOOT" --ssh-authorized-keys-file "$SSH_KEY_FILE" 2>&1)
  if echo "$RES" | grep -q '"lifecycle-state":'; then
    IID=$(echo "$RES" | grep -o 'ocid1\.instance[^"]*' | head -1)
    break
  elif echo "$RES" | grep -Eqi '"status": *429|TooManyRequests'; then
    WAIT=$((WAIT+30)); [ "$WAIT" -gt "$MAXW" ] && WAIT=$MAXW; UNK=0
    KR="요청이 너무 많아요(429), 간격을 늘려요"
  elif echo "$RES" | grep -qi "Out of host capacity"; then
    WAIT=$((WAIT-10)); [ "$WAIT" -lt "$BASE" ] && WAIT=$BASE; UNK=0
    KR="서버 자리가 없어요(Out of host capacity), 계속 재시도해요"
  elif echo "$RES" | grep -qi "LimitExceeded"; then
    echo "한도 초과로 중단: $RES"; dstatus "중단 - 무료 한도 초과(LimitExceeded)"; exit 1
  else
    # 응답이 오류여도(타임아웃 등) 실제로는 만들어졌을 수 있어요. 중복 생성을 막기 위해 먼저 확인해요
    IID=$(find_instance "$NAME")
    if [ -n "$IID" ]; then echo "  → 응답은 오류였지만 인스턴스가 이미 만들어졌어요. 그대로 진행해요"; break; fi
    if echo "$RES" | grep -Eqi 'RequestException|ConnectTimeout|ConnectionError|timed out|Max retries'; then
      UNK=0; KR="네트워크 연결 문제, 계속 재시도해요"
    else
      UNK=$((UNK+1)); KR="알 수 없는 오류 ${UNK}/5: $(echo "$RES" | grep '"message":' | head -1 | cut -c1-120)"
      if [ "$UNK" -ge 5 ]; then echo "$RES" | tail -15; dstatus "중단 - 알 수 없는 오류가 5번 연속이에요. 로그를 확인하세요"; exit 1; fi
    fi
  fi
  S=$(( $(date +%s)-T0 ))
  SL=$((WAIT + RANDOM % 15))
  echo "  → $KR (다음 시도 $(fmt_secs "$SL") 뒤)"
  dstatus "$KR" "$SL"
  sleep "$SL"
done
echo "생성 요청 성공! 실행 상태를 기다려요..."
dstatus "생성 요청 성공, 실행(RUNNING)을 기다리는 중"
ST=""
for i in $(seq 1 60); do
  ST=$(oci compute instance get --instance-id "$IID" --query 'data."lifecycle-state"' --raw-output 2>/dev/null)
  [ "$ST" = "RUNNING" ] && break; sleep 10
done
IP=""
for i in $(seq 1 30); do
  IP=$(oci compute instance list-vnics --instance-id "$IID" --query 'data[0]."public-ip"' --raw-output 2>/dev/null)
  { [ -n "$IP" ] && [ "$IP" != "null" ]; } && break; IP=""; sleep 10
done
echo "공인 IP: $IP"
dstatus "$(conn_info "$ST" "$IP")"
exit 0
)

do_resize() (
OC="${1:-4}"; MEM="${2:-24}"; NAME="${ORACLE_NAME:-free-a1}"
reset_msgs; T0=$(date +%s); N=0; WAIT=15; UNK=0
IID=$(find_instance "$NAME")
[ -z "$IID" ] && { echo "인스턴스를 못 찾았어요: $NAME"; exit 1; }
CO0=$(oci compute instance get --instance-id "$IID" --query 'data."shape-config".ocpus' --raw-output 2>/dev/null)
CM0=$(oci compute instance get --instance-id "$IID" --query 'data."shape-config"."memory-in-gbs"' --raw-output 2>/dev/null)
DS_TITLE="${NAME} ($(printf '%.0f' "${CO0:-0}") OCPU / $(printf '%.0f' "${CM0:-0}")GB → ${OC} OCPU / ${MEM}GB)"
dstatus "사양 변경 시작 (재부팅돼요)"
while true; do
  N=$((N+1)); echo "[$(date '+%F %T')] 사양 변경 시도 $N"
  RES=$(oci compute instance update --instance-id "$IID" --shape-config "{\"ocpus\":$OC,\"memoryInGBs\":$MEM}" --force 2>&1)
  if echo "$RES" | grep -q '"lifecycle-state":'; then break
  elif echo "$RES" | grep -Eqi '"status": *429|TooManyRequests'; then
    WAIT=$((WAIT*2)); [ "$WAIT" -gt 120 ] && WAIT=120; UNK=0; KR="요청이 너무 많아요(429)"
  elif echo "$RES" | grep -qi "Out of host capacity"; then
    WAIT=15; UNK=0; KR="서버 자리가 없어요(Out of host capacity)"
  elif echo "$RES" | grep -Eqi "being modified|Conflict"; then
    WAIT=20; UNK=0; KR="다른 변경이 진행 중이에요"
  elif echo "$RES" | grep -qi "LimitExceeded"; then
    echo "한도 초과: $RES"; dstatus "중단 - 한도 초과(LimitExceeded)"; exit 1
  else
    UNK=$((UNK+1)); KR="알 수 없는 오류 ${UNK}/5: $(echo "$RES" | grep '"message":' | head -1 | cut -c1-120)"
    if [ "$UNK" -ge 5 ]; then echo "$RES" | tail -15; dstatus "중단 - 알 수 없는 오류가 5번 연속이에요. 로그를 확인하세요"; exit 1; fi
  fi
  S=$(( $(date +%s)-T0 ))
  SL=$((WAIT + RANDOM % 10))
  echo "  → $KR (다음 시도 $(fmt_secs "$SL") 뒤)"
  dstatus "$KR" "$SL"
  sleep "$SL"
done
echo "변경 요청 성공! 적용을 기다려요..."
dstatus "변경 요청 성공, 적용(재부팅)을 기다리는 중"
ST=""; CO=""
for i in $(seq 1 60); do
  ST=$(oci compute instance get --instance-id "$IID" --query 'data."lifecycle-state"' --raw-output 2>/dev/null)
  CO=$(oci compute instance get --instance-id "$IID" --query 'data."shape-config".ocpus' --raw-output 2>/dev/null)
  CO=$(printf '%.0f' "${CO:-0}")
  [ "$ST" = "STOPPED" ] && oci compute instance action --action START --instance-id "$IID" > /dev/null 2>&1
  { [ "$ST" = "RUNNING" ] && [ "$CO" = "$OC" ]; } && break; sleep 15
done
IP=$(oci compute instance list-vnics --instance-id "$IID" --query 'data[0]."public-ip"' --raw-output 2>/dev/null); [ "$IP" = "null" ] && IP=""
if [ "$ST" = "RUNNING" ] && [ "$CO" = "$OC" ]; then
  dstatus "| 사양 변경 완료 (${CO} OCPU / ${MEM}GB)"$'\n'"$(conn_info "$ST" "$IP")"
else
  dstatus "적용을 확인하지 못했어요 (지금 ${CO} OCPU, 상태 ${ST}). 콘솔에서 확인하세요"
fi
exit 0
)


FREE_BOOT=200

notify() { ( reset_msgs; DP_RETRY=0; dpost "$1" ); }

find_instance() {
  local X
  X=$(oci compute instance list --compartment-id "$CID" --display-name "$1" --query 'data[?"lifecycle-state"!=`TERMINATED` && "lifecycle-state"!=`TERMINATING`].id | [0]' --raw-output 2>/dev/null)
  [ "$X" = "null" ] && X=""
  echo "$X"
}

boot_info() {
  local IAD BV SZ
  IAD=$(oci compute instance get --instance-id "$1" --query 'data."availability-domain"' --raw-output)
  BV=$(oci compute boot-volume-attachment list --availability-domain "$IAD" --compartment-id "$CID" --instance-id "$1" --query 'data[0]."boot-volume-id"' --raw-output)
  SZ=$(oci bv boot-volume get --boot-volume-id "$BV" --query 'data."size-in-gbs"' --raw-output)
  echo "$BV $(printf '%.0f' "${SZ:-0}")"
}

grow_boot() {
  local INFO BV CUR
  INFO=$(boot_info "$1"); BV="${INFO% *}"; CUR="${INFO#* }"
  if [ "$CUR" -ge "$2" ]; then echo "부트 볼륨은 이미 ${CUR}GB예요"; return 0; fi
  echo "부트 볼륨 확장 중... ${CUR}GB -> ${2}GB"
  if oci bv boot-volume update --boot-volume-id "$BV" --size-in-gbs "$2" --wait-for-state AVAILABLE > /dev/null; then
    notify "💾 부트 볼륨 확장 완료: ${CUR}GB -> ${2}GB. 인스턴스 안에서 파일시스템 확장이 필요해요."
    echo "OCI 쪽 확장 완료. 인스턴스 안에서 아래를 실행해야 실제로 늘어나요:"
    echo "  sudo apt install -y cloud-guest-utils"
    echo '  ROOT=$(findmnt -n -o SOURCE /); DISK=$(lsblk -no PKNAME "$ROOT"); PART=$(echo "$ROOT" | grep -o "[0-9]*$")'
    echo '  echo 1 | sudo tee /sys/class/block/$DISK/device/rescan'
    echo '  sudo growpart /dev/$DISK $PART && sudo resize2fs "$ROOT" && df -h /'
  else
    echo "부트 볼륨 확장 실패"; return 1
  fi
}

grow_max() {
  local IID ST COC CMEM
  for i in $(seq 1 60); do
    IID=$(find_instance "$1")
    ST=""
    [ -n "$IID" ] && ST=$(oci compute instance get --instance-id "$IID" --query 'data."lifecycle-state"' --raw-output 2>/dev/null)
    [ "$ST" = "RUNNING" ] && break
    sleep 15
  done
  [ "$ST" = "RUNNING" ] || { echo "인스턴스가 RUNNING이 아니라 키우지 못했어요"; notify "⚠️ $1 인스턴스가 RUNNING이 아니라 키우지 못했어요"; return 1; }
  grow_boot "$IID" "$FREE_BOOT" || return 1
  COC=$(oci compute instance get --instance-id "$IID" --query 'data."shape-config".ocpus' --raw-output)
  CMEM=$(oci compute instance get --instance-id "$IID" --query 'data."shape-config"."memory-in-gbs"' --raw-output)
  COC=$(printf '%.0f' "${COC:-0}"); CMEM=$(printf '%.0f' "${CMEM:-0}")
  if [ "$COC" -lt "$FREE_OC" ] || [ "$CMEM" -lt "$FREE_MEM" ]; then
    echo y | ORACLE_NAME="$1" do_resize "$FREE_OC" "$FREE_MEM"
  else
    echo "OCPU/RAM은 이미 최대치예요"
  fi
}

case "$1" in
  __create)
    shift
    do_create "$1" "$2" "$3" "$4"; RC=$?
    if [ -n "$(find_instance "$4")" ]; then
      if [ "$5" = "y" ]; then grow_max "$4"; else echo "나중에 oracle.sh를 다시 실행하면 최대치로 키울 수 있어요"; fi
    fi
    exit $RC ;;
  __resize) shift; do_resize "$@"; exit $? ;;
  __grow) shift; grow_max "$1"; exit $? ;;
esac

[ -f "$ENV_FILE" ] || { echo "설정 파일이 없어요: $ENV_FILE"; exit 1; }
[ -z "$CID" ] && { echo "CID 값이 비어 있어요 ($ENV_FILE)"; exit 1; }

OCPUS="${1:-}"; MEM_GB="${2:-}"; BOOT_GB="${3:-}"; NAME="${4:-}"; GROW="${5:-}"
DEF_NAME="${INSTANCE_NAME:-}"   # 마지막으로 쓴 이름(또는 3번에서 고른 인스턴스)이 기본값이에요
if [ -z "$DEF_NAME" ] && [ -z "$NAME" ]; then
  # 저장된 이름이 없으면 계정의 A1 서버를 찾아서, 하나뿐이면 그 이름을 기본값으로 써요
  echo "계정의 A1 서버를 찾는 중이에요... (oci 응답에 10~30초쯤 걸릴 수 있어요)"
  # 입력은 /dev/null 로 막아서 oci 가 안 보이는 질문을 띄우고 멈추는 일을 막고, 최대 60초만 기다려요
  TO=""; timeout --foreground 1 true 2>/dev/null && TO="timeout --foreground 60"
  ERRF=$(mktemp "${TMPDIR:-/tmp}/oracle.XXXXXX"); A1N=""
  if J=$($TO oci compute instance list --compartment-id "$CID" --all </dev/null 2>"$ERRF"); then
    A1N=$(printf '%s' "$J" | python3 -c '
import json, sys
try:
    items = json.loads(sys.stdin.read()).get("data") or []
except Exception:
    items = []
for i in items:
    if isinstance(i, dict) and i.get("shape") == "VM.Standard.A1.Flex" and i.get("lifecycle-state") not in ("TERMINATED", "TERMINATING"):
        print(i.get("display-name") or "")
')
  elif [ $? -eq 124 ]; then
    echo "oci 응답이 60초 넘게 없어서 건너뛰어요."
  else
    echo "서버 목록을 못 가져와서 건너뛰어요: $(oci_err_line "$ERRF")"
  fi
  rm -f "$ERRF"
  N_A1=$(printf '%s' "$A1N" | grep -c .)
  if [ "$N_A1" -eq 1 ]; then
    DEF_NAME="$A1N"; echo "계정에서 A1 서버를 찾았어요: $DEF_NAME"
  elif [ "$N_A1" -gt 1 ]; then
    echo "계정에 A1 서버가 ${N_A1}개 있어요: $(printf '%s' "$A1N" | tr '\n' ',' | sed 's/,/, /g') (./oracle.sh setup 에서 3번으로 고를 수 있어요)"
  fi
fi
DEF_NAME="${DEF_NAME:-free-a1}"
[ -z "$NAME" ] && [ -n "$PICKED" ] && NAME="$DEF_NAME"
[ -z "$NAME" ] && read -r -p "인스턴스 이름 [$DEF_NAME]: " NAME
NAME="${NAME:-$DEF_NAME}"
# 다음 실행 때 기본값이 되도록 실제로 쓴 이름(찾은 서버 또는 생성을 시작한 서버)을 기억해요
# (" $ ` \ 가 든 이름은 .env 에 안전하게 못 써서 건너뛰어요)
remember_name() {
  [ "$NAME" = "${INSTANCE_NAME:-}" ] && return 0
  case "$NAME" in *[\"\$\`\\]*) ;; *) set_env_var INSTANCE_NAME "$NAME" ;; esac
}

EXIST=$(find_instance "$NAME")
if [ -n "$EXIST" ]; then
  ST=$(oci compute instance get --instance-id "$EXIST" --query 'data."lifecycle-state"' --raw-output)
  COC=$(oci compute instance get --instance-id "$EXIST" --query 'data."shape-config".ocpus' --raw-output)
  CMEM=$(oci compute instance get --instance-id "$EXIST" --query 'data."shape-config"."memory-in-gbs"' --raw-output)
  INFO=$(boot_info "$EXIST"); CURBVI="${INFO#* }"
  COCI=$(printf '%.0f' "${COC:-0}"); CMEMI=$(printf '%.0f' "${CMEM:-0}")
  echo "기존 인스턴스를 찾았어요: $NAME (새로 만들지 않고 이 인스턴스를 키워요)"
  remember_name
  echo "현재: 상태 $ST / ${COCI} OCPU / ${CMEMI}GB RAM / 부트 볼륨 ${CURBVI}GB"
  [ "$ST" != "RUNNING" ] && { echo "RUNNING 상태일 때만 변경할 수 있어요 (현재 $ST)"; exit 1; }
  if [ "$COCI" -ge "$FREE_OC" ] && [ "$CMEMI" -ge "$FREE_MEM" ] && [ "$CURBVI" -ge "$FREE_BOOT" ]; then
    echo "이미 무료 한도 최대치예요."; exit 0
  fi
  echo "변경 예정: ${FREE_OC} OCPU / ${FREE_MEM}GB RAM / 부트 볼륨 ${FREE_BOOT}GB (재부팅돼요)"
  if [ -t 0 ]; then read -r -p "최대치로 키울까요? [y/N]: " G; else G="$GROW"; fi
  if [ "$G" = "y" ] || [ "$G" = "Y" ]; then
    GLOG="$BASE/resize.log"
    if [ -t 1 ]; then
      nohup "$SELF" __grow "$NAME" >> "$GLOG" 2>&1 &
      echo "백그라운드에서 키우기를 시작했어요 (PID $!)"
      echo "로그 확인: tail -f $GLOG"
    else
      exec "$SELF" __grow "$NAME"
    fi
  else
    echo "취소했어요. 다시 실행하면 같은 질문을 해요."
  fi
  exit 0
fi

echo "──────────── 생성 사양 안내 ────────────"
echo "무료 한도 최대: ${FREE_OC} OCPU / ${FREE_MEM}GB RAM / 부트 볼륨 ${FREE_BOOT}GB"
echo "최대치로 만들면 자리가 날 때까지 언제 생성될지 알 수 없어요."
echo "빨리 만들려면 최소치를 추천드려요: 2 OCPU / 12GB RAM / 부트 볼륨 50GB 또는 100GB"
echo "생성이 끝나면 최대치로 자동으로 키울 수도 있어요."
echo "────────────────────────────────────────"
[ -z "$OCPUS" ] && read -r -p "OCPU 개수 (최대 ${FREE_OC}, 추천 2, Enter=2): " OCPUS
[ -z "$MEM_GB" ] && read -r -p "RAM GB (최대 ${FREE_MEM}, 추천 12, Enter=12): " MEM_GB
[ -z "$BOOT_GB" ] && read -r -p "부트 볼륨 GB (50~${FREE_BOOT}, 추천 50 또는 100, Enter=100): " BOOT_GB
OCPUS="${OCPUS:-2}"; MEM_GB="${MEM_GB:-12}"; BOOT_GB="${BOOT_GB:-100}"
for v in OCPUS MEM_GB BOOT_GB; do [[ "${!v}" =~ ^[0-9]+$ ]] || { echo "$v 는 숫자여야 해요: ${!v}"; exit 1; }; done
OCPUS=$((10#$OCPUS)); MEM_GB=$((10#$MEM_GB)); BOOT_GB=$((10#$BOOT_GB))
{ [ "$OCPUS" -ge 1 ] && [ "$OCPUS" -le "$FREE_OC" ]; } || { echo "OCPU는 1~${FREE_OC} 사이여야 해요 (무료 한도)"; exit 1; }
{ [ "$MEM_GB" -ge 1 ] && [ "$MEM_GB" -le "$FREE_MEM" ]; } || { echo "RAM은 1~${FREE_MEM}GB 사이여야 해요 (무료 한도)"; exit 1; }
[ "$MEM_GB" -ge "$OCPUS" ] || { echo "RAM은 OCPU 1개당 최소 1GB가 필요해요 (OCPU ${OCPUS}개 → RAM ${OCPUS}GB 이상)"; exit 1; }
{ [ "$BOOT_GB" -ge 50 ] && [ "$BOOT_GB" -le "$FREE_BOOT" ]; } || { echo "부트 볼륨은 50~${FREE_BOOT}GB 사이여야 해요 (무료 한도)"; exit 1; }
if [ -z "$GROW" ]; then
  if [ "$OCPUS" -ge "$FREE_OC" ] && [ "$MEM_GB" -ge "$FREE_MEM" ] && [ "$BOOT_GB" -ge "$FREE_BOOT" ]; then
    GROW="n"
  else
    read -r -p "생성이 끝나면 최대치(${FREE_OC} / ${FREE_MEM}GB / ${FREE_BOOT}GB)로 바로 키울까요? [y/N]: " GROW
  fi
fi
[ "$GROW" = "Y" ] && GROW="y"
[ "$GROW" != "y" ] && GROW="n"
remember_name
echo "생성 설정: ${NAME} / ${OCPUS} OCPU / ${MEM_GB}GB / 부트 ${BOOT_GB}GB / 생성 후 최대치로 키우기: ${GROW}"
LOG="$BASE/oracle.log"
if [ -t 1 ]; then
  nohup "$SELF" __create "$OCPUS" "$MEM_GB" "$BOOT_GB" "$NAME" "$GROW" > "$LOG" 2>&1 &
  echo "백그라운드에서 생성을 시작했어요 (PID $!)"
  echo "로그 확인: tail -f $LOG"
  echo "중단: pkill -f oracle.sh"
else
  exec "$SELF" __create "$OCPUS" "$MEM_GB" "$BOOT_GB" "$NAME" "$GROW"
fi
