<#
.SYNOPSIS
  Tests for lib_io.ps1. Run: pwsh -File test_lib_io.ps1

.NOTES
  These pin the behaviour that matters when a save collides with a lock,
  which is what enrich_links.ps1 hit on 2026-12-17. The important case is
  [3]: when every retry fails the ORIGINAL must survive. A direct
  WriteAllText to a 39 MB auctions.json would truncate it instead.
#>
. (Join-Path $PSScriptRoot 'lib_io.ps1')

$dir = Join-Path ([System.IO.Path]::GetTempPath()) ("libio_test_" + [guid]::NewGuid().ToString('N').Substring(0,8))
New-Item -ItemType Directory -Path $dir | Out-Null
$pass = 0; $fail = 0
function Check($name, $cond) {
  if ($cond) { Write-Host "  PASS  $name" -ForegroundColor Green; $script:pass++ }
  else       { Write-Host "  FAIL  $name" -ForegroundColor Red;   $script:fail++ }
}
# Hold an exclusive handle from another process for $ms, then release.
function Lock-File($path, $ms) {
  Start-Job -ScriptBlock {
    param($p, $m)
    $fs = [System.IO.File]::Open($p, 'Open', 'ReadWrite', 'None')
    Start-Sleep -Milliseconds $m
    $fs.Close(); $fs.Dispose()
  } -ArgumentList $path, $ms
}

Write-Host "`n[1] plain write"
$t = Join-Path $dir 'a.json'
Write-FileAtomic $t 'hello'
Check "content written"     ((Get-Content $t -Raw) -eq 'hello')
Check "no .tmp left behind" (-not (Test-Path "$t.tmp"))

Write-Host "`n[2] transient lock, released mid-retry - must recover"
$t2 = Join-Path $dir 'b.json'
Write-FileAtomic $t2 'original'
$job = Lock-File $t2 1500
Start-Sleep -Milliseconds 300
$t0 = Get-Date
try { Write-FileAtomic $t2 'updated'; $threw = $false } catch { $threw = $true }
$elapsed = ((Get-Date) - $t0).TotalSeconds
Wait-Job $job | Out-Null; Remove-Job $job
Check "did not throw"       (-not $threw)
Check "content updated"     ((Get-Content $t2 -Raw) -eq 'updated')
Check "actually retried"    ($elapsed -gt 0.4)
Check "no .tmp left behind" (-not (Test-Path "$t2.tmp"))

Write-Host "`n[3] permanent lock - must throw AND leave the original intact"
$t3 = Join-Path $dir 'c.json'
Write-FileAtomic $t3 'precious-original-data'
$job2 = Lock-File $t3 30000
Start-Sleep -Milliseconds 300
try { Write-FileAtomic $t3 'should-never-land'; $threw2 = $false } catch { $threw2 = $true }
Stop-Job $job2 -ErrorAction SilentlyContinue; Remove-Job $job2 -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 400
Check "threw after exhausting retries"  $threw2
Check "ORIGINAL INTACT, not truncated"  ((Get-Content $t3 -Raw) -eq 'precious-original-data')
Check "no .tmp left behind"             (-not (Test-Path "$t3.tmp"))

Write-Host "`n[4] Save-AuctionData keeps the pair consistent"
$j = Join-Path $dir 'auctions.json'; $s = Join-Path $dir 'auctions.js'
Save-AuctionData $j $s '{"auctions":[1,2]}'
Check "json correct" ((Get-Content $j -Raw) -eq '{"auctions":[1,2]}')
Check "js correct"   ((Get-Content $s -Raw) -eq 'window.AUCTION_DATA = {"auctions":[1,2]};')

Write-Host ""
Write-Host "RESULT: $pass passed, $fail failed" -ForegroundColor $(if ($fail) {'Red'} else {'Green'})
Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
if ($fail) { exit 1 }
