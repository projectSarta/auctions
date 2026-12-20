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
function Check([string]$what, [bool]$ok, [string]$detail = '') {
  if ($ok) { $script:pass++; Write-Host "  PASS  $what" -ForegroundColor Green }
  else     { $script:fail++; Write-Host "  FAIL  $what $detail" -ForegroundColor Red }
}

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

Remove-Item $EnrichRotationFile -Force -ErrorAction SilentlyContinue
Remove-Item $Log -Force -ErrorAction SilentlyContinue
Write-Host ""
Write-Host ("RESULT: {0} passed, {1} failed" -f $pass, $fail) -ForegroundColor $(if ($fail) { 'Red' } else { 'Green' })
if ($fail) { exit 1 }
