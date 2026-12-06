#!/usr/bin/env python
"""Delete mirrored expert-report PDFs for auctions that have closed.

WHY THIS EXISTS
---------------
MoJ serves expert reports as losslessly-encoded scans, so reports/ grows
without bound. compress_reports.py cut it from 1363.9 MB to 699.6 MB, but
that still left the published site at 1104 MB - over GitHub Pages' documented
1 GB ceiling. Pruning closed lots took it to 542.9 MB.

That was a one-off cleanup. Live lots close every day, so reports/ drifts back
up; this script is the recurring form, wired in as Phase 7a of
overnight_run.ps1 (before 7b, so the compression budget is never spent on a
file that is about to be deleted).

WHAT "CLOSED" MEANS HERE
------------------------
endDate is in the past, by more than --grace-days.

The dashboard's own rule is broader - it ALSO hides rows that dropped out of
the MoJ listing for 7+ days, even with a future endDate
(dashboard.html:1205, build_summary.ps1:40-46). This script deliberately does
NOT prune on that second condition. A row with a future deadline that has gone
stale is ambiguous: it may be re-announced, or MoJ's listing may simply have
been flaky. Deleting on a guess, unattended, every night, is how an archive
quietly disappears. Deadline-passed is the unambiguous half, and it accounts
for essentially all of the size (in the 2026-12-06 prune: 1636 of 1637 files,
540.4 of 540.6 MB - the stale-but-future case was a single 0.2 MB file).

SAFETY RULES, all of which exist because this runs unattended
-------------------------------------------------------------
1. Never delete a mirror that is a row's ONLY copy. A file is removed only
   when its row carries a reportUrl, which dashboard.html:1380 falls back to
   once pdfPath is gone. No reportUrl means the file stays, forever if need be.
2. Never guess a date. An endDate that does not parse means "not closed", so
   the file is kept. A format change upstream makes this script do nothing,
   rather than something wrong.
3. Abort on an implausibly large deletion (--max-delete-pct), but only once
   the batch is also bigger than --always-allow. Steady state is a handful of
   newly-closed lots per run; wiping most of reports/ in one night means
   something upstream broke - a bad endDate format, a truncated auctions.json
   - and the right response is to stop and leave a message, not to proceed
   efficiently. The absolute floor matters as much as the percentage: once
   reports/ is small, a few genuinely-closed lots are a large FRACTION of it,
   and a percentage-only cap would refuse every run forever and silently stop
   pruning. Percentage catches the catastrophe; the floor keeps the ordinary
   case working.
4. Unreferenced files (on disk, pointed at by no row) are only touched with
   --include-unreferenced, and even then only when their row exists, is
   closed, and has a reportUrl. An ACTIVE row that transiently lost its
   pdfPath keeps its file.

This only rewrites auctions.json and auctions.js. Phase 8 re-serialises both
through pwsh afterwards, which is what normalises the formatting; running this
standalone leaves them in Python's format, which is equivalent but produces a
large one-off diff.

Exit code is 0 unless the arguments themselves are wrong. A refusal to prune
is a normal outcome, not a failure, and must never cost the publish.
"""

import argparse
import datetime as dt
import glob
import io
import json
import os
import sys

# Jordan is UTC+3 year round - no DST since 2022.
AMMAN = dt.timezone(dt.timedelta(hours=3))
END_FMT = "%Y-%m-%d %H:%M:%S"


def parse_end(value):
    """Return an aware datetime, or None if it cannot be parsed.

    None means "treat as not closed". Never raise: a single malformed row
    must not stop the phase, and must not be guessed at either.
    """
    if not value:
        return None
    try:
        return dt.datetime.strptime(str(value), END_FMT).replace(tzinfo=AMMAN)
    except (ValueError, TypeError):
        return None


def is_closed(row, cutoff):
    end = parse_end(row.get("endDate"))
    return end is not None and end <= cutoff


def has_fallback(row):
    return bool(str(row.get("reportUrl") or "").strip())


def collect(data, reports_dir, cutoff, include_unreferenced, base):
    """Return (targets, kept_no_fallback, unreferenced_kept).

    targets is a list of (path, row_or_None). pdfPath is stored relative to
    the data file ("reports/123.pdf"), so it is resolved against `base`
    rather than the process's working directory - the orchestrator does not
    guarantee which directory it invokes us from.
    """
    rows = data.get("auctions") or []
    targets = []
    kept_no_fallback = 0

    referenced = set()
    for row in rows:
        pdf = row.get("pdfPath")
        if not pdf:
            continue
        referenced.add(os.path.basename(str(pdf)))
        if not is_closed(row, cutoff):
            continue
        if not has_fallback(row):
            kept_no_fallback += 1
            continue
        targets.append((os.path.join(base, str(pdf)), row))

    unreferenced_kept = 0
    if include_unreferenced:
        by_id = {str(r.get("id")): r for r in rows}
        for path in glob.glob(os.path.join(reports_dir, "*.pdf")):
            name = os.path.basename(path)
            if name in referenced:
                continue
            row = by_id.get(os.path.splitext(name)[0])
            # Only an orphan belonging to a closed row with a fallback. An
            # active row that lost its pdfPath keeps its file.
            if row and is_closed(row, cutoff) and has_fallback(row):
                targets.append((path.replace(os.sep, "/"), None))
            else:
                unreferenced_kept += 1

    return targets, kept_no_fallback, unreferenced_kept


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--dir", default="reports")
    ap.add_argument("--data", default="auctions.json")
    ap.add_argument("--grace-days", type=float, default=0.0,
                    help="wait this long after endDate before pruning")
    ap.add_argument("--max-delete-pct", type=float, default=50.0,
                    help="refuse to run if it would delete more than this "
                         "percentage of the PDFs on disk (only applies once "
                         "the batch exceeds --always-allow)")
    ap.add_argument("--always-allow", type=int, default=50,
                    help="batches this size or smaller are never refused, so "
                         "a small reports/ cannot deadlock the prune")
    ap.add_argument("--include-unreferenced", action="store_true",
                    help="also remove files no row points at (closed rows only)")
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()

    if not os.path.isdir(args.dir):
        print("prune: %s is not a directory - nothing to do." % args.dir)
        return 0
    if not os.path.isfile(args.data):
        print("prune: %s not found - nothing to do." % args.data)
        return 0

    with io.open(args.data, encoding="utf-8") as fh:
        data = json.load(fh)

    cutoff = dt.datetime.now(AMMAN) - dt.timedelta(days=args.grace_days)
    base = os.path.dirname(os.path.abspath(args.data))
    on_disk = len(glob.glob(os.path.join(args.dir, "*.pdf")))
    targets, kept_no_fallback, unref_kept = collect(
        data, args.dir, cutoff, args.include_unreferenced, base)

    print("Pruning reports closed on or before %s (grace %.3g days)"
          % (cutoff.strftime("%Y-%m-%d %H:%M"), args.grace_days))
    print("  PDFs on disk        : %d" % on_disk)
    print("  eligible to delete  : %d" % len(targets))
    if kept_no_fallback:
        print("  kept, no reportUrl  : %d  (deleting would leave no copy)"
              % kept_no_fallback)
    if args.include_unreferenced and unref_kept:
        print("  unreferenced kept   : %d  (row active, missing, or no URL)"
              % unref_kept)

    if not targets:
        print("  nothing to prune.")
        return 0

    # Safeguard 3. A normal run clears a handful of newly-closed lots; a run
    # that wants most of the directory has been handed bad data. The floor
    # keeps a small reports/ from refusing every ordinary run forever.
    pct = (100.0 * len(targets) / on_disk) if on_disk else 0.0
    if len(targets) > args.always_allow and pct > args.max_delete_pct:
        print("  REFUSING: %d files is %.1f%% of reports/, over the %.1f%% cap."
              % (len(targets), pct, args.max_delete_pct))
        print("  Nothing deleted. Find out why so many rows look closed at once,")
        print("  then re-run by hand with a higher --max-delete-pct if it is real.")
        return 0

    freed = deleted = missing = 0
    for path, row in targets:
        if os.path.exists(path):
            size = os.path.getsize(path)
            if not args.dry_run:
                try:
                    os.remove(path)
                except OSError as exc:
                    print("  could not delete %s: %s" % (path, exc))
                    continue
            freed += size
            deleted += 1
        else:
            missing += 1
        if row is not None and not args.dry_run:
            row.pop("pdfPath", None)

    verb = "would delete" if args.dry_run else "deleted"
    print("  %s            : %d files, %.1f MB" % (verb, deleted, freed / 1048576.0))
    if missing:
        print("  already absent      : %d" % missing)

    if args.dry_run:
        print("  dry run - %s untouched." % args.data)
        return 0

    # Both files, so a standalone run cannot leave auctions.js pointing at
    # PDFs that no longer exist. Phase 8 re-serialises these through pwsh.
    payload = json.dumps(data, ensure_ascii=False, indent=2)
    for path, text in ((args.data, payload),
                       (os.path.join(os.path.dirname(args.data) or ".",
                                     "auctions.js"),
                        "window.AUCTION_DATA = %s;" % payload)):
        tmp = path + ".prune-tmp"
        with io.open(tmp, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(text)
        os.replace(tmp, path)
    print("  rewrote %s and auctions.js" % os.path.basename(args.data))
    return 0


if __name__ == "__main__":
    sys.exit(main())
