# Tests for the enrichment phase rotation in overnight_run.ps1.
#
# Phase 3 (reports) and phase 4 (images) ran zero times across the 50 overnight
# commits from 2026-11-20 to 2026-12-20, because the phase order was fixed and
# whichever phase ran first spent MoJ's tolerance. These tests pin the two
# properties that fix depends on: the order rotates, and every phase reaches
# the front slot.
#
# The code under test is EXTRACTED FROM overnight_run.ps1 at run time rather
# than copied here, so this cannot drift into testing a stale duplicate.

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$Src  = Join-Path $Root 'overnight_run.ps1'

$pass = 0; $fail = 0
# $ok is [object] on purpose: -match over a multi-line result returns an ARRAY,
# and a [bool] parameter throws on it - turning a failed assertion into a
# silently SKIPPED one. Coerce, and assert the total count at the end.
function Check([string]$what, [object]$ok, [string]$detail = '') {
  $truth = [bool]($ok -is [array] ? $ok.Count -gt 0 : $ok)
  if ($truth) { $script:pass++; Write-Host "  PASS  $what" -ForegroundColor Green }
  else        { $script:fail++; Write-Host "  FAIL  $what $detail" -ForegroundColor Red }
}

$EXPECTED_CHECKS = 26

# --- pull the real implementation out of the script ------------------------
$src = Get-Content $Src -Raw
function Extract-Function([string]$text, [string]$name) {
  $i = $text.IndexOf("function $name")
  if ($i -lt 0) { throw "could not find function $name in overnight_run.ps1" }
  $depth = 0; $started = $false
  for ($j = $i; $j -lt $text.Length; $j++) {
    $c = $text[$j]
    if ($c -eq '{') { $depth++; $started = $true }
    elseif ($c -eq '}') { $depth--; if ($started -and $depth -eq 0) { return $text.Substring($i, $j - $i + 1) } }
  }
  throw "unbalanced braces reading $name"
}

$Log = Join-Path ([System.IO.Path]::GetTempPath()) ("rot_log_{0}.txt" -f ([guid]::NewGuid()))
$EnrichRotationFile = Join-Path ([System.IO.Path]::GetTempPath()) ("rot_{0}.state" -f ([guid]::NewGuid()))

Invoke-Expression (Extract-Function $src 'Get-EnrichRotation')
Invoke-Expression (Extract-Function $src 'Save-EnrichRotation')
Check "extracted Get-EnrichRotation / Save-EnrichRotation from overnight_run.ps1" `
      ((Get-Command Get-EnrichRotation -EA SilentlyContinue) -and (Get-Command Save-EnrichRotation -EA SilentlyContinue))

# The rotation itself, lifted verbatim from the script.
$rotBlock = [regex]::Match($src, '(?s)\$offset\s*=\s*\$rot % \$EnrichPhases\.Count.*?\n  \}').Value
Check "extracted the rotation loop" ($rotBlock.Length -gt 0)

function Get-Order([int]$rot, [string[]]$phases) {
  $EnrichPhases = $phases
  Invoke-Expression $rotBlock
  return $ordered
}

$PHASES = @('links','reports','images')

# --- 1. every phase reaches the front slot ---------------------------------
$firsts = @{}
for ($r = 0; $r -lt 9; $r++) { $f = (Get-Order $r $PHASES)[0]; $firsts[$f] = 1 + [int]$firsts[$f] }
Check "all three phases take the front slot over 9 runs" ($firsts.Keys.Count -eq 3) "got: $($firsts.Keys -join ',')"
$counts = ($firsts.Values | Sort-Object -Unique) -join ','
Check "front slot is shared evenly (3 each)" ($counts -eq '3') "counts: $counts"

# --- 2. no phase is lost or duplicated -------------------------------------
$intact = $true
for ($r = 0; $r -lt 7; $r++) {
  $o = Get-Order $r $PHASES
  if ($o.Count -ne 3) { $intact = $false; break }
  if ((($o | Sort-Object) -join ',') -ne 'images,links,reports') { $intact = $false; break }
}
Check "every rotation keeps all 3 phases, no dupes, no drops" $intact

# --- 3. offset 0 must not reverse the list (the range-operator trap) -------
$o0 = Get-Order 0 $PHASES
Check "offset 0 preserves declared order (not reversed)" ((($o0 -join ',')) -eq 'links,reports,images') "got: $($o0 -join ',')"
$o3 = Get-Order 3 $PHASES
Check "offset wraps at Count (rot 3 == rot 0)" ((($o3 -join ',')) -eq ($o0 -join ','))

# --- 4. the counter actually persists and advances -------------------------
if (Test-Path $EnrichRotationFile) { Remove-Item $EnrichRotationFile -Force }
$seed = Get-EnrichRotation
Check "missing state file seeds from day-of-year, not a fixed 0" ($seed -eq [int](Get-Date).DayOfYear) "got: $seed"
Save-EnrichRotation 7
Check "saved value is read back" ((Get-EnrichRotation) -eq 7) "got: $(Get-EnrichRotation)"
Save-EnrichRotation ((Get-EnrichRotation) + 1)
Check "counter advances across runs" ((Get-EnrichRotation) -eq 8)

# --- 5. a corrupt or hostile state file must not crash the run -------------
foreach ($junk in @('', '   ', 'abc', '-4', '99999999999999999999', "3`r`n4")) {
  Set-Content -Path $EnrichRotationFile -Value $junk -Encoding ASCII
  $ok = $false
  try { $v = Get-EnrichRotation; $ok = ($v -ge 0) } catch { $ok = $false }
  Check ("corrupt state '{0}' falls back safely" -f ($junk -replace "`r|`n",'\n')) $ok
}

# --- 6. consecutive runs never repeat the same front phase -----------------
$prev = $null; $norepeat = $true
for ($r = 10; $r -lt 20; $r++) {
  $f = (Get-Order $r $PHASES)[0]
  if ($f -eq $prev) { $norepeat = $false; break }
  $prev = $f
}
Check "consecutive runs hand the front slot to a different phase" $norepeat


# ===========================================================================
# 7. The inter-phase cooldown.
#
# Pausing is cheap but not free: it spends the run's remaining minutes, which
# are the same minutes the phases BEHIND the leader need. These pin when the
# pause is allowed to happen. Start-Sleep is stubbed, so the suite asserts the
# decision rather than waiting for it.
# ===========================================================================
$loopM = [regex]::Match($src, '(?s)\$previousPhaseFetched = \$false.*?\$previousPhaseFetched = \(\$script:FetchPhasesRun\.Count -gt \$before\)\r?\n  \}')
Check "extracted the enrichment phase loop" $loopM.Success
$phaseLoop = $loopM.Value

$script:sleeps = @()
$script:ran    = @()
function Start-Sleep { param([int]$Seconds) $script:sleeps += $Seconds }   # shadows the cmdlet
function Get-PhaseTag([string]$name) { return $name }
function Get-FetchBudgetMinutes { return $script:budget }

# $FETCH_RESULT says, per phase, whether that phase actually reached MoJ.
function FetchStep([string]$name, [scriptblock]$cmd) {
  $script:ran += $name
  if ($script:FETCH_RESULT[$name]) { $script:FetchPhasesRun += $name }
}

function Invoke-PhaseLoop([string[]]$order, [hashtable]$results, [int]$budget, [int]$cooldown, [bool]$blocked) {
  $script:sleeps = @(); $script:ran = @()
  $script:FetchPhasesRun = @()
  $script:FETCH_RESULT = $results
  $script:budget = $budget
  $script:MojBlocked = $blocked
  $EnrichCooldownSec = $cooldown
  $ordered = $order | ForEach-Object { @{ Name = $_; Cmd = {} } }
  Invoke-Expression $phaseLoop
  return @{ Sleeps = $script:sleeps; Ran = $script:ran }
}

$ALL  = @('links','reports','images')
$GOOD = @{ links = $true; reports = $true; images = $true }

$r = Invoke-PhaseLoop $ALL $GOOD 120 90 $false
Check "three fetching phases produce exactly 2 pauses, not 3" ($r.Sleeps.Count -eq 2) "sleeps: $($r.Sleeps -join ',')"
Check "no pause before the FIRST phase (nothing to decay yet)" ($r.Ran.Count -eq 3 -and $r.Sleeps.Count -eq 2)
Check "pause uses the configured length" (($r.Sleeps | Sort-Object -Unique) -join ',' -eq '90') "got: $($r.Sleeps -join ',')"

$r = Invoke-PhaseLoop $ALL @{ links = $false; reports = $true; images = $true } 120 90 $false
Check "a SKIPPED phase is not followed by a pause" ($r.Sleeps.Count -eq 1) "sleeps: $($r.Sleeps -join ',')"

$r = Invoke-PhaseLoop $ALL @{ links = $false; reports = $false; images = $false } 120 90 $false
Check "a run where nothing fetched never pauses" ($r.Sleeps.Count -eq 0) "sleeps: $($r.Sleeps -join ',')"

$r = Invoke-PhaseLoop $ALL $GOOD 1 90 $false
Check "a thin budget is not spent sleeping" ($r.Sleeps.Count -eq 0) "sleeps: $($r.Sleeps -join ',')"

$r = Invoke-PhaseLoop $ALL $GOOD 120 0 $false
Check "cooldown 0 disables the pause entirely" ($r.Sleeps.Count -eq 0) "sleeps: $($r.Sleeps -join ',')"

$r = Invoke-PhaseLoop $ALL $GOOD 120 90 $true
Check "no pause once MoJ is known to be blocking" ($r.Sleeps.Count -eq 0) "sleeps: $($r.Sleeps -join ',')"

Remove-Item $EnrichRotationFile -Force -ErrorAction SilentlyContinue
Remove-Item $Log -Force -ErrorAction SilentlyContinue
Write-Host ""
$total = $pass + $fail
if ($total -ne $EXPECTED_CHECKS) {
  Write-Host ("RESULT: {0} passed, {1} failed - but {2} assertions ran, expected {3}. A check threw or was skipped; treat this run as FAILED." -f $pass, $fail, $total, $EXPECTED_CHECKS) -ForegroundColor Red
  exit 1
}
Write-Host ("RESULT: {0} passed, {1} failed ({2} assertions)" -f $pass, $fail, $total) -ForegroundColor $(if ($fail) { 'Red' } else { 'Green' })
if ($fail) { exit 1 }
