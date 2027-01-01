#requires -Version 5.1
<#
  핫딜장인 - 로컬 서버
  - 커뮤니티 핫딜(공식 RSS 또는 robots.txt가 허용하는 목록 페이지)과 쿠팡 파트너스 API를 모아서
    http://localhost:8787/ 에 보여줍니다.
  - 커뮤니티 글은 제목, 가격, 원문 링크만 저장합니다. 본문은 복사하지 않습니다.
  실행: start.cmd 더블클릭, 또는  powershell -ExecutionPolicy Bypass -File server.ps1
  -Once: 한 번만 수집해서 public/deals.json 에 저장하고 끝냅니다 (GitHub Actions용)
  -RssOut 파일: 커뮤니티 RSS만 받아 그 파일에 저장하고 끝냅니다 (rss-send.ps1이 씁니다)
#>
param([int]$Port = 0, [switch]$Once, [switch]$Demo, [string]$RssOut)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Root       = $PSScriptRoot
$PublicDir  = Join-Path $Root 'public'
$DataDir    = if ($Once) { $PublicDir } else { Join-Path $Root 'data' }
$DataFile   = Join-Path $DataDir 'deals.json'
$ConfigFile = Join-Path $Root 'config.json'
if (-not (Test-Path $DataDir)) { New-Item -ItemType Directory -Path $DataDir | Out-Null }

$Config = Get-Content -Raw -Encoding UTF8 $ConfigFile | ConvertFrom-Json
# 비밀키는 파일 대신 환경변수(GitHub Secrets)로도 넣을 수 있습니다
if ($env:COUPANG_ACCESS_KEY) { $Config.coupang.accessKey = $env:COUPANG_ACCESS_KEY }
if ($env:COUPANG_SECRET_KEY) { $Config.coupang.secretKey = $env:COUPANG_SECRET_KEY }
if ($env:COUPANG_SUB_ID)     { $Config.coupang.subId     = $env:COUPANG_SUB_ID }
if ($env:TELEGRAM_BOT_TOKEN) { $Config.telegram.botToken = $env:TELEGRAM_BOT_TOKEN }
if ($env:TELEGRAM_CHAT_ID)   { $Config.telegram.chatId   = $env:TELEGRAM_CHAT_ID }
if ($env:YOUTUBE_API_KEY) {
  if (-not $Config.youtube) { $Config | Add-Member -NotePropertyName youtube -NotePropertyValue ([pscustomobject]@{ apiKey = '' }) }
  $Config.youtube.apiKey = $env:YOUTUBE_API_KEY
}
if (-not $Config.naver) { $Config | Add-Member -NotePropertyName naver -NotePropertyValue ([pscustomobject]@{ clientId = ''; clientSecret = '' }) }
if ($env:NAVER_CLIENT_ID)     { $Config.naver.clientId = $env:NAVER_CLIENT_ID }
if ($env:NAVER_CLIENT_SECRET) { $Config.naver.clientSecret = $env:NAVER_CLIENT_SECRET }
if (-not $Config.elevenst) { $Config | Add-Member -NotePropertyName elevenst -NotePropertyValue ([pscustomobject]@{ apiKey = '' }) }
if ($env:ELEVENST_API_KEY)    { $Config.elevenst.apiKey = $env:ELEVENST_API_KEY }
if (-not $Config.ali) { $Config | Add-Member -NotePropertyName ali -NotePropertyValue ([pscustomobject]@{ appKey = ''; appSecret = ''; trackingId = ''; maxItems = 90; minSold = 300 }) }
if ($env:ALI_APP_KEY)     { $Config.ali.appKey = $env:ALI_APP_KEY }
if ($env:ALI_APP_SECRET)  { $Config.ali.appSecret = $env:ALI_APP_SECRET }
if ($env:ALI_TRACKING_ID) { $Config.ali.trackingId = $env:ALI_TRACKING_ID }
# 11번가 응답은 EUC-KR이라 .NET Core(pwsh)에서는 코드페이지 인코딩을 따로 켜야 합니다
try { [Text.Encoding]::RegisterProvider([Text.CodePagesEncodingProvider]::Instance) } catch { }
if ($env:ALERT_KEYWORDS)   { $Config.alertKeywords = @($env:ALERT_KEYWORDS -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
if ($Port -eq 0) { $Port = [int]$Config.port }
if ($Port -eq 0) { $Port = 8787 }
$MaxDeals = if ($Config.maxDeals) { [int]$Config.maxDeals } else { 600 }
$DropPct  = if ($Config.priceDrop -and $Config.priceDrop.minPercent) { [double]$Config.priceDrop.minPercent } else { 3 }
$UserAgent = 'Mozilla/5.0 (compatible; ProHotdeal/0.1; personal low-frequency reader)'
$Inv = [Globalization.CultureInfo]::InvariantCulture

function Write-Log([string]$Message) {
  Write-Host ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $Message)
}

function Get-UtcNowIso { [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', $Inv) }

# ---------------------------------------------------------------- HTTP 가져오기
function Get-WebText {
  param([string]$Url, [hashtable]$Headers)
  $req = [Net.HttpWebRequest]::Create($Url)
  $req.UserAgent = $UserAgent
  $req.Timeout = 20000
  $req.ReadWriteTimeout = 20000
  $req.AutomaticDecompression = [Net.DecompressionMethods]::GZip -bor [Net.DecompressionMethods]::Deflate
  if ($Headers) { foreach ($k in $Headers.Keys) { $req.Headers[$k] = $Headers[$k] } }
  try {
    $resp = $req.GetResponse()
  } catch [Net.WebException] {
    $r = $_.Exception.Response
    if ($r) {
      $code = [int]$r.StatusCode
      $body = ''
      try { $body = (New-Object IO.StreamReader($r.GetResponseStream())).ReadToEnd() } catch { }
      $r.Close()
      if ($body.Length -gt 200) { $body = $body.Substring(0, 200) }
      throw "HTTP $code $body"
    }
    throw
  }
  try {
    $ms = New-Object IO.MemoryStream
    $resp.GetResponseStream().CopyTo($ms)
    $bytes = $ms.ToArray()
    $enc = [Text.Encoding]::UTF8
    $cs = $null
    if ($resp.ContentType -match 'charset=([A-Za-z0-9_-]+)') { $cs = $Matches[1] }
    else {
      # 헤더에 charset이 없으면 XML 선언(<?xml ... encoding="euc-kr"?>)을 봅니다
      $head = [Text.Encoding]::ASCII.GetString($bytes, 0, [Math]::Min(200, $bytes.Length))
      if ($head -match '<\?xml[^>]*encoding="([A-Za-z0-9_-]+)"') { $cs = $Matches[1] }
    }
    if ($cs) { try { $enc = [Text.Encoding]::GetEncoding($cs) } catch { } }
    return $enc.GetString($bytes)
  } finally { $resp.Close() }
}

# ---------------------------------------------------------------- 파싱 도우미
function ConvertTo-PlainText([string]$s) {
  if (-not $s) { return '' }
  $s = [regex]::Replace($s, '<[^>]+>', ' ')
  $s = [Net.WebUtility]::HtmlDecode($s)
  return ([regex]::Replace($s, '\s+', ' ')).Trim()
}

function Get-Shop([string]$Title) {
  $m = [regex]::Match($Title, '^\s*\[([^\]]{1,30})\]')
  if ($m.Success) { return $m.Groups[1].Value.Trim() }
  return $null
}

function Get-Price([string]$Title) {
  # 1) 괄호 속 "(45,120원/무료)", "(6490/무료)"가 실제 판매가 → 제목에 다른 금액이 있어도 이것을 먼저 씁니다
  $m = [regex]::Match($Title, '\(\s*([0-9][0-9,]{2,10})\s*원?\s*/\s*[^0-9\s]')
  if ($m.Success) { return [long]($m.Groups[1].Value -replace ',', '') }
  # 2) "8000원 할인", "3만원 이상", "5만원 교환권"처럼 판매가가 아닌 금액은 빼고 찾습니다
  $t = $Title -replace '[0-9][0-9,.]*\s*만?\s*원\s*(?:이상|할인|쿠폰|적립|페이백|환급|교환권|상품권|권)', ' '
  $m = [regex]::Match($t, '([0-9][0-9,]*(?:\.[0-9]+)?)\s*만\s*원')
  if ($m.Success) { return [long]([double]($m.Groups[1].Value -replace ',', '') * 10000) }
  $m = [regex]::Match($t, '([0-9][0-9,]{2,})\s*원')
  if (-not $m.Success) { $m = [regex]::Match($t, '[￦₩]\s*([0-9][0-9,]{2,})') }
  if ($m.Success) {
    $n = $m.Groups[1].Value -replace ',', ''
    if ($n.Length -le 11) { return [long]$n }
  }
  return $null
}

function ConvertTo-UtcIso($Value) {
  if ($null -eq $Value -or "$Value".Trim() -eq '') { return Get-UtcNowIso }
  $s = "$Value".Trim() -replace '([+-]\d{2})(\d{2})$', '$1:$2'
  $dto = [DateTimeOffset]::MinValue
  if ([DateTimeOffset]::TryParse($s, $Inv, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$dto)) {
    return $dto.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ', $Inv)
  }
  return Get-UtcNowIso
}

# http/https 주소만 받고, https 사이트에서 막히지 않도록 http는 https로 바꿉니다
function Get-SafeLink($u) {
  $s = "$u".Trim()
  if ($s -notmatch '^https?://') { return $null }
  return ($s -replace '^http://', 'https://')
}

function Get-FirstImg([string]$Html) {
  $m = [regex]::Match($Html, '<img[^>]+src=["'']([^"'']+)["'']', 'IgnoreCase')
  if (-not $m.Success) { return $null }
  $u = [Net.WebUtility]::HtmlDecode($m.Groups[1].Value)
  if ($u.StartsWith('//')) { $u = 'https:' + $u }
  if ($u -notmatch '^https?://') { return $null }
  return $u
}

function New-Deal {
  param($Source, $Key, $Title, $Url, $Thumb, $Category, $PostedAt, $Price, $Shop, [bool]$Affiliate = $false, $Extra)
  if ($null -eq $Price -or "$Price" -eq '') { $Price = Get-Price $Title }
  if (-not $Shop) { $Shop = Get-Shop $Title }
  [pscustomobject]@{
    id          = "$($Source):$Key"
    source      = $Source
    title       = $Title
    url         = $Url
    thumb       = $Thumb
    category    = $Category
    shop        = $Shop
    price       = $Price
    postedAt    = ConvertTo-UtcIso $PostedAt
    collectedAt = Get-UtcNowIso
    affiliate   = $Affiliate
    extra       = $Extra
  }
}

function Get-RssItems([string]$Url) {
  $text = Get-WebText $Url
  $xml = New-Object Xml.XmlDocument
  $xml.XmlResolver = $null
  $xml.LoadXml($text.TrimStart([char]0xFEFF))
  return @($xml.SelectNodes('//item'))
}

function Get-NodeText($Node, [string]$Name) {
  $n = $Node.SelectSingleNode($Name)
  if ($n) { return $n.InnerText.Trim() }
  return ''
}

# ---------------------------------------------------------------- 수집기
# 뽐뿌: 공식 RSS (rss.php)
function Get-PpomppuDeals([string]$BoardId, [string]$SourceId) {
  foreach ($it in Get-RssItems "https://www.ppomppu.co.kr/rss.php?id=$BoardId") {
    $link = (Get-NodeText $it 'link') -replace '^http://', 'https://'
    $no = [regex]::Match($link, 'no=(\d+)').Groups[1].Value
    if (-not $no) { continue }
    # 글 속 사진은 저작권이 글쓴이·판매자에게 있어 가져오지 않습니다 (화면에는 종류별 그림이 나옴)
    New-Deal -Source $SourceId -Key $no -Title (ConvertTo-PlainText (Get-NodeText $it 'title')) -Url $link `
      -PostedAt (Get-NodeText $it 'pubDate')
  }
}

# 루리웹 유저 핫딜: 공식 RSS
function Get-RuliwebDeals {
  foreach ($it in Get-RssItems 'https://bbs.ruliweb.com/market/board/1020/rss') {
    $link = Get-NodeText $it 'link'
    $no = [regex]::Match($link, '/read/(\d+)').Groups[1].Value
    if (-not $no) { continue }
    New-Deal -Source 'ruliweb' -Key $no -Title (ConvertTo-PlainText (Get-NodeText $it 'title')) -Url $link `
      -Category (Get-NodeText $it 'category') `
      -PostedAt (Get-NodeText $it 'pubDate')
  }
}

# 쿠팡 파트너스 Open API (HMAC 서명)
function Invoke-CoupangApi([string]$Path, [string]$Query) {
  $ak = "$($Config.coupang.accessKey)".Trim()
  $sk = "$($Config.coupang.secretKey)".Trim()
  if (-not $ak -or -not $sk) { throw 'SKIP: config.json의 coupang accessKey, secretKey를 입력하면 켜집니다' }
  $now = [DateTime]::UtcNow
  $signed = $now.ToString('yyMMdd', $Inv) + 'T' + $now.ToString('HHmmss', $Inv) + 'Z'
  $hmac = [Security.Cryptography.HMACSHA256]::new([Text.Encoding]::UTF8.GetBytes($sk))
  $hash = $hmac.ComputeHash([Text.Encoding]::UTF8.GetBytes($signed + 'GET' + $Path + $Query))
  $sig = -join ($hash | ForEach-Object { $_.ToString('x2') })
  $auth = "CEA algorithm=HmacSHA256, access-key=$ak, signed-date=$signed, signature=$sig"
  $url = 'https://api-gateway.coupang.com' + $Path
  if ($Query) { $url += '?' + $Query }
  return (Get-WebText $url @{ Authorization = $auth }) | ConvertFrom-Json
}

# ---------------------------------------------------------------- 쿠팡 딥링크: 커뮤니티 핫딜마다 '같은 상품명 쿠팡 검색' 제휴 링크 (승인 후 키가 있을 때만)
function Invoke-CoupangPost([string]$Path, $Body) {
  $ak = "$($Config.coupang.accessKey)".Trim(); $sk = "$($Config.coupang.secretKey)".Trim()
  if (-not $ak -or -not $sk) { throw 'SKIP: 쿠팡 키 없음' }
  $now = [DateTime]::UtcNow
  $signed = $now.ToString('yyMMdd', $Inv) + 'T' + $now.ToString('HHmmss', $Inv) + 'Z'
  $hmac = [Security.Cryptography.HMACSHA256]::new([Text.Encoding]::UTF8.GetBytes($sk))
  $sig = -join ($hmac.ComputeHash([Text.Encoding]::UTF8.GetBytes($signed + 'POST' + $Path)) | ForEach-Object { $_.ToString('x2') })
  $json = ConvertTo-Json -InputObject $Body -Depth 4 -Compress
  $r = Invoke-WebRequest -Uri ('https://api-gateway.coupang.com' + $Path) -Method Post -UseBasicParsing -TimeoutSec 20 `
    -Headers @{ Authorization = "CEA algorithm=HmacSHA256, access-key=$ak, signed-date=$signed, signature=$sig" } `
    -ContentType 'application/json;charset=UTF-8' -Body ([Text.Encoding]::UTF8.GetBytes($json))
  $txt = [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray())
  return $txt | ConvertFrom-Json
}
function Get-SearchKeyword([string]$Title) {
  $s = $Title -replace '\[[^\]]*\]|\([^)]*\)|[\d,]+원|\d+%|무료|무배|배송|특가|할인|쿠폰', ' '
  $s = ($s -replace '[/|~·]', ' ' -replace '\s+', ' ').Trim()
  return (@($s -split ' ' | Where-Object { $_ }) | Select-Object -First 3) -join ' '
}
# 쿠팡 딜(제목이나 쇼핑몰이 쿠팡)은 상품 검색 API로 같은 상품을 찾아 상품 페이지 제휴 링크를 바로 붙입니다.
# 이름이 60% 이상 겹치고 가격 차이가 25% 안일 때만 같은 상품으로 봅니다. 못 찾으면 아래 딥링크(검색 결과)로 넘어갑니다.
function Get-CoupangName([string]$Title) {
  $s = $Title -replace '\[[^\]]*\]|\([^)]*\)|(카할|와우)?\s*[\d,]+원|무료배송|무료|무배|특가|할인|쿠폰', ' '
  return ($s -replace '[/|~·,+]', ' ' -replace '\s+', ' ').Trim()
}
function Select-CoupangMatch([string]$Name, $Price, $Products) {
  $tokens = @($Name.ToLower() -split ' ' | Where-Object { $_.Length -ge 2 } | Select-Object -Unique)
  if (-not $tokens.Count) { return $null }
  $best = $null; $bestScore = 0.0
  foreach ($p in @($Products)) {
    if (-not $p.productUrl -or -not $p.productName) { continue }
    $n = "$($p.productName)".ToLower() -replace '\s', ''
    $score = @($tokens | Where-Object { $n.Contains($_) }).Count / [double]$tokens.Count
    if ($score -lt 0.6) { continue }
    if ($Price) {
      if (-not $p.productPrice) { continue }
      $gap = [Math]::Abs([double]$p.productPrice - [double]$Price) / [double]$Price
      if ($gap -gt 0.25) { continue }
      $score -= $gap
    }
    if ($score -gt $bestScore) { $best = $p; $bestScore = $score }
  }
  return $best
}
function Add-CoupangProductLinks {
  $cut = [DateTime]::UtcNow.AddDays(-3)
  $todo = @($Store.Values | Where-Object { $_.source -notin @('coupang', 'linkprice', 'ali') -and -not $_.PSObject.Properties['cpq'] -and
      ("$($_.shop) " + $_.title.Substring(0, [Math]::Min(12, $_.title.Length))) -match '쿠팡' -and (ConvertTo-UtcDate $_.postedAt) -gt $cut } |
    Sort-Object { $_.postedAt } -Descending | Select-Object -First 2)  # 호출이 너무 많으면 API가 막힐 수 있어 한 번에 2개만
  foreach ($d in $todo) {
    $name = Get-CoupangName $d.title
    if ($name.Length -ge 2) {
      $q = 'keyword=' + [Uri]::EscapeDataString($name.Substring(0, [Math]::Min(50, $name.Length))) + '&limit=10'
      if ($Config.coupang.subId) { $q += '&subId=' + [Uri]::EscapeDataString("$($Config.coupang.subId)") }
      try {
        $r = Invoke-CoupangApi '/v2/providers/affiliate_open_api/apis/openapi/products/search' $q
        if ("$($r.rCode)" -ne '0') { throw "$($r.rCode) $($r.rMessage)" }
      } catch { Write-Log "쿠팡 상품 검색 실패: $($_.Exception.Message)"; return }
      $hit = Select-CoupangMatch $name $d.price $r.data.productData
      if ($hit) {
        $d | Add-Member -NotePropertyName cp -NotePropertyValue $hit.productUrl -Force
        $d | Add-Member -NotePropertyName cpd -NotePropertyValue $true -Force
        if (-not $d.thumb -and $hit.productImage) { $d | Add-Member -NotePropertyName thumb -NotePropertyValue "$($hit.productImage)" -Force }  # 쿠팡 API가 준 상품 사진
      }
    }
    $d | Add-Member -NotePropertyName cpq -NotePropertyValue $true -Force  # 찾아봤음 표시 (다시 검색하지 않게)
  }
}
$script:CpLinkFail = $false
$script:CpLinkAt = [DateTime]::MinValue
function Add-CoupangLinks {
  if ($script:CpLinkFail -or -not "$($Config.coupang.accessKey)".Trim() -or -not "$($Config.coupang.secretKey)".Trim()) { return }
  $cut = [DateTime]::UtcNow.AddDays(-3)
  if (([DateTime]::UtcNow - $script:CpLinkAt).TotalMinutes -lt 9) { return }
  $script:CpLinkAt = [DateTime]::UtcNow
  Add-CoupangProductLinks
  $todo = @($Store.Values | Where-Object { $_.source -notin @('coupang', 'linkprice', 'ali') -and -not $_.PSObject.Properties['cp'] -and (ConvertTo-UtcDate $_.postedAt) -gt $cut } |
    Sort-Object { $_.postedAt } -Descending | Select-Object -First 10)
  if (-not $todo.Count) { return }
  $made = 0
  for ($i = 0; $i -lt $todo.Count; $i += 10) {
    $batch = @($todo[$i..([Math]::Min($i + 9, $todo.Count - 1))])
    $map = @{}
    foreach ($d in $batch) { $kw = Get-SearchKeyword $d.title; if ($kw.Length -ge 2) { $map[$d.id] = 'https://www.coupang.com/np/search?q=' + [Uri]::EscapeDataString($kw) } }
    if (-not $map.Count) { continue }
    $body = @{ coupangUrls = @($map.Values | Select-Object -Unique) }
    if ($Config.coupang.subId) { $body.subId = "$($Config.coupang.subId)" }
    try { $res = Invoke-CoupangPost '/v2/providers/affiliate_open_api/apis/openapi/v1/deeplink' $body }
    catch { $script:CpLinkFail = $true; Write-Log "쿠팡 딥링크 실패(이번 실행은 골드박스 링크 유지): $($_.Exception.Message)"; return }
    $short = @{}; foreach ($x in @($res.data)) { if ($x.originalUrl -and $x.shortenUrl) { $short[$x.originalUrl] = $x.shortenUrl } }
    foreach ($d in $batch) {
      $u = $map[$d.id]; if (-not $u) { $d | Add-Member -NotePropertyName cp -NotePropertyValue '' -Force; continue }
      $s = $short[$u]; if (-not $s) { $s = $short[[Uri]::UnescapeDataString($u)] }
      if ($s) { $d | Add-Member -NotePropertyName cp -NotePropertyValue $s -Force; $made++ }
    }
  }
  if ($made) { Write-Log "쿠팡 검색 딥링크 $made개 만듦" }
}
# ---------------------------------------------------------------- 쿠팡 가격 기록 (어제보다 n% 내려간 상품 찾기)
# 상품마다 날짜별 [yyyyMMdd(한국 날짜), 그날 마지막 가격, 그날 최저가]를 최근 40일치 저장합니다.
$CoupangCategoryNames = @{
  1001 = '여성패션'; 1002 = '남성패션'; 1010 = '뷰티'; 1011 = '출산/유아동'; 1012 = '식품'; 1013 = '주방용품'
  1014 = '생활용품'; 1015 = '홈인테리어'; 1016 = '가전디지털'; 1017 = '스포츠/레저'; 1018 = '자동차용품'
  1019 = '도서/음반/DVD'; 1020 = '완구/취미'; 1021 = '문구/오피스'; 1024 = '헬스/건강식품'; 1029 = '반려동물용품'; 1030 = '유아동패션'
}
function Get-KstDay([int]$Offset = 0) { [int][DateTime]::UtcNow.AddHours(9).AddDays($Offset).ToString('yyyyMMdd', $Inv) }

$PriceFile = Join-Path $DataDir 'prices.json'
$Prices = @{}
$script:PriceDemo = $false

function Add-PricePoint($Id, $Name, $Url, $Image, $Cat, $Price, [bool]$Rocket, [string]$Mall = '쿠팡') {
  if (-not $Id -or -not $Price) { return }
  $p = [long]$Price
  $today = Get-KstDay
  $e = $Prices["$Id"]
  if (-not $e) { $e = @{ id = "$Id"; h = New-Object Collections.ArrayList }; $Prices["$Id"] = $e }
  $e.name = $Name; $e.url = $Url; $e.image = $Image; $e.cat = $Cat; $e.rocket = $Rocket; $e.mall = $Mall; $e.seen = Get-UtcNowIso
  $n = $e.h.Count
  if ($n -gt 0 -and [int]$e.h[$n - 1][0] -eq $today) {
    $e.h[$n - 1] = @($today, $p, [Math]::Min([long]$e.h[$n - 1][2], $p))
  } else {
    [void]$e.h.Add(@($today, $p, $p))
  }
  while ($e.h.Count -gt 40) { $e.h.RemoveAt(0) }
}

function Get-PriceDrops {
  $today = Get-KstDay; $yday = Get-KstDay -1
  $out = New-Object Collections.ArrayList
  foreach ($e in $Prices.Values) {
    $n = $e.h.Count
    if ($n -lt 2) { continue }
    $cur = $e.h[$n - 1]; $prev = $e.h[$n - 2]
    if ([int]$cur[0] -ne $today -or [int]$prev[0] -ne $yday) { continue }
    $now = [long]$cur[1]; $before = [long]$prev[1]
    if ($before -le 0) { continue }
    $pct = [Math]::Round(($before - $now) * 100.0 / $before, 1)
    if ($pct -lt $DropPct) { continue }
    $minBefore = [long]::MaxValue
    for ($i = 0; $i -lt $n - 1; $i++) { $m = [long]$e.h[$i][2]; if ($m -lt $minBefore) { $minBefore = $m } }
    [void]$out.Add([pscustomobject]@{
      id = $e.id; name = $e.name; url = $e.url; image = $e.image; category = $e.cat; rocket = [bool]$e.rocket; mall = $(if ($e.mall) { $e.mall } else { '쿠팡' })
      price = $now; prevPrice = $before; dropPct = $pct; lowest = ($n -ge 7 -and $now -lt $minBefore); days = $n; checkedAt = $e.seen
    })
  }
  return @($out | Sort-Object dropPct -Descending)
}

function Save-Prices {
  if ($script:PriceDemo) { return }
  $cut = Get-KstDay -45
  $list = @(foreach ($e in $Prices.Values) {
    if ($e.h.Count -and [int]$e.h[$e.h.Count - 1][0] -ge $cut) {
      [pscustomobject]@{ id = $e.id; name = $e.name; url = $e.url; image = $e.image; cat = $e.cat; rocket = [bool]$e.rocket; mall = $e.mall; seen = $e.seen; best = $e.best; bestCat = $e.bestCat; bestAt = $e.bestAt; h = @($e.h) }
    }
  })
  $arr = if ($list.Count) { ConvertTo-Json -InputObject $list -Depth 5 -Compress } else { '[]' }
  [IO.File]::WriteAllText($PriceFile, '{"savedAt":"' + (Get-UtcNowIso) + '","products":' + $arr + '}', (New-Object Text.UTF8Encoding $false))
}

function Import-Prices {
  if (-not (Test-Path $PriceFile)) { return }
  try {
    foreach ($e in @((Get-Content -Raw -Encoding UTF8 $PriceFile | ConvertFrom-Json).products)) {
      if (-not $e.id) { continue }
      $h = New-Object Collections.ArrayList
      foreach ($pt in @($e.h)) { [void]$h.Add(@([int]$pt[0], [long]$pt[1], [long]$pt[2])) }
      $Prices["$($e.id)"] = @{ id = "$($e.id)"; name = $e.name; url = $e.url; image = $e.image; cat = $e.cat; rocket = [bool]$e.rocket; mall = $e.mall; seen = (ConvertTo-IsoString $e.seen); best = $e.best; bestCat = $e.bestCat; bestAt = (ConvertTo-IsoString $e.bestAt); h = $h }
    }
    Write-Log "쿠팡 가격 기록 $($Prices.Count)개 상품을 불러왔습니다"
  } catch { Write-Log "가격 기록 파일을 읽지 못했습니다: $($_.Exception.Message)" }
}

# 쿠팡 API 키 없이 화면을 확인하기 위한 가짜 데이터 (-Demo 로 실행할 때만, 화면에 "예시 데이터"로 표시됨)
function Initialize-DemoPrices {
  $script:PriceDemo = $true
  $rnd = New-Object Random 42
  $names = @('생수 2L x 12병', '물티슈 100매 x 10팩', '키친타월 6롤', '캡슐커피 50개입', '무선 이어폰', '보조배터리 10000mAh',
    '강아지 사료 6kg', '기저귀 대형 4팩', '단백질 쉐이크 1kg', '세탁세제 3L', '텀블러 500ml', '전기포트 1.7L', 'LED 스탠드',
    '수건 10장 세트', '화장지 30롤', '핸드크림 3개입', '닭가슴살 30팩', '견과류 30봉', '고양이 모래 10L', '샴푸 1L 2개')
  $cats = @('식품', '생활용품', '주방용품', '가전디지털', '반려동물용품', '출산/유아동', '헬스/건강식품', '뷰티')
  for ($i = 0; $i -lt $names.Count; $i++) {
    $base = $rnd.Next(50, 900) * 100
    $e = @{ id = "demo$i"; name = '[예시] ' + $names[$i]; url = 'https://www.coupang.com/'; image = $null
      cat = $cats[$i % $cats.Count]; rocket = ($i % 2 -eq 0); seen = Get-UtcNowIso; h = New-Object Collections.ArrayList }
    $prevP = $base
    for ($d = 9; $d -ge 0; $d--) {
      $p = [long]([Math]::Round($base * (1 + ($rnd.NextDouble() - 0.5) * 0.04) / 10) * 10)
      if ($d -eq 0 -and $i % 3 -eq 0) { $p = [long]([Math]::Round($prevP * (1 - (0.03 + $rnd.NextDouble() * 0.12)) / 10) * 10) }
      $prevP = $p
      [void]$e.h.Add(@((Get-KstDay (-$d)), $p, $p))
    }
    $Prices[$e.id] = $e
  }
  Write-Log '예시 데이터 모드: 쿠팡 가격 하락 화면을 가짜 상품으로 보여줍니다'
}

# 링크프라이스 핫딜 API: 제휴 쇼핑몰(11번가, 예스24 등)의 추천 상품. 링크가 제휴 링크라 구매 시 수수료가 생깁니다
$LinkpriceMalls = @{ '11st' = '11번가'; 'yes24' = '예스24'; 'gmarket' = 'G마켓'; 'auction' = '옥션'; 'lotteon' = '롯데ON'; 'himart' = '하이마트'; 'emart' = '이마트몰'; 'ssg' = 'SSG.COM'; 'aliexpress' = '알리익스프레스' }
$LinkpriceCats = @{ list_recommend = '추천'; list_fashion = '패션'; list_book = '도서'; list_food = '식품' }
$LinkpriceBundle = '기획전|모음|골라\s*담기|\d+\s*종|시즌\s*오프|클리어런스|창고|BEST|SALE|특\.?가!|~\s*\d+%|(^|\s)외(\s|$)|할인\s*外|[가-힣]/[가-힣]+/[가-힣]'
function Get-LinkpriceDeals {
  $aff = "$($Config.linkprice.affiliateId)".Trim()
  if (-not $aff) { throw 'SKIP: config.json의 linkprice affiliateId를 넣으면 켜집니다' }
  $max = if ($Config.linkprice.maxItems) { [int]$Config.linkprice.maxItems } else { 60 }
  $j = Get-WebText "https://api.linkprice.com/ci/product/data/$aff" | ConvertFrom-Json
  if ($j.'error-message') { throw "링크프라이스: $($j.'error-message')" }
  $now = Get-UtcNowIso
  $out = New-Object Collections.ArrayList
  foreach ($cat in $j.PSObject.Properties) {
    if ($cat.Value -isnot [psobject]) { continue }
    foreach ($m in $cat.Value.PSObject.Properties) {
      $mall = if ($LinkpriceMalls[$m.Name]) { $LinkpriceMalls[$m.Name] } else { $m.Name }
      foreach ($p in @($m.Value)) {
        if (-not $p.p_code -or -not $p.target_url) { continue }
        # 11번가 상품도 가격을 매일 기록해 '어제보다 싸진 상품'에 함께 보여줍니다. 여러 상품을 묶은 기획전은 가격 비교가 맞지 않아 뺍니다
        if ($m.Name -eq '11st' -and "$($p.p_name)" -notmatch $LinkpriceBundle) {
          Add-PricePoint "11st-$($p.p_code)" (ConvertTo-PlainText $p.p_name) (Get-SafeLink $p.target_url) (Get-SafeLink $p.img_url) $null ([long]('0' + ("$($p.p_price)" -replace '[^\d]', ''))) $false '11번가'
        }
        if ($out.Count -ge $max) { break }
        [void]$out.Add((New-Deal -Source 'linkprice' -Key "$($m.Name)-$($p.p_code)" -Title (ConvertTo-PlainText $p.p_name) `
          -Url (Get-SafeLink $p.target_url) -Thumb (Get-SafeLink $p.img_url) -Category $LinkpriceCats[$cat.Name] `
          -PostedAt $now -Price ([long]('0' + ("$($p.p_price)" -replace '[^\d]', ''))) -Shop $mall -Affiliate $true))
      }
    }
  }
  Save-Prices
  # 리얼핫딜 API에서 지마켓 상품(사진·가격·제휴 링크 포함)만 더 받습니다. 실패해도 위 상품은 그대로 씁니다
  try {
    $hot = Get-WebText "https://api.linkprice.com/ci/hotdeal/data/$aff" | ConvertFrom-Json
    foreach ($p in @($hot | Where-Object { $_.merchant_id -eq 'gmarket' -and $_.product_name -and $_.click_url })) {
      $won = if ([long]$p.discount_price -gt 0) { [long]$p.discount_price } else { [long]$p.normal_price }
      $pic = "$($p.product_image)" -replace '^//', 'https://'
      [void]$out.Add((New-Deal -Source 'linkprice' -Key "gmarket-$($p.product_code)" -Title (ConvertTo-PlainText $p.product_name) `
        -Url (Get-SafeLink $p.click_url) -Thumb (Get-SafeLink $pic) -PostedAt $now -Price $won -Shop 'G마켓' -Affiliate $true))
    }
  } catch { Write-Log "링크프라이스 지마켓 상품 실패: $($_.Exception.Message)" }
  return @($out | Where-Object { $_.url })
}

# 알리익스프레스 공식 제휴(Affiliate) API: 한국 배송 가능한 인기 할인 상품. 링크가 제휴 링크(promotion_link)라 구매 시 수수료가 생깁니다
function Invoke-AliApi([string]$Method, [hashtable]$Params) {
  $ak = "$($Config.ali.appKey)".Trim(); $sk = "$($Config.ali.appSecret)".Trim()
  if (-not $ak -or -not $sk -or -not "$($Config.ali.trackingId)".Trim()) { throw 'SKIP: 알리익스프레스 제휴 키(ALI_APP_KEY, ALI_APP_SECRET, ALI_TRACKING_ID)를 넣으면 켜집니다' }
  $p = @{ method = $Method; app_key = $ak; sign_method = 'sha256'; timestamp = [string][long]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()) }
  foreach ($k in $Params.Keys) { $p[$k] = [string]$Params[$k] }
  # 서명: 이름순으로 정렬한 '이름값' 을 이어 붙여 App Secret으로 HMAC-SHA256 → 대문자 16진수
  $sb = New-Object Text.StringBuilder
  $keys = [string[]]@($p.Keys); [Array]::Sort($keys, [StringComparer]::Ordinal)
  foreach ($k in $keys) { [void]$sb.Append($k).Append($p[$k]) }
  $h = New-Object Security.Cryptography.HMACSHA256 (,[Text.Encoding]::UTF8.GetBytes($sk))
  $p.sign = (-join ($h.ComputeHash([Text.Encoding]::UTF8.GetBytes($sb.ToString())) | ForEach-Object { $_.ToString('X2') }))
  $q = ($p.Keys | ForEach-Object { [Uri]::EscapeDataString($_) + '=' + [Uri]::EscapeDataString($p[$_]) }) -join '&'
  return (Get-WebText "https://api-sg.aliexpress.com/sync?$q" | ConvertFrom-Json)
}
# 상품 한 번 조회. 인기상품 API는 앱 권한이 따로 필요할 수 있어, 권한이 없다고 하면 일반 상품 검색 API(판매량순)로 받습니다
$script:AliMethod = 'aliexpress.affiliate.hotproduct.query'
function Find-AliProducts([string]$Keywords) {
  $query = @{
    tracking_id = "$($Config.ali.trackingId)".Trim(); page_no = 1; page_size = 50
    target_currency = 'KRW'; target_language = 'KO'; ship_to_country = 'KR'; sort = 'LAST_VOLUME_DESC'
    fields = 'product_id,product_title,target_sale_price,target_original_price,discount,product_main_image_url,promotion_link,first_level_category_name,lastest_volume,evaluate_rate'
  }
  if ($Keywords) { $query.keywords = $Keywords }
  $r = Invoke-AliApi $script:AliMethod $query
  if ("$($r.error_response.code)" -eq 'InsufficientPermission' -and $script:AliMethod -like '*.hotproduct.query') {
    Write-Log '알리 인기상품 API 권한이 없어 상품 검색 API로 받습니다'
    $script:AliMethod = 'aliexpress.affiliate.product.query'
    $r = Invoke-AliApi $script:AliMethod $query
  }
  if ($r.error_response) { throw "알리 API 오류($($script:AliMethod -replace '^aliexpress\.affiliate\.', '')): $($r.error_response.code) $($r.error_response.msg)" }
  $res = $r.(($script:AliMethod -replace '\.', '_') + '_response').resp_result
  if ("$($res.resp_code)" -eq '405') { return @() }  # 검색 결과 없음
  if ("$($res.resp_code)" -ne '200') { throw "알리 API 응답: $($res.resp_code) $($res.resp_msg)" }
  return @($res.result.products.product | Where-Object { $_.product_id -and $_.promotion_link })
}

# 비교 기준 상품: 쿠팡 베스트 순위 → 쿠팡 골드박스 → 11번가 추천 순으로, 종류(ali-types.json)마다 하나씩 고릅니다
$AliRefSkip = '세정액|증정|메모리\s*카드|아쿠아리움|수족관|사료|져키|간식|프로틴|기획전|모음|클리어런스|시즌오프|외\s*\d+종|BEST'
# 쿠팡·11번가 상품을 순위 순서로 모읍니다
function Get-AliPool {
  $cut = [DateTime]::UtcNow.AddHours(-6); $day = [DateTime]::UtcNow.AddHours(-48)
  $pool = New-Object Collections.ArrayList
  foreach ($e in @($Prices.Values | Where-Object { $_.best -and $_.bestAt -and (ConvertTo-UtcDate $_.bestAt) -gt $cut } | Sort-Object { [int]$_.best }, { "$($_.id)" })) {
    [void]$pool.Add(@{ ord = [int]$e.best; mall = '쿠팡'; rank = [int]$e.best; cat = $e.bestCat; title = $e.name; price = [long]$e.h[$e.h.Count - 1][1]; url = $e.url; image = $e.image })
  }
  $n = 0
  foreach ($src in 'coupang', 'linkprice') {
    foreach ($d in @($Store.Values | Where-Object { $_.source -eq $src -and $_.price -and (ConvertTo-UtcDate $_.postedAt) -gt $day } | Sort-Object id)) {
      $n++
      [void]$pool.Add(@{ ord = 1000 + $n; mall = $d.shop; rank = $null; cat = $null; title = $d.title; price = [long]$d.price; url = $d.url; image = $d.thumb })
    }
  }
  return $pool.ToArray()
}
function Get-AliRefs($Types) {
  $pool = @(Get-AliPool)
  $used = @{}
  $refs = @(foreach ($t in $Types) {
    foreach ($p in $pool) {
      if ($used["$($p.url)"] -or $p.title -notmatch $t.match -or $p.title -match $AliRefSkip -or ($t.not -and $p.title -match $t.not)) { continue }
      $used["$($p.url)"] = $true
      [pscustomobject]@{ type = $t; ord = $p.ord; ref = $p }
      break
    }
  })
  return @($refs | Sort-Object ord)
}

function New-AliDeal($pr, $Ref, [string]$Type, [int]$Order) {
  $x = @{ discount = "$($pr.discount)"; sold = [long]('0' + ("$($pr.lastest_volume)" -replace '\D', '')); order = $Order }
  if ($Type) { $x.type = $Type }
  if ($Ref) { $x.ref = @{ mall = $Ref.mall; rank = $Ref.rank; cat = $Ref.cat; title = $Ref.title; price = $Ref.price; url = (Get-SafeLink $Ref.url) } }
  New-Deal -Source 'ali' -Key $pr.product_id -Title (ConvertTo-PlainText $pr.product_title) -Url (Get-SafeLink $pr.promotion_link) `
    -Thumb (Get-SafeLink $pr.product_main_image_url) -Category $pr.first_level_category_name -PostedAt (Get-UtcNowIso) -Price (Get-AliPrice $pr) -Shop '알리익스프레스' -Affiliate $true -Extra $x
}
function Get-AliPrice($pr) { [long][Math]::Round([double]('0' + ("$($pr.target_sale_price)" -replace '[^\d.]', ''))) }
function Get-AliPct($pr) { [int]('0' + ("$($pr.discount)" -replace '\D', '')) }

# 잘 팔리는 상품인지: 최근 판매량이 기준 이상이고, 좋은 평가 비율이 있으면 90% 이상
function Test-AliPopular($pr, [long]$MinSold) {
  if ([long]("0" + ("$($pr.lastest_volume)" -replace "\D", "")) -lt $MinSold) { return $false }
  $rate = "$($pr.evaluate_rate)" -replace "[^\d.]", ""
  return (-not $rate -or [double]$rate -ge 90)
}

# 디지털 → 생활 → 차량 → 취미 순으로 번갈아 놓습니다. 같은 종류의 두 번째 상품은 첫 번째 상품들이 다 나온 뒤에 놓습니다
function Get-AliMixed($Items, $Types) {
  $group = @{}; foreach ($t in $Types) { $group[$t.name] = $t.group }
  $names = '디지털', '생활', '차량', '취미'
  $first = @{}; $rows = @(foreach ($d in $Items) { $k = $d.extra.type; $again = [int][bool]$first[$k]; $first[$k] = $true; [pscustomobject]@{ d = $d; again = $again; g = $(if ($group[$k]) { $group[$k] } else { '생활' }) } })
  $mixed = New-Object Collections.ArrayList
  foreach ($round in 0, 1) {
    $lists = @{}; foreach ($n in $names) { $lists[$n] = @($rows | Where-Object { $_.again -eq $round -and $_.g -eq $n }) }
    for ($i = 0; $i -lt $rows.Count; $i++) { foreach ($n in $names) { if ($i -lt $lists[$n].Count) { $x = $lists[$n][$i].d; $x.extra.order = $mixed.Count; [void]$mixed.Add($x) } } }
  }
  return ,$mixed
}

# ---- 쿠팡 대신 알리: 쿠팡·11번가 상품에서 출발해, 사양이 비슷하고 더 싼 알리 상품을 찾습니다 (규칙은 ali-swaps.json)
# 브랜드 때문에 사는 상품과, 몇 개가 들었는지에 따라 값이 달라지는 묶음 상품은 비교하지 않습니다
$SwapBrand = 'Apple|애플(?!\s*카플레이)|에어팟|삼성|LG전자|레고|로지텍|다이슨|필립스|브라운|BRAUN|스탠리|샤오미|쿠쿠|테팔|소니|BOSE|보스|타포|티피링크'
$SwapBundle = '세트|\+|(?<![\d.])(?:[2-9]|\d{2,})\s*(?:개|p|매|입|팩|pcs)(?![a-z])'
$SwapUnits = [ordered]@{ W = '(\d+(?:\.\d+)?)\s*(?:W|와트)(?![a-z])'; mAh = '(\d{4,6})\s*mAh'; L = '(?<![\d.])(\d+(?:\.\d+)?)\s*(?:L|리터)(?![a-z])'; ml = '(\d{2,4})\s*ml'; '구' = '(\d+)\s*(?:구|포트)' }
function Get-SwapSpec([string]$Title) {
  $s = @{}
  foreach ($u in $SwapUnits.Keys) {
    $v = @([regex]::Matches($Title, $SwapUnits[$u], 'IgnoreCase') | ForEach-Object { [double]::Parse($_.Groups[1].Value, $Inv) } | Where-Object { $_ -gt 0 } | Sort-Object -Unique)
    if ($u -eq 'ml') { $v = @($v | Where-Object { $_ -lt 1000 }) }
    if ($v.Count) { $s[$u] = $v }
  }
  return $s
}
# 이름에 적힌 화질 (2K → 1440). 여러 개면 가장 낮은 것을 봅니다. 없으면 0
function Get-SwapRes([string]$Title) {
  $found = @(foreach ($r in @(@(2160, '(?<![\d.])4\s*K(?![a-z])|2160\s*p|UHD'), @(1620, '(?<![\d.])3\s*K(?![a-z])|1620\s*p'), @(1440, '(?<![\d.])2(\.5)?\s*K(?![a-z])|1440\s*p|QHD'), @(1080, '1080\s*p?(?!\d)|FHD|풀\s*HD'), @(720, '720\s*p'))) { if ($Title -match $r[1]) { $r[0] } })
  if ($found.Count) { return [int]($found | Measure-Object -Minimum).Minimum }
  return 0
}
# 알리 상품이 쿠팡 상품을 대신할 수 있는지. 되면 '25W 같음' 같은 설명을, 안 되면 $null을 돌려줍니다
function Test-AliSwap($Rule, $Ref, [string]$Title, [long]$Price) {
  if ($Price -lt [long]$Rule.min -or $Price -gt $Ref.price * 0.85 -or $Price -lt $Ref.price * 0.2 -or ($Ref.price - $Price) -lt 1000) { return $null }
  if ($Title -notmatch $Rule.ali -or ($Rule.aliNot -and $Title -match $Rule.aliNot) -or $Title -match '부품|교체용|보호\s*케이스|중고|리퍼') { return $null }
  foreach ($f in @($Rule.flags | Where-Object { $_ })) { if (($Ref.title -match $f) -ne ($Title -match $f)) { return $null } }
  $a = Get-SwapSpec $Title; $b = Get-SwapSpec $Ref.title; $same = @()
  foreach ($u in @($Rule.spec | Where-Object { $_ })) {
    # 20W/65W/100W처럼 여러 사양이 섞인 상품은 가격이 어느 것인지 알 수 없어 뺍니다
    if (-not $a[$u] -or -not $b[$u] -or $a[$u].Count -gt 1 -or $b[$u].Count -gt 1) { return $null }
    $x = $a[$u][0]; $y = $b[$u][0]
    if ($x -lt $y * 0.95 -or $x -gt $y * 1.35) { return $null }
    $label = if ($u -eq '구') { '포트' } else { $u }
    $same += $(if ($x -eq $y) { "$y$label 같음" } else { "쿠팡 $y$label · 알리 $x$label" })
  }
  # 양쪽 이름에 다 적힌 다른 사양도 알리가 더 낮으면 뺍니다 (예: 3포트 대신 1포트)
  foreach ($u in 'W', 'mAh', '구') { if ($u -notin @($Rule.spec) -and $a[$u] -and $b[$u] -and $a[$u][-1] -lt $b[$u][-1] * 0.95) { return $null } }
  # 쿠팡 상품이 여러 포트인데 알리 이름에 포트 이야기가 없으면 1포트일 수 있어 뺍니다
  if ($Ref.title -match '듀얼\s*포트|[2-9]\s*(포트|구)' -and $Title -notmatch '[2-9]\s*(포트|구)|다포트|멀티\s*포트|듀얼') { return $null }
  # 쿠팡 이름에 화질이 적혀 있으면 알리도 그 이상이라고 적혀 있어야 합니다 (예: 2K 대신 1080P는 뺍니다)
  $res = Get-SwapRes $Ref.title
  if ($res -and (Get-SwapRes $Title) -lt $res) { return $null }
  if ($same.Count) { return ($same -join ' · ') }
  return '같은 용도'
}
function Get-AliSwaps {
  $path = Join-Path $PSScriptRoot 'ali-swaps.json'
  $out = New-Object Collections.ArrayList
  if (-not (Test-Path $path)) { return , $out }
  $rules = @(Get-Content -Raw -Encoding UTF8 $path | ConvertFrom-Json | ForEach-Object { $_ })
  $minSold = if ($null -ne $Config.ali.minSold) { [long]$Config.ali.minSold } else { 300 }
  $pool = @(Get-AliPool | Where-Object { $_.price -gt 0 -and $_.title -notmatch $SwapBrand })
  $clock = [Diagnostics.Stopwatch]::StartNew(); $seen = @{}; $cache = @{}; $fails = 0; $tried = 0
  foreach ($r in $rules) {
    $made = 0
    $refs = @($pool | Where-Object { ($r.setOk -or $_.title -notmatch $SwapBundle) -and $_.title -match $r.match -and -not ($r.not -and $_.title -match $r.not) } | Where-Object { $s = Get-SwapSpec $_.title; -not @($r.spec | Where-Object { $_ -and (-not $s[$_] -or $s[$_].Count -gt 1) }).Count } | Select-Object -First 4)
    foreach ($ref in $refs) {
      if ($made -ge 2 -or $clock.Elapsed.TotalSeconds -gt 80 -or $fails -ge 4) { break }
      $q = $r.q; $spec = Get-SwapSpec $ref.title
      foreach ($u in @($r.spec | Where-Object { $_ })) { $q = $q.Replace("{$u}", [string]$spec[$u][0]) }
      if (-not $cache.ContainsKey($q)) {
        try { $cache[$q] = @(Find-AliProducts $q) } catch { $fails++; Write-Log "알리 대체품 '$($r.name)' 검색 실패: $($_.Exception.Message)"; continue }
        Start-Sleep -Milliseconds 200
      }
      $tried++
      foreach ($pr in $cache[$q]) {   # 많이 팔린 순서
        if ($seen["$($pr.product_id)"] -or -not (Test-AliPopular $pr $minSold)) { continue }
        $why = Test-AliSwap $r $ref "$($pr.product_title)" (Get-AliPrice $pr)
        if (-not $why) { continue }
        $seen["$($pr.product_id)"] = $true; $made++
        $d = New-AliDeal $pr $ref $r.name $out.Count
        $d.extra.swap = @{ save = [long]$ref.price - [long]$d.price; why = $why; img = (Get-SafeLink $ref.image) }
        [void]$out.Add($d)
        break
      }
    }
  }
  Write-Log "쿠팡 대신 알리: 쿠팡·11번가 상품 $($tried)개를 찾아보고 $($out.Count)개 연결"
  return , $out
}

function Get-AliDeals {
  $max = if ($Config.ali.maxItems) { [int]$Config.ali.maxItems } else { 60 }
  $minSold = if ($null -ne $Config.ali.minSold) { [long]$Config.ali.minSold } else { 300 }  # 최근 판매량이 이보다 적은 상품은 올리지 않습니다
  $types = @(Get-Content -Raw -Encoding UTF8 (Join-Path $PSScriptRoot 'ali-types.json') | ConvertFrom-Json | ForEach-Object { $_ })
  $fun = @(Find-AliProducts '')                # 키나 권한 문제면 여기서 바로 오류가 납니다
  $refs = @(Get-AliRefs $types)
  # 오늘 쿠팡·11번가 핫딜에 같은 종류가 있는 것 + 한국에서 늘 인기인 종류(always)를 올립니다
  $refNames = @($refs | ForEach-Object { $_.type.name })
  $plan = @($refs) + @($types | Where-Object { $_.always -and $_.name -notin $refNames } | ForEach-Object { [pscustomobject]@{ type = $_; ord = 9999; ref = $null } })
  $out = New-Object Collections.ArrayList; $seen = @{}; $fails = 0
  $clock = [Diagnostics.Stopwatch]::StartNew()
  foreach ($q in $plan) {
    if ($out.Count -ge $max -or $clock.Elapsed.TotalSeconds -gt 150 -or $fails -ge 5) { break }
    $t = $q.type; $want = if ($q.ref -and $out.Count -lt 20) { 2 } else { 1 }  # 순위가 높은 종류는 2개까지. 두 번째 상품은 목록 뒤쪽에 놓습니다
    $re = if ($t.ali) { $t.ali } else { $t.match }
    try { $found = @(Find-AliProducts $t.q) } catch { $fails++; Write-Log "알리 '$($t.name)' 검색 실패: $($_.Exception.Message)"; continue }
    $got = 0
    foreach ($pr in $found) {
      if ($got -ge $want) { break }
      $title = "$($pr.product_title)"; $price = Get-AliPrice $pr
      if ($seen["$($pr.product_id)"] -or (Get-AliPct $pr) -lt 5 -or $price -lt [long]$t.min) { continue }
      if ($title -notmatch $re -or ($t.not -and $title -match $t.not)) { continue }
      if ($t.aliNot -and $title -match $t.aliNot) { continue }
      if (-not (Test-AliPopular $pr $minSold)) { continue }
      $seen["$($pr.product_id)"] = $true; $got++
      [void]$out.Add((New-AliDeal $pr $q.ref $t.name $out.Count))
    }
    Start-Sleep -Milliseconds 200
  }
  $matched = $out.Count
  $out = Get-AliMixed $out $types
  # 매칭이 거의 안 되면 빈 화면이 되지 않게 전체 인기 상품으로 채웁니다
  $fill = if ($matched -lt 10) { $max } else { $matched }
  foreach ($pr in $fun) {
    if ($out.Count -ge $fill) { break }
    if ($seen["$($pr.product_id)"] -or (Get-AliPct $pr) -lt 5) { continue }
    $seen["$($pr.product_id)"] = $true
    [void]$out.Add((New-AliDeal $pr $null '' $out.Count))
  }
  Write-Log "알리: 비교 기준 $($refs.Count)종류, 매칭 $($matched)개, 전체 $($out.Count)개"
  # '쿠팡 대신 알리'를 맨 앞에 놓고, 겹치는 상품은 한 번만 보여줍니다
  try { $swaps = Get-AliSwaps } catch { $swaps = @(); Write-Log "쿠팡 대신 알리 오류: $($_.Exception.Message)" }
  $ids = @{}; foreach ($d in $swaps) { $ids[$d.id] = $true }
  $all = @($swaps) + @($out | Where-Object { -not $ids[$_.id] })
  for ($i = 0; $i -lt $all.Count; $i++) { $all[$i].extra.order = $i }
  return @($all | Where-Object { $_.url })
}
function Get-CoupangDeals {
  $sub = ''
  if ($Config.coupang.subId) { $sub = 'subId=' + [Uri]::EscapeDataString("$($Config.coupang.subId)") }
  $res = Invoke-CoupangApi '/v2/providers/affiliate_open_api/apis/openapi/products/goldbox' $sub
  if ("$($res.rCode)" -ne '0') { throw "쿠팡 API 오류: $($res.rCode) $($res.rMessage)" }
  $deals = @(foreach ($p in @($res.data)) {
    if (-not $p.productId) { continue }
    Add-PricePoint $p.productId $p.productName $p.productUrl $p.productImage $p.categoryName $p.productPrice ([bool]$p.isRocket)
    New-Deal -Source 'coupang' -Key $p.productId -Title $p.productName -Url $p.productUrl -Thumb $p.productImage `
      -Category $p.categoryName -Price $p.productPrice -Shop '쿠팡' -Affiliate $true `
      -Extra @{ rocket = [bool]$p.isRocket; freeShipping = [bool]$p.isFreeShipping }
  })
  # 카테고리별 베스트 상품 가격 기록 (가격 하락 비교용)
  foreach ($c in @($Config.coupang.categories | Where-Object { $_ })) {
    $q = 'limit=100'
    if ($sub) { $q += '&' + $sub }
    try {
      $r = Invoke-CoupangApi "/v2/providers/affiliate_open_api/apis/openapi/products/bestcategories/$c" $q
      if ("$($r.rCode)" -ne '0') { throw "$($r.rCode) $($r.rMessage)" }
      $catName = $CoupangCategoryNames[[int]$c]
      $rank = 0
      foreach ($p in @($r.data)) {
        $rank++
        $cn = if ($p.categoryName) { $p.categoryName } else { $catName }
        Add-PricePoint $p.productId $p.productName $p.productUrl $p.productImage $cn $p.productPrice ([bool]$p.isRocket)
        $e = $Prices["$($p.productId)"]
        if ($e) { $e.best = $rank; $e.bestCat = $catName; $e.bestAt = Get-UtcNowIso }  # 알리 특가를 이 순위대로 맞춥니다
      }
    } catch { Write-Log "쿠팡 카테고리 $c 가격 수집 실패: $($_.Exception.Message)" }
    Start-Sleep -Milliseconds 500
  }
  Save-Prices
  return $deals
}

# ---------------------------------------------------------------- 유튜브 인기 쇼핑 쇼츠 TOP 20 (YouTube Data API v3 공식)
$script:Trending = @()
$script:TrendingAt = $null
$script:TrendDemo = $false

function Get-YouTubeTrending {
  $key = "$($Config.youtube.apiKey)".Trim()
  if (-not $key) { throw 'SKIP: config.json의 youtube apiKey를 입력하면 켜집니다' }
  $days = if ($Config.youtube.days) { [int]$Config.youtube.days } else { 7 }
  $after = [DateTime]::UtcNow.AddDays(-$days).ToString('yyyy-MM-ddTHH:mm:ssZ', $Inv)
  $queries = @($Config.youtube.queries | Where-Object { "$_".Trim() })
  if ($queries.Count -eq 0) { $queries = @('쿠팡 추천템', '다이소 꿀템', '살림템 추천') }
  $ids = New-Object 'Collections.Generic.List[string]'
  foreach ($q in $queries) {
    $url = 'https://www.googleapis.com/youtube/v3/search?part=id&type=video&videoDuration=short&order=viewCount&maxResults=50' +
      '&regionCode=KR&relevanceLanguage=ko&publishedAfter=' + [Uri]::EscapeDataString($after) +
      '&q=' + [Uri]::EscapeDataString("$q #shorts") + '&key=' + [Uri]::EscapeDataString($key)
    $r = Get-WebText $url | ConvertFrom-Json
    foreach ($it in @($r.items)) { $vid = $it.id.videoId; if ($vid -and -not $ids.Contains($vid)) { $ids.Add($vid) } }
  }
  $videos = New-Object Collections.ArrayList
  for ($i = 0; $i -lt $ids.Count; $i += 50) {
    $chunk = ($ids.GetRange($i, [Math]::Min(50, $ids.Count - $i))) -join ','
    $r = Get-WebText ("https://www.googleapis.com/youtube/v3/videos?part=snippet,statistics,contentDetails&id=$chunk&key=" + [Uri]::EscapeDataString($key)) | ConvertFrom-Json
    foreach ($v in @($r.items)) {
      try { if ([Xml.XmlConvert]::ToTimeSpan($v.contentDetails.duration).TotalSeconds -gt 180) { continue } } catch { continue }
      $th = $v.snippet.thumbnails
      $thumb = if ($th.high) { $th.high.url } elseif ($th.medium) { $th.medium.url } else { $th.default.url }
      $pa = $v.snippet.publishedAt
      [void]$videos.Add([pscustomobject]@{
        id = $v.id; title = $v.snippet.title; channel = $v.snippet.channelTitle; thumb = $thumb
        views = [long]("0" + $v.statistics.viewCount); likes = [long]("0" + $v.statistics.likeCount)
        publishedAt = $(if ($pa -is [DateTime]) { $pa.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', $Inv) } else { ConvertTo-UtcIso $pa })
        url = "https://www.youtube.com/shorts/$($v.id)"
      })
    }
  }
  $script:Trending = @($videos | Sort-Object views -Descending | Select-Object -First 20)
  $script:TrendingAt = Get-UtcNowIso
  Write-Log "유튜브 쇼츠 TOP 20 갱신 (후보 $($videos.Count)개)"
  return @()
}

function Initialize-DemoTrending {
  $script:TrendDemo = $true
  $titles = @('이거 하나로 주방 정리 끝', '다이소 신상 3천원 꿀템', '자취생 필수템 TOP 5', '쿠팡에서 산 것 중 제일 잘 산 것',
    '겨울 난방비 줄이는 아이템', '청소 귀찮은 사람 필수', '1만원대 가성비 이어폰', '냉장고 정리 이렇게 하세요',
    '욕실 곰팡이 한 번에', '캠핑 가성비템 모음', '강아지 산책 꿀템', '아기 키우는 집 필수템', '책상 위 정리템',
    '차 안에 두면 좋은 것', '다이어트 간식 추천', '수납 끝판왕', '전기세 아끼는 멀티탭', '세탁 꿀팁 아이템', '여행 짐 싸기 꿀템', '홈카페 필수템')
  $views = 2400000
  $script:Trending = @(for ($i = 0; $i -lt $titles.Count; $i++) {
    $views = [long]($views * 0.82)
    [pscustomobject]@{ id = "demo$i"; title = '[예시] ' + $titles[$i]; channel = '예시 채널'; thumb = $null; views = $views; likes = [long]($views / 40)
      publishedAt = [DateTime]::UtcNow.AddHours(-6 * ($i + 1)).ToString('yyyy-MM-ddTHH:mm:ssZ', $Inv); url = 'https://www.youtube.com/' }
  })
  $script:TrendingAt = Get-UtcNowIso
}

# ---------------------------------------------------------------- 유튜브 바이럴(인기 급상승) + 천만뷰 영상 (YouTube Data API v3 공식)
$script:Viral = [pscustomobject]@{ hot = @(); big = @() }
$script:ViralAt = $null
$script:ViralDemo = $false

function ConvertTo-VideoItem($v) {
  $th = $v.snippet.thumbnails
  $thumb = if ($th.high) { $th.high.url } elseif ($th.medium) { $th.medium.url } else { $th.default.url }
  $pa = $v.snippet.publishedAt
  $pub = if ($pa -is [DateTime]) { $pa.ToUniversalTime() } else { [DateTime]::Parse((ConvertTo-UtcIso $pa), $Inv, [Globalization.DateTimeStyles]::AdjustToUniversal) }
  $sec = 0; try { $sec = [int][Xml.XmlConvert]::ToTimeSpan($v.contentDetails.duration).TotalSeconds } catch { }
  $views = [long]("0" + $v.statistics.viewCount)
  $hours = [Math]::Max(1.0, ([DateTime]::UtcNow - $pub).TotalHours)
  return [pscustomobject]@{
    id = $v.id; title = $v.snippet.title; channel = $v.snippet.channelTitle; thumb = $thumb
    views = $views; likes = [long]("0" + $v.statistics.likeCount); perHour = [long]($views / $hours); short = ($sec -gt 0 -and $sec -le 180)
    publishedAt = $pub.ToString('yyyy-MM-ddTHH:mm:ssZ', $Inv)
    url = $(if ($sec -gt 0 -and $sec -le 180) { "https://www.youtube.com/shorts/$($v.id)" } else { "https://www.youtube.com/watch?v=$($v.id)" })
  }
}

# 한국 쇼츠 검색: 검색 결과를 pages쪽(50개씩)까지 받아 영상 정보로 바꿈 (쪽당 약 101 유닛)
# 제목이나 채널명에 한글이 있는 쇼츠(3분 이하)만 → 해외 쇼츠 제외
function Search-YouTubeShorts($k, [string]$q, [int]$days, [int]$pages) {
  $after = [Uri]::EscapeDataString([DateTime]::UtcNow.AddDays(-$days).ToString('yyyy-MM-ddTHH:mm:ssZ', $Inv))
  $qs = if ($q) { '&q=' + [Uri]::EscapeDataString($q) } else { '' }
  $ids = New-Object 'Collections.Generic.List[string]'; $tok = ''
  for ($p = 0; $p -lt [Math]::Max(1, $pages); $p++) {
    $s = Get-WebText ("https://www.googleapis.com/youtube/v3/search?part=id&type=video&videoDuration=short&order=viewCount&maxResults=50&regionCode=KR&relevanceLanguage=ko&publishedAfter=$after$qs$tok&key=$k") | ConvertFrom-Json
    foreach ($it in @($s.items)) { $vid = $it.id.videoId; if ($vid -and -not $ids.Contains($vid)) { $ids.Add($vid) } }
    if (-not $s.nextPageToken) { break }
    $tok = '&pageToken=' + [Uri]::EscapeDataString($s.nextPageToken)
  }
  $out = New-Object Collections.ArrayList
  for ($i = 0; $i -lt $ids.Count; $i += 50) {
    $chunk = ($ids.GetRange($i, [Math]::Min(50, $ids.Count - $i))) -join ','
    $r = Get-WebText ("https://www.googleapis.com/youtube/v3/videos?part=snippet,statistics,contentDetails&id=$chunk&key=$k") | ConvertFrom-Json
    foreach ($v in @($r.items)) { $it = ConvertTo-VideoItem $v; if ($it.short -and ("$($it.title) $($it.channel)" -match '[가-힣]')) { [void]$out.Add($it) } }
  }
  return $out
}

# 이슈 급상승: 최근 2일 이슈·뉴스 쇼츠를 시간당 조회수 순으로 issueMax개(기본 50)까지 (issuePages쪽, 쪽당 약 101 유닛)
# 30분마다 따로 갱신. 사이트에서는 이 중 10개를 새로고침할 때마다 랜덤으로 뽑아 보여줌
# 자극적인 영상은 issueBlock(정규식)에 걸리면 뺌 — config.json에서 단어 추가 가능
function Get-YouTubeIssue {
  $key = "$($Config.youtube.apiKey)".Trim()
  if (-not $key) { throw 'SKIP: config.json의 youtube apiKey를 입력하면 켜집니다' }
  $k = [Uri]::EscapeDataString($key)
  $yt = $Config.youtube
  $cfg = { param($name, $def) if ($null -ne $yt.$name -and "$($yt.$name)" -ne '') { $yt.$name } else { $def } }
  $q = & $cfg 'issueQuery' '뉴스|이슈|속보|화제|논란'
  $block = & $cfg 'issueBlock' '살인|시신|사체|자살|성폭|성범죄|성추행|강간|마약|19금|야동|노출|고어|잔혹|학대|혐오|도박|토토|카지노'
  $issueHot = @(Search-YouTubeShorts $k $q 2 ([int](& $cfg 'issuePages' 1)) |
    Where-Object { "$($_.title) $($_.channel)" -notmatch $block } |
    Sort-Object perHour -Descending | Select-Object -First ([int](& $cfg 'issueMax' 50)))
  if (-not $issueHot.Count) { throw '이슈 급상승 검색 결과가 없어 이전 목록을 유지합니다' }
  if (-not $script:Viral) { $script:Viral = [pscustomobject]@{ hot = @(); big = @(); shorts = @(); idol = @(); issueHot = @(); minViews = 10000000; bigDays = 30 } }
  $script:Viral.issueHot = $issueHot
  if (-not $script:ViralAt) { $script:ViralAt = Get-UtcNowIso }
  Write-Log "이슈 급상승 $($issueHot.Count)개 갱신"
}

function Get-YouTubeViral {
  $key = "$($Config.youtube.apiKey)".Trim()
  if (-not $key) { throw 'SKIP: config.json의 youtube apiKey를 입력하면 켜집니다' }
  $k = [Uri]::EscapeDataString($key)
  $minViews = if ($Config.youtube.bigMinViews) { [long]$Config.youtube.bigMinViews } else { 10000000 }
  $bigDays = if ($Config.youtube.bigDays) { [int]$Config.youtube.bigDays } else { 30 }

  # 1) 지금 바이럴: 한국 인기 급상승 50개를 '시간당 조회수'로 다시 줄 세움 (1 유닛)
  $r = Get-WebText ("https://www.googleapis.com/youtube/v3/videos?part=snippet,statistics,contentDetails&chart=mostPopular&regionCode=KR&maxResults=50&key=$k") | ConvertFrom-Json
  $hot = @(foreach ($v in @($r.items)) { ConvertTo-VideoItem $v })
  $hot = @($hot | Sort-Object perHour -Descending | Select-Object -First 20)

  $yt = $Config.youtube
  $cfg = { param($name, $def) if ($null -ne $yt.$name -and "$($yt.$name)" -ne '') { $yt.$name } else { $def } }

  # 2) 인기 쇼츠 1~100위: 최근 3일 한국 쇼츠 조회수 상위 (쪽당 101 유닛, 기본 3쪽)
  #    사이트에서는 이 100개 중 20개를 5분마다 랜덤으로 뽑아 보여줌
  $shorts = @()
  try {
    $found = @(Search-YouTubeShorts $k '' 3 ([int](& $cfg 'shortsPages' 3)))
    # 조회수 1위, 좋아요 1위, 조회수 2위, 좋아요 2위… 번갈아 섞기 (겹치면 한 번만)
    $byViews = @($found | Sort-Object views -Descending); $byLikes = @($found | Sort-Object likes -Descending)
    $seen = @{}; $mix = New-Object Collections.Generic.List[object]
    for ($i = 0; $i -lt $found.Count -and $mix.Count -lt 100; $i++) {
      foreach ($c in @($byViews[$i], $byLikes[$i])) { if ($c -and -not $seen.ContainsKey($c.id) -and $mix.Count -lt 100) { $seen[$c.id] = 1; $c | Add-Member -NotePropertyName hot -NotePropertyValue $(if ($c.likes -ge [long]($c.views / 20)) { 'like' } else { 'view' }) -Force; $mix.Add($c) } }
    }
    $shorts = $mix.ToArray()
  } catch { Write-Log "인기 쇼츠 갱신 실패: $($_.Exception.Message)" }

  # 3) 아이돌 쇼츠 1~100위: 최근 idolDays일(기본 14) 아이돌·K-POP 쇼츠 조회수 상위 (기본 3쪽)
  $idol = @()
  try {
    $q = & $cfg 'idolQuery' '아이돌|케이팝|kpop|직캠|챌린지|컴백'
    $idol = @(Search-YouTubeShorts $k $q ([int](& $cfg 'idolDays' 14)) ([int](& $cfg 'idolPages' 3)) | Sort-Object views -Descending | Select-Object -First 100)
  } catch { Write-Log "아이돌 쇼츠 갱신 실패: $($_.Exception.Message)" }

  # 4) 이슈 급상승은 따로 30분마다 갱신(Get-YouTubeIssue) → 여기서는 직전 목록을 그대로 둠
  $issueHot = if ($script:Viral) { @($script:Viral.issueHot | Where-Object { $_ }) } else { @() }

  $script:Viral = [pscustomobject]@{ hot = $hot; big = @(); shorts = $shorts; idol = $idol; issueHot = $issueHot; minViews = $minViews; bigDays = $bigDays }
  $script:ViralAt = Get-UtcNowIso
  Write-Log "유튜브 바이럴 $($hot.Count)개, 인기 쇼츠 $($shorts.Count)개, 아이돌 쇼츠 $($idol.Count)개, 이슈 급상승 $($issueHot.Count)개 갱신"
  # 5) 영화·드라마 신작: 하루 두 번만 (검색 3번 = 약 303 유닛). 실패하면 이전 목록을 그대로 둠
  if (-not $script:ScreenAt -or ([DateTime]::UtcNow - (ConvertTo-UtcDate $script:ScreenAt)).TotalHours -ge 11) {
    try { Update-YouTubeScreen $k } catch { Write-Log "영화·드라마 신작 갱신 실패: $($_.Exception.Message)" }
  }
  return @()
}

# 영화·드라마 신작: 최근 screenDays일(기본 30) 안에 공식 채널이 올린 예고편·하이라이트를 조회수 순으로 40개까지
# 방송사·배급사·OTT 채널(screenChannels 정규식)만 → 개인이 올린 요약·몰아보기는 제외. 한 작품은 조회수가 가장 높은 영상 하나만
$script:Screen = @()
$script:ScreenAt = $null
# 영화·드라마만 남기고(예능·시상식 제외) 한 작품은 조회수가 가장 높은 영상 하나만. 저장된 목록을 읽을 때도 같은 규칙을 씁니다
function Select-ScreenVideos($List) {
  $variety = if ($Config.youtube.screenVariety) { $Config.youtube.screenVariety } else { '디글|tvN D ENT|연기대상|연예대상|가요대전|가요대제전|가요대축제|시상식|꿈의콜라보|예능|콘서트|흑백요리사|솔로지옥|피지컬|나는 ?솔로|런닝맨' }
  $noise = '예고|티저|선공개|하이라이트|trailer|teaser|방송|공식|^(?:영화|드라마|tvN|JTBC|SBS|KBS|MBC|MBN|ENA|OCN|TV|넷플릭스|디즈니|티빙|쿠팡플레이|웨이브|메인|파이널|파트|시즌|SBSCatch)|^\d+[화회부]?$|^EP\d'
  $seen = @{}
  foreach ($it in @($List | Where-Object { $_.id } | Sort-Object { [long]$_.views } -Descending)) {
    $t = "$($it.title)"
    if ("$t $($it.channel)" -match $variety) { continue }
    # 작품 이름 후보: #해시태그, | 로 나눈 칸, 묶음표 안의 말("너의 그라운드 1차 티저"는 앞부분만)
    $cand = @([regex]::Matches($t, '#([^\s#]{2,30})') | ForEach-Object { $_.Groups[1].Value })
    if ($t -match '[|ㅣ]') { $cand += @(($t -split '[|ㅣ]') | Where-Object { $_.Trim().Length -le 20 }) }
    $cand += @([regex]::Matches($t, '[<〈《『「\[\uFF3B\u2018\u201C\u0027\u0022]([^<>〈〉《》『』「」\[\]\uFF3B\uFF3D\u2018\u2019\u201C\u201D\u0027\u0022]{2,40})[>〉》』」\]\uFF3D\u2019\u201D\u0027\u0022]') | ForEach-Object { $_.Groups[1].Value })
    $keys = @($cand | ForEach-Object {
        $w = $_ -replace '\s*(?:\d+차|메인|공식|파이널|스페셜|캐릭터)?\s*(?:티저|예고편|하이라이트)\s*$', '' -replace '[^\p{L}\p{N}]', ''
        if ($w.Length -ge 2 -and $w -notmatch $noise) { $w.ToLower() } } | Select-Object -Unique)
    if (@($keys | Where-Object { $seen.ContainsKey($_) }).Count) { continue }
    foreach ($w in $keys) { $seen[$w] = 1 }
    $it
  }
}
function Update-YouTubeScreen([string]$k) {
  $script:ScreenAt = Get-UtcNowIso  # 실패해도 다음 정기 수집까지 기다림 (검색 사용량 보호)
  $yt = $Config.youtube
  $cfg = { param($name, $def) if ($null -ne $yt.$name -and "$($yt.$name)" -ne '') { $yt.$name } else { $def } }
  $queries = @(& $cfg 'screenQueries' @('영화 예고편', '드라마 예고편|드라마 티저', '드라마 선공개|드라마 하이라이트'))
  $need = '예고|티저|트레일러|선공개|하이라이트|trailer|teaser'
  $official = & $cfg 'screenChannels' 'CJ ENM|쇼박스|SHOWBOX|롯데엔터|넥스트엔터|플러스엠|PLUS M|워너|Warner|소니 ?픽|Sony Pictures|유니버설|Universal|디즈니|Disney|마블|Marvel|넷플릭스|Netflix|티빙|TVING|쿠팡플레이|Coupang Play|웨이브|Wavve|tvN|JTBC|SBS|KBS|MBC|MBN|ENA|OCN|채널 ?A|Channel A|TV ?조선|TV ?CHOSUN|디글|CGV|메가박스|롯데시네마|배급|영화사|스튜디오드래곤|Studio Dragon|파라마운트|Paramount|애플 ?TV|Apple TV'
  $block = & $cfg 'screenBlock' '결말|몰아보기|리뷰|해석|요약|리액션|게임|뮤직비디오|M/V|\bMV\b'
  $bad = & $cfg 'issueBlock' '살인|시신|사체|자살|성폭|성범죄|성추행|강간|마약|19금|야동|노출|고어|잔혹|학대|혐오|도박|토토|카지노'
  $after = [Uri]::EscapeDataString([DateTime]::UtcNow.AddDays(-[int](& $cfg 'screenDays' 30)).ToString('yyyy-MM-ddTHH:mm:ssZ', $Inv))
  $ids = New-Object 'Collections.Generic.List[string]'
  foreach ($q in $queries) {
    $s = Get-WebText ("https://www.googleapis.com/youtube/v3/search?part=id&type=video&videoEmbeddable=true&order=viewCount&maxResults=50&regionCode=KR&relevanceLanguage=ko&publishedAfter=$after&q=" + [Uri]::EscapeDataString($q) + "&key=$k") | ConvertFrom-Json
    foreach ($it in @($s.items)) { $vid = $it.id.videoId; if ($vid -and -not $ids.Contains($vid)) { $ids.Add($vid) } }
  }
  $out = New-Object Collections.ArrayList
  for ($i = 0; $i -lt $ids.Count; $i += 50) {
    $chunk = ($ids.GetRange($i, [Math]::Min(50, $ids.Count - $i))) -join ','
    $r = Get-WebText ("https://www.googleapis.com/youtube/v3/videos?part=snippet,statistics,contentDetails&id=$chunk&key=$k") | ConvertFrom-Json
    foreach ($v in @($r.items)) {
      $it = ConvertTo-VideoItem $v; $all = "$($it.title) $($it.channel)"
      if ($it.title -match $need -and $it.channel -match $official -and $all -match '[가-힣]' -and $all -notmatch $block -and $all -notmatch $bad) { [void]$out.Add($it) }
    }
  }
  if (-not $out.Count) { throw '검색 결과가 없어 이전 목록을 유지합니다' }
  $script:Screen = @(Select-ScreenVideos $out | Select-Object -First 40)
  Write-Log "영화·드라마 신작 $($script:Screen.Count)개 갱신 (후보 $($ids.Count)개)"
}

function Initialize-DemoViral {
  $script:ViralDemo = $true
  $hotT = @('신곡 뮤비 공개 하루 만에 화제', '예능 레전드 장면 다시보기', '요즘 난리난 챌린지 원본', '먹방 신기록 도전', '아이돌 직캠 역주행',
    '드라마 명장면 하이라이트', '게임 신작 첫 공개 반응', '개그 숏츠 조회수 폭발', '축구 결승골 모음', '여행 브이로그 화제')
  $bigT = @('글로벌 히트곡 공식 뮤직비디오', '역대급 예능 클립', '전세계가 따라한 챌린지', '인기 웹드라마 1화', '먹방 유튜버 레전드편',
    '아이돌 컴백 무대', '애니메이션 OST 라이브', '키즈 인기 동요 신곡')
  $now = [DateTime]::UtcNow
  $hot = @(for ($i = 0; $i -lt $hotT.Count; $i++) { $h = 3 + $i * 5; $v = [long](4200000 / ($i + 1)); [pscustomobject]@{ id = "dh$i"; title = '[예시] ' + $hotT[$i]; channel = '예시 채널'; thumb = $null
    views = $v; likes = [long]($v / 30); perHour = [long]($v / $h); short = ($i % 3 -eq 2); publishedAt = $now.AddHours(-$h).ToString('yyyy-MM-ddTHH:mm:ssZ', $Inv); url = 'https://www.youtube.com/' } })
  $big = @(for ($i = 0; $i -lt $bigT.Count; $i++) { $v = [long](52000000 / (1 + $i * 0.55)); [pscustomobject]@{ id = "db$i"; title = '[예시] ' + $bigT[$i]; channel = '예시 채널'; thumb = $null
    views = $v; likes = [long]($v / 25); perHour = 0; short = $false; publishedAt = $now.AddDays(-2 - $i * 3).ToString('yyyy-MM-ddTHH:mm:ssZ', $Inv); url = 'https://www.youtube.com/' } })
  $shorts = @(for ($i = 0; $i -lt 8; $i++) { $v = [long](3600000 / ($i + 1)); [pscustomobject]@{ id = "dsh$i"; title = "[예시] 요즘 뜨는 한국 쇼츠 $($i + 1)"; channel = '예시 채널'; thumb = $null
    views = $v; likes = [long]($v / 20); perHour = [long]($v / 30); short = $true; publishedAt = $now.AddHours(-30).ToString('yyyy-MM-ddTHH:mm:ssZ', $Inv); url = 'https://www.youtube.com/' } })
  $script:Viral = [pscustomobject]@{ hot = $hot; big = $big; shorts = $shorts; idol = $shorts; issueHot = @($shorts | Sort-Object perHour -Descending); minViews = 10000000; bigDays = 30 }
  $script:ViralAt = Get-UtcNowIso
  $script:Screen = @($big)
  $script:ScreenAt = Get-UtcNowIso
}

# ---------------------------------------------------------------- 쿠팡 vs 네이버 최저가 비교 (네이버 쇼핑 검색 Open API 공식)
$script:Compare = @()
$script:CompareAt = $null
$script:CompareDemo = $false

# 상품명에서 [예시], (옵션), 특수문자를 빼고 앞쪽 핵심 단어만 남겨 검색어로 씁니다
function Get-SearchQuery([string]$Name) {
  $s = [regex]::Replace($Name, '\[[^\]]*\]|\([^)]*\)', ' ')
  $s = [regex]::Replace($s, '[^\p{L}\p{N}\s\.\-]', ' ')
  $words = @($s -split '\s+' | Where-Object { $_ }) | Select-Object -First 7
  return ($words -join ' ').Trim()
}
function Get-Tokens([string]$s) { @(([regex]::Replace($s.ToLower(), '[^\p{L}\p{N}]+', ' ')) -split ' ' | Where-Object { $_.Length -ge 2 } | Select-Object -Unique) }

# 비교 상대 판매처. 11번가 키가 있으면 11번가, 없고 네이버 키가 있으면 네이버(쇼핑 검색 API는 2026-07 신규 발급 종료)
function Get-CompareProvider {
  if ("$($Config.elevenst.apiKey)".Trim()) { return '11번가' }
  if ("$($Config.naver.clientId)".Trim() -and "$($Config.naver.clientSecret)".Trim()) { return '네이버' }
  return $null
}
$script:CompareProvider = Get-CompareProvider

# 검색 결과를 { title, price, mall, url, image, cat } 모양으로 맞춰서 돌려줍니다
function Search-NaverShop([string]$Query) {
  $h = @{ 'X-Naver-Client-Id' = "$($Config.naver.clientId)".Trim(); 'X-Naver-Client-Secret' = "$($Config.naver.clientSecret)".Trim() }
  $url = 'https://openapi.naver.com/v1/search/shop.json?display=30&sort=sim&exclude=used:rental:cbshop&query=' + [Uri]::EscapeDataString($Query)
  $r = Get-WebText $url $h | ConvertFrom-Json
  Start-Sleep -Milliseconds 150   # 초당 호출 제한 여유
  return @($r.items | ForEach-Object {
    [pscustomobject]@{ title = (ConvertTo-PlainText $_.title); price = [long]("0" + $_.lprice); mall = $(if ($_.mallName) { "$($_.mallName)" } else { '네이버' })
      url = $_.link; image = $_.image; cat = $_.category2 }
  })
}

function Get-XmlText($node, [string]$name) { $n = $node.SelectSingleNode($name); if ($n) { return "$($n.InnerText)".Trim() } return '' }

function Search-11stShop([string]$Query) {
  $key = "$($Config.elevenst.apiKey)".Trim()
  # 11번가 Open API 상품검색. 키는 주소와 openapikey 헤더 양쪽으로 보냅니다(버전에 따라 받는 곳이 달라서)
  $url = 'https://openapi.11st.co.kr/openapi/OpenApiService.tmall?apiCode=ProductSearch&pageSize=30&sortCd=CP&key=' +
    [Uri]::EscapeDataString($key) + '&keyword=' + [Uri]::EscapeDataString($Query)
  $text = Get-WebText $url @{ openapikey = $key }
  Start-Sleep -Milliseconds 200
  $text = $text -replace '^\s*<\?xml[^>]*\?>', ''
  $xml = New-Object Xml.XmlDocument
  try { $xml.LoadXml($text) } catch { throw "11번가 응답을 읽지 못했어요: $($text.Substring(0, [Math]::Min(120, $text.Length)))" }
  $err = $xml.SelectSingleNode('//ErrorMessage')
  if ($err) { throw "11번가: $($err.InnerText)" }
  return @(foreach ($p in $xml.SelectNodes('//Product')) {
    $sale = [long]('0' + ((Get-XmlText $p 'SalePrice') -replace '[^\d]', ''))
    $list = [long]('0' + ((Get-XmlText $p 'ProductPrice') -replace '[^\d]', ''))
    $seller = Get-XmlText $p 'SellerNick'
    $img = Get-XmlText $p 'ProductImage300'; if (-not $img) { $img = Get-XmlText $p 'ProductImage' }
    $link = Get-XmlText $p 'DetailPageUrl'
    if (-not $link) { $code = Get-XmlText $p 'ProductCode'; if ($code) { $link = "https://www.11st.co.kr/products/$code" } }
    [pscustomobject]@{ title = (ConvertTo-PlainText (Get-XmlText $p 'ProductName')); price = $(if ($sale -gt 0) { $sale } else { $list })
      mall = $(if ($seller) { "11번가 · $seller" } else { '11번가' }); url = $link; image = $img; cat = $null }
  })
}

function Search-Shop([string]$Query) {
  if ($script:CompareProvider -eq '11번가') { return Search-11stShop $Query }
  return Search-NaverShop $Query
}

# 검색 결과 중 같은 상품으로 볼 만한 것만 판매처별 최저가로 정리
function Get-ShopOffers($Items, [string]$Query, $RefPrice) {
  $qt = Get-Tokens $Query
  $best = @{}
  foreach ($it in $Items) {
    $title = $it.title
    $price = [long]$it.price
    if ($price -le 0) { continue }
    $mall = "$($it.mall)"
    if ($mall -eq '쿠팡') { continue }
    if ($RefPrice -and ($price -lt $RefPrice * 0.45 -or $price -gt $RefPrice * 2.2)) { continue }
    $tt = Get-Tokens $title
    $hit = @($qt | Where-Object { $tt -contains $_ }).Count
    if ($qt.Count -and $hit / $qt.Count -lt 0.5) { continue }
    if (-not $best.ContainsKey($mall) -or $best[$mall].price -gt $price) {
      $best[$mall] = [pscustomobject]@{ mall = $mall; price = $price; url = $it.url; title = $title; image = $it.image; cat = $it.cat }
    }
  }
  return @($best.Values | Sort-Object price)
}

function New-CompareItem($Id, $Name, $Image, $Cat, $Coupang, $Offers, $Count) {
  $low = $Offers | Select-Object -First 1
  $diff = $null; $cheaper = 'other'
  if ($Coupang -and $low) { $diff = [long]$Coupang.price - [long]$low.price; $cheaper = if ($diff -gt 0) { 'other' } elseif ($diff -lt 0) { 'coupang' } else { 'same' } }
  elseif ($Coupang) { $cheaper = 'coupang' }
  $all = @($Offers | ForEach-Object { $_.price }); if ($Coupang) { $all += [long]$Coupang.price }
  [pscustomobject]@{
    id = "$Id"; name = $Name; image = $(if ($Image) { $Image } elseif ($low) { $low.image } else { $null }); category = $Cat
    coupang = $Coupang
    other = $(if ($low) { [pscustomobject]@{ price = $low.price; mall = $low.mall; url = $low.url } } else { $null })
    offers = @($Offers | Select-Object -First 6 | ForEach-Object { [pscustomobject]@{ mall = $_.mall; price = $_.price; url = $_.url } })
    sellers = $Count + $(if ($Coupang) { 1 } else { 0 })
    maxPrice = $(if ($all.Count) { ($all | Measure-Object -Maximum).Maximum } else { $null })
    diff = $diff; cheaper = $cheaper; checkedAt = Get-UtcNowIso
  }
}

function Get-ShopCompare {
  $script:CompareProvider = Get-CompareProvider
  if (-not $script:CompareProvider) { throw 'SKIP: 11번가 Open API 키(ELEVENST_API_KEY)를 넣으면 켜집니다' }
  $max = if ($Config.naver.maxProducts) { [int]$Config.naver.maxProducts } else { 40 }
  $out = New-Object Collections.ArrayList
  # 1) 쿠팡 상품: 가격이 내려간 상품 먼저, 그다음 최근에 본 상품
  $dropIds = @(Get-PriceDrops | ForEach-Object { $_.id })
  $pool = @($Prices.Values | Where-Object { $_.h.Count -and $_.mall -ne '11번가' } | Sort-Object @{ e = { if ($dropIds -contains $_.id) { 0 } else { 1 } } }, @{ e = { $_.seen }; Descending = $true } | Select-Object -First $max)
  foreach ($e in $pool) {
    try {
      $cp = [long]$e.h[$e.h.Count - 1][1]
      $q = Get-SearchQuery $e.name
      if (-not $q) { continue }
      $items = Search-Shop $q
      $offers = Get-ShopOffers $items $q $cp
      $coupang = [pscustomobject]@{ price = $cp; url = $e.url; rocket = [bool]$e.rocket }
      [void]$out.Add((New-CompareItem "c$($e.id)" $e.name $e.image $e.cat $coupang $offers $offers.Count))
    } catch { Write-Log "가격비교 실패($($e.name)): $($_.Exception.Message)" }
  }
  # 2) 인기 상품 키워드: 판매처끼리 비교
  foreach ($kw in @($Config.naver.keywords | Where-Object { "$_".Trim() })) {
    try {
      $items = Search-Shop $kw
      $offers = Get-ShopOffers $items $kw $null
      if (-not $offers.Count) { continue }
      $mid = $offers[[int][Math]::Floor($offers.Count / 2)].price
      $offers = @($offers | Where-Object { $_.price -ge $mid * 0.5 })   # 케이스, 부품 같은 너무 싼 결과는 제외
      [void]$out.Add((New-CompareItem ("k:" + $kw) $kw $null $offers[0].cat $null $offers $offers.Count))
    } catch { Write-Log "가격비교 실패($kw): $($_.Exception.Message)" }
  }
  $script:Compare = @($out)
  $script:CompareAt = Get-UtcNowIso
  Write-Log "쿠팡·$($script:CompareProvider) 가격비교 $($out.Count)개 갱신"
  return @()
}

function Initialize-DemoCompare {
  $script:CompareDemo = $true
  $script:CompareProvider = '11번가'
  $rnd = New-Object Random 7
  $malls = @('11번가 · 공식스토어', '11번가 · A셀러', '11번가 · B셀러', '11번가 · C셀러', '11번가 · 아마존', '11번가 · D셀러', '11번가 · E셀러', '11번가 · F셀러')
  $mk = {
    param($base, $n)
    $ms = $malls | Sort-Object { $rnd.Next() } | Select-Object -First $n
    @($ms | ForEach-Object { [pscustomobject]@{ mall = $_; price = [long]([Math]::Round($base * (0.9 + $rnd.NextDouble() * 0.22) / 10) * 10); url = 'https://www.11st.co.kr/'; image = $null; cat = $null } } | Sort-Object price)
  }
  $out = New-Object Collections.ArrayList
  foreach ($e in @($Prices.Values | Sort-Object id)) {
    $cp = [long]$e.h[$e.h.Count - 1][1]
    $offers = & $mk $cp (2 + $rnd.Next(5))
    [void]$out.Add((New-CompareItem "c$($e.id)" $e.name $null $e.cat ([pscustomobject]@{ price = $cp; url = $e.url; rocket = [bool]$e.rocket }) $offers ($offers.Count + $rnd.Next(20))))
  }
  $kw = @(@('[예시] 무선 이어폰 프로', 289000), @('[예시] 헤어 스타일러', 699000), @('[예시] 휴대용 게임기', 398000), @('[예시] 로봇청소기', 899000))
  foreach ($k in $kw) {
    $offers = & $mk $k[1] 6
    [void]$out.Add((New-CompareItem ("k:" + $k[0]) $k[0] $null '인기 상품' $null $offers ($offers.Count + $rnd.Next(40))))
  }
  $script:Compare = @($out)
  $script:CompareAt = Get-UtcNowIso
}

# 소스 목록. minInterval(분)은 config.json에서 더 짧게 잡아도 이 값 아래로는 내려가지 않습니다.
$Sources = [ordered]@{
  ppomppu  = @{ name = '뽐뿌';           kind = 'community'; minInterval = 3;  fetch = { Get-PpomppuDeals 'ppomppu' 'ppomppu' } }
  ppomppu4 = @{ name = '해외뽐뿌';       kind = 'community'; minInterval = 5;  fetch = { Get-PpomppuDeals 'ppomppu4' 'ppomppu4' } }
  ruliweb  = @{ name = '루리웹';         kind = 'community'; minInterval = 3;  fetch = { Get-RuliwebDeals } }
  coupang  = @{ name = '쿠팡 골드박스';  kind = 'api';       minInterval = 30; fetch = { Get-CoupangDeals } }
  ali      = @{ name = '알리 특가';     kind = 'api';       minInterval = 30; fetch = { Get-AliDeals } }
  linkprice = @{ name = '11번가 특가';   kind = 'api';       minInterval = 30; fetch = { Get-LinkpriceDeals } }
  youtube  = @{ name = '유튜브 쇼츠';    kind = 'trend';     minInterval = 180; fetch = { Get-YouTubeTrending } }
  viral    = @{ name = '유튜브 바이럴';  kind = 'trend';     minInterval = 180; fetch = { Get-YouTubeViral } }
  issue    = @{ name = '이슈 급상승';    kind = 'trend';     minInterval = 30;  fetch = { Get-YouTubeIssue } }
  compare  = @{ name = '가격비교';       kind = 'trend';     minInterval = 120; fetch = { Get-ShopCompare } }
}

# ---------------------------------------------------------------- 집 컴퓨터가 받아 보낸 커뮤니티 RSS (rss-send.ps1 → rss 브랜치 → GitHub Actions)
if ($RssOut) {
  $got = [ordered]@{}
  foreach ($id in @($Sources.Keys | Where-Object { $Sources[$_].kind -eq 'community' })) {
    try { $got[$id] = @(& $Sources[$id].fetch | Where-Object { $_ }); Write-Log "$($Sources[$id].name): $($got[$id].Count)건" }
    catch { Write-Log "$($Sources[$id].name) 받기 실패: $($_.Exception.Message)" }
  }
  if (-not $got.Count) { Write-Log '받은 RSS가 없습니다'; exit 1 }
  $json = ConvertTo-Json -InputObject ([ordered]@{ at = Get-UtcNowIso; sources = $got }) -Depth 6 -Compress
  [IO.File]::WriteAllText($RssOut, $json, (New-Object Text.UTF8Encoding $false))
  exit 0
}

# ---------------------------------------------------------------- 저장소
# PowerShell 7은 JSON의 날짜 문자열을 DateTime으로 바꿔버려서 다시 문자열로 맞춥니다
function ConvertTo-IsoString($v) {
  if ($v -is [DateTime]) { return $v.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', $Inv) }
  if ($v -is [DateTimeOffset]) { return $v.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ', $Inv) }
  return $v
}
function ConvertTo-UtcDate($v) {
  if (-not $v) { return $null }
  if ($v -is [DateTime]) { return $v.ToUniversalTime() }
  return [DateTime]::Parse((ConvertTo-UtcIso $v), $Inv, [Globalization.DateTimeStyles]::AdjustToUniversal)
}

$Store = @{}
$SavedSources = @{}
if (Test-Path $DataFile) {
  try {
    $saved = Get-Content -Raw -Encoding UTF8 $DataFile | ConvertFrom-Json
    foreach ($d in @($saved.deals)) {
      if (-not $d.id) { continue }
      if (-not $Sources.Contains("$($d.source)")) { continue }  # 더 이상 모으지 않는 곳의 글은 버립니다
      $d.postedAt = ConvertTo-IsoString $d.postedAt
      $d.collectedAt = ConvertTo-IsoString $d.collectedAt
      if ("$($d.thumb)" -match '^https?://[^/]*(ruliweb|ppomppu)\.') { $d.thumb = $null }  # 예전에 받아 둔 글 속 사진은 지웁니다
      if ("$($d.source)" -match '^(ppomppu|ruliweb)') { $d.price = Get-Price "$($d.title)" }  # 가격 읽는 규칙을 고치면 이미 모은 글에도 바로 적용
      $Store[$d.id] = $d
    }
    foreach ($s in @($saved.sources)) { if ($s.id) { $SavedSources[$s.id] = $s } }
    if ($saved.trending -and -not $saved.trending.demo) {
      $script:TrendingAt = ConvertTo-IsoString $saved.trending.updatedAt
      $script:Trending = @(foreach ($v in @($saved.trending.items)) { if ($v.id) { $v.publishedAt = ConvertTo-IsoString $v.publishedAt; $v } })
    }
    if ($saved.compare -and -not $saved.compare.demo) {
      $script:CompareAt = ConvertTo-IsoString $saved.compare.updatedAt
      $script:Compare = @(foreach ($c in @($saved.compare.items)) { if ($c.id) { $c.checkedAt = ConvertTo-IsoString $c.checkedAt; $c } })
    }
    if ($saved.viral -and -not $saved.viral.demo) {
      $script:ViralAt = ConvertTo-IsoString $saved.viral.updatedAt
      $fix = { param($list) @(foreach ($v in @($list)) { if ($v.id) { $v.publishedAt = ConvertTo-IsoString $v.publishedAt; $v } }) }
      $script:Viral = [pscustomobject]@{ hot = (& $fix $saved.viral.hot); big = (& $fix $saved.viral.big); shorts = (& $fix $saved.viral.shorts); idol = (& $fix $saved.viral.idol); issueHot = (& $fix $saved.viral.issueHot); minViews = $saved.viral.minViews; bigDays = $saved.viral.bigDays }
      if ($saved.viral.screenAt) { $script:ScreenAt = ConvertTo-IsoString $saved.viral.screenAt; $script:Screen = @(Select-ScreenVideos (& $fix $saved.viral.screen)) }
    }
    Write-Log "저장된 핫딜 $($Store.Count)건을 불러왔습니다"
  } catch { Write-Log "저장 파일을 읽지 못해 새로 시작합니다: $($_.Exception.Message)" }
}

# 30분 안에 받은 것이 있으면 그것을 쓰고, 없으면(컴퓨터가 꺼져 있으면) 지금처럼 직접 받습니다
$Relay = $null
if ($env:RSS_FILE -and (Test-Path $env:RSS_FILE)) {
  try {
    $r = Get-Content -Raw -Encoding UTF8 $env:RSS_FILE | ConvertFrom-Json
    $age = ([DateTime]::UtcNow - (ConvertTo-UtcDate (ConvertTo-IsoString $r.at))).TotalMinutes
    if ($age -ge -5 -and $age -le 30) { $Relay = $r.sources; Write-Log ("컴퓨터가 보낸 RSS를 씁니다 ({0:0}분 전)" -f $age) }
    else { Write-Log ("컴퓨터가 보낸 RSS가 오래됐어요 ({0:0}분 전). 직접 받습니다" -f $age) }
  } catch { Write-Log "컴퓨터가 보낸 RSS를 읽지 못했어요: $($_.Exception.Message)" }
}
function Get-RelayDeals([string]$Id) {
  foreach ($d in @($Relay.$Id)) {
    $url = Get-SafeLink $d.url
    if (-not $url -or "$($d.id)" -notlike "$($Id):*") { continue }
    New-Deal -Source $Id -Key ("$($d.id)".Substring($Id.Length + 1)) -Title "$($d.title)" -Url $url -Thumb (Get-SafeLink $d.thumb) -Category $d.category -PostedAt (ConvertTo-IsoString $d.postedAt) -Price $d.price -Shop $d.shop
  }
}

$State = @{}
foreach ($id in $Sources.Keys) {
  $hasData = [bool]($Store.Values | Where-Object { $_.source -eq $id } | Select-Object -First 1)
  $State[$id] = @{ lastRun = $null; lastOk = $null; lastError = $null; status = 'wait'; seeded = $hasData }
  $prev = $SavedSources[$id]
  if ($prev) {
    try {
      $State[$id].lastRun = ConvertTo-UtcDate $prev.lastRun
      $State[$id].lastOk = ConvertTo-UtcDate $prev.lastOk
    } catch { }
    if ($prev.status) { $State[$id].status = $prev.status; $State[$id].lastError = $prev.error }
  }
}

function Get-IsoOrNull($dt) { if ($dt) { return $dt.ToString('yyyy-MM-ddTHH:mm:ssZ', $Inv) } return $null }

if ($Demo) { Initialize-DemoPrices } else { Import-Prices }
if ($Demo -and -not "$($Config.youtube.apiKey)".Trim()) { Initialize-DemoTrending; Initialize-DemoViral }
if ($Demo -and -not (Get-CompareProvider)) { Initialize-DemoCompare }

function Get-CompareJson {
  $items = if ($script:Compare.Count) { ConvertTo-Json -InputObject @($script:Compare) -Depth 5 -Compress } else { '[]' }
  $at = if ($script:CompareAt) { '"' + $script:CompareAt + '"' } else { 'null' }
  $pv = if ($script:CompareProvider) { '"' + $script:CompareProvider + '"' } else { 'null' }
  return '{"updatedAt":' + $at + ',"demo":' + "$($script:CompareDemo)".ToLower() + ',"provider":' + $pv + ',"items":' + $items + '}'
}

function Get-ViralJson {
  $o = [pscustomobject]@{ updatedAt = $script:ViralAt; demo = $script:ViralDemo; minViews = $script:Viral.minViews; bigDays = $script:Viral.bigDays
    hot = @($script:Viral.hot); big = @($script:Viral.big); shorts = @($script:Viral.shorts | Where-Object { $_ }); idol = @($script:Viral.idol | Where-Object { $_ }); issueHot = @($script:Viral.issueHot | Where-Object { $_ }); screen = @($script:Screen | Where-Object { $_ }); screenAt = $script:ScreenAt }
  return ConvertTo-Json -InputObject $o -Depth 4 -Compress
}

function Get-TrendingJson {
  $items = if ($script:Trending.Count) { ConvertTo-Json -InputObject @($script:Trending) -Depth 3 -Compress } else { '[]' }
  $at = if ($script:TrendingAt) { '"' + $script:TrendingAt + '"' } else { 'null' }
  return '{"updatedAt":' + $at + ',"demo":' + "$($script:TrendDemo)".ToLower() + ',"items":' + $items + '}'
}

$script:DealsJson = $null
$script:DropsJson = '[]'
function Update-Drops {
  $drops = @(Get-PriceDrops)
  $script:DropsJson = if ($drops.Count) { ConvertTo-Json -InputObject $drops -Depth 3 -Compress } else { '[]' }
}
function Get-PriceInfoJson {
  $days = 0
  foreach ($e in $Prices.Values) { if ($e.h.Count -gt $days) { $days = $e.h.Count } }
  $enabled = $script:PriceDemo -or [bool]"$($Config.coupang.accessKey)".Trim()
  return ConvertTo-Json -Compress -InputObject ([pscustomobject]@{
    enabled = $enabled; demo = $script:PriceDemo; tracked = $Prices.Count; days = $days; threshold = $DropPct })
}
function Get-FeedJson {
  $counts = @{}
  foreach ($d in $Store.Values) { $counts[$d.source] = 1 + [int]$counts[$d.source] }
  $srcs = foreach ($id in $Sources.Keys) {
    $s = $State[$id]
    [pscustomobject]@{
      id = $id; name = $Sources[$id].name; kind = $Sources[$id].kind; status = $s.status
      lastRun = (Get-IsoOrNull $s.lastRun); lastOk = (Get-IsoOrNull $s.lastOk); error = $s.lastError; count = [int]$counts[$id]
    }
  }
  return '{"now":"' + (Get-UtcNowIso) + '","sources":' + (ConvertTo-Json -InputObject @($srcs) -Depth 3 -Compress) + ',"deals":' + $script:DealsJson + ',"drops":' + $script:DropsJson + ',"priceInfo":' + (Get-PriceInfoJson) + ',"trending":' + (Get-TrendingJson) + ',"viral":' + (Get-ViralJson) + ',"compare":' + (Get-CompareJson) + '}'
}

function Save-Store {
  $list = @($Store.Values | Sort-Object postedAt -Descending | Select-Object -First $MaxDeals)
  if ($Store.Count -gt $MaxDeals) {
    $Store.Clear()
    foreach ($d in $list) { $Store[$d.id] = $d }
  }
  $script:DealsJson = ConvertTo-Json -InputObject $list -Depth 5 -Compress
  if ($list.Count -eq 0) { $script:DealsJson = '[]' }
  Update-Drops
  [IO.File]::WriteAllText($DataFile, (Get-FeedJson), (New-Object Text.UTF8Encoding $false))
}

# ---------------------------------------------------------------- 키워드 알림 (텔레그램)
function Send-Telegram([string]$Text) {
  $body = ConvertTo-Json -InputObject @{ chat_id = "$($Config.telegram.chatId)"; text = $Text } -Compress
  Invoke-RestMethod -Method Post -Uri "https://api.telegram.org/bot$($Config.telegram.botToken)/sendMessage" `
    -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) | Out-Null
}

function Send-Alerts($Deals) {
  $kw = @($Config.alertKeywords | Where-Object { "$_".Trim() })
  if ($kw.Count -eq 0 -or -not $Config.telegram.botToken -or -not $Config.telegram.chatId) { return }
  foreach ($d in $Deals) {
    $hit = $kw | Where-Object { $d.title.IndexOf("$_".Trim(), [StringComparison]::OrdinalIgnoreCase) -ge 0 } | Select-Object -First 1
    if (-not $hit) { continue }
    $priceTxt = if ($d.price) { ' / ' + ([long]$d.price).ToString('N0', $Inv) + '원' } else { '' }
    $text = "🔔 [$hit] $($d.title)$priceTxt`n$($Sources[$d.source].name) · $($d.url)"
    # 대가성 문구는 맨 위에 있어야 합니다 (쿠팡 파트너스 심사 기준)
    if ($d.source -eq 'coupang') { $text = "이 포스팅은 쿠팡 파트너스 활동의 일환으로, 이에 따른 일정액의 수수료를 제공받습니다.`n$text" }
    elseif ($d.affiliate) { $text = "제휴 링크로, 구매 시 일정액의 수수료를 받습니다.`n$text" }
    try { Send-Telegram $text; Write-Log "텔레그램 알림 전송: $hit" } catch { Write-Log "텔레그램 전송 실패: $($_.Exception.Message)" }
  }
}

# ---------------------------------------------------------------- 수집 스케줄러
function Invoke-Collector([string]$Id) {
  $src = $Sources[$Id]; $st = $State[$Id]
  $st.lastRun = [DateTime]::UtcNow
  try {
    $deals = @(if ($Relay -and $Relay.$Id) { Get-RelayDeals $Id } else { & $src.fetch })
    $new = New-Object Collections.ArrayList
    if ($Id -eq 'ali' -and $deals.Count) {
      # 알리는 쿠팡·11번가 순위에 맞춘 목록이라 통째로 바꿉니다. 계속 남는 상품은 처음 올라온 시간을 지킵니다
      $old = @{}
      foreach ($k in @($Store.Keys | Where-Object { $_ -like 'ali:*' })) { $old[$k] = $Store[$k]; $Store.Remove($k) }
      foreach ($d in $deals) { if ($d -and $old[$d.id]) { $d.postedAt = $old[$d.id].postedAt; $Store[$d.id] = $d } }
    }
    foreach ($d in $deals) {
      if (-not $d) { continue }
      if (-not $Store.ContainsKey($d.id)) { $Store[$d.id] = $d; [void]$new.Add($d) }
      elseif ($d.extra -and $d.extra.ContainsKey('likes')) { $Store[$d.id].extra = $d.extra } # 공감·댓글 수는 다시 읽을 때마다 갱신
    }
    $st.lastOk = [DateTime]::UtcNow; $st.lastError = $null; $st.status = 'ok'
    if ($st.seeded -and $new.Count -gt 0) { Send-Alerts $new }
    $st.seeded = $true
    if ($new.Count -gt 0) { Write-Log "$($src.name): 새 글 $($new.Count)건" }
    return $new.Count
  } catch {
    $msg = "$($_.Exception.Message)"
    if ($msg -like 'SKIP:*') { $st.status = 'setup'; $st.lastError = $msg.Substring(5).Trim() }
    else { $st.status = 'error'; $st.lastError = $msg; Write-Log "$($src.name) 수집 실패: $msg" }
    return 0
  }
}

function Invoke-DueCollectors {
  $added = 0
  foreach ($id in @($Sources.Keys)) {
    $cfg = $Config.sources.$id
    if ($cfg -and $cfg.enabled -eq $false) { $State[$id].status = 'off'; continue }
    $interval = [double]$Sources[$id].minInterval
    if ($cfg -and $cfg.intervalMinutes) { $interval = [Math]::Max($interval, [double]$cfg.intervalMinutes) }
    if ($Once) { $interval -= 2 }  # 예약 실행이 몇 분씩 밀려도 한 번 건너뛰지 않도록 여유를 둡니다
    $last = $State[$id].lastRun
    # 키가 없어 건너뛴(setup) 수집기는 키를 넣은 뒤 바로 다시 돌도록 간격을 기다리지 않습니다
    # 영화·드라마 신작을 아직 한 번도 안 모았으면 유튜브 수집을 바로 한 번 돌립니다
    $needScreen = ($id -eq 'viral' -and -not $script:ScreenAt -and $State[$id].status -eq 'ok')
    # 쿠팡 베스트 순위나 순위에 맞춘 알리 목록이 아직 없으면(기능을 넣은 뒤 처음) 간격을 기다리지 않고 한 번 돌립니다
    $needRank = ($State[$id].status -eq 'ok' -and (($id -eq 'coupang' -and $Prices.Count -and -not @($Prices.Values | Where-Object { $_.best }).Count) -or
      ($id -eq 'ali' -and -not @($Store.Values | Where-Object { $_.source -eq 'ali' -and $_.extra -and $null -ne $_.extra.order }).Count)))
    if ($null -eq $last -or $needScreen -or $needRank -or $State[$id].status -eq 'setup' -or ([DateTime]::UtcNow - $last).TotalMinutes -ge $interval) {
      $added += Invoke-Collector $id
      if ($id -in @('coupang', 'linkprice', 'youtube', 'viral', 'issue', 'compare')) { $added++ }  # 새 글이 없어도 가격, 순위가 바뀌었을 수 있으니 저장
    }
  }
  $cpCount = { @($Store.Values | Where-Object { $_.PSObject.Properties['cp'] }).Count + @($Store.Values | Where-Object { $_.PSObject.Properties['cpq'] }).Count }
  $before = & $cpCount
  try { Add-CoupangLinks } catch { Write-Log "쿠팡 딥링크 오류: $($_.Exception.Message)" }
  if ((& $cpCount) -ne $before) { $added++ }
  if ($added -gt 0 -or $null -eq $script:DealsJson) { Save-Store }
}

if ($Once) {
  Invoke-DueCollectors
  Save-Store
  Write-Log "수집 완료: 총 $($Store.Count)건 → $DataFile"
  exit 0
}

# ---------------------------------------------------------------- 웹 서버
$Mime = @{
  '.html' = 'text/html; charset=utf-8'; '.js' = 'application/javascript; charset=utf-8'
  '.css' = 'text/css; charset=utf-8'; '.json' = 'application/json; charset=utf-8'
  '.svg' = 'image/svg+xml'; '.png' = 'image/png'; '.webmanifest' = 'application/manifest+json'
}

function Send-Response($Ctx, [int]$Code, [string]$ContentType, [byte[]]$Bytes) {
  $res = $Ctx.Response
  $res.StatusCode = $Code
  $res.ContentType = $ContentType
  $res.Headers['Cache-Control'] = 'no-store'
  $res.ContentLength64 = $Bytes.Length
  $res.OutputStream.Write($Bytes, 0, $Bytes.Length)
  $res.OutputStream.Close()
}

function Invoke-Request($Ctx) {
  $path = $Ctx.Request.Url.AbsolutePath
  try {
    if ($path -eq '/api/deals' -or $path -eq '/deals.json') {
      Send-Response $Ctx 200 'application/json; charset=utf-8' ([Text.Encoding]::UTF8.GetBytes((Get-FeedJson)))
      return
    }
    if ($path -eq '/') { $path = '/index.html' }
    $file = [IO.Path]::GetFullPath((Join-Path $PublicDir ($path.TrimStart('/') -replace '/', '\')))
    if (-not $file.StartsWith($PublicDir + '\', [StringComparison]::OrdinalIgnoreCase) -or -not (Test-Path -LiteralPath $file -PathType Leaf)) {
      Send-Response $Ctx 404 'text/plain; charset=utf-8' ([Text.Encoding]::UTF8.GetBytes('Not found'))
      return
    }
    $ct = $Mime[[IO.Path]::GetExtension($file).ToLower()]
    if (-not $ct) { $ct = 'application/octet-stream' }
    Send-Response $Ctx 200 $ct ([IO.File]::ReadAllBytes($file))
  } catch {
    Write-Log "요청 처리 오류 ($path): $($_.Exception.Message)"
    try { Send-Response $Ctx 500 'text/plain; charset=utf-8' ([Text.Encoding]::UTF8.GetBytes('Server error')) } catch { }
  }
}

$listener = New-Object Net.HttpListener
$listener.Prefixes.Add("http://localhost:$Port/")
try { $listener.Start() } catch {
  Write-Host "포트 $Port 을(를) 열 수 없습니다. 이미 실행 중이거나 다른 프로그램이 쓰고 있어요. config.json의 port를 바꿔보세요."
  exit 1
}
Write-Log "핫딜장인 실행 중: http://localhost:$Port/  (끄려면 Ctrl+C)"
try {
  Invoke-DueCollectors
  while ($listener.IsListening) {
    $task = $listener.GetContextAsync()
    while (-not $task.AsyncWaitHandle.WaitOne(1000)) { Invoke-DueCollectors }
    Invoke-Request $task.Result
  }
} finally {
  $listener.Stop(); $listener.Close()
}
