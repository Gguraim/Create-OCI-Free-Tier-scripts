# oracle.ps1 - Oracle Cloud 무료(Always Free) A1 서버 생성/확장 도우미 (Windows PowerShell 5.1+ / PowerShell 7)
# 사용법: .\oracle.ps1          (처음이면 설정 마법사가 먼저 실행돼요)
#         .\oracle.ps1 setup    (설정을 다시 하고 싶을 때)
#         .\oracle.ps1 notify   (알림 Discord/텔레그램/Slack 만 설정할 때)
# 실행이 막히면: powershell -ExecutionPolicy Bypass -File .\oracle.ps1
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$OutputEncoding = [Text.Encoding]::UTF8
$env:OCI_CLI_SUPPRESS_FILE_PERMISSIONS_WARNING = 'True'
# Windows PowerShell 5.1은 TLS 1.2가 꺼져 있을 수 있어요 (Discord 웹훅에 필요)
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
# .env는 스크립트 폴더에, OCI 인증 정보(config, oci.pem)는 .oracle\ 에 저장해요 (SSH 키만 ~\.ssh)
$EnvFile = Join-Path $PSScriptRoot '.env'
$Dir = Join-Path $PSScriptRoot '.oracle'
$OldDir = Join-Path $HOME 'oracle'   # 이전 버전의 저장 위치
$FREE_OC = 4; $FREE_MEM = 24; $FREE_BOOT = 200
$script:C = @{}
$script:MsgId = ''; $script:TgId = ''; $script:SlTs = ''; $script:SlCh = ''; $script:DpRetry = $false; $script:LastErr = ''
$NotifyKeys = @('HOOK', 'TG_TOKEN', 'TG_CHAT', 'SLACK_WEBHOOK', 'SLACK_TOKEN', 'SLACK_CHANNEL')
$script:Picked = $false   # 3번에서 인스턴스를 골랐는지
$Utf8 = New-Object Text.UTF8Encoding $false

function Lock-File($p) { & icacls $p /inheritance:r /grant:r "$($env:USERNAME):(R,W)" | Out-Null }
function Save-Text($p, $t) { [IO.File]::WriteAllText($p, $t, $Utf8) }
function ParseJson($s) {
  $i = $s.IndexOfAny([char[]]@('{', '['))
  if ($i -lt 0) { return $null }
  try { return ($s.Substring($i) | ConvertFrom-Json) } catch { return $null }
}
function Invoke-Oci([string[]]$A) {
  $o = (& oci @A 2>&1 | ForEach-Object { "$_" }) -join "`n"
  return @{ Out = $o; Code = $LASTEXITCODE }
}
function Json-Arg($obj) {
  $p = [IO.Path]::GetTempFileName()
  Save-Text $p (ConvertTo-Json -InputObject $obj -Compress -Depth 8)
  return 'file://' + ($p -replace '\\', '/')
}
function Remove-JsonArg([string]$a) { if ($a) { Remove-Item -LiteralPath ($a -replace '^file://', '') -Force -ErrorAction SilentlyContinue } }
function Load-Env {
  $script:C = @{}
  if (-not (Test-Path $EnvFile)) { return }
  foreach ($l in Get-Content $EnvFile -Encoding UTF8) {
    if ($l -match '^\s*([A-Za-z_][A-Za-z0-9_]*)="(.*)"\s*$') { $script:C[$Matches[1]] = $Matches[2] }
  }
  if ($script:C['OCI_CLI_CONFIG_FILE']) { $env:OCI_CLI_CONFIG_FILE = $script:C['OCI_CLI_CONFIG_FILE'] }
  # 폴더를 옮겨도 동작하도록 config와 키 경로를 현재 폴더 기준으로 맞춰요
  $conf = Join-Path $Dir 'config'; $pem = Join-Path $Dir 'oci.pem'
  if (Test-Path $conf) {
    $script:C['OCI_CLI_CONFIG_FILE'] = $conf; $env:OCI_CLI_CONFIG_FILE = $conf
    if (Test-Path $pem) {
      $want = 'key_file=' + ($pem -replace '\\', '/')
      $lines = @(Get-Content -LiteralPath $conf -Encoding UTF8)
      if ($lines -notcontains $want) { Save-Text $conf ((@($lines | ForEach-Object { if ($_ -match '^key_file=') { $want } else { $_ } }) -join "`n") + "`n") }
    }
  }
}
# ───────── 알림 (Discord / 텔레그램 / Slack) ─────────
# .env 값: HOOK(Discord 웹훅) / TG_TOKEN, TG_CHAT(텔레그램 봇) / SLACK_WEBHOOK 또는 SLACK_TOKEN, SLACK_CHANNEL
function Send-Json([string]$method, [string]$uri, $obj, [hashtable]$headers = @{}) {
  try {
    $body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $obj -Compress))
    return Invoke-RestMethod -Method $method -Uri $uri -ContentType 'application/json; charset=utf-8' -Body $body -Headers $headers -TimeoutSec 15
  } catch {
    if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $script:LastErr = $_.ErrorDetails.Message } else { $script:LastErr = $_.Exception.Message }
    return $null
  }
}
function Slack-Esc([string]$s) { return $s.Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;') }
function Tg-Chat([string]$c) { if ($c -match '^-?\d+$') { return [long]$c }; return $c }
# 알림 보내기: Discord / 텔레그램 / Slack 중 설정된 곳 모두
#  - Discord·텔레그램·Slack(봇 토큰)은 메시지 한 개를 계속 고쳐요
#  - Slack Incoming Webhook 은 고칠 수 없어서, 재시도 중간 소식($script:DpRetry)은 건너뛰고 새 메시지로 보내요
function Dpost([string]$text) {
  $c = $script:C
  if ($c['HOOK']) {
    if (-not $script:MsgId) { $r = Send-Json Post ($c['HOOK'] + '?wait=true') @{ content = $text }; if ($r) { $script:MsgId = [string]$r.id } }
    else { Send-Json Patch ($c['HOOK'] + '/messages/' + $script:MsgId) @{ content = $text } | Out-Null }
  }
  if ($c['TG_TOKEN'] -and $c['TG_CHAT']) {
    $tg = 'https://api.telegram.org/bot' + $c['TG_TOKEN']
    if (-not $script:TgId) { $r = Send-Json Post "$tg/sendMessage" @{ chat_id = (Tg-Chat $c['TG_CHAT']); text = $text }; if ($r -and $r.ok) { $script:TgId = [string]$r.result.message_id } }
    else { Send-Json Post "$tg/editMessageText" @{ chat_id = (Tg-Chat $c['TG_CHAT']); message_id = [long]$script:TgId; text = $text } | Out-Null }
  }
  if ($c['SLACK_TOKEN'] -and $c['SLACK_CHANNEL']) {
    $h = @{ Authorization = 'Bearer ' + $c['SLACK_TOKEN'] }
    if (-not $script:SlTs) {
      $r = Send-Json Post 'https://slack.com/api/chat.postMessage' @{ channel = $c['SLACK_CHANNEL']; text = (Slack-Esc $text) } $h
      if ($r -and $r.ok) { $script:SlTs = [string]$r.ts; $script:SlCh = [string]$r.channel }
    } else { Send-Json Post 'https://slack.com/api/chat.update' @{ channel = $script:SlCh; ts = $script:SlTs; text = (Slack-Esc $text) } $h | Out-Null }
  } elseif ($c['SLACK_WEBHOOK'] -and -not $script:DpRetry) {
    Send-Json Post $c['SLACK_WEBHOOK'] @{ text = (Slack-Esc $text) } | Out-Null
  }
}
# 새 상태 메시지를 시작할 때 (생성/사양 변경마다 메시지 한 개)
function Reset-Msgs { $script:MsgId = ''; $script:TgId = ''; $script:SlTs = ''; $script:SlCh = '' }
# 한 번만 보내는 알림 (부트 볼륨 확장 완료 등): 상태 메시지와 별도로 새 메시지
function Notify([string]$text) {
  $save = @($script:MsgId, $script:TgId, $script:SlTs, $script:SlCh, $script:DpRetry)
  Reset-Msgs; $script:DpRetry = $false; Dpost $text
  $script:MsgId, $script:TgId, $script:SlTs, $script:SlCh, $script:DpRetry = $save
}
function Notify-State($v) { if ($v) { return '설정됨' }; return '없음' }
# .env 에 안전하게 쓸 수 없는 문자(" $ ` \)가 있으면 거절해요
function Safe-Val([string]$v) { if ($v -match '["$`\\]') { Write-Host ' ! 쓸 수 없는 문자(" $ ` \)가 있어서 건너뛰어요'; return $false }; return $true }

# 알림 설정 (setup 마지막 단계, 또는 .\oracle.ps1 notify). Enter=그대로 두기(처음이면 건너뛰기), -=지우기
function Notify-Setup {
  $c = $script:C
  foreach ($k in $NotifyKeys) { if (-not $c.ContainsKey($k)) { $c[$k] = '' } }
  Write-Host ''; Write-Host '──── 알림 설정 (모두 선택이에요. Enter=그대로 두기/건너뛰기, -=지우기) ────'
  Write-Host '진행 상황을 Discord, 텔레그램, Slack 으로 받을 수 있어요. 여러 곳을 같이 써도 돼요.'
  $v = ([string](Read-Host "1) Discord 웹훅 주소 (지금: $(Notify-State $c['HOOK']))") -replace '^OCI_API_KEY', '' -replace '\s', '')
  if ($v -eq '-') { $c['HOOK'] = '' }
  elseif ($v -like 'https://*') { if (Safe-Val $v) { $c['HOOK'] = $v } }
  elseif ($v) { Write-Host ' ! 웹훅 주소는 https:// 로 시작해야 해요. 건너뛰어요' }
  $v = ([string](Read-Host "2) 텔레그램 봇 토큰 (BotFather 에서 받은 123456:ABC..., 지금: $(Notify-State $c['TG_TOKEN']))") -replace '\s', '')
  if ($v -eq '-') { $c['TG_TOKEN'] = ''; $c['TG_CHAT'] = '' }
  elseif ($v -match '^\d+:[A-Za-z0-9_-]+$') {
    Read-Host '   텔레그램에서 그 봇에게 아무 메시지나 보낸 뒤 Enter 를 누르세요 (채팅 ID를 자동으로 찾아요)' | Out-Null
    $cid = ''
    try {
      $u = Invoke-RestMethod -Uri "https://api.telegram.org/bot$v/getUpdates" -TimeoutSec 15
      foreach ($x in @($u.result)) { foreach ($k in 'message', 'channel_post', 'my_chat_member', 'edited_message') { if ($x.$k -and $x.$k.chat -and $null -ne $x.$k.chat.id) { $cid = [string]$x.$k.chat.id } } }
    } catch { }
    if ($cid) { Write-Host "   ✔ 채팅 ID: $cid" }
    else { $cid = ([string](Read-Host '   채팅 ID를 못 찾았어요. 직접 입력하세요 (숫자 또는 @채널이름, Enter=건너뛰기)') -replace '\s', '') }
    if ($cid -match '^-?\d+$' -or $cid -match '^@[A-Za-z0-9_]+$') { $c['TG_TOKEN'] = $v; $c['TG_CHAT'] = $cid }
    else { Write-Host ' ! 채팅 ID가 없어서 텔레그램은 건너뛰어요' }
  }
  elseif ($v) { Write-Host ' ! 봇 토큰 형식이 아니에요 (숫자:문자 형태). 건너뛰어요' }
  $v = ([string](Read-Host "3) Slack Incoming Webhook 주소 또는 봇 토큰 xoxb-... (지금: $(Notify-State ([string]$c['SLACK_WEBHOOK'] + [string]$c['SLACK_TOKEN'])))") -replace '\s', '')
  if ($v -eq '-') { $c['SLACK_WEBHOOK'] = ''; $c['SLACK_TOKEN'] = ''; $c['SLACK_CHANNEL'] = '' }
  elseif ($v -like 'https://hooks.slack.com/*') {
    if (Safe-Val $v) {
      $c['SLACK_WEBHOOK'] = $v; $c['SLACK_TOKEN'] = ''; $c['SLACK_CHANNEL'] = ''
      Write-Host '   (Incoming Webhook 은 메시지를 고칠 수 없어서 시작·완료·중단 소식만 새 메시지로 보내요.'
      Write-Host '    한 메시지로 진행 상황을 계속 보려면 봇 토큰 xoxb-... 를 쓰세요)'
    }
  }
  elseif ($v -like 'xoxb-*' -or $v -like 'xoxp-*') {
    $ch = ([string](Read-Host '   보낼 채널 ID 또는 이름 (예: C0123ABCD 또는 #alerts, 봇을 그 채널에 초대해 두세요)') -replace '\s', '')
    if ($ch -and (Safe-Val $v) -and (Safe-Val $ch)) { $c['SLACK_TOKEN'] = $v; $c['SLACK_CHANNEL'] = $ch; $c['SLACK_WEBHOOK'] = '' }
    else { Write-Host ' ! 채널이 없어서 Slack 은 건너뛰어요' }
  }
  elseif ($v) { Write-Host ' ! https://hooks.slack.com/... 주소나 xoxb- 로 시작하는 봇 토큰이어야 해요. 건너뛰어요' }
  foreach ($k in $NotifyKeys) { Set-EnvVar $k ([string]$c[$k]) }
  Notify-Test
}

# 설정된 곳마다 테스트 메시지를 보내고 결과를 알려 줘요
function Notify-Test {
  $c = $script:C; $t = '🔔 oracle.sh 알림 테스트예요. 서버 생성·확장 소식을 여기로 보내요.'
  if (-not ([string]$c['HOOK'] + [string]$c['TG_TOKEN'] + [string]$c['SLACK_WEBHOOK'] + [string]$c['SLACK_TOKEN'])) {
    Write-Host '알림 없이 진행해요. 나중에 .\oracle.ps1 notify 로 설정할 수 있어요.'; return
  }
  Write-Host '테스트 메시지를 보내요...'
  $cut = { param($s) $s = [string]$s; if ($s.Length -gt 150) { $s.Substring(0, 150) } else { $s } }
  if ($c['HOOK']) {
    $r = Send-Json Post ($c['HOOK'] + '?wait=true') @{ content = $t }
    if ($r -and $r.id) { Write-Host ' ✔ Discord' } else { Write-Host " ✗ Discord 실패: $(& $cut $script:LastErr)" }
  }
  if ($c['TG_TOKEN'] -and $c['TG_CHAT']) {
    $r = Send-Json Post ('https://api.telegram.org/bot' + $c['TG_TOKEN'] + '/sendMessage') @{ chat_id = (Tg-Chat $c['TG_CHAT']); text = $t }
    if ($r -and $r.ok) { Write-Host ' ✔ 텔레그램' } else { Write-Host " ✗ 텔레그램 실패: $(& $cut $script:LastErr)" }
  }
  if ($c['SLACK_TOKEN'] -and $c['SLACK_CHANNEL']) {
    $script:LastErr = ''
    $r = Send-Json Post 'https://slack.com/api/chat.postMessage' @{ channel = $c['SLACK_CHANNEL']; text = $t } @{ Authorization = 'Bearer ' + $c['SLACK_TOKEN'] }
    if ($r -and $r.ok) { Write-Host ' ✔ Slack' } else { Write-Host " ✗ Slack 실패: $(if ($r) { $r.error } else { & $cut $script:LastErr }) (봇을 채널에 초대했는지, chat:write 권한이 있는지 확인하세요)" }
  } elseif ($c['SLACK_WEBHOOK']) {
    $r = Send-Json Post $c['SLACK_WEBHOOK'] @{ text = $t }
    if ([string]$r -eq 'ok') { Write-Host ' ✔ Slack' } else { Write-Host " ✗ Slack 실패: $(& $cut $script:LastErr)" }
  }
}
# Discord 상태 메시지 (메시지 한 개를 계속 고쳐요)
#   서버: 이름 (사양) / 시도: N회 | 경과: 1h 12m / 마지막 결과: ... / 갱신: 12-16 15:58:55 KST
#   결과가 여러 줄이면 "마지막 결과:" 다음 줄부터 "| 항목" 으로 한 줄씩 보여 줘요
#   $next(초)를 주면 갱신 시각 옆에 "다음 시도: 1분 12초 뒤" 를 붙여요
function Format-Secs([int]$s) {
  if ($s -lt 60) { return "${s}초" }
  if ($s % 60 -eq 0) { return "$([math]::Floor($s / 60))분" }
  return "$([math]::Floor($s / 60))분 $($s % 60)초"
}
function Dstatus([string]$title, [int]$n, [datetime]$t0, [string]$result, [int]$next = -1) {
  $el = (Get-Date) - $t0
  if ($el.TotalHours -ge 1) { $els = '{0}h {1}m' -f [int][math]::Floor($el.TotalHours), $el.Minutes } else { $els = '{0}m' -f [int][math]::Floor($el.TotalMinutes) }
  if ($result.Contains("`n")) { $r = "`n" + $result } else { $r = ' ' + $result }
  $kst = [DateTime]::UtcNow.AddHours(9).ToString('MM-dd HH:mm:ss')
  $nx = ''; $script:DpRetry = $false; if ($next -ge 0) { $nx = " | 다음 시도: $(Format-Secs $next) 뒤"; $script:DpRetry = $true }
  Dpost ("서버: {0}`n시도: {1}회 | 경과: {2}`n마지막 결과:{3}`n갱신: {4} KST{5}" -f $title, $n, $els, $r, $kst, $nx)
}
# 접속 안내 (세 줄): | 상태 RUNNING / | 공인 IP x / | ssh -i oracle_pz ubuntu@x
function Conn-Info([string]$st, [string]$ip) {
  $k = Split-Path -Leaf ($script:C['SSH_KEY_FILE'] -replace '\.pub$', '')
  $ipShow = $ip; $ipSsh = $ip; if (-not $ip) { $ipShow = '확인 못 함'; $ipSsh = '<공인 IP>' }
  return "| 상태 $st`n| 공인 IP $ipShow`n| ssh -i $k ubuntu@$ipSsh"
}

# A1 인스턴스를 조회해서 고르게 해요. 반환: @{Id; Name; Ad} / 'none'(고를 수 있는 A1 인스턴스 없음) / $null(조회 실패)
function Pick-Instance([string]$cid) {
  Write-Host '인스턴스를 조회하는 중...'
  $r = Invoke-Oci @('compute', 'instance', 'list', '--compartment-id', $cid, '--all')
  if ($r.Code -ne 0) { Write-Host '인스턴스 조회에 실패했어요:'; Write-Host (($r.Out -split "`n" | Select-Object -Last 5) -join "`n"); return $null }
  $j = ParseJson $r.Out
  $live = @(); if ($j -and $j.data) { $live = @($j.data | Where-Object { $_.'lifecycle-state' -ne 'TERMINATED' -and $_.'lifecycle-state' -ne 'TERMINATING' }) }
  $a1 = @($live | Where-Object { $_.shape -eq 'VM.Standard.A1.Flex' })
  $skip = $live.Count - $a1.Count
  if ($a1.Count -eq 0) {
    Write-Host 'A1 인스턴스를 찾지 못했어요.'
    if ($skip -gt 0) { Write-Host " ※ A1이 아닌 인스턴스 ${skip}개는 이 스크립트로 키울 수 없어서 뺐어요" }
    return 'none'
  }
  Write-Host '관리할 A1 인스턴스를 고르세요:'
  for ($i = 0; $i -lt $a1.Count; $i++) {
    $sc = $a1[$i].'shape-config'
    $oc = [int][math]::Round([double]$sc.ocpus); $mem = [int][math]::Round([double]$sc.'memory-in-gbs')
    Write-Host (' {0}) {1}  ({2} OCPU / {3}GB, {4})' -f ($i + 1), $a1[$i].'display-name', $oc, $mem, $a1[$i].'lifecycle-state')
  }
  if ($skip -gt 0) { Write-Host " ※ A1이 아닌 인스턴스 ${skip}개는 이 스크립트로 키울 수 없어서 목록에서 뺐어요" }
  while ($true) {
    $n = Read-Host '선택 [1]'; if (-not $n) { $n = '1' }
    if ($n -match '^\d{1,4}$' -and [int]$n -ge 1 -and [int]$n -le $a1.Count) { break }
    Write-Host " 1~$($a1.Count) 중에서 골라 주세요"
  }
  $p = $a1[[int]$n - 1]
  Write-Host " ✔ 선택: $($p.'display-name')"
  return @{ Id = [string]$p.id; Name = [string]$p.'display-name'; Ad = [string]$p.'availability-domain' }
}
# .env 의 $k 값을 $v 로 바꾸거나 없으면 추가해요
function Set-EnvVar([string]$k, [string]$v) {
  $lines = @(); if (Test-Path $EnvFile) { $lines = @(Get-Content -LiteralPath $EnvFile -Encoding UTF8 | Where-Object { $_ -notmatch ('^' + [regex]::Escape($k) + '=') }) }
  Save-Text $EnvFile ((($lines + "$k=`"$v`"") -join "`n") + "`n")
}

function Run-Setup {
  if (-not (Get-Command oci -ErrorAction SilentlyContinue)) {
    Write-Host 'OCI CLI(oci 명령)가 설치되어 있지 않아요. PowerShell에서 아래를 실행해 설치하세요:'
    Write-Host '  Set-ExecutionPolicy RemoteSigned -Scope CurrentUser'
    Write-Host '  iex ((New-Object System.Net.WebClient).DownloadString("https://raw.githubusercontent.com/oracle/oci-cli/master/scripts/install/install.ps1"))'
    Write-Host '설치 후 PowerShell을 다시 열고 실행하세요.'; return $false
  }
  New-Item -ItemType Directory -Force -Path $Dir | Out-Null
  Write-Host '=== OCI 서버 만들기 ==='
  Write-Host '처음 오라클 프리티어를 만드시나요?'
  Write-Host ' 1) 네, 처음이에요'
  Write-Host ' 2) 아니요, 이미 설정했어요'
  Write-Host ' 3) 이미 인스턴스가 있어요'
  $a = Read-Host '선택 [1]'; if (-not $a) { $a = '1' }
  $mode = 'new'; $iname = ''; if ($a -eq '3') { $mode = 'existing' }
  if ($a -eq '2') {
    if (Test-Path $EnvFile) { Write-Host "설정이 이미 있어요: $EnvFile"; return $true }
    Write-Host '기존 설정을 찾지 못했어요. 1번(처음)으로 진행해 주세요.'; return $false
  }
  # 3번 + 이미 설정이 있으면: 키를 다시 넣지 않고 바로 인스턴스를 골라요
  if ($mode -eq 'existing' -and (Test-Path $EnvFile) -and (Test-Path (Join-Path $Dir 'config'))) {
    Load-Env
    $pick = Pick-Instance $script:C['CID']
    if ($pick -is [hashtable]) {
      Set-EnvVar 'INSTANCE_NAME' $pick.Name
      Write-Host " ✔ 관리할 인스턴스로 저장했어요: $($pick.Name)"; $script:Picked = $true; return $true
    }
    if ($pick -eq 'none') { Write-Host '새로 만들려면 .\oracle.ps1 setup 에서 1번을 고르세요.' }
    return $false
  }
  if (Test-Path $EnvFile) {
    $y = Read-Host '이미 설정이 있어요. 새로 만들까요? [y/N]'
    if ($y -ne 'y' -and $y -ne 'Y') { return $true }
  }
  Write-Host ''; Write-Host '[1/3] API 키 만들기 (오라클 콘솔에서)'
  Write-Host ' 1. cloud.oracle.com 로그인'
  Write-Host ' 2. 오른쪽 위 사람 아이콘 → 내 프로필'
  Write-Host " 3. 왼쪽 아래 'API 키' → 'API 키 추가'"
  Write-Host " 4. 'API 키 쌍 생성' → '개인 키 다운로드' (파일은 보관만 하세요)"
  Write-Host " 5. '추가'를 누르면 나오는 '구성 파일 미리보기' 전체를 복사"
  Write-Host '※ 키와 구성 내용은 이 화면에만 붙여 넣으세요. 채팅이나 GitHub에는 올리지 마세요.'
  Write-Host ''; Write-Host '[2/3] 구성 내용을 붙여 넣고, 빈 줄을 한 번 더 Enter 하세요'
  $cfg = New-Object Collections.Generic.List[string]
  while ($true) {
    $l = Read-Host; if ($null -eq $l) { break }
    $l = $l.Trim()
    if (-not $l) { if ($cfg.Count -gt 0) { break } else { continue } }
    $cfg.Add($l)
  }
  function Get-V($k) { foreach ($x in $cfg) { if ($x -match ('^' + $k + '\s*=\s*(.*)$')) { return $Matches[1].Trim() } }; return '' }
  $usr = Get-V 'user'; $fp = Get-V 'fingerprint'; $ten = Get-V 'tenancy'; $reg = Get-V 'region'
  if ($usr -notlike 'ocid1.user*') { Write-Host 'user 값을 못 찾았어요. 구성 미리보기를 전체 복사했는지 확인해 주세요.'; return $false }
  if ($ten -notlike 'ocid1.tenancy*') { Write-Host 'tenancy 값을 못 찾았어요.'; return $false }
  if (-not $fp -or -not $reg) { Write-Host 'fingerprint 또는 region 값을 못 찾았어요.'; return $false }
  Write-Host " ✔ 확인: 리전 $reg"
  Write-Host ''; Write-Host '[3/3] 개인 키(.pem 파일 내용)를 붙여 넣으세요 (END 줄에서 자동 종료)'
  $key = New-Object Collections.Generic.List[string]
  while ($true) {
    $l = Read-Host; if ($null -eq $l) { break }
    $l = $l.Trim(); if (-not $l) { continue }
    $key.Add($l)
    if ($l -match '^-----END .*PRIVATE KEY-----') { break }
  }
  # 오라클에서 받은 키 파일 끝의 'OCI_API_KEY' 같은 남은 줄이 다음 질문의 답으로 들어가지 않게 비워요
  Start-Sleep -Milliseconds 300; try { $Host.UI.RawUI.FlushInputBuffer() } catch { }
  if ($key.Count -eq 0 -or $key[0] -notmatch 'BEGIN') { Write-Host '개인 키 형식이 아니에요 (-----BEGIN ... 으로 시작해야 해요)'; return $false }
  $pem = Join-Path $Dir 'oci.pem'; $conf = Join-Path $Dir 'config'
  Save-Text $pem (($key -join "`n") + "`nOCI_API_KEY`n"); Lock-File $pem   # 오라클에서 받은 형식 그대로 끝에 라벨 줄을 둬요
  $keyPath = $pem -replace '\\', '/'
  Save-Text $conf ("[DEFAULT]`nuser=$usr`nfingerprint=$fp`ntenancy=$ten`nregion=$reg`nkey_file=$keyPath`n"); Lock-File $conf
  $env:OCI_CLI_CONFIG_FILE = $conf
  Write-Host ' ✔ 키 저장 완료. 인증 확인 중...'
  $r = Invoke-Oci @('iam', 'availability-domain', 'list', '--compartment-id', $ten)
  $j = ParseJson $r.Out
  if ($r.Code -ne 0 -or -not $j) {
    Write-Host '인증에 실패했어요. 구성/키가 같은 API 키의 것인지 확인해 주세요:'
    Write-Host (($r.Out -split "`n" | Select-Object -Last 5) -join "`n"); return $false
  }
  $ads = @($j.data | ForEach-Object { $_.name })
  if ($ads.Count -eq 0 -or -not $ads[0]) { Write-Host '가용 영역 목록을 읽지 못했어요.'; return $false }
  # 3번: 인스턴스를 고르면 가용 영역과 서브넷은 그 인스턴스 것을 써요 (네트워크를 새로 만들지 않아요)
  if ($mode -eq 'existing') {
    $pick = Pick-Instance $ten
    if ($pick -is [hashtable]) {
      $iname = $pick.Name; $ad = $pick.Ad
      $v = Invoke-Oci @('compute', 'vnic-attachment', 'list', '--compartment-id', $ten, '--instance-id', $pick.Id); $vj = ParseJson $v.Out
      $sub = ''; if ($vj -and $vj.data) { $sub = [string]$vj.data[0].'subnet-id' }
    } elseif ($pick -eq 'none') { Write-Host '새로 만드는 쪽으로 이어서 진행할게요 (방금 넣은 키는 그대로 써요).'; $mode = 'new' }
    else { return $false }
  }
  if ($mode -eq 'new') {
    $ad = $ads[0]
    if ($ads.Count -gt 1) {
      Write-Host '가용 영역(서버가 놓일 데이터센터 구역)을 고르세요:'
      for ($i = 0; $i -lt $ads.Count; $i++) { Write-Host (' ' + ($i + 1) + ') ' + $ads[$i]) }
      $n = Read-Host '선택 [1]'
      if ($n -match '^\d+$' -and [int]$n -ge 1 -and [int]$n -le $ads.Count) { $ad = $ads[[int]$n - 1] }
    }
  }
  Write-Host " ✔ 가용 영역: $ad"
  $sshDir = Join-Path $HOME '.ssh'; New-Item -ItemType Directory -Force -Path $sshDir | Out-Null
  $priv = Join-Path $sshDir 'oracle_pz'
  if (-not (Test-Path $priv)) {
    # 빈 암호: PowerShell 5.1은 '""'로 넘겨야 하고, 7.3+는 ''를 그대로 넘겨야 해요 ('""'를 넘기면 암호가 "" 두 글자가 돼요)
    $emptyPass = '""'
    if ((Get-Variable PSNativeCommandArgumentPassing -ErrorAction SilentlyContinue) -and $PSNativeCommandArgumentPassing -ne 'Legacy') { $emptyPass = '' }
    & ssh-keygen -q -t rsa -b 4096 -N $emptyPass -f $priv -C oracle | Out-Null
  }
  if (-not (Test-Path ($priv + '.pub'))) { Write-Host 'SSH 키 생성에 실패했어요. Windows의 "선택적 기능"에서 OpenSSH 클라이언트를 설치해 주세요.'; return $false }
  Write-Host " ✔ 서버 접속용 SSH 키: $priv"
  if ($mode -eq 'new') {
    Write-Host ''; Write-Host '서버가 들어갈 네트워크(서브넷)를 찾는 중...'
    $sub = ''
    $r = Invoke-Oci @('network', 'subnet', 'list', '--compartment-id', $ten, '--all'); $j = ParseJson $r.Out
    if ($j -and $j.data) {
      $m = @($j.data | Where-Object { $_.'lifecycle-state' -eq 'AVAILABLE' -and $_.'prohibit-public-ip-on-vnic' -eq $false })
      if ($m.Count -gt 0) { $sub = $m[0].id }
    }
    if ($sub) { Write-Host ' ✔ 기존 공용 서브넷을 사용해요' }
    else {
      Write-Host '네트워크가 없어서 새로 만들어요 (인터넷 연결 포함)'
      $pr = Read-Host '서버에서 추가로 열 UDP 포트 (예: 16261-16262, Enter=건너뛰기)'
      $pr = ([string]$pr -replace '^OCI_API_KEY', '' -replace '\s', '')
      $r = Invoke-Oci @('network', 'vcn', 'create', '--compartment-id', $ten, '--cidr-block', '10.0.0.0/16', '--display-name', 'oracle-vcn', '--wait-for-state', 'AVAILABLE')
      $vcn = (ParseJson $r.Out).data; if (-not $vcn) { Write-Host $r.Out; return $false }
      $r = Invoke-Oci @('network', 'internet-gateway', 'create', '--compartment-id', $ten, '--vcn-id', $vcn.id, '--is-enabled', 'true', '--display-name', 'oracle-igw', '--wait-for-state', 'AVAILABLE')
      $igw = (ParseJson $r.Out).data; if (-not $igw) { Write-Host $r.Out; return $false }
      $route = Json-Arg (@(, @{ destination = '0.0.0.0/0'; destinationType = 'CIDR_BLOCK'; networkEntityId = $igw.id }))
      $r = Invoke-Oci @('network', 'route-table', 'update', '--rt-id', $vcn.'default-route-table-id', '--route-rules', $route, '--force', '--wait-for-state', 'AVAILABLE')
      Remove-JsonArg $route
      if ($r.Code -ne 0) { Write-Host $r.Out; return $false }
      # SSH(22) + OCI 기본 보안 목록에 있던 ICMP 규칙(경로 MTU 탐색용)을 함께 유지해요
      $rules = @(
        @{ source = '0.0.0.0/0'; protocol = '6'; isStateless = $false; tcpOptions = @{ destinationPortRange = @{ min = 22; max = 22 } } },
        @{ source = '0.0.0.0/0'; protocol = '1'; isStateless = $false; icmpOptions = @{ type = 3; code = 4 } },
        @{ source = '10.0.0.0/16'; protocol = '1'; isStateless = $false; icmpOptions = @{ type = 3 } }
      )
      if ($pr -match '^(\d{1,5})(-(\d{1,5}))?$') {
        $p1 = [int]$Matches[1]; $p2 = $p1; if ($Matches[3]) { $p2 = [int]$Matches[3] }
        if ($p1 -ge 1 -and $p1 -le $p2 -and $p2 -le 65535) {
          $rules += @{ source = '0.0.0.0/0'; protocol = '17'; isStateless = $false; udpOptions = @{ destinationPortRange = @{ min = $p1; max = $p2 } } }
        } else { Write-Host " ! UDP 포트 범위가 올바르지 않아 건너뛰어요: $pr" }
      } elseif ($pr) { Write-Host " ! UDP 포트 형식이 올바르지 않아 건너뛰어요: $pr" }
      $ing = Json-Arg $rules
      $r = Invoke-Oci @('network', 'security-list', 'update', '--security-list-id', $vcn.'default-security-list-id', '--ingress-security-rules', $ing, '--force', '--wait-for-state', 'AVAILABLE')
      Remove-JsonArg $ing
      if ($r.Code -ne 0) { Write-Host $r.Out; return $false }
      $r = Invoke-Oci @('network', 'subnet', 'create', '--compartment-id', $ten, '--vcn-id', $vcn.id, '--cidr-block', '10.0.0.0/24', '--display-name', 'oracle-public', '--wait-for-state', 'AVAILABLE')
      $s = (ParseJson $r.Out).data; if (-not $s) { Write-Host $r.Out; return $false }
      $sub = $s.id
      Write-Host ' ✔ 네트워크 생성 완료 (SSH 22번 포트 열림)'
    }
  }
  # 다시 setup 하는 경우 기존 알림 설정을 기억해 둬요 (아래 알림 설정에서 Enter=그대로)
  $oldN = @{}
  if (Test-Path $EnvFile) { foreach ($l in Get-Content $EnvFile -Encoding UTF8) { if ($l -match ('^\s*(' + ($NotifyKeys -join '|') + ')="(.*)"\s*$')) { $oldN[$Matches[1]] = $Matches[2] } } }
  $envText = "CID=`"$ten`"`nAD=`"$ad`"`nSUBNET_ID=`"$sub`"`nSSH_KEY_FILE=`"$($priv + '.pub')`"`nOCI_CLI_CONFIG_FILE=`"$conf`"`n"
  if ($iname) { $envText += "INSTANCE_NAME=`"$iname`"`n" }
  Save-Text $EnvFile $envText; Lock-File $EnvFile
  foreach ($k in $NotifyKeys) { $script:C[$k] = [string]$oldN[$k] }
  Notify-Setup
  Write-Host ''; Write-Host "설정 완료! $PSScriptRoot 에 저장했어요:"
  Write-Host ' ├ .env          (CID, 서브넷, 알림 등)'
  Write-Host ' └ .oracle\'
  Write-Host '    ├ config     (OCI 인증 정보)'
  Write-Host '    └ oci.pem    (개인 키)'
  if ($iname) { Write-Host " ✔ 관리할 인스턴스: $iname"; $script:Picked = $true } else { Write-Host '이제 서버 사양을 고르세요.' }
  return $true
}

function Find-Instance([string]$name) {
  $r = Invoke-Oci @('compute', 'instance', 'list', '--compartment-id', $script:C['CID'], '--display-name', $name, '--all')
  if ($r.Code -ne 0) { return $null }
  $j = ParseJson $r.Out; if (-not $j -or -not $j.data) { return $null }
  $m = @($j.data | Where-Object { $_.'lifecycle-state' -ne 'TERMINATED' -and $_.'lifecycle-state' -ne 'TERMINATING' })
  if ($m.Count -gt 0) { return $m[0].id }
  return $null
}
function Get-Inst($id) { $r = Invoke-Oci @('compute', 'instance', 'get', '--instance-id', $id); $j = ParseJson $r.Out; if ($j) { return $j.data }; return $null }
function Get-Boot($id) {
  $i = Get-Inst $id; if (-not $i) { return $null }
  $r = Invoke-Oci @('compute', 'boot-volume-attachment', 'list', '--availability-domain', $i.'availability-domain', '--compartment-id', $script:C['CID'], '--instance-id', $id)
  $j = ParseJson $r.Out; if (-not $j -or -not $j.data) { return $null }
  $b = Invoke-Oci @('bv', 'boot-volume', 'get', '--boot-volume-id', $j.data[0].'boot-volume-id'); $bj = ParseJson $b.Out
  if (-not $bj) { return $null }
  return @{ Id = $bj.data.id; Size = [int][math]::Round([double]$bj.data.'size-in-gbs') }
}
function Grow-Boot($id, [int]$target) {
  $b = Get-Boot $id; if (-not $b) { Write-Host '부트 볼륨 정보를 못 읽었어요'; return $false }
  if ($b.Size -ge $target) { Write-Host "부트 볼륨은 이미 $($b.Size)GB예요"; return $true }
  Write-Host "부트 볼륨 확장 중... $($b.Size)GB -> ${target}GB"
  $r = Invoke-Oci @('bv', 'boot-volume', 'update', '--boot-volume-id', $b.Id, '--size-in-gbs', "$target", '--wait-for-state', 'AVAILABLE')
  if ($r.Code -ne 0) { Write-Host '부트 볼륨 확장 실패'; Write-Host $r.Out; return $false }
  Notify "💾 부트 볼륨 확장 완료: $($b.Size)GB -> ${target}GB. 서버 안에서 파일시스템 확장이 필요해요."
  Write-Host 'OCI 쪽 확장 완료. 서버(Ubuntu) 안에서 아래를 실행해야 실제로 늘어나요:'
  Write-Host '  sudo apt install -y cloud-guest-utils'
  Write-Host '  ROOT=$(findmnt -n -o SOURCE /); DISK=$(lsblk -no PKNAME "$ROOT"); PART=$(echo "$ROOT" | grep -o "[0-9]*$")'
  Write-Host '  echo 1 | sudo tee /sys/class/block/$DISK/device/rescan'
  Write-Host '  sudo growpart /dev/$DISK $PART && sudo resize2fs "$ROOT" && df -h /'
  return $true
}

function Do-Resize([int]$oc, [int]$mem, [string]$name) {
  Reset-Msgs; $t0 = Get-Date; $n = 0; $wait = 15; $unk = 0
  $iid = Find-Instance $name
  if (-not $iid) { Write-Host "인스턴스를 못 찾았어요: $name"; return $false }
  $d0 = Get-Inst $iid; $co0 = 0; $cm0 = 0
  if ($d0) { $co0 = [int][math]::Round([double]$d0.'shape-config'.ocpus); $cm0 = [int][math]::Round([double]$d0.'shape-config'.'memory-in-gbs') }
  $title = "$name ($co0 OCPU / ${cm0}GB → $oc OCPU / ${mem}GB)"
  Dstatus $title $n $t0 '사양 변경 시작 (재부팅돼요)'
  while ($true) {
    $n++; Write-Host ("[{0}] 사양 변경 시도 {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $n)
    $sc = Json-Arg @{ ocpus = $oc; memoryInGBs = $mem }
    $r = Invoke-Oci @('compute', 'instance', 'update', '--instance-id', $iid, '--shape-config', $sc, '--force')
    Remove-JsonArg $sc
    $o = $r.Out
    if ($o -match '"lifecycle-state":') { break }
    elseif ($o -match '"status":\s*429|TooManyRequests') { $wait = [Math]::Min($wait * 2, 120); $unk = 0; $kr = '요청이 너무 많아요(429)' }
    elseif ($o -match 'Out of host capacity') { $wait = 15; $unk = 0; $kr = '서버 자리가 없어요(Out of host capacity)' }
    elseif ($o -match 'being modified|Conflict') { $wait = 20; $unk = 0; $kr = '다른 변경이 진행 중이에요' }
    elseif ($o -match 'LimitExceeded') { Write-Host "한도 초과: $o"; Dstatus $title $n $t0 '중단 - 한도 초과(LimitExceeded)'; return $false }
    else {
      $unk++; $msg = ([regex]::Match($o, '"message":[^\n]*')).Value; if ($msg.Length -gt 120) { $msg = $msg.Substring(0, 120) }
      $kr = "알 수 없는 오류 $unk/5: $msg"
      if ($unk -ge 5) { Write-Host $o; Dstatus $title $n $t0 '중단 - 알 수 없는 오류가 5번 연속이에요. 로그를 확인하세요'; return $false }
    }
    $sl = $wait + (Get-Random -Maximum 10)
    Write-Host "  → $kr (다음 시도 $(Format-Secs $sl) 뒤)"
    Dstatus $title $n $t0 $kr $sl
    Start-Sleep -Seconds $sl
  }
  Write-Host '변경 요청 성공! 적용을 기다려요...'
  Dstatus $title $n $t0 '변경 요청 성공, 적용(재부팅)을 기다리는 중'
  $st = ''; $co = 0
  for ($i = 0; $i -lt 60; $i++) {
    $d = Get-Inst $iid
    if ($d) { $st = $d.'lifecycle-state'; $co = [int][math]::Round([double]$d.'shape-config'.ocpus) }
    if ($st -eq 'STOPPED') { Invoke-Oci @('compute', 'instance', 'action', '--action', 'START', '--instance-id', $iid) | Out-Null }
    if ($st -eq 'RUNNING' -and $co -eq $oc) { break }
    Start-Sleep -Seconds 15
  }
  $ip = ''; $v = Invoke-Oci @('compute', 'instance', 'list-vnics', '--instance-id', $iid); $vj = ParseJson $v.Out
  if ($vj -and $vj.data -and $vj.data[0].'public-ip') { $ip = [string]$vj.data[0].'public-ip' }
  if ($st -eq 'RUNNING' -and $co -eq $oc) { Dstatus $title $n $t0 ("| 사양 변경 완료 ($co OCPU / ${mem}GB)`n" + (Conn-Info $st $ip)) }
  else { Dstatus $title $n $t0 "적용을 확인하지 못했어요 (지금 $co OCPU, 상태 $st). 콘솔에서 확인하세요" }
  return $true
}

function Do-Create([int]$oc, [int]$mem, [int]$boot, [string]$name) {
  Reset-Msgs; $t0 = Get-Date; $n = 0; $wait = 60; $unk = 0
  foreach ($k in 'CID', 'AD', 'SUBNET_ID', 'SSH_KEY_FILE') { if (-not $script:C[$k]) { Write-Host "$k 값이 비어 있어요 ($EnvFile 확인)"; return $false } }
  $r = Invoke-Oci @('compute', 'image', 'list', '--compartment-id', $script:C['CID'], '--operating-system', 'Canonical Ubuntu', '--operating-system-version', '22.04', '--shape', 'VM.Standard.A1.Flex', '--sort-by', 'TIMECREATED', '--sort-order', 'DESC', '--limit', '1')
  $j = ParseJson $r.Out
  if (-not $j -or -not $j.data) { Write-Host 'Ubuntu 이미지를 못 찾았어요'; return $false }
  $img = $j.data[0].id; Write-Host "이미지: $img"
  $title = "$name ($oc OCPU / ${mem}GB / 볼륨 ${boot}GB)"
  Dstatus $title $n $t0 '생성 시작'
  while ($true) {
    $n++; $h = (Get-Date).Hour
    $base = 60; if ($h -ge 2 -and $h -lt 6) { $base = 25 }
    if ($wait -lt $base) { $wait = $base }
    Write-Host ("[{0}] 시도 {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $n)
    $sc = Json-Arg @{ ocpus = $oc; memoryInGBs = $mem }
    $r = Invoke-Oci @('compute', 'instance', 'launch', '--availability-domain', $script:C['AD'], '--compartment-id', $script:C['CID'], '--shape', 'VM.Standard.A1.Flex', '--shape-config', $sc, '--display-name', $name, '--image-id', $img, '--subnet-id', $script:C['SUBNET_ID'], '--assign-public-ip', 'true', '--boot-volume-size-in-gbs', "$boot", '--ssh-authorized-keys-file', $script:C['SSH_KEY_FILE'])
    Remove-JsonArg $sc
    $o = $r.Out
    if ($o -match '"lifecycle-state":') { $iid = ([regex]::Match($o, 'ocid1\.instance[^"]*')).Value; break }
    elseif ($o -match '"status":\s*429|TooManyRequests') { $wait = [Math]::Min($wait + 30, 300); $unk = 0; $kr = '요청이 너무 많아요(429), 간격을 늘려요' }
    elseif ($o -match 'Out of host capacity') { $wait = [Math]::Max($wait - 10, $base); $unk = 0; $kr = '서버 자리가 없어요(Out of host capacity), 계속 재시도해요' }
    elseif ($o -match 'LimitExceeded') { Write-Host "한도 초과로 중단: $o"; Dstatus $title $n $t0 '중단 - 무료 한도 초과(LimitExceeded)'; return $false }
    else {
      # 응답이 오류여도(타임아웃 등) 실제로는 만들어졌을 수 있어요. 중복 생성을 막기 위해 먼저 확인해요
      $found = Find-Instance $name
      if ($found) { $iid = $found; Write-Host '  → 응답은 오류였지만 인스턴스가 이미 만들어졌어요. 그대로 진행해요'; break }
      if ($o -match 'RequestException|ConnectTimeout|ConnectionError|timed out|Max retries') { $unk = 0; $kr = '네트워크 연결 문제, 계속 재시도해요' }
      else {
        $unk++; $msg = ([regex]::Match($o, '"message":[^\n]*')).Value; if ($msg.Length -gt 120) { $msg = $msg.Substring(0, 120) }
        $kr = "알 수 없는 오류 $unk/5: $msg"
        if ($unk -ge 5) { Write-Host $o; Dstatus $title $n $t0 '중단 - 알 수 없는 오류가 5번 연속이에요. 로그를 확인하세요'; return $false }
      }
    }
    $sl = $wait + (Get-Random -Maximum 15)
    Write-Host "  → $kr (다음 시도 $(Format-Secs $sl) 뒤)"
    Dstatus $title $n $t0 $kr $sl
    Start-Sleep -Seconds $sl
  }
  Write-Host '생성 요청 성공! 실행 상태를 기다려요...'
  Dstatus $title $n $t0 '생성 요청 성공, 실행(RUNNING)을 기다리는 중'
  $st = ''
  for ($i = 0; $i -lt 60; $i++) { $d = Get-Inst $iid; if ($d) { $st = $d.'lifecycle-state' }; if ($st -eq 'RUNNING') { break }; Start-Sleep -Seconds 10 }
  $ip = ''
  for ($i = 0; $i -lt 30; $i++) {
    $v = Invoke-Oci @('compute', 'instance', 'list-vnics', '--instance-id', $iid); $vj = ParseJson $v.Out
    if ($vj -and $vj.data -and $vj.data[0].'public-ip') { $ip = $vj.data[0].'public-ip'; break }
    Start-Sleep -Seconds 10
  }
  Write-Host "공인 IP: $ip"
  Dstatus $title $n $t0 (Conn-Info $st $ip)
  return $true
}

function Grow-Max([string]$name) {
  $iid = $null; $st = ''
  for ($i = 0; $i -lt 60; $i++) {
    $iid = Find-Instance $name
    if ($iid) { $d = Get-Inst $iid; if ($d) { $st = $d.'lifecycle-state' } }
    if ($st -eq 'RUNNING') { break }
    Start-Sleep -Seconds 15
  }
  if ($st -ne 'RUNNING') { Write-Host '인스턴스가 RUNNING이 아니라 키우지 못했어요'; Notify "⚠️ $name 인스턴스가 RUNNING이 아니라 키우지 못했어요"; return $false }
  if (-not (Grow-Boot $iid $FREE_BOOT)) { return $false }
  $d = Get-Inst $iid
  $coc = [int][math]::Round([double]$d.'shape-config'.ocpus); $cmem = [int][math]::Round([double]$d.'shape-config'.'memory-in-gbs')
  if ($coc -lt $FREE_OC -or $cmem -lt $FREE_MEM) { return (Do-Resize $FREE_OC $FREE_MEM $name) }
  Write-Host 'OCPU/RAM은 이미 최대치예요'; return $true
}

function Start-Background([string[]]$a, [string]$log) {
  $exe = (Get-Process -Id $PID).Path
  $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $PSCommandPath + '"')) + @($a | ForEach-Object { '"' + $_ + '"' })
  $p = Start-Process -FilePath $exe -ArgumentList $argList -WindowStyle Hidden -PassThru -RedirectStandardOutput $log -RedirectStandardError ($log + '.err')
  Write-Host "백그라운드에서 시작했어요 (PID $($p.Id))"
  Write-Host "로그 확인: Get-Content `"$log`" -Encoding UTF8 -Wait -Tail 20"
  Write-Host "중단: Stop-Process -Id $($p.Id)"
  Write-Host '※ PC가 절전/종료되면 멈춰요. 완료될 때까지 켜 두세요.'
}

# ───────── 진입점 ─────────
# 이전 버전은 홈 폴더(~\oracle)에 저장했어요. 여기에 설정이 없으면 복사해 와요
# (옮기지 않고 복사: 업데이트 전에 시작한 백그라운드 작업이 예전 경로를 계속 쓸 수 있어요)
if (-not (Test-Path $EnvFile) -and (Test-Path (Join-Path $OldDir '.env'))) {
  New-Item -ItemType Directory -Force -Path $Dir | Out-Null
  foreach ($f in '.env', 'config', 'oci.pem') {
    $src = Join-Path $OldDir $f
    if (Test-Path $src) {
      $dst = Join-Path $Dir $f; if ($f -eq '.env') { $dst = $EnvFile }
      Copy-Item -LiteralPath $src -Destination $dst -Force; Lock-File $dst
    }
  }
  Write-Host "이전 설정($OldDir)을 이 폴더로 복사했어요. 잘 동작하면 $OldDir 폴더는 지워도 돼요."
}
$cmd = ''; if ($args.Count -gt 0) { $cmd = [string]$args[0] }
# .\oracle.ps1 notify : 알림(Discord/텔레그램/Slack)만 다시 설정해요
if ($cmd -eq 'notify') {
  if (-not (Test-Path $EnvFile)) { Write-Host '설정 파일이 없어요. 먼저 .\oracle.ps1 을 실행해서 설정을 마쳐 주세요.'; exit 1 }
  Load-Env; Notify-Setup; exit 0
}
if ($cmd -eq 'setup') { if (-not (Run-Setup)) { exit 1 }; exit 0 }
if (-not (Test-Path $EnvFile)) { if (-not (Run-Setup)) { exit 1 } }
Load-Env
if (-not $script:C['CID']) { Write-Host "CID 값이 비어 있어요 ($EnvFile)"; exit 1 }
# 인증 설정을 미리 확인해요. 없으면 oci 가 "새로 만들까요?" 같은 질문을 띄우고 멈추거나 그만둬요
$ocfg = [string]$env:OCI_CLI_CONFIG_FILE; if (-not $ocfg) { $ocfg = Join-Path $HOME '.oci\config' }
if ($ocfg -like '~*') { $ocfg = $HOME + $ocfg.Substring(1); $env:OCI_CLI_CONFIG_FILE = $ocfg }
if (-not (Test-Path -LiteralPath $ocfg)) {
  Write-Host "OCI 인증 설정 파일(config)이 없어요: $ocfg"
  Write-Host ".\oracle.ps1 setup 을 실행해서 API 키를 다시 등록해 주세요. (새 설정은 $Dir 에 저장돼요)"; exit 1
}
$okey = [string](@(Get-Content -LiteralPath $ocfg -Encoding UTF8 | Where-Object { $_ -match '^\s*key_file\s*=' }) | Select-Object -First 1)
$okey = ($okey -replace '^\s*key_file\s*=\s*', '').Trim(); if ($okey -like '~*') { $okey = $HOME + $okey.Substring(1) }
if (-not $okey -or -not (Test-Path -LiteralPath $okey)) {
  Write-Host "config 에 적힌 API 키 파일이 없어요: $(if ($okey) { $okey } else { '(key_file 줄이 없어요)' })"
  Write-Host "config 위치: $ocfg"; Write-Host '.\oracle.ps1 setup 을 실행해서 API 키를 다시 등록해 주세요.'; exit 1
}
if ((Select-String -LiteralPath $okey -Pattern 'ENCRYPTED' -Quiet) -and -not (Select-String -LiteralPath $ocfg -Pattern '^\s*pass_phrase' -Quiet)) {
  Write-Host "API 키 파일에 비밀번호가 걸려 있는데 config 에 pass_phrase 가 없어요: $okey"
  Write-Host '오라클 콘솔에서 받은 키(비밀번호 없음)로 .\oracle.ps1 setup 을 다시 해 주세요.'; exit 1
}
# oci 는 키 끝에 'OCI_API_KEY' 줄이 없으면 호출마다 경고를 띄워요.
# 이 폴더(.oracle)의 키에는 그 줄을 한 번 붙이고, 다른 곳의 키는 건드리지 않고 경고만 꺼요
if (-not (Select-String -LiteralPath $okey -Pattern '^OCI_API_KEY' -Quiet)) {
  $ownPem = Join-Path $Dir 'oci.pem'
  if ((Test-Path -LiteralPath $ownPem) -and (Resolve-Path -LiteralPath $okey).Path -eq (Resolve-Path -LiteralPath $ownPem).Path) {
    $kt = [IO.File]::ReadAllText($okey); if (-not $kt.EndsWith("`n")) { $kt += "`n" }; Save-Text $okey ($kt + "OCI_API_KEY`n")
  } else { $env:SUPPRESS_LABEL_WARNING = 'True' }
}

switch ($cmd) {
  '__create' { $ok = Do-Create ([int]$args[1]) ([int]$args[2]) ([int]$args[3]) ([string]$args[4])
    if ($ok -and (Find-Instance ([string]$args[4]))) { if ($args[5] -eq 'y') { Grow-Max ([string]$args[4]) | Out-Null } else { Write-Host '나중에 oracle.ps1을 다시 실행하면 최대치로 키울 수 있어요' } }
    if ($ok) { exit 0 } else { exit 1 } }
  '__grow' { if (Grow-Max ([string]$args[1])) { exit 0 } else { exit 1 } }
}

$defName = [string]$script:C['INSTANCE_NAME']   # 마지막으로 쓴 이름(또는 3번에서 고른 인스턴스)이 기본값이에요
$name = ''; if ($args.Count -ge 4) { $name = [string]$args[3] }
if (-not $defName -and -not $name) {
  # 저장된 이름이 없으면 계정의 A1 서버를 찾아서, 하나뿐이면 그 이름을 기본값으로 써요
  Write-Host '계정의 A1 서버를 찾는 중이에요... (oci 응답에 10~30초쯤 걸릴 수 있어요)'
  $r = Invoke-Oci @('compute', 'instance', 'list', '--compartment-id', $script:C['CID'], '--all'); $j = ParseJson $r.Out
  if ($r.Code -ne 0) {
    $lines = @($r.Out -split "`n" | Where-Object { $_.Trim() }); $msg = @($lines | Where-Object { $_ -match '"message"' })
    if ($msg.Count -eq 0) { $msg = @($lines | Select-Object -Last 1) }
    Write-Host "서버 목록을 못 가져와서 건너뛰어요: $(([string]$msg[0]).Trim())"
  }
  $a1 = @(); if ($r.Code -eq 0 -and $j -and $j.data) { $a1 = @($j.data | Where-Object { $_.shape -eq 'VM.Standard.A1.Flex' -and $_.'lifecycle-state' -ne 'TERMINATED' -and $_.'lifecycle-state' -ne 'TERMINATING' }) }
  if ($a1.Count -eq 1) { $defName = [string]$a1[0].'display-name'; Write-Host "계정에서 A1 서버를 찾았어요: $defName" }
  elseif ($a1.Count -gt 1) { Write-Host ("계정에 A1 서버가 {0}개 있어요: {1} (.\oracle.ps1 setup 에서 3번으로 고를 수 있어요)" -f $a1.Count, (($a1 | ForEach-Object { $_.'display-name' }) -join ', ')) }
}
if (-not $defName) { $defName = 'free-a1' }
if (-not $name -and $script:Picked) { $name = $defName }
if (-not $name) { $name = Read-Host "인스턴스 이름 [$defName]" }
if (-not $name) { $name = $defName }
# 다음 실행 때 기본값이 되도록 실제로 쓴 이름(찾은 서버 또는 생성을 시작한 서버)을 기억해요
# (" $ ` \ 가 든 이름은 .env 에 안전하게 못 써서 건너뛰어요)
function Remember-Name { if ($name -cne [string]$script:C['INSTANCE_NAME'] -and $name -notmatch '["$`\\]') { Set-EnvVar 'INSTANCE_NAME' $name } }
$exist = Find-Instance $name
if ($exist) {
  $d = Get-Inst $exist; $b = Get-Boot $exist
  $coc = [int][math]::Round([double]$d.'shape-config'.ocpus); $cmem = [int][math]::Round([double]$d.'shape-config'.'memory-in-gbs')
  Write-Host "기존 인스턴스를 찾았어요: $name (새로 만들지 않고 이 인스턴스를 키워요)"
  Remember-Name
  Write-Host "현재: 상태 $($d.'lifecycle-state') / ${coc} OCPU / ${cmem}GB RAM / 부트 볼륨 $($b.Size)GB"
  if ($d.'lifecycle-state' -ne 'RUNNING') { Write-Host "RUNNING 상태일 때만 변경할 수 있어요 (현재 $($d.'lifecycle-state'))"; exit 1 }
  if ($coc -ge $FREE_OC -and $cmem -ge $FREE_MEM -and $b.Size -ge $FREE_BOOT) { Write-Host '이미 무료 한도 최대치예요.'; exit 0 }
  Write-Host "변경 예정: $FREE_OC OCPU / ${FREE_MEM}GB RAM / 부트 볼륨 ${FREE_BOOT}GB (재부팅돼요)"
  $g = Read-Host '최대치로 키울까요? [y/N]'
  if ($g -eq 'y' -or $g -eq 'Y') { Start-Background @('__grow', $name) (Join-Path $PSScriptRoot 'resize.log') } else { Write-Host '취소했어요. 다시 실행하면 같은 질문을 해요.' }
  exit 0
}

Write-Host '──────────── 생성 사양 안내 ────────────'
Write-Host "무료 한도 최대: $FREE_OC OCPU / ${FREE_MEM}GB RAM / 부트 볼륨 ${FREE_BOOT}GB"
Write-Host '최대치로 만들면 자리가 날 때까지 언제 생성될지 알 수 없어요.'
Write-Host '빨리 만들려면 최소치를 추천드려요: 2 OCPU / 12GB RAM / 부트 볼륨 50GB 또는 100GB'
Write-Host '생성이 끝나면 최대치로 자동으로 키울 수도 있어요.'
Write-Host '────────────────────────────────────────'
$o1 = Read-Host "OCPU 개수 (최대 $FREE_OC, 추천 2, Enter=2)"; if (-not $o1) { $o1 = '2' }
$m1 = Read-Host "RAM GB (최대 $FREE_MEM, 추천 12, Enter=12)"; if (-not $m1) { $m1 = '12' }
$b1 = Read-Host "부트 볼륨 GB (50~$FREE_BOOT, 추천 50 또는 100, Enter=100)"; if (-not $b1) { $b1 = '100' }
foreach ($v in $o1, $m1, $b1) { if ($v -notmatch '^\d{1,5}$') { Write-Host "숫자여야 해요: $v"; exit 1 } }
$oc = [int]$o1; $mem = [int]$m1; $boot = [int]$b1
if ($oc -lt 1 -or $oc -gt $FREE_OC) { Write-Host "OCPU는 1~$FREE_OC 사이여야 해요 (무료 한도)"; exit 1 }
if ($mem -lt 1 -or $mem -gt $FREE_MEM) { Write-Host "RAM은 1~${FREE_MEM}GB 사이여야 해요 (무료 한도)"; exit 1 }
if ($mem -lt $oc) { Write-Host "RAM은 OCPU 1개당 최소 1GB가 필요해요 (OCPU ${oc}개 → RAM ${oc}GB 이상)"; exit 1 }
if ($boot -lt 50 -or $boot -gt $FREE_BOOT) { Write-Host "부트 볼륨은 50~${FREE_BOOT}GB 사이여야 해요 (무료 한도)"; exit 1 }
$grow = 'n'
if (-not ($oc -ge $FREE_OC -and $mem -ge $FREE_MEM -and $boot -ge $FREE_BOOT)) {
  $gq = Read-Host "생성이 끝나면 최대치($FREE_OC / ${FREE_MEM}GB / ${FREE_BOOT}GB)로 바로 키울까요? [y/N]"
  if ($gq -eq 'y' -or $gq -eq 'Y') { $grow = 'y' }
}
Remember-Name
Write-Host "생성 설정: $name / $oc OCPU / ${mem}GB / 부트 ${boot}GB / 생성 후 최대치로 키우기: $grow"
Start-Background @('__create', "$oc", "$mem", "$boot", $name, $grow) (Join-Path $PSScriptRoot 'oracle.log')
