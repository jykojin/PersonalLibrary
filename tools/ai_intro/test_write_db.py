"""Synthetic work copies exercise the offline pipeline at its command boundaries."""
import sqlite3
from argparse import Namespace
from contextlib import closing

import pytest
from openpyxl import load_workbook

import pipeline


@pytest.fixture
def work(tmp_path):
    db = tmp_path / "work.plbackup"
    with closing(sqlite3.connect(db)) as conn:
        conn.execute("""CREATE TABLE ZBOOK (
            Z_PK INTEGER PRIMARY KEY, ZTITLE TEXT, ZAUTHOR TEXT, ZISBN TEXT,
            ZPUBLISHER TEXT, ZWEREADBOOKID TEXT, ZBOOKTYPE TEXT, ZBOOKINTRODUCTION TEXT)""")
        conn.executemany("INSERT INTO ZBOOK VALUES (?,?,?,?,?,?,?,?)", [
            (1, "样本甲", "作者甲", "sample-isbn", "出版甲", None, "paper", "旧甲"),
            (2, "样本乙", "作者乙", None, None, None, "ebook", "旧乙"),
        ])
        conn.commit()
    first = dict(pk=1, title="样本甲", author="作者甲", isbn="sample-isbn", intro="新甲")
    second = dict(pk=2, title="样本乙", author="作者乙", isbn=None, intro="新乙")
    return Namespace(db=db, merged=tmp_path / "merged.json"), [first, second]


def intros(db):
    with closing(sqlite3.connect(db)) as conn:
        return [row[0] for row in conn.execute("SELECT ZBOOKINTRODUCTION FROM ZBOOK ORDER BY Z_PK")]


@pytest.mark.parametrize("invalid", [dict(pk=99), dict(title="其他书"), dict(author="其他作者"),
                                      dict(isbn="other-isbn"), dict(pk=1, title="样本甲", author="作者甲",
                                                                     isbn="sample-isbn")])
def test_failed_write_keeps_all_original_values(work, invalid):
    args, rows = work
    rows[1].update(invalid)
    pipeline.write_json(args.merged, rows)
    assert pipeline.cmd_write_db(args) == 1
    assert intros(args.db) == ["旧甲", "旧乙"]


def test_valid_write_commits_entire_batch(work):
    args, rows = work
    pipeline.write_json(args.merged, rows)
    assert pipeline.cmd_write_db(args) == 0
    assert intros(args.db) == ["新甲", "新乙"]


def test_legacy_merge_requires_matching_original_batch(work):
    args, rows = work
    pipeline.write_json(args.merged, [{k: r[k] for k in ("pk", "title", "intro")} for r in rows])
    assert pipeline.cmd_write_db(args) == 1
    assert intros(args.db) == ["旧甲", "旧乙"]
    parent = args.merged.parent
    pipeline.write_json(parent / "manifest.json", [{"batch_id": "001", "count": 2}])
    pipeline.write_json(parent / "in/batch_001.json", {"batch_id": "001", "books": rows})
    assert pipeline.cmd_write_db(args) == 0
    assert intros(args.db) == ["新甲", "新乙"]


def test_export_preserves_formula_like_title_as_text(work, tmp_path):
    args, _ = work
    with closing(sqlite3.connect(args.db)) as conn:
        conn.execute("UPDATE ZBOOK SET ZTITLE='=sample' WHERE Z_PK=1")
        conn.commit()
    path = tmp_path / "export.xlsx"
    assert pipeline.cmd_export_xlsx(Namespace(db=args.db, out=path, skip_empty=False)) == 0
    workbook = load_workbook(path)
    cell = workbook.active["A2"]
    assert (cell.value, cell.data_type) == ("=sample", "s")
    workbook.close()


@pytest.mark.parametrize("incorrect", ["different_title", "missing_title", "missing_batch"])
def test_mixed_batch_output_is_excluded_before_write(tmp_path, monkeypatch, incorrect):
    import validate

    # 此用例只核对批次身份，正文质量由独立验证器的测试覆盖。
    monkeypatch.setattr(validate, "validate_intro", lambda *args, **kwargs: [])
    sample_intro = "合成的书目简介"

    monkeypatch.setattr(pipeline, "WORKDIR", tmp_path)
    pipeline.write_json(tmp_path / "manifest.json", [{"batch_id": "001", "count": 1}])
    source = dict(pk=1, title="样本原书", author="样本作者", isbn=None)
    pipeline.write_json(tmp_path / "in/batch_001.json", {"batch_id": "001", "books": [source]})
    row = dict(pk=1, title="另一册样本", status="ok", intro=sample_intro)
    output = tmp_path / "out/batch_001.json"
    payload = {"batch_id": "001", "results": [row]}
    if incorrect == "missing_title":
        del row["title"]
    elif incorrect == "missing_batch":
        row["title"] = source["title"]
        del payload["batch_id"]
    pipeline.write_json(output, payload)
    pipeline.cmd_merge(Namespace())
    assert pipeline.json.loads((tmp_path / "merged.json").read_text()) == []
    row["title"] = source["title"]
    pipeline.write_json(output, {"batch_id": "001", "results": [row]})
    pipeline.cmd_merge(Namespace())
    accepted, = pipeline.json.loads((tmp_path / "merged.json").read_text())
    assert accepted["author"] == source["author"]
    assert accepted["intro"] == sample_intro


def test_store_identity_prevents_writing_another_copy_with_identical_books(work):
    args, rows = work
    with closing(sqlite3.connect(args.db)) as conn:
        conn.execute("CREATE TABLE Z_METADATA(Z_UUID TEXT)")
        conn.execute("INSERT INTO Z_METADATA VALUES ('store-B')")
        conn.commit()
    for row in rows:
        row["store_uuid"] = "store-A"
    pipeline.write_json(args.merged, rows)
    assert pipeline.cmd_write_db(args) == 1
    assert intros(args.db) == ["旧甲", "旧乙"]
