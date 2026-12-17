<#
  이 컴퓨터에서 커뮤니티 RSS를 받아 GitHub의 rss 브랜치로 보냅니다. GitHub에서 RSS가 가끔 막히기 때문입니다.
  작업 스케줄러의 "핫딜장인 RSS 보내기"가 10분마다 실행합니다.
  rss 브랜치에는 제목, 가격, 링크만 올라가고 본문은 올라가지 않습니다.
  끄기:  Unregister-ScheduledTask -TaskName '핫딜장인 RSS 보내기'
#>
param([switch]$Force)
$ErrorActionPreference = 'Stop'
$Dir  = Join-Path (Split-Path $PSScriptRoot -Parent) 'rss-sender'   # rss 브랜치만 담는 폴더
$Log  = Join-Path $Dir '.git\rss-send.log'
$New  = Join-Path $Dir '.git\rss-new.json'
$File = Join-Path $Dir 'rss.json'
$env:GIT_TERMINAL_PROMPT = '0'; $env:GCM_INTERACTIVE = 'never'

function Write-Line([string]$m) {
  $lines = @(); if (Test-Path $Log) { $lines = @(Get-Content $Log -Encoding UTF8 -Tail 300) }
  ($lines + ('{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $m)) | Set-Content $Log -Encoding UTF8
}
function Invoke-Git {
  $ErrorActionPreference = 'Continue'
  $out = & git -C $Dir @args 2>&1 | Out-String
  if ($LASTEXITCODE -ne 0) { throw "git $($args[0]) 실패: $($out.Trim())" }
}
function Get-Ids([string]$Path) {
  if (-not (Test-Path $Path)) { return @() }
  $j = Get-Content -Raw -Encoding UTF8 $Path | ConvertFrom-Json
  return @($j.sources.PSObject.Properties | ForEach-Object { $_.Value } | ForEach-Object { $_.id })
}

try {
  Remove-Item $New -ErrorAction SilentlyContinue
  & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'server.ps1') -RssOut $New | Out-Null
  if (-not (Test-Path $New)) { throw 'RSS를 받지 못했습니다' }
  $old = Get-Ids $File
  $fresh = @(Get-Ids $New | Where-Object { $old -notcontains $_ }).Count
  $wait = if (Test-Path $File) { ((Get-Date) - (Get-Item $File).LastWriteTime).TotalMinutes } else { 9999 }
  # 새 글이 없으면 25분에 한 번만 보냅니다
  if (-not $Force -and $fresh -eq 0 -and $wait -lt 25) { Write-Line '새 글 없음'; exit 0 }
  Copy-Item $New $File -Force
  (Get-Item $File).LastWriteTime = Get-Date
  Invoke-Git add rss.json
  Invoke-Git commit -q --amend -m 'RSS update'        # 기록이 쌓이지 않게 커밋 하나만 계속 바꿉니다
  Invoke-Git push -q --force origin HEAD:rss
  Write-Line "보냄: 새 글 ${fresh}건"
} catch { Write-Line "오류: $($_.Exception.Message)"; exit 1 }
