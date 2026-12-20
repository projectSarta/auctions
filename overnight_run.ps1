<#
.SYNOPSIS
  Overnight orchestration: enrich active listings (images + reports), fetch
  new listings via a fresh scrape, then re-enrich newly-discovered active
  rows, resize images, and commit + push.

.NOTES
  Each phase logs to overnight.log. Failures in one phase don't abort the
  rest — we just keep going so a single transient hiccup doesn't kill the
  whole run.
#>
[CmdletBinding()]
param(
  # Which MoJ phases this run owns.
  #   all     - every phase (default; unchanged behaviour for a local run)
  #   scrape  - phase 1 only, then the local phases
  #   enrich  - phases 2/3/4 only, then the local phases
  #
  # The split exists because phase 1 consumes MoJ's tolerance. Measured across
  # every run from 2026-12-06 to 12-14: phase 1's probe passes, phase 1 works
  # for ~47 minutes, and phase 2's probe - same URL, same method, same IP -
  # then fails. Enrichment never got a turn on any of them, and active report
  # coverage fell 423 -> 140 while every run reported success. Separate runs
  # each start against a fresh tolerance budget.
  [ValidateSet('all','scrape','enrich')]
  [string]$Mode = 'all',

  # Seconds to pause between enrichment phases that actually reached MoJ.
  #
  # 90 is not a number invented here: it is scrape.ps1's $CaptchaCooldownSec,
  # which this project already uses as "how long MoJ needs before it serves us
  # again" in both Wait-PastCaptcha and Reset-Session. Reusing it keeps one
  # figure for one behaviour rather than adding a second, unrelated guess.
  #
  # It is a parameter so the workflow can tune it without touching the loop,
  # and it SHOULD be tuned: 90s is the best-supported starting value, not a
  # measured optimum for this particular use. Set 0 to disable the pause.
  [ValidateRange(0, 600)]
  [int]$EnrichCooldownSec = 90
)

# Which phases this mode owns. Local phases (5 onward) always run: they touch
# no external service and a run that fetched nothing still needs to rebuild the
# summary and commit whatever the other mode last left.
$RunScrapePhase  = ($Mode -eq 'all' -or $Mode -eq 'scrape')
$RunEnrichPhases = ($Mode -eq 'all' -or $Mode -eq 'enrich')

# Re-exec under PowerShell 7 if we were started by Windows PowerShell 5.1.
#
# This is the real fix for the 100 MiB auctions.json, and it has to happen
# here rather than per-child. Phase 8 re-serialises auctions.json with
# ConvertTo-Json in THIS shell, so pinning only the child scripts leaves the
# inflation path wide open: 5.1 indents 4 spaces and puts two spaces after
# every colon, taking a ~36 MiB file to ~100 MiB of byte-identical data and
# past GitHub's per-file ceiling, at which point the push just fails.
#
# CI never hit this because every step in daily-scrape.yml declares
# `shell: pwsh`, which is why every published auctions.json is 2-space even
# though the child scripts were invoked through powershell.exe.
#
# MOJ_REEXEC guards against recursion if pwsh itself ever reports < 6.
if ($PSVersionTable.PSVersion.Major -lt 6 -and -not $env:MOJ_REEXEC) {
  $pwsh7 = Get-Command pwsh -ErrorAction SilentlyContinue
  if ($pwsh7) {
    Write-Host "Started under PowerShell $($PSVersionTable.PSVersion); re-exec under pwsh." -ForegroundColor Cyan
    $env:MOJ_REEXEC = '1'
    try {
      # -Mode must be forwarded: the re-exec replaces this process, and a
      # bound parameter is NOT inherited across -File. Dropping it here would
      # silently turn every scheduled scrape run back into a full run.
      & $pwsh7.Source -NoLogo -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath -Mode $Mode
      exit $LASTEXITCODE
    } finally {
      Remove-Item Env:\MOJ_REEXEC -ErrorAction SilentlyContinue
    }
  }
  Write-Host "WARNING: running under Windows PowerShell and pwsh is not installed." -ForegroundColor Yellow
  Write-Host "         auctions.json will be written ~2.75x larger and may exceed" -ForegroundColor Yellow
  Write-Host "         GitHub's 100 MiB file limit, making the push fail." -ForegroundColor Yellow
}

$ErrorActionPreference = 'Continue'
$Root = $PSScriptRoot
$Log  = Join-Path $Root 'overnight.log'

# Which PowerShell runs the child scripts. This is not cosmetic: the JSON
# writer in scrape.ps1 is `ConvertTo-Json`, whose formatting is shell-dependent.
# Windows PowerShell 5.1 indents 4 spaces and puts TWO spaces after every
# colon, which inflates auctions.json from ~36 MiB to ~100 MiB of byte-identical
# data - past GitHub's 100 MiB per-file ceiling, so the push simply fails.
# PowerShell 7 emits the 2-space form that every published file already uses.
# Resolve it once here rather than trusting what `powershell.exe` happens to
# mean on a given machine; it differs between this box and the CI runner.
$pwshCmd = Get-Command pwsh -ErrorAction SilentlyContinue
$Shell   = if ($pwshCmd) { $pwshCmd.Source } else { 'powershell.exe' }
if (-not $pwshCmd) {
  Write-Host "WARNING: pwsh not found - falling back to Windows PowerShell." -ForegroundColor Yellow
  Write-Host "         auctions.json will be written ~2.75x larger and may exceed" -ForegroundColor Yellow
  Write-Host "         GitHub's 100 MiB file limit, making the push fail." -ForegroundColor Yellow
}

# What this run actually did. Phase 8 builds the commit message from these, so
# the git log says what HAPPENED rather than what was intended.
#
# This exists because the message used to be a fixed string - "enrich active
# images + reports + fresh scrape" - stamped on every commit regardless. A run
# inside the no-run window correctly refused all four MoJ phases and then
# committed claiming it had scraped. That is the same "every step reported
# success" failure the fail-fast logic was written to kill, just moved into the
# commit message, where it is worse: the log is what you read months later when
# reconstructing what the pipeline did on a given night.
$script:PhasesRun      = @()   # short tags, in order
$script:FetchPhasesRun = @()   # the subset that talked to MoJ
$script:PhasesSkipped  = @()   # "tag (reason)"
$script:InFetchStep    = $false

# Short tags keyed by phase id, for a readable commit subject. A phase whose id
# is not listed falls back to its full description: a new phase shows up
# verbosely rather than vanishing from the message.
$PhaseShortName = @{
  '1' = 'scrape'; '2' = 'links'; '3' = 'reports'; '4' = 'images'; '5' = 'maps'
  '6' = 'summary'; '7' = 'resize'; '7a' = 'prune'; '7b' = 'compress'
}

function Get-PhaseTag([string]$name) {
  if ($name -match '^\s*Phase\s+(\S+?)\s*:\s*(.+)$') {
    $id = $Matches[1]
    if ($PhaseShortName.ContainsKey($id)) { return $PhaseShortName[$id] }
    return ($Matches[2] -replace '\s*\(.*$', '').Trim()
  }
  return $name.Trim()
}

function Step([string]$name, [scriptblock]$cmd) {
  $ts = Get-Date -Format 'HH:mm:ss'
  $hdr = "`n[$ts] ===== $name ====="
  Add-Content -Path $Log -Value $hdr -Encoding UTF8
  Write-Host $hdr -ForegroundColor Cyan
  $tag = Get-PhaseTag $name
  try {
    & $cmd 2>&1 | Tee-Object -FilePath $Log -Append
    $script:PhasesRun += $tag
    if ($script:InFetchStep) { $script:FetchPhasesRun += $tag }
  }
  catch {
    $err = "[$ts] ERROR in $name : $($_.Exception.Message)"
    Add-Content -Path $Log -Value $err -Encoding UTF8
    Write-Host $err -ForegroundColor Red
    # Record it as attempted-but-failed rather than as clean work, so the
    # commit message cannot claim a phase that threw.
    $script:PhasesSkipped += "$tag (errored)"
  }
}

# ---------------------------------------------------------------------------
# No-run window: nothing may touch auctions.moj.gov.jo between 11:00 and 17:00
# Amman. Cron alone cannot guarantee this — GitHub fires scheduled jobs late
# under load, and a run that starts safely can still be mid-scrape when the
# window opens. So the window is enforced here, per phase, against the clock.
# ---------------------------------------------------------------------------
$NoRunStartHour = 11
$NoRunEndHour   = 17
$StopMarginMin  = 10     # stop this many minutes BEFORE the window opens

function Get-AmmanNow {
  # Windows and Linux .NET use different ids for the same zone; try both rather
  # than hardcoding a UTC offset (Jordan's DST rules have changed before).
  foreach ($id in @('Jordan Standard Time','Asia/Amman')) {
    try {
      return [System.TimeZoneInfo]::ConvertTimeFromUtc([DateTime]::UtcNow, [System.TimeZoneInfo]::FindSystemTimeZoneById($id))
    } catch { }
  }
  return $null
}

# Minutes of fetching still permitted before the window opens.
#   -1 = not allowed at all (inside the window, or Amman time unknowable).
# $Now is for testing only; left unset it reads the real Amman clock. A guard
# that enforces a hard rule should be checkable without waiting for the clock.
function Get-FetchBudgetMinutes([datetime]$Now = [datetime]::MinValue) {
  $a = if ($Now -eq [datetime]::MinValue) { Get-AmmanNow } else { $Now }
  if ($null -eq $a) { return -1 }                     # can't verify => don't fetch
  if ($a.Hour -ge $NoRunStartHour -and $a.Hour -lt $NoRunEndHour) { return -1 }
  $next = $a.Date.AddHours($NoRunStartHour)
  if ($a -ge $next) { $next = $next.AddDays(1) }
  $mins = [int](($next - $a).TotalMinutes) - $StopMarginMin
  # Clamp to the -1 sentinel. This matters: scrape.ps1 reads -MaxMinutes <= 0
  # as "no limit", so handing it a small-or-negative number would remove the
  # ceiling at exactly the moment the least time is left.
  if ($mins -lt 1) { return -1 }
  return $mins
}

# Is MoJ actually serving us right now? One cheap GET, using the same block
# test scrape.ps1 uses: a truncated body or a 'Validation request' /
# 'captcha_resp' marker means we are being refused.
#
# This exists because of what the 2026-10-05 06:20 run did. MoJ was already
# serving captchas 90 seconds in, and the run then spent 76 of its 80 minutes
# discovering that over and over - 21 minutes in report enrichment, 55 in the
# scrape (56 captcha/retry events, six 90-second cooldowns per category) -
# before giving up on every category and committing nothing. Every phase
# reported success, so from the outside the pipeline looked healthy.
# $Url is for testing only; left unset it probes MoJ's index page.
function Test-MojServing([string]$Url = 'https://auctions.moj.gov.jo/index.aspx') {
  $tmp = [System.IO.Path]::GetTempFileName()
  try {
    & curl.exe --silent --insecure --location --compressed --max-time 25 `
      --user-agent 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36' `
      --output $tmp $Url | Out-Null
    if ($LASTEXITCODE -ne 0) { return $false }          # timeout / connection reset
    $h = [System.IO.File]::ReadAllText($tmp, [System.Text.UTF8Encoding]::new($false))
    if ($h.Length -lt 5000) { return $false }
    if ($h.Contains('Validation request') -or $h.Contains('captcha_resp')) { return $false }
    return $true
  } catch { return $false }
  finally { if (Test-Path $tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue } }
}

$script:MojBlocked = $false

function Skip-Phase([string]$name, [string]$why) {
  $msg = "[skip] $name - $why"
  Add-Content -Path $Log -Value $msg -Encoding UTF8
  Write-Host $msg -ForegroundColor Yellow
  $script:PhasesSkipped += ("{0} ({1})" -f (Get-PhaseTag $name), $why)
}

# ---------------------------------------------------------------------------
# Enrichment phase rotation.
#
# Measured over the 50 overnight commits from 2026-11-20 to 2026-12-20: phase 3
# (reports) and phase 4 (images) ran ZERO times between them. Phase 2 (links)
# ran 6 times and was itself skipped 13. The order is fixed, so whichever phase
# goes first spends MoJ's tolerance and every phase behind it is skipped with
# "MoJ is blocking (detected earlier this run)".
#
# Splitting scrape out of enrich (the $Mode parameter above) fixed exactly this
# one level up, and moved the starvation down one slot rather than removing it.
# Rotating means each enrichment phase takes the front slot in turn, so each one
# meets a fresh tolerance budget about every third enrich run instead of never.
#
# The counter sits beside the checkout and is deliberately NOT committed: it is
# per-runner state, and committing it would conflict on every push. When the
# file is missing - first run, or a workspace wiped between runs - it is seeded
# from the day of the year, so even a runner that keeps no state still rotates
# daily instead of pinning phase 2 to the front for ever.
$EnrichRotationFile = Join-Path $Root '.enrich_rotation'

function Get-EnrichRotation {
  try {
    if (Test-Path $EnrichRotationFile) {
      $raw = (Get-Content $EnrichRotationFile -Raw -ErrorAction Stop).Trim()
      $n = 0
      if ([int]::TryParse($raw, [ref]$n) -and $n -ge 0) { return $n }
    }
  } catch { }
  return [int](Get-Date).DayOfYear
}

function Save-EnrichRotation([int]$n) {
  try {
    Set-Content -Path $EnrichRotationFile -Value ([string]$n) -Encoding ASCII -ErrorAction Stop
  } catch {
    Add-Content -Path $Log -Value "[note] could not persist enrich rotation: $($_.Exception.Message)" -Encoding UTF8
  }
}

# A phase that talks to MoJ. Skipped when the no-run budget is gone, and
# skipped for the rest of the run once MoJ is found to be blocking, so a
# blocked run degrades to "commit what we already have" in seconds instead of
# grinding for over an hour.
#
# This gate only decides whether a phase STARTS. It cannot interrupt one that is
# already running, so every phase must also be able to stop itself: the budget
# is handed to each via -MaxMinutes ($script:PhaseBudgetMin) and each honours it
# between items. Without that the gate is much weaker than it looks - on
# 2026-10-06 a reports batch started with 22 minutes of budget, took 63, and ran
# 30 minutes into the protected window.
function FetchStep([string]$name, [scriptblock]$cmd) {
  if ($script:MojBlocked) { Skip-Phase $name 'MoJ is blocking (detected earlier this run)'; return }

  $budget = Get-FetchBudgetMinutes
  if ($budget -lt 1) {
    $a = Get-AmmanNow
    $when = if ($null -eq $a) { 'Amman time unavailable' } else { $a.ToString('HH:mm') + ' Amman' }
    Skip-Phase $name "no-run window ($when)"
    return
  }

  # One failed probe is not proof of a block. MoJ's front end returns timeouts
  # and short bodies on its own, and this single call decides whether EVERY
  # remaining fetch phase is abandoned - a decision the run cannot walk back.
  # Confirm it once before paying that price.
  if (-not (Test-MojServing)) {
    Start-Sleep -Seconds 20
    if (-not (Test-MojServing)) {
      $script:MojBlocked = $true
      Skip-Phase $name 'MoJ is serving captchas - abandoning all remaining fetch phases'
      return
    }
  }

  $script:PhaseBudgetMin = $budget
  $script:InFetchStep = $true
  try { Step $name $cmd } finally { $script:InFetchStep = $false }
}

# Start fresh log header
$start = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
Set-Content -Path $Log -Value "===== Overnight run started $start =====" -Encoding UTF8

# Phase order note (changed 2026-10-05): the scrape used to run THIRD, behind
# two enrichment passes. MoJ blocks us well before a run finishes, so whatever
# requests we get before the wall went to image and report enrichment while the
# scrape - the only phase that refreshes endDate, bids and new listings - got
# whatever was left, usually nothing. The scrape now goes first.
#
# Running it first also removes the old double enrichment pass: the scrape
# backfills caseId, which report enrichment needs, so a single pass afterwards
# sees the fresh caseIds and there is nothing left for a second pass to catch.

# Phase 1: fresh full scrape - new listings, refreshed endDate/bids, caseId backfill.
# The 15-minute cap is the second half of the fix. Even in 'scrape' mode the
# scrape must not spend the whole budget: a run that hammers MoJ for 47 minutes
# is what trips the anti-bot in the first place, and phases 5-8 still have to
# follow. Fifteen minutes is enough for the listing delta; a full backfill is a
# deliberate local run, not a nightly one.
#
# Min() is safe here: PhaseBudgetMin is only assigned after FetchStep has
# already rejected a budget below 1, so scrape.ps1's "<= 0 means no limit"
# sentinel cannot reach it. Phase 2 below relies on the same guarantee.
if ($RunScrapePhase) {
  FetchStep 'Phase 1: full scrape (new listings + backfill caseId)' {
    & $Shell -ExecutionPolicy Bypass -File (Join-Path $Root 'scrape.ps1') -Full -MaxMinutes ([Math]::Min(15, $script:PhaseBudgetMin))
  }
}

# Phase 2: per-lot permalinks. MoJ's AuctionInfo.aspx?token=<perLotToken> is a
# real single-auction page, reachable only by replaying the listing's
# LinkButton2 postback. The token is deterministic, so one harvest per lot is
# enough and repeat runs only pay for lots added since.
#
# Moved ahead of the other enrichment on 2026-10-06, because running last made
# it the first thing starved when MoJ blocked us mid-run: permalink coverage on
# active lots had fallen to 5% (30 of 649). That cured this phase and killed the
# two behind it, which is why the order is now rotated rather than ranked - a
# fixed order only ever decides WHICH phase starves.
#
# The cap stays TIGHT (150 lots, ~5 min) rather than the 500 it had when it ran
# last. Under rotation the front slot is shared, so a phase holding the front
# should take a useful slice and then leave budget for the two behind it; a big
# slice would just reproduce the starvation it is in the rotation to avoid.
#
# Phase 3 is expert reports, now with caseIds the scrape backfilled this run.
# Phase 4 is images for active listings, including everything the scrape just
# found.
#
# The phase NUMBERS below are identifiers, not an execution order: they drive
# the short tags in the commit message and stay stable so the run history keeps
# meaning the same thing. The execution order is rotated per run, so no phase
# is permanently last and therefore permanently starved.
if ($RunEnrichPhases) {
  $EnrichPhases = @(
    @{ Name = 'Phase 2: harvest per-lot MoJ permalinks (active)'
       Cmd  = { & $Shell -ExecutionPolicy Bypass -File (Join-Path $Root 'enrich_links.ps1')   -MaxLots 150 -DelayMs 900 -MaxMinutes ([Math]::Min(8, $script:PhaseBudgetMin)) } },
    @{ Name = 'Phase 3: enrich reports (active)'
       Cmd  = { & $Shell -ExecutionPolicy Bypass -File (Join-Path $Root 'enrich_reports.ps1') -ActiveOnly -MaxItems 2000 -DelayMs 1200 -MaxMinutes $script:PhaseBudgetMin } },
    @{ Name = 'Phase 4: enrich images (active)'
       Cmd  = { & $Shell -ExecutionPolicy Bypass -File (Join-Path $Root 'enrich_images.ps1')  -ActiveOnly -MaxItems 2000 -DelayMs 400  -MaxMinutes $script:PhaseBudgetMin } }
  )

  # Rotate by a whole number of places. Built with an explicit loop because
  # PowerShell's range operator counts DOWN when the end is below the start, so
  # the obvious $a[0..($offset-1)] silently reverses the list at offset 0.
  $rot     = Get-EnrichRotation
  $offset  = $rot % $EnrichPhases.Count
  $ordered = @()
  for ($i = 0; $i -lt $EnrichPhases.Count; $i++) {
    $ordered += $EnrichPhases[($offset + $i) % $EnrichPhases.Count]
  }

  $orderMsg = "[info] enrichment order this run: " + (($ordered | ForEach-Object { Get-PhaseTag $_.Name }) -join ' -> ')
  Add-Content -Path $Log -Value $orderMsg -Encoding UTF8
  Write-Host $orderMsg -ForegroundColor Cyan

  # Let MoJ settle between phases that actually fetched.
  #
  # The pattern this addresses, seen on every recent enrich run: a phase
  # completes normally, and the very next phase's probe - same URL, same
  # method, same IP, seconds later - comes back refused. That is the shape of
  # a rate limit that has not decayed yet, not of a ban: a banned runner would
  # fail the FIRST probe too. The phases behind the leader are arriving too
  # soon rather than being unwelcome.
  #
  # Only after a phase that genuinely reached MoJ. There is nothing to decay
  # after a phase that was skipped, and pausing then would burn budget that
  # the phases behind it still need.
  $previousPhaseFetched = $false
  foreach ($p in $ordered) {
    if ($previousPhaseFetched -and -not $script:MojBlocked -and $EnrichCooldownSec -gt 0) {
      # Budget this thin means FetchStep is about to refuse the next phase
      # anyway, so sleeping first would spend the run's last minutes on
      # nothing. The no-run window itself is still enforced by FetchStep after
      # the pause, so a long cooldown can never push a fetch into it.
      $left = Get-FetchBudgetMinutes
      if ($left -ge 2) {
        $msg = "[cooldown] {0}s before {1} - letting MoJ's rate limit decay" -f $EnrichCooldownSec, (Get-PhaseTag $p.Name)
        Add-Content -Path $Log -Value $msg -Encoding UTF8
        Write-Host $msg -ForegroundColor DarkGray
        Start-Sleep -Seconds $EnrichCooldownSec
      } else {
        Write-Host "[cooldown] skipped - too little budget left to spend on it" -ForegroundColor DarkGray
      }
    }

    $before = $script:FetchPhasesRun.Count
    FetchStep $p.Name $p.Cmd
    $previousPhaseFetched = ($script:FetchPhasesRun.Count -gt $before)
  }

  # Advance even when every phase was skipped, so a blocked run still hands the
  # front slot to a different phase next time instead of retrying the same one.
  Save-EnrichRotation ($rot + 1)
}  # end $RunEnrichPhases

# Phase 5: aradi.io parcel polygons (fetched server-side, embedded so the
# browser doesn't have to hit aradi's no-CORS /api/plot endpoint at all).
# NOT a FetchStep, deliberately. This phase talks to aradi.io, never to MoJ, so
# none of FetchStep's three gates apply to it: the 11:00-17:00 Amman window
# protects MoJ and not aradi, $script:MojBlocked says nothing about aradi's
# availability, and Test-MojServing would hit MoJ for no reason before an
# aradi-only job.
#
# It used to be a FetchStep, and that is why coverage stalled. Measured
# 2026-11-17: 419 of 613 active land and apartment lots had never been offered
# to aradi at all -- no aradiPlot field, not an error -- while aradi itself
# answered every request put to it (zero error statuses anywhere in the
# archive). Any night MoJ was blocking or the window budget was spent, this
# phase was skipped even though it could have run fine.
#
# Its own fixed ceiling, independent of $script:PhaseBudgetMin, so a starved
# MoJ night no longer starves the map.
Step 'Phase 5: enrich aradi polygons (active land rows)' {
  & $Shell -ExecutionPolicy Bypass -File (Join-Path $Root 'enrich_aradi.ps1') -MaxItems 600 -DelayMs 250 -MaxMinutes 20
}

# Phase 6: rebuild summary.json — the landing page (index.html) reads this
# few-KB digest instead of the ~17 MB auctions.json.
Step 'Phase 6: build landing-page summary' {
  & $Shell -ExecutionPolicy Bypass -File (Join-Path $Root 'build_summary.ps1')
}

# Phase 7: resize all images to thumbnails to stay under GitHub Pages limits
Step 'Phase 7: resize images' {
  & $Shell -ExecutionPolicy Bypass -File (Join-Path $Root 'resize_images.ps1')
}

# Phase 7a: delete mirrored reports for auctions that have closed.
#
# Pruning closed lots is what finally got the published site under GitHub
# Pages' 1 GB ceiling (1104 MB -> 542.9 MB on 2026-12-06); compression alone
# left it over the line. That was a one-off, but lots close every day, so
# reports/ drifts back up and this is the recurring form.
#
# It runs BEFORE 7b deliberately: there is no point spending the compression
# budget on a file that is about to be deleted.
#
# prune_reports.py refuses rather than guesses - it keeps any row whose
# reportUrl is missing (deleting would leave no copy at all), keeps any
# endDate it cannot parse, and aborts on an implausibly large batch. See its
# docstring, and test_prune_reports.py for the cases that pin those down.
#
# --include-unreferenced also sweeps files no row points at any more, but only
# when their row is closed AND still has a reportUrl, so an active row that
# transiently lost its pdfPath keeps its file.
#
# Non-fatal, like 7b: no python just means reports/ stays large.
Step 'Phase 7a: prune reports for closed auctions' {
  $py = Get-Command python -ErrorAction SilentlyContinue
  if (-not $py) {
    Write-Host "python not found - skipping report prune." -ForegroundColor Yellow
  } else {
    & $py.Source (Join-Path $Root 'prune_reports.py') `
        --dir (Join-Path $Root 'reports') `
        --data (Join-Path $Root 'auctions.json') `
        --include-unreferenced
  }
}

# Phase 7b: shrink the mirrored expert-report PDFs, for the same reason
# Phase 7 shrinks images. MoJ serves these reports as scanned pages encoded
# losslessly (Indexed/DeviceRGB + FlateDecode), which is how reports/ reached
# 1.36 GB on its own - against GitHub Pages' documented 1 GB ceiling for a
# published site.
#
# The script is conservative by design: it skips small files, which this
# encoding already handles well, and keeps a rewrite only when the result is
# genuinely smaller. Compressed files are tagged in their PDF metadata, so
# repeated runs skip them instead of stacking JPEG generation loss.
#
# Both failure modes are non-fatal. Python or PyMuPDF missing just means the
# PDFs stay large; it must never cost us the publish.
Step 'Phase 7b: compress report PDFs' {
  $py = Get-Command python -ErrorAction SilentlyContinue
  if (-not $py) {
    Write-Host "python not found - skipping report compression." -ForegroundColor Yellow
  } else {
    & $py.Source (Join-Path $Root 'compress_reports.py') `
        --dir (Join-Path $Root 'reports') --max-minutes 20
  }
}

# Phase 8: commit + push. Wrap git calls in try/catch so the harmless
# LF/CRLF warnings (which PowerShell promotes to fatal errors under
# ErrorActionPreference=Stop) don't kill the publish.
#
# A failed publish is treated as a failure, not a note: it throws, so Step
# records the phase as errored instead of counting it as clean work.
Step 'Phase 8: commit + push' {
  Set-Location $Root
  $ErrorActionPreference = 'Continue'

  # Stamp `lastRunAt` on auctions.json BEFORE staging so the dashboard knows
  # when this orchestrator actually ran. (Unlike `scrapedAt`, which only
  # updates when scrape.ps1 reaches its final Save-All — meaning a captcha
  # or zero-new-items run leaves it stale.)
  try {
    $json = Get-Content (Join-Path $Root 'auctions.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $json | Add-Member -MemberType NoteProperty -Name 'lastRunAt' -Value $stamp -Force
    $out = $json | ConvertTo-Json -Depth 12
    [System.IO.File]::WriteAllText((Join-Path $Root 'auctions.json'), $out, [System.Text.UTF8Encoding]::new($false))
    [System.IO.File]::WriteAllText((Join-Path $Root 'auctions.js'),   "window.AUCTION_DATA = $out;", [System.Text.UTF8Encoding]::new($false))
  } catch { Write-Host "lastRunAt stamp note: $($_.Exception.Message)" }

  try {
    & git add auctions.js auctions.json summary.json images reports dashboard.html index.html enrich_images.ps1 enrich_reports.ps1 enrich_aradi.ps1 enrich_links.ps1 lib_io.ps1 test_lib_io.ps1 manual_locations.js manual_locations.json test_manual_locations.mjs test_enrich_rotation.ps1 test_phase8_push.ps1 build_summary.ps1 resize_images.ps1 compress_reports.py prune_reports.py test_prune_reports.py overnight_run.ps1 probe_report.ps1 2>&1 | Out-String | Write-Host
  } catch { Write-Host "git add note: $($_.Exception.Message)" }
  $status = (& git status --porcelain 2>$null) -join "`n"
  if (-not $status) { Write-Host "nothing to commit"; return }
  $ts  = (Get-Date).ToString('yyyy-MM-dd HH:mm')
  # No Co-Authored-By trailer. These commits are the scheduled job's own work,
  # and the house rule is that commit messages carry no attribution lines.
  # Do not re-add one: this runs nightly, so a trailer here reaches every
  # commit the project makes.
  # Subject names the MoJ phases that actually ran, because those are the ones
  # that change the data; a run with none is a local rebuild and says so. The
  # body records every phase either way, with the reason for each skip, so the
  # log explains itself without needing the run's console output.
  if ($script:FetchPhasesRun.Count -gt 0) {
    $subject = "Overnight: {0} ({1})" -f (($script:FetchPhasesRun | Select-Object -Unique) -join ' + '), $ts
  } else {
    $subject = "Overnight: local rebuild, no MoJ phases ran ($ts)"
  }

  $bodyLines = @()
  if ($script:PhasesRun.Count -gt 0) {
    $bodyLines += "ran:     " + (($script:PhasesRun | Select-Object -Unique) -join ', ')
  } else {
    $bodyLines += "ran:     nothing"
  }
  if ($script:PhasesSkipped.Count -gt 0) {
    $bodyLines += "skipped: " + ($script:PhasesSkipped -join '; ')
  }
  # A phase this mode does not own was not skipped - it belongs to the other
  # job. Recording that keeps the body honest without inventing a skip reason.
  if ($Mode -ne 'all') {
    $owns = if ($Mode -eq 'scrape') { 'phase 1' } else { 'phases 2-4' }
    $bodyLines += "mode:    $Mode (this job owns $owns; the rest is the other workflow's)"
  }

  $committed = $false
  try {
    # Not $args: that is an automatic variable, and this runs inside a
    # scriptblock where it already means the block's own arguments.
    $gitArgs = @('commit', '-m', $subject)
    foreach ($line in $bodyLines) { $gitArgs += @('-m', $line) }
    & git @gitArgs 2>&1 | Out-String | Write-Host
    $committed = ($LASTEXITCODE -eq 0)
  } catch { Write-Host "git commit note: $($_.Exception.Message)" }

  if (-not $committed) {
    Write-Host '::error::Phase 8: git commit failed - this run has nothing to publish.'
    throw 'Phase 8: git commit failed'
  }

  # Publish, replaying onto origin/main if something landed there first.
  #
  # This matters more than it looks. The runner checks out fresh for every job
  # (actions/checkout, fetch-depth 1), so a commit that does not reach origin is
  # destroyed at job teardown - the work is not "still sitting locally", it is
  # gone. The old code pushed once and swallowed the result into a log note, so
  # that loss was silent AND the run still reported the phase as clean work.
  #
  # daily-scrape.yml and enrich.yml share the 'moj-pipeline' concurrency group,
  # so those two cannot overlap. live-bids.yml is in a group of its own and
  # pushes live_bids.json every five minutes, so it can land between this job's
  # checkout and this push. A rejected push is therefore an expected event, not
  # a fault: it just needs replaying on top of whatever arrived.
  #
  # FETCH_HEAD rather than origin/main, because the checkout is shallow and this
  # avoids depending on a remote-tracking ref a depth-1 clone need not maintain
  # the way a full clone does. autoStash covers tracked-but-unstaged files -
  # live_bids.json is tracked and is deliberately never staged here, so a
  # concurrent tracker leaves exactly that shape behind.
  $pushed = $false
  for ($attempt = 1; $attempt -le 3; $attempt++) {
    & git push origin main 2>&1 | Out-String | Write-Host
    if ($LASTEXITCODE -eq 0) { $pushed = $true; break }
    if ($attempt -eq 3) { break }

    Write-Host "push rejected (attempt $attempt of 3) - replaying onto origin/main"
    & git fetch origin main 2>&1 | Out-String | Write-Host
    if ($LASTEXITCODE -ne 0) { Start-Sleep -Seconds 5; continue }

    & git -c rebase.autoStash=true rebase FETCH_HEAD 2>&1 | Out-String | Write-Host
    if ($LASTEXITCODE -ne 0) {
      # Leave the tree clean. A half-finished rebase poisons every git command
      # after it, and nothing here can resolve a conflict in generated data
      # safely - auctions.json is a single 100k-line blob, so "take theirs" and
      # "take ours" both silently discard a whole run's work.
      & git rebase --abort 2>&1 | Out-String | Write-Host
      Write-Host '::error::Phase 8: rebase onto origin/main conflicted - this run was NOT published.'
      break
    }
    Start-Sleep -Seconds 5
  }

  if (-not $pushed) {
    Write-Host '::error::Phase 8: push to origin/main FAILED - this run is NOT published and its work is lost when the job ends.'
    throw 'Phase 8: push to origin/main failed'
  }
  Write-Host "published: $subject"
}

$end = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
$done = "`n===== Overnight run finished $end ====="
Add-Content -Path $Log -Value $done -Encoding UTF8
Write-Host $done -ForegroundColor Green

# Print summary stats
$data = Get-Content (Join-Path $Root 'auctions.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$tot     = $data.auctions.Count
$withImg = ($data.auctions | Where-Object { $_.image -and $_.image -ne '' }).Count
$withRpt = ($data.auctions | Where-Object { $_.reportUrl -and $_.reportUrl -ne '' }).Count
$nowMs = [DateTimeOffset]::Now.ToUnixTimeMilliseconds()
$active = $data.auctions | Where-Object {
  if (-not $_.endDate) { return $true }
  try { ([DateTimeOffset]::new([DateTime]::Parse([string]$_.endDate)).ToUnixTimeMilliseconds() -gt $nowMs) }
  catch { $true }
}
$summary = @"
--- Summary ---
  Total auctions:       $tot
  Active listings:      $($active.Count)
  Active with image:    $((($active | Where-Object { $_.image -and $_.image -ne '' })).Count)
  Active with report:   $((($active | Where-Object { $_.reportUrl -and $_.reportUrl -ne '' })).Count)
  Total with image:     $withImg
  Total with report:    $withRpt
"@
Add-Content -Path $Log -Value $summary -Encoding UTF8
Write-Host $summary
