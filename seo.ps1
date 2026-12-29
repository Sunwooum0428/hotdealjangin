#requires -Version 5.1
<#
  핫딜장인 - 검색엔진(네이버, 구글, 다음)용 파일 만들기
  수집이 끝난 public/deals.json을 읽어서 매번 새로 만듭니다.
    today.html   어제보다 싸진 상품을 글자로 정리한 페이지 (자바스크립트 없이도 읽힘)
    rss.xml      같은 상품 목록의 RSS. 네이버 서치어드바이저 > 요청 > RSS 제출에 넣습니다
    sitemap.xml  첫 화면과 today.html의 수정 시각을 넣습니다
    index.html   SEO 표시(<!--SEO:LIST-->) 자리에 상위 20개를 미리 넣습니다. 화면이 열리면 원래 목록으로 바뀝니다
  시험:  powershell -ExecutionPolicy Bypass -File seo.ps1 -Dir <public을 복사한 폴더>
#>
param([string]$Dir)

$ErrorActionPreference = 'Stop'
if (-not $Dir) { $Dir = Join-Path $PSScriptRoot 'public' }
$Dir = (Resolve-Path -LiteralPath $Dir).ProviderPath
$Site = 'https://hotdealjangin.com/'
$Inv = [Globalization.CultureInfo]::InvariantCulture
$Utf8 = New-Object Text.UTF8Encoding $false

# XML에 못 넣는 제어 문자를 빼고 HTML/XML용으로 바꿉니다
function Esc($s) { [Security.SecurityElement]::Escape(([regex]::Replace("$s", '[\x00-\x08\x0B\x0C\x0E-\x1F\uFFFE\uFFFF]', ''))) }
function Won($n) { ([long]$n).ToString('N0', $Inv) + '원' }
function Url($u) { if ("$u" -match '^https?://') { return Esc $u } return '' }
function Utc($v) {
  if ($v -is [DateTime]) { return $v.ToUniversalTime() }
  return [DateTime]::Parse("$v", $Inv, [Globalization.DateTimeStyles]'AssumeUniversal,AdjustToUniversal')
}

$feed = [IO.File]::ReadAllText((Join-Path $Dir 'deals.json'), $Utf8) | ConvertFrom-Json
$items = @(@($feed.drops) | Where-Object { $_ -and $_.name -and (Url $_.url) -and $_.price -gt 0 -and $_.prevPrice -gt $_.price } | Sort-Object { [double]$_.dropPct } -Descending)
$now = [DateTime]::UtcNow
$kst = $now.AddHours(9)
$day = "$($kst.Year)년 $($kst.Month)월 $($kst.Day)일"
$iso = $kst.ToString('yyyy-MM-ddTHH:mm:ss', $Inv) + '+09:00'

function Get-Pct($d) { [int][Math]::Round([double]$d.dropPct) }
function Get-Mall($d) { if ($d.mall) { "$($d.mall)" } else { '쿠팡' } }
function Get-Anchor($d) { 'p' + ("$($d.id)" -replace '[^\w-]', '') }
function Get-Line($d) { "$(Get-Mall $d) 어제 $(Won $d.prevPrice) → 오늘 $(Won $d.price) ($(Get-Pct $d)% 하락)" }

# ---------------------------------------------------------------- today.html
$li = foreach ($d in $items) {
  $im = Url $d.image
  $pic = if ($im) { "<img src=`"$im`" alt=`"$(Esc $d.name)`" width=`"96`" height=`"96`" loading=`"lazy`" referrerpolicy=`"no-referrer`">" } else { '' }
  "    <li id=`"$(Get-Anchor $d)`">$pic<div><h2><a href=`"$(Url $d.url)`" target=`"_blank`" rel=`"sponsored nofollow noopener noreferrer`">$(Esc $d.name)</a></h2><p><b class=`"pct`">▼$(Get-Pct $d)%</b> <s>$(Won $d.prevPrice)</s> <b>$(Won $d.price)</b></p><p class=`"date`">$(Esc (Get-Mall $d))$(if ($d.category) { ' · ' + (Esc $d.category) })</p></div></li>"
}
$body = if ($items.Count) { "  <ol class=`"drops`">`n$($li -join "`n")`n  </ol>" } else { '  <p class="box">아직 오늘 가격이 내린 상품을 찾지 못했어요. 잠시 뒤에 다시 확인해 주세요.</p>' }
$desc = if ($items.Count) { "$day 어제보다 가격이 내린 쿠팡·11번가 상품 $($items.Count)개. 최대 $(Get-Pct $items[0])% 하락, 어제 가격과 오늘 가격을 비교해 보세요." } else { '쿠팡·11번가 가격을 매일 비교해 어제보다 싸진 상품을 보여드려요.' }
$today = @"
<!DOCTYPE html>
<html lang="ko">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>어제보다 싸진 상품 - 쿠팡·11번가 가격 하락 | 핫딜장인</title>
<meta name="description" content="$(Esc $desc)">
<link rel="canonical" href="${Site}today.html">
<meta property="og:type" content="website">
<meta property="og:site_name" content="핫딜장인">
<meta property="og:url" content="${Site}today.html">
<meta property="og:title" content="어제보다 싸진 상품 - 핫딜장인">
<meta property="og:description" content="$(Esc $desc)">
<meta property="og:image" content="${Site}og.png">
<link rel="alternate" type="application/rss+xml" title="핫딜장인 - 어제보다 싸진 상품" href="${Site}rss.xml">
<link rel="icon" href="icon.svg" type="image/svg+xml">
<link rel="stylesheet" href="https://cdn.jsdelivr.net/gh/orioncactus/pretendard@v1.3.9/dist/web/variable/pretendardvariable-dynamic-subset.min.css">
<link rel="stylesheet" href="https://fonts.googleapis.com/css2?family=Jua&display=swap">
<link rel="stylesheet" href="page.css">
<style>
  .ad { margin: 0 0 14px; padding: 8px 12px; border-radius: 10px; background: #f2eaff; color: #5a14d6; font-size: 13px; font-weight: 700; }
  .drops { list-style: none; margin: 16px 0; padding: 0; }
  .drops li { display: flex; gap: 14px; align-items: center; padding: 12px 0; border-top: 1px solid var(--line); scroll-margin-top: 12px; }
  .drops li:target { background: var(--bg); }
  .drops img { flex: none; object-fit: contain; background: #fff; border-radius: 10px; }
  .drops h2 { margin: 0; font-size: 16px; line-height: 1.4; } .drops p { margin: 3px 0 0; } .drops s { color: var(--muted); } .pct { color: #e0002f; }
</style>
<script src="ga.js"></script>
</head>
<body>
<header><a href="./">핫딜<span>장인</span></a></header>
<main>
  <p class="ad" role="note">광고 · 본 사이트는 제휴마케팅을 통해 일정액의 수수료를 지급받습니다</p>
  <h1>어제보다 싸진 상품</h1>
  <div class="date">$day $($kst.ToString('HH:mm', $Inv)) 기준 · $($items.Count)개</div>
  <p>핫딜장인이 쿠팡과 11번가 상품 가격을 매일 기록해서, 어제보다 가격이 내린 상품을 많이 내린 순서로 정리했어요. 더 많은 특가는 <a href="./">핫딜장인 첫 화면</a>에서 볼 수 있어요.</p>
$body
  <p class="date">가격은 확인한 시점 기준이라 판매처에서 바뀌었을 수 있어요. 쿠팡 상품 링크는 쿠팡 파트너스 활동의 일환으로 이에 따른 일정액의 수수료를 제공받습니다. 11번가 상품 링크는 링크프라이스 제휴 링크로, 구매 시 일정액의 수수료를 받습니다.</p>
</main>
</body>
</html>
"@
[IO.File]::WriteAllText((Join-Path $Dir 'today.html'), $today, $Utf8)

# ---------------------------------------------------------------- rss.xml
$rssItems = foreach ($d in ($items | Select-Object -First 50)) {
  $at = try { Utc $d.checkedAt } catch { $now }
  $im = Url $d.image
  $pic = if ($im) { '<p><img src="' + $im + '" alt=""></p>' } else { '' }
  $htmlDesc = $pic + '<p>' + (Esc (Get-Line $d)) + '</p>'
@"
  <item>
    <title>$(Esc "$($d.name) $(Won $d.price) (▼$(Get-Pct $d)%)")</title>
    <link>${Site}today.html#$(Get-Anchor $d)</link>
    <guid isPermaLink="false">$(Get-Anchor $d)-$($kst.ToString('yyyyMMdd', $Inv))-$([long]$d.price)</guid>
    <description>$(Esc $htmlDesc)</description>
    <pubDate>$($at.ToString('r', $Inv))</pubDate>
  </item>
"@
}
$rss = @"
<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:atom="http://www.w3.org/2005/Atom">
<channel>
  <title>핫딜장인 - 어제보다 싸진 상품</title>
  <link>$Site</link>
  <atom:link href="${Site}rss.xml" rel="self" type="application/rss+xml"/>
  <description>쿠팡·11번가 가격을 매일 비교해 어제보다 싸진 상품을 알려드려요. 제휴마케팅을 통해 일정액의 수수료를 지급받습니다.</description>
  <language>ko</language>
  <lastBuildDate>$($now.ToString('r', $Inv))</lastBuildDate>
$($rssItems -join "`n")
</channel>
</rss>
"@
[xml]$null = $rss   # 형식이 틀리면 여기서 멈춥니다
[IO.File]::WriteAllText((Join-Path $Dir 'rss.xml'), $rss, $Utf8)

# ---------------------------------------------------------------- sitemap.xml
$sitemap = @"
<?xml version="1.0" encoding="UTF-8"?>
<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">
  <url><loc>$Site</loc><lastmod>$iso</lastmod><changefreq>hourly</changefreq><priority>1.0</priority></url>
  <url><loc>${Site}today.html</loc><lastmod>$iso</lastmod><changefreq>hourly</changefreq><priority>0.9</priority></url>
  <url><loc>${Site}terms.html</loc><changefreq>yearly</changefreq><priority>0.2</priority></url>
  <url><loc>${Site}privacy.html</loc><changefreq>yearly</changefreq><priority>0.2</priority></url>
  <url><loc>${Site}contact.html</loc><changefreq>yearly</changefreq><priority>0.2</priority></url>
</urlset>
"@
[xml]$null = $sitemap
[IO.File]::WriteAllText((Join-Path $Dir 'sitemap.xml'), $sitemap, $Utf8)

# ---------------------------------------------------------------- index.html
$indexFile = Join-Path $Dir 'index.html'
$html = [IO.File]::ReadAllText($indexFile, $Utf8)
$mark = '<!--SEO:LIST-->'
$n = $html.Split([string[]]@($mark), [StringSplitOptions]::None).Count - 1
if ($n -ne 1) { throw "index.html에 $mark 자리가 1개여야 하는데 $($n)개예요" }
if ($items.Count) {
  $top = foreach ($d in ($items | Select-Object -First 20)) { "<li><a href=`"$(Url $d.url)`" target=`"_blank`" rel=`"sponsored nofollow noopener noreferrer`">$(Esc $d.name)</a> $(Esc (Get-Line $d))</li>" }
  $html = $html.Replace($mark, "<div class=`"seolist`"><h2>$day 어제보다 싸진 상품</h2><ol>$($top -join '')</ol></div>")
  [IO.File]::WriteAllText($indexFile, $html, $Utf8)
}
Write-Host "검색엔진용 파일 완료: 상품 $($items.Count)개"
