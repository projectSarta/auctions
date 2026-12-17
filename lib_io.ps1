<#
.SYNOPSIS
  Atomic file writes with retry, shared by the enrichment scripts.

.NOTES
  Extracted 2026-12-17 after enrich_links.ps1 threw on its final save:

    Exception calling "WriteAllText" with "3" argument(s): "The requested
    operation cannot be performed on a file with a user-mapped section
    open. : 'C:\Dev\moj_auctions\auctions.json'."

  It cost one harvested permalink that run - the script saves
  incrementally, so the other 69 had already landed. The same throw in
  enrich_reports.ps1, which saves once per batch, would discard every
  report fetched since the previous save. Those are real MoJ requests
  against a service that gives this pipeline very little tolerance, so
  losing a batch is worse than it sounds.

  scrape.ps1 has carried this exact mitigation since it was bitten twice
  the same way, and still has its own copy: it is the most critical
  script in the pipeline and runs unattended tonight, so it is not being
  refactored in the same change that introduces this file. Folding it in
  is a follow-up, not a reason to leave the other four unprotected.
#>

# Write one file atomically: build a sibling .tmp, then rename over the
# target. A rename cannot half-succeed, so a collision can never leave a
# truncated auctions.json behind - which a direct WriteAllText to a ~39 MB
# file genuinely could.
#
# The retry is for transient Windows sharing failures. Two have been seen
# here: OneDrive holding the file open mid-sync ("being used by another
# process"), and an indexer or AV holding a mapped view of it ("cannot be
# performed on a file with a user-mapped section open"). Both clear on
# their own within a second or two.
#
# Still throws if all five attempts fail. A save that cannot happen must
# be loud: swallowing it would let a run report success having written
# nothing, which is the failure mode this project keeps having to kill.
function Write-FileAtomic([string]$path, [string]$text) {
  $tmp = "$path.tmp"
  $enc = [System.Text.UTF8Encoding]::new($false)
  $lastErr = $null
  for ($try = 1; $try -le 5; $try++) {
    try {
      [System.IO.File]::WriteAllText($tmp, $text, $enc)
      Move-Item -LiteralPath $tmp -Destination $path -Force -ErrorAction Stop
      return
    } catch {
      $lastErr = $_
      if ($try -lt 5) {
        Write-Host ("    [io] write to {0} failed (attempt {1}/5), retrying: {2}" -f (Split-Path $path -Leaf), $try, $_.Exception.Message.Split("`n")[0]) -ForegroundColor DarkYellow
        Start-Sleep -Milliseconds (400 * $try)
      }
    }
  }
  if (Test-Path $tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
  throw $lastErr
}

# Both data files in one call, since every caller writes them as a pair and
# auctions.js must never describe a different dataset from auctions.json.
function Save-AuctionData([string]$jsonPath, [string]$jsPath, [string]$json) {
  Write-FileAtomic $jsonPath $json
  Write-FileAtomic $jsPath   "window.AUCTION_DATA = $json;"
}
