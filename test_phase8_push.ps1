# Tests for Phase 8's publish step in overnight_run.ps1.
#
# A push that never reaches origin is work DESTROYED, not deferred: the runner
# checks out fresh every job, so an unpublished commit dies at teardown. The
# old code pushed once and swallowed the result into a log note, so that loss
# was silent and the phase still counted as clean work.
#
# These tests run the real retry loop - extracted from overnight_run.ps1 at run
# time, not copied - against throwaway local repositories, including the race
# that actually threatens us: live-bids.yml is in its own concurrency group and
# pushes live_bids.json every five minutes, so it can land between this job's
# checkout and its push.

$ErrorActionPreference = 'Continue'
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$Src  = Join-Path $Root 'overnight_run.ps1'

$pass = 0; $fail = 0
# $ok is [object], not [bool], on purpose: PowerShell's -match over a multi-line
# command result returns an ARRAY, and a [bool] parameter throws on it. That
# turns a failed assertion into a skipped one - the check never runs, nothing is
# recorded, and the suite still reports all green. Coerce instead.
function Check([string]$what, [object]$ok, [string]$detail = '') {
  $truth = [bool]($ok -is [array] ? $ok.Count -gt 0 : $ok)
  if ($truth) { $script:pass++; Write-Host "  PASS  $what" -ForegroundColor Green }
  else        { $script:fail++; Write-Host "  FAIL  $what $detail" -ForegroundColor Red }
}

# Every assertion this file intends to make. If the count at the end does not
# match, a check threw or was skipped and the result is not trustworthy.
$EXPECTED_CHECKS = 12

# --- lift the real retry loop out of the script ----------------------------
$src = Get-Content $Src -Raw
$m = [regex]::Match($src, '(?s)\r?\n  \$pushed = \$false\r?\n.*?\r?\n  \}\r?\n\r?\n  if \(-not \$pushed\)')
if (-not $m.Success) { throw 'could not extract the publish retry loop from overnight_run.ps1' }
$pushLoop = $m.Value -replace '\r?\n  if \(-not \$pushed\)$', ''
Check "extracted the publish retry loop from overnight_run.ps1" ($pushLoop -match 'rebase' -and $pushLoop -match 'git push')

function New-Sandbox {
  $base = Join-Path ([System.IO.Path]::GetTempPath()) ("p8_{0}" -f ([guid]::NewGuid().ToString('N').Substring(0,8)))
  New-Item -ItemType Directory -Path $base -Force | Out-Null
  $originPath = Join-Path $base 'origin.git'
  git init --quiet --bare $originPath
  # seed
  $seed = Join-Path $base 'seed'
  git clone --quiet $originPath $seed 2>&1 | Out-Null
  Push-Location $seed
  git config user.email 't@t.t'; git config user.name 'T'
  Set-Content -Path 'auctions.json' -Value '{"auctions":[]}' -Encoding ASCII
  Set-Content -Path 'live_bids.json' -Value '{"bids":[]}' -Encoding ASCII
  git add -A 2>&1 | Out-Null; git commit --quiet -m 'seed' 2>&1 | Out-Null
  git push --quiet origin HEAD:refs/heads/main 2>&1 | Out-Null
  Pop-Location
  return @{ Base = $base; Origin = $originPath }
}

function New-Worker([string]$originPath, [string]$name, [switch]$Shallow) {
  $p = Join-Path (Split-Path $originPath -Parent) $name
  if ($Shallow) { git clone --quiet --depth 1 --branch main $originPath $p 2>&1 | Out-Null }
  else          { git clone --quiet --branch main $originPath $p 2>&1 | Out-Null }
  Push-Location $p; git config user.email 't@t.t'; git config user.name 'T'; Pop-Location
  return $p
}

function Invoke-PushLoop { Invoke-Expression $pushLoop; return $pushed }

# ===========================================================================
# 1. Clean push still works (no interference)
# ===========================================================================
$sb = New-Sandbox
$a = New-Worker $sb.Origin 'workA' -Shallow
Push-Location $a
Set-Content -Path 'auctions.json' -Value '{"auctions":[1]}' -Encoding ASCII
git add auctions.json 2>&1 | Out-Null; git commit --quiet -m 'run A' 2>&1 | Out-Null
$ok = Invoke-PushLoop
Pop-Location
Check "uncontested push succeeds" ($ok -eq $true)
Check "uncontested commit reached origin" ((((git --git-dir=$($sb.Origin) log --oneline main) -join "`n")) -match 'run A')
Remove-Item $sb.Base -Recurse -Force -ErrorAction SilentlyContinue

# ===========================================================================
# 2. THE REAL RACE: another job pushes a DIFFERENT file first.
#    Old behaviour: push rejected, swallowed, run A's work lost.
# ===========================================================================
$sb = New-Sandbox
$a = New-Worker $sb.Origin 'workA' -Shallow
$b = New-Worker $sb.Origin 'workB'

# live-bids lands first, touching only live_bids.json
Push-Location $b
Set-Content -Path 'live_bids.json' -Value '{"bids":[{"id":1}]}' -Encoding ASCII
git add live_bids.json 2>&1 | Out-Null; git commit --quiet -m 'live bids tick' 2>&1 | Out-Null
git push --quiet origin main 2>&1 | Out-Null
Pop-Location

Push-Location $a
Set-Content -Path 'auctions.json' -Value '{"auctions":[1,2]}' -Encoding ASCII
git add auctions.json 2>&1 | Out-Null; git commit --quiet -m 'run A enrich' 2>&1 | Out-Null
$ok = Invoke-PushLoop
Pop-Location

$originLog = (git --git-dir=$($sb.Origin) log --oneline main) -join "`n"
Check "push rejected by a concurrent pusher still succeeds after rebase" ($ok -eq $true)
Check "this run's work reached origin (not silently lost)" ($originLog -match 'run A enrich')
Check "the other job's commit survived (not clobbered)" ($originLog -match 'live bids tick')
Remove-Item $sb.Base -Recurse -Force -ErrorAction SilentlyContinue

# ===========================================================================
# 3. Tracked-but-unstaged file must not block the rebase (autoStash).
#    live_bids.json is tracked and deliberately never staged by Phase 8.
# ===========================================================================
$sb = New-Sandbox
$a = New-Worker $sb.Origin 'workA' -Shallow
$b = New-Worker $sb.Origin 'workB'
Push-Location $b
Add-Content -Path 'auctions.json' -Value ' '
git add -A 2>&1 | Out-Null; git commit --quiet -m 'other side' 2>&1 | Out-Null
git push --quiet origin main 2>&1 | Out-Null
Pop-Location

Push-Location $a
Set-Content -Path 'summary.json' -Value '{"x":1}' -Encoding ASCII
git add summary.json 2>&1 | Out-Null; git commit --quiet -m 'run A summary' 2>&1 | Out-Null
Set-Content -Path 'live_bids.json' -Value '{"bids":[{"dirty":true}]}' -Encoding ASCII  # tracked, unstaged
$ok = Invoke-PushLoop
$clean = -not (git status --porcelain | Where-Object { $_ -match '^(UU|AA|DD)' })
Pop-Location
Check "unstaged tracked file does not block the rebase" ($ok -eq $true)
Check "no conflict markers left in the tree" $clean
Remove-Item $sb.Base -Recurse -Force -ErrorAction SilentlyContinue

# ===========================================================================
# 4. A genuine conflict must ABORT cleanly and report failure, never
#    half-finish a rebase or silently claim success.
# ===========================================================================
$sb = New-Sandbox
$a = New-Worker $sb.Origin 'workA' -Shallow
$b = New-Worker $sb.Origin 'workB'
Push-Location $b
Set-Content -Path 'auctions.json' -Value '{"auctions":["THEIRS"]}' -Encoding ASCII
git add auctions.json 2>&1 | Out-Null; git commit --quiet -m 'theirs' 2>&1 | Out-Null
git push --quiet origin main 2>&1 | Out-Null
Pop-Location

Push-Location $a
Set-Content -Path 'auctions.json' -Value '{"auctions":["OURS"]}' -Encoding ASCII
git add auctions.json 2>&1 | Out-Null; git commit --quiet -m 'ours' 2>&1 | Out-Null
$ok = Invoke-PushLoop
$midRebase = (Test-Path (Join-Path $a '.git/rebase-merge')) -or (Test-Path (Join-Path $a '.git/rebase-apply'))
$headOk = (git rev-parse --abbrev-ref HEAD) -eq 'main'
Pop-Location
Check "a real conflict reports failure rather than success" ($ok -ne $true) "pushed=$ok"
Check "conflict leaves NO half-finished rebase behind" (-not $midRebase)
Check "HEAD is still on main after the abort (not detached)" $headOk
Check "the other side's commit is intact in origin" (((git --git-dir=$($sb.Origin) log --oneline main) -join "`n") -match 'theirs')
Remove-Item $sb.Base -Recurse -Force -ErrorAction SilentlyContinue

Write-Host ""
$total = $pass + $fail
if ($total -ne $EXPECTED_CHECKS) {
  Write-Host ("RESULT: {0} passed, {1} failed - but {2} assertions ran, expected {3}. A check threw or was skipped; treat this run as FAILED." -f $pass, $fail, $total, $EXPECTED_CHECKS) -ForegroundColor Red
  exit 1
}
Write-Host ("RESULT: {0} passed, {1} failed ({2} assertions)" -f $pass, $fail, $total) -ForegroundColor $(if ($fail) { 'Red' } else { 'Green' })
if ($fail) { exit 1 }
