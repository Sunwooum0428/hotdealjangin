#requires -Version 5.1
<#
  핫딜장인 - 가격 하락 메일 알림
  - deals.json(오늘 수집 결과)으로 "어제보다 싸진 상품 TOP 10" 메일을 만듭니다.
  - 미리보기:  powershell -ExecutionPolicy Bypass -File newsletter.ps1 -DealsFile http://localhost:8787/deals.json -OutFile public\newsletter.html
  - 발송(Brevo): 환경변수 BREVO_API_KEY, BREVO_LIST_ID, NEWSLETTER_SENDER_EMAIL 이 있어야 합니다.
      -Send          구독자 목록 전체에게 발송
      -TestTo a@b.c  테스트 발송만
#>
param([string]$DealsFile, [string]$OutFile, [switch]$Send, [string]$TestTo, [switch]$Force)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$Root = $PSScriptRoot
$Inv = [Globalization.CultureInfo]::InvariantCulture
$Config = Get-Content -Raw -Encoding UTF8 (Join-Path $Root 'config.json') | ConvertFrom-Json
$NL = $Config.newsletter

function Get-Opt([string]$Name, [string]$EnvName, [string]$Default) {
  $v = [Environment]::GetEnvironmentVariable($EnvName)
  if ($v) { return $v }
  if ($NL -and "$($NL.$Name)".Trim()) { return "$($NL.$Name)".Trim() }
  return $Default
}
$siteUrl = Get-Opt 'siteUrl' 'SITE_URL' ''
if (-not $siteUrl -and $env:GITHUB_REPOSITORY) {
  $siteUrl = "https://$($env:GITHUB_REPOSITORY_OWNER).github.io/$(($env:GITHUB_REPOSITORY -split '/')[1])/"
}
$senderName   = Get-Opt 'senderName' 'NEWSLETTER_SENDER_NAME' '핫딜장인'
$senderEmail  = Get-Opt 'senderEmail' 'NEWSLETTER_SENDER_EMAIL' ''
$contactEmail = Get-Opt 'contactEmail' 'CONTACT_EMAIL' $senderEmail
$topN = [int](Get-Opt 'topN' 'NEWSLETTER_TOP_N' '10')

# ---------------------------------------------------------------- 데이터 읽기
if (-not $DealsFile) { $DealsFile = Join-Path (Join-Path $Root 'public') 'deals.json' }
if ($DealsFile -match '^https?://') {
  $wc = New-Object Net.WebClient; $wc.Encoding = [Text.Encoding]::UTF8
  $raw = $wc.DownloadString($DealsFile)
} else {
  $raw = Get-Content -Raw -Encoding UTF8 $DealsFile
}
$feed = $raw | ConvertFrom-Json
$demo = [bool]$feed.priceInfo.demo
# 메일 문구가 쿠팡 파트너스 기준이라 쿠팡 상품만 담습니다
$drops = @(@($feed.drops) | Where-Object { $_ -and $_.mall -ne '11번가' } | Sort-Object { [double]$_.dropPct } -Descending | Select-Object -First $topN)
$trend = @(@($feed.trending.items) | Where-Object { $_ } | Select-Object -First 5)

# ---------------------------------------------------------------- 메일 만들기
function ConvertTo-HtmlText($s) { [Net.WebUtility]::HtmlEncode("$s") }
function Won($n) { if ($null -eq $n -or "$n" -eq '') { return '' }; ([long]$n).ToString('N0', $Inv) + '원' }
function U($u) { if ("$u" -match '^https?://') { return ConvertTo-HtmlText $u } return '#' }
function Views($n) {
  $n = [double]$n
  if ($n -ge 1e8) { return ('{0:0.#}억회' -f ($n / 1e8)) }
  if ($n -ge 1e4) { return ('{0:0.#}만회' -f ($n / 1e4)) }
  return ([long]$n).ToString('N0', $Inv) + '회'
}

$k = [DateTime]::UtcNow.AddHours(9)
$dateLabel = "$($k.Month)월 $($k.Day)일"
$maxDrop = if ($drops.Count) { $drops[0].dropPct } else { 0 }
$subject = if ($drops.Count) { "(광고) [핫딜장인] $dateLabel 어제보다 싸진 상품 $($drops.Count)개 · 최대 ▼$maxDrop%" } else { "(광고) [핫딜장인] $dateLabel 가격 하락 소식" }
$siteLink = if ($siteUrl) { ConvertTo-HtmlText $siteUrl } else { '#' }

$sb = New-Object Text.StringBuilder
[void]$sb.Append(@"
<!DOCTYPE html><html lang="ko"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>$(ConvertTo-HtmlText $subject)</title></head>
<body style="margin:0;padding:0;background:#f5f3fa;font-family:'Apple SD Gothic Neo','Malgun Gothic',sans-serif;color:#191f28">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#f5f3fa"><tr><td align="center" style="padding:24px 12px">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width:600px;background:#ffffff;border-radius:16px;overflow:hidden">
<tr><td style="background:#fff3bf;padding:10px 24px;color:#3b2f00;font-size:14px;font-weight:700">이 포스팅은 쿠팡 파트너스 활동의 일환으로, 이에 따른 일정액의 수수료를 제공받습니다.</td></tr>
<tr><td style="background:#7B2FF7;padding:22px 24px;color:#ffffff">
  <div style="font-size:24px;font-weight:900;letter-spacing:-0.5px">&#128081; 핫딜<span style="color:#FFD43B">장인</span></div>
  <div style="font-size:14px;margin-top:6px;opacity:.95">$dateLabel · 어제보다 싸진 쿠팡 상품만 골랐어요</div>
</td></tr>
"@)
if ($demo) {
  [void]$sb.Append('<tr><td style="padding:10px 24px;background:#fff4e6;color:#d9480f;font-size:13px">이 메일은 예시 데이터로 만든 미리보기예요.</td></tr>')
}
[void]$sb.Append('<tr><td style="padding:20px 24px 4px"><div style="font-size:18px;font-weight:800">📉 오늘의 가격 하락 TOP ' + $drops.Count + '</div></td></tr><tr><td style="padding:0 24px">')
if ($drops.Count -eq 0) {
  [void]$sb.Append('<p style="color:#6b7684;font-size:14px;padding:16px 0">오늘은 어제보다 크게 내려간 상품이 없어요.</p>')
}
$rank = 0
foreach ($d in $drops) {
  $rank++
  $img = if ("$($d.image)" -match '^https?://') {
    "<img src=""$(U $d.image)"" width=""76"" height=""76"" alt="""" style=""display:block;width:76px;height:76px;border-radius:10px;object-fit:cover;border:1px solid #e5e8eb"">"
  } else {
    '<div style="width:76px;height:76px;border-radius:10px;background:#f2eaff;color:#7B2FF7;font-weight:800;font-size:13px;line-height:76px;text-align:center">쿠팡</div>'
  }
  $low = if ($d.lowest) { ' <span style="background:#2f9e44;color:#fff;font-size:11px;font-weight:700;border-radius:4px;padding:1px 5px">기록 중 최저가</span>' } else { '' }
  $cat = if ($d.category) { ' · ' + (ConvertTo-HtmlText $d.category) } else { '' }
  [void]$sb.Append(@"
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border-bottom:1px solid #eef0f3"><tr>
<td width="88" valign="top" style="padding:14px 0"><a href="$(U $d.url)">$img</a></td>
<td valign="top" style="padding:14px 0 14px 4px">
  <div style="font-size:12px;color:#7B2FF7;font-weight:800">$rank위 · ▼ $(ConvertTo-HtmlText $d.dropPct)%$cat</div>
  <a href="$(U $d.url)" style="display:block;color:#191f28;text-decoration:none;font-size:15px;font-weight:600;line-height:1.45;margin-top:2px">$(ConvertTo-HtmlText $d.name)</a>
  <div style="margin-top:6px"><span style="font-size:17px;font-weight:800;color:#191f28">$(Won $d.price)</span>
  <span style="font-size:12px;color:#8b95a1;text-decoration:line-through;margin-left:4px">어제 $(Won $d.prevPrice)</span>$low</div>
</td></tr></table>
"@)
}
[void]$sb.Append('</td></tr>')

if ($trend.Count) {
  [void]$sb.Append('<tr><td style="padding:24px 24px 4px"><div style="font-size:16px;font-weight:800">🔥 요즘 뜨는 쇼핑 쇼츠</div></td></tr><tr><td style="padding:4px 24px 0">')
  $i = 0
  foreach ($v in $trend) {
    $i++
    [void]$sb.Append("<div style=""padding:8px 0;border-bottom:1px dashed #e5e8eb;font-size:14px""><b style=""color:#7B2FF7"">$i</b> &nbsp;<a href=""$(U $v.url)"" style=""color:#191f28;text-decoration:none"">$(ConvertTo-HtmlText $v.title)</a> <span style=""color:#8b95a1;font-size:12px"">$(Views $v.views)</span></div>")
  }
  [void]$sb.Append('</td></tr>')
}

$contactLine = if ($contactEmail) { "연락처: $(ConvertTo-HtmlText $contactEmail)" } else { '연락처: (설정 필요)' }
[void]$sb.Append(@"
<tr><td align="center" style="padding:26px 24px 8px">
  <a href="$siteLink" style="display:inline-block;background:#7B2FF7;color:#ffffff;text-decoration:none;font-weight:700;font-size:15px;padding:12px 26px;border-radius:999px">사이트에서 더 보기</a>
</td></tr>
<tr><td style="padding:18px 24px 24px;font-size:12px;line-height:1.7;color:#8b95a1">
  가격은 메일을 만든 시점 기준이에요. 실제 가격은 쿠팡에서 바뀌었을 수 있어요.<br>
  이 메일은 가격 하락 알림 수신에 동의하신 분께 보내드려요.<br>
  보낸 곳: $(ConvertTo-HtmlText $senderName) · $contactLine<br>
  더 이상 받고 싶지 않다면 <a href="__UNSUB__" style="color:#6b7684">수신거부</a>를 눌러주세요.
</td></tr>
</table></td></tr></table></body></html>
"@)
$html = $sb.ToString()

# ---------------------------------------------------------------- 미리보기 저장
if ($OutFile) {
  $preview = $html.Replace('__UNSUB__', '#')
  [IO.File]::WriteAllText($OutFile, $preview, (New-Object Text.UTF8Encoding $false))
  Write-Host "메일 미리보기 저장: $OutFile  (제목: $subject)"
}

# ---------------------------------------------------------------- 발송 (Brevo)
if (-not $Send -and -not $TestTo) { exit 0 }
$key = $env:BREVO_API_KEY; $listId = $env:BREVO_LIST_ID
if (-not $key -or -not $listId -or -not $senderEmail) {
  Write-Host '메일 발송 건너뜀: BREVO_API_KEY, BREVO_LIST_ID, NEWSLETTER_SENDER_EMAIL 이 필요합니다'
  exit 0
}
if ($demo) { throw '예시 데이터로는 메일을 보내지 않습니다' }
if ($drops.Count -eq 0 -and -not $Force) { Write-Host '오늘은 가격 하락 상품이 없어 메일을 보내지 않습니다'; exit 0 }

function Invoke-Brevo([string]$Path, $Body) {
  $p = @{ Method = 'Post'; Uri = "https://api.brevo.com$Path"; Headers = @{ 'api-key' = $key; 'accept' = 'application/json' }; ContentType = 'application/json; charset=utf-8' }
  if ($null -ne $Body) { $p.Body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Body -Depth 6 -Compress)) }
  Invoke-RestMethod @p
}

$campaign = Invoke-Brevo '/v3/emailCampaigns' @{
  name = "핫딜장인 $($k.ToString('yyyy-MM-dd HH:mm', $Inv))"
  subject = $subject
  sender = @{ name = $senderName; email = $senderEmail }
  htmlContent = $html.Replace('__UNSUB__', '{{ unsubscribe }}')
  recipients = @{ listIds = @([int]$listId) }
}
$id = $campaign.id
if ($TestTo) {
  $to = @($TestTo -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
  Invoke-Brevo "/v3/emailCampaigns/$id/sendTest" @{ emailTo = $to } | Out-Null
  Write-Host "테스트 메일 발송 요청 완료 (캠페인 $id → $($to -join ', '))"
} else {
  Invoke-Brevo "/v3/emailCampaigns/$id/sendNow" $null | Out-Null
  Write-Host "구독자에게 발송 요청 완료 (캠페인 $id, 상품 $($drops.Count)개)"
}
