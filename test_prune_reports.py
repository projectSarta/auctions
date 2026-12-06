"""Tests for prune_reports.py.

This script deletes files unattended, every night, with no human watching the
output. The cases that matter are the ones where it must REFUSE to delete:
a row with no fallback link, a date it cannot parse, an implausibly large
batch. Those are what these tests pin down.

Run: python -m pytest test_prune_reports.py -q
"""

import datetime as dt
import io
import json
import os
import subprocess
import sys

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                      "prune_reports.py")
AMMAN = dt.timezone(dt.timedelta(hours=3))
URL = "https://example.test/report?token=SYNTHETIC"


def stamp(days_from_now):
    d = dt.datetime.now(AMMAN) + dt.timedelta(days=days_from_now)
    return d.strftime("%Y-%m-%d %H:%M:%S")


def build(tmp_path, rows, extra_files=()):
    """Write a synthetic auctions.json plus the reports/ files it names."""
    reports = tmp_path / "reports"
    reports.mkdir()
    for row in rows:
        if row.get("pdfPath"):
            (tmp_path / row["pdfPath"]).write_bytes(b"%PDF-1.4 synthetic\n")
    for name in extra_files:
        (reports / name).write_bytes(b"%PDF-1.4 synthetic orphan\n")
    path = tmp_path / "auctions.json"
    with io.open(str(path), "w", encoding="utf-8") as fh:
        json.dump({"auctions": rows}, fh, ensure_ascii=False)
    return path, reports


def run(tmp_path, *args):
    cmd = [sys.executable, SCRIPT,
           "--dir", str(tmp_path / "reports"),
           "--data", str(tmp_path / "auctions.json")] + list(args)
    env = dict(os.environ, PYTHONIOENCODING="utf-8")
    p = subprocess.run(cmd, capture_output=True, text=True, env=env)
    assert p.returncode == 0, p.stdout + p.stderr
    return p.stdout


def load(path):
    with io.open(str(path), encoding="utf-8") as fh:
        return json.load(fh)


def test_deletes_closed_row_with_fallback(tmp_path):
    rows = [{"id": 1, "pdfPath": "reports/1.pdf",
             "reportUrl": URL, "endDate": stamp(-5)}]
    data_path, reports = build(tmp_path, rows)

    run(tmp_path)

    assert not (reports / "1.pdf").exists()
    assert "pdfPath" not in load(data_path)["auctions"][0]


def test_keeps_closed_row_without_fallback(tmp_path):
    """Deleting this file would leave the row with no report at all."""
    rows = [{"id": 2, "pdfPath": "reports/2.pdf",
             "reportUrl": "", "endDate": stamp(-5)}]
    data_path, reports = build(tmp_path, rows)

    out = run(tmp_path)

    assert (reports / "2.pdf").exists()
    assert load(data_path)["auctions"][0]["pdfPath"] == "reports/2.pdf"
    assert "no reportUrl" in out


def test_keeps_active_row(tmp_path):
    rows = [{"id": 3, "pdfPath": "reports/3.pdf",
             "reportUrl": URL, "endDate": stamp(+5)}]
    data_path, reports = build(tmp_path, rows)

    run(tmp_path)

    assert (reports / "3.pdf").exists()
    assert load(data_path)["auctions"][0]["pdfPath"] == "reports/3.pdf"


def test_unparseable_date_is_never_treated_as_closed(tmp_path):
    """A format change upstream must make this do nothing, not something wrong."""
    rows = [{"id": 4, "pdfPath": "reports/4.pdf",
             "reportUrl": URL, "endDate": "15/03/2020"},
            {"id": 5, "pdfPath": "reports/5.pdf",
             "reportUrl": URL, "endDate": None}]
    _, reports = build(tmp_path, rows)

    run(tmp_path)

    assert (reports / "4.pdf").exists()
    assert (reports / "5.pdf").exists()


def test_grace_days_defers_a_just_closed_row(tmp_path):
    rows = [{"id": 6, "pdfPath": "reports/6.pdf",
             "reportUrl": URL, "endDate": stamp(-2)}]
    _, reports = build(tmp_path, rows)

    run(tmp_path, "--grace-days", "7")
    assert (reports / "6.pdf").exists()

    run(tmp_path, "--grace-days", "1")
    assert not (reports / "6.pdf").exists()


def test_refuses_an_implausibly_large_batch(tmp_path):
    """Bad upstream data must stop the phase, not get efficiently executed."""
    rows = [{"id": i, "pdfPath": "reports/%d.pdf" % i,
             "reportUrl": URL, "endDate": stamp(-5)} for i in range(200)]
    data_path, reports = build(tmp_path, rows)

    out = run(tmp_path, "--max-delete-pct", "50", "--always-allow", "50")

    assert "REFUSING" in out
    assert len(list(reports.glob("*.pdf"))) == 200
    assert all("pdfPath" in r for r in load(data_path)["auctions"])


def test_small_batch_is_never_refused_however_large_its_share(tmp_path):
    """A percentage-only cap would deadlock once reports/ got small.

    Here every file on disk is closed - 100% of the directory - but the batch
    is below the floor, so the prune must still run.
    """
    rows = [{"id": 20 + i, "pdfPath": "reports/%d.pdf" % (20 + i),
             "reportUrl": URL, "endDate": stamp(-5)} for i in range(3)]
    _, reports = build(tmp_path, rows)

    out = run(tmp_path, "--max-delete-pct", "50", "--always-allow", "50")

    assert "REFUSING" not in out
    assert len(list(reports.glob("*.pdf"))) == 0


def test_dry_run_changes_nothing(tmp_path):
    rows = [{"id": 7, "pdfPath": "reports/7.pdf",
             "reportUrl": URL, "endDate": stamp(-5)}]
    data_path, reports = build(tmp_path, rows)

    out = run(tmp_path, "--dry-run")

    assert "would delete" in out
    assert (reports / "7.pdf").exists()
    assert load(data_path)["auctions"][0]["pdfPath"] == "reports/7.pdf"


def test_unreferenced_needs_the_flag_and_a_closed_row(tmp_path):
    """Orphans of ACTIVE rows stay: the row may have lost pdfPath transiently."""
    rows = [{"id": 8, "reportUrl": URL, "endDate": stamp(-5)},   # closed, orphan
            {"id": 9, "reportUrl": URL, "endDate": stamp(+5)},   # active, orphan
            {"id": 10, "pdfPath": "reports/10.pdf",
             "reportUrl": URL, "endDate": stamp(+5)}]
    build(tmp_path, rows, extra_files=("8.pdf", "9.pdf", "99.pdf"))
    reports = tmp_path / "reports"

    run(tmp_path)
    assert (reports / "8.pdf").exists(), "no flag: orphans untouched"

    run(tmp_path, "--include-unreferenced")
    assert not (reports / "8.pdf").exists(), "closed row's orphan goes"
    assert (reports / "9.pdf").exists(), "active row's orphan stays"
    assert (reports / "99.pdf").exists(), "orphan with no row at all stays"


def test_rewrites_auctions_js_in_step_with_json(tmp_path):
    """A standalone run must not leave auctions.js pointing at deleted files."""
    rows = [{"id": 11, "pdfPath": "reports/11.pdf",
             "reportUrl": URL, "endDate": stamp(-5)}]
    data_path, _ = build(tmp_path, rows)

    run(tmp_path)

    js = (tmp_path / "auctions.js").read_text(encoding="utf-8")
    assert js.startswith("window.AUCTION_DATA = ")
    assert js.rstrip().endswith(";")
    payload = json.loads(js[len("window.AUCTION_DATA = "):].rstrip().rstrip(";"))
    assert "pdfPath" not in payload["auctions"][0]
    assert payload == load(data_path)


def test_missing_inputs_are_not_an_error(tmp_path):
    """A missing reports/ dir must never fail the publish."""
    (tmp_path / "auctions.json").write_text('{"auctions": []}', encoding="utf-8")
    cmd = [sys.executable, SCRIPT,
           "--dir", str(tmp_path / "nope"),
           "--data", str(tmp_path / "auctions.json")]
    p = subprocess.run(cmd, capture_output=True, text=True,
                       env=dict(os.environ, PYTHONIOENCODING="utf-8"))
    assert p.returncode == 0
    assert "nothing to do" in p.stdout
