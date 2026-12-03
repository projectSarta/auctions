#!/usr/bin/env python
"""
Shrink the mirrored expert-report PDFs in reports/.

WHY THIS EXISTS
---------------
MoJ serves these reports as scanned page images encoded as Indexed/DeviceRGB
with FlateDecode - a lossless, PNG-style encoding of what are effectively
photographs. That is the worst possible container for a scan: the 1942 files
mirrored here total 1364 MB, against GitHub Pages' documented 1 GB ceiling for
a published site.

Measured on this corpus (2026-12-03):
  * Lossless repacking (garbage collect + deflate) saves 0%. The files are
    already optimally packed; there is no slack to recover.
  * Re-encoding pages as JPEG makes SMALL files dramatically WORSE - a 78 KB
    file ballooned to 353 KB, because Flate handles indexed-colour scans of
    text far better than JPEG does.
  * It is a large win on big files: the 6 largest dropped to 18% of their
    original size at 110 dpi / quality 60, with Arabic body text and tabulated
    figures still fully legible on inspection.

So this is deliberately NOT a blanket re-encode. Two guards keep it safe:
  1. --min-kb skips files small enough that re-encoding would likely inflate.
  2. The never-worse rule: output is written only if it is at most
     --margin of the original. Otherwise the original is left untouched.

None of these PDFs carry a text layer (every sampled file reported zero
extractable characters), so rasterising destroys no searchable text.

TRADEOFF, STATED PLAINLY
------------------------
This rewrites files that are already committed. Git keeps the old blobs
forever, so .git GROWS while the working tree - which is what GitHub Pages
actually publishes, and what is over the limit - shrinks. Reclaiming the
history would need a destructive rewrite, which this script does not do.

IDEMPOTENCY
-----------
Each rewritten file is tagged in its PDF metadata (producer = TAG). Tagged
files are skipped on later runs, so repeated pipeline runs never recompress
and never stack JPEG generation loss.
"""

import argparse
import os
import sys
import time

TAG = "moj-auctions/compress-v1"


def human(n):
    return "%.1f MB" % (n / 1048576.0) if n >= 1048576 else "%.0f KB" % (n / 1024.0)


def already_tagged(doc):
    try:
        md = doc.metadata or {}
        return TAG in (md.get("producer") or "")
    except Exception:
        return False


def compress_one(fitz, path, dpi, quality, margin, dry_run):
    """Returns (status, original_bytes, new_bytes)."""
    orig = os.path.getsize(path)
    try:
        doc = fitz.open(path)
    except Exception as exc:
        return ("error:%s" % type(exc).__name__, orig, orig)

    try:
        if doc.needs_pass or doc.is_encrypted:
            return ("encrypted", orig, orig)
        if doc.page_count == 0:
            return ("empty", orig, orig)
        if already_tagged(doc):
            return ("skip:tagged", orig, orig)

        out = fitz.open()
        try:
            for page in doc:
                pix = page.get_pixmap(dpi=dpi)
                jpg = pix.tobytes("jpeg", jpg_quality=quality)
                newpage = out.new_page(width=page.rect.width, height=page.rect.height)
                newpage.insert_image(page.rect, stream=jpg)
            out.set_metadata({"producer": TAG})
            blob = out.tobytes(garbage=4, deflate=True)
        finally:
            out.close()
    finally:
        doc.close()

    new = len(blob)
    # Never-worse rule. A rewrite has to earn its place.
    if new > orig * margin:
        return ("kept:not-smaller", orig, orig)
    if dry_run:
        return ("would-shrink", orig, new)

    # Atomic replace so an interrupted run can never leave a truncated PDF.
    tmp = path + ".tmp"
    with open(tmp, "wb") as fh:
        fh.write(blob)
    os.replace(tmp, path)
    return ("shrunk", orig, new)


def main():
    ap = argparse.ArgumentParser(description="Compress mirrored report PDFs.")
    ap.add_argument("--dir", default="reports")
    ap.add_argument("--min-kb", type=int, default=300,
                    help="Skip files smaller than this; re-encoding tends to inflate them.")
    ap.add_argument("--dpi", type=int, default=110)
    ap.add_argument("--quality", type=int, default=60)
    ap.add_argument("--margin", type=float, default=0.85,
                    help="Keep output only if it is at most this fraction of the original.")
    ap.add_argument("--max-minutes", type=float, default=0, help="0 = no limit.")
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()

    try:
        import fitz  # PyMuPDF
    except ImportError:
        print("PyMuPDF (fitz) is not installed - skipping report compression.", file=sys.stderr)
        print("Install it with:  python -m pip install pymupdf", file=sys.stderr)
        return 0  # Non-fatal: the pipeline should not die over an optional optimisation.

    if not os.path.isdir(args.dir):
        print("No %s directory - nothing to do." % args.dir)
        return 0

    files = sorted(
        (os.path.join(args.dir, f) for f in os.listdir(args.dir) if f.lower().endswith(".pdf")),
        key=os.path.getsize, reverse=True)

    threshold = args.min_kb * 1024
    started = time.time()
    counts, before, after, processed = {}, 0, 0, 0

    print("%s %d PDFs in %s/ (min-kb=%d dpi=%d q=%d margin=%.2f)"
          % ("Scanning" if args.dry_run else "Compressing",
             len(files), args.dir, args.min_kb, args.dpi, args.quality, args.margin))

    for path in files:
        size = os.path.getsize(path)
        before += size
        if size < threshold:
            counts["skip:small"] = counts.get("skip:small", 0) + 1
            after += size
            continue
        if args.max_minutes and (time.time() - started) / 60.0 >= args.max_minutes:
            counts["skip:budget"] = counts.get("skip:budget", 0) + 1
            after += size
            continue

        status, o, n = compress_one(fitz, path, args.dpi, args.quality, args.margin, args.dry_run)
        counts[status] = counts.get(status, 0) + 1
        after += n
        processed += 1
        if status in ("shrunk", "would-shrink"):
            if processed <= 10 or processed % 100 == 0:
                print("  %-14s %-18s %9s -> %9s  (%.0f%%)"
                      % (status, os.path.basename(path), human(o), human(n), 100.0 * n / o))
        elif status.startswith("error"):
            print("  %-14s %s" % (status, os.path.basename(path)), file=sys.stderr)

    print()
    for k in sorted(counts):
        print("  %-18s %d" % (k, counts[k]))
    saved = before - after
    print()
    print("  before : %s" % human(before))
    print("  after  : %s" % human(after))
    print("  saved  : %s  (%.0f%%)" % (human(saved), 100.0 * saved / before if before else 0))
    print("  elapsed: %.1f min" % ((time.time() - started) / 60.0))
    if args.dry_run:
        print("\n  DRY RUN - nothing was written.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
