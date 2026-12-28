#!/usr/bin/env python3
"""AI介绍 批量重写管线。

对 `.plbackup`（SwiftData 的 SQLite store）里的 `ZBOOK.ZBOOKINTRODUCTION` 做
「存档 → 清空 → 分批 → 合并校验 → 写回 → checkpoint → 导出」的一条流水线。

绝不改动原始备份文件：所有操作都在 work 副本上做，original 副本只用于最终比对。
用法见 .claude/skills/ai-book-intro/SKILL.md。
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import sqlite3
import sys
from contextlib import closing
from dataclasses import dataclass
from pathlib import Path

# Core Data 的时间戳纪元是 2001-01-01，Unix 纪元是 1970-01-01
CORE_DATA_EPOCH_OFFSET = 978_307_200

# 豆瓣简介作为原料的截断上限：写一段 900 字的介绍用不到更多，
# 而库里最长的有 7158 字，全塞进批次文件会让 agent 输入无谓膨胀。
DOUBAN_INTRO_CAP = 2500

# 分轨门槛：豆瓣简介少于这个字数视为「缺料」，需要联网查证
TRACK_A_MIN_DOUBAN = 50

BATCH_SIZE_TRACK_A = 25
BATCH_SIZE_TRACK_B = 10

# 工作区。默认在 /tmp，但**跑长批前务必换到持久目录** ——
# 2026-08-31 死机重启后 /private/tmp 被系统清空，40 批约 1000 段稿件全丢，
# tmutil 无快照可救（/tmp 不在 Time Machine 范围），而 agent 只回报统计数字、
# 正文从不进上下文，所以稿件一丢就没有任何副本。
#     PL_AI_INTRO_WORKDIR=~/pl-ai-intro python3 tools/ai_intro/pipeline.py status
WORKDIR = Path(os.environ.get("PL_AI_INTRO_WORKDIR", "/tmp/pl-ai-intro")).expanduser()


# --------------------------------------------------------------------------- #
# 基础设施
# --------------------------------------------------------------------------- #


def connect(db: Path, *, readonly: bool = False) -> sqlite3.Connection:
    uri = db.resolve().as_uri() + ("?mode=ro" if readonly else "?mode=rw")
    conn = sqlite3.connect(uri, uri=True)
    conn.row_factory = sqlite3.Row
    return conn


def publish_year(raw: float | None) -> int | None:
    """Core Data TIMESTAMP → 公历年份。

    库里有脏数据（实测有一条换算出公元 20208 年），超出合理区间的一律当作没有年份 ——
    宁可导语段不写年份，也不能把假年份喂给 agent 当事实。
    """
    if raw is None:
        return None
    import datetime

    try:
        ts = float(raw) + CORE_DATA_EPOCH_OFFSET
        year = datetime.datetime.fromtimestamp(ts, datetime.timezone.utc).year
    except (ValueError, OverflowError, OSError):
        return None
    return year if 1000 <= year <= datetime.date.today().year + 1 else None


def batch_path(kind: str, batch_id: str) -> Path:
    return WORKDIR / kind / f"batch_{batch_id}.json"


def write_json(path: Path, payload: object) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")


# --------------------------------------------------------------------------- #
# 1. archive —— 把现有 AI介绍 存档，迁移出错时的唯一退路
# --------------------------------------------------------------------------- #


def cmd_archive(args: argparse.Namespace) -> int:
    conn = connect(args.db, readonly=True)
    rows = conn.execute(
        """
        SELECT Z_PK, ZTITLE, ZAUTHOR, ZPUBLISHER, ZISBN, ZWEREADBOOKID, ZBOOKINTRODUCTION
        FROM ZBOOK
        WHERE ZBOOKINTRODUCTION IS NOT NULL AND ZBOOKINTRODUCTION <> ''
        ORDER BY Z_PK
        """
    ).fetchall()
    conn.close()

    records = [
        {
            "pk": r["Z_PK"],
            "title": r["ZTITLE"],
            "author": r["ZAUTHOR"],
            "publisher": r["ZPUBLISHER"],
            "isbn": r["ZISBN"],
            "weread_id": r["ZWEREADBOOKID"],
            "intro": r["ZBOOKINTRODUCTION"],
        }
        for r in rows
    ]
    write_json(args.out_json, records)
    _write_intro_xlsx(args.out_xlsx, records, sheet_title="旧AI介绍存档")
    print(f"存档 {len(records)} 条 → {args.out_json}")
    print(f"存档 {len(records)} 条 → {args.out_xlsx}")
    return 0


# --------------------------------------------------------------------------- #
# 2. clear —— 清空字段，并验证真的清空了
# --------------------------------------------------------------------------- #


def cmd_clear(args: argparse.Namespace) -> int:
    conn = connect(args.db)
    before = conn.execute(
        "SELECT COUNT(*) FROM ZBOOK WHERE ZBOOKINTRODUCTION IS NOT NULL AND ZBOOKINTRODUCTION <> ''"
    ).fetchone()[0]
    conn.execute("UPDATE ZBOOK SET ZBOOKINTRODUCTION = NULL")
    conn.commit()
    after = conn.execute(
        "SELECT COUNT(*) FROM ZBOOK WHERE ZBOOKINTRODUCTION IS NOT NULL AND ZBOOKINTRODUCTION <> ''"
    ).fetchone()[0]
    conn.close()

    print(f"清空前 {before} 条，清空后 {after} 条")
    if after != 0:
        print("清空未生效，中止", file=sys.stderr)
        return 1
    return 0


# --------------------------------------------------------------------------- #
# 3. export-batches —— 按轨道切批，产出 agent 的输入文件
# --------------------------------------------------------------------------- #


@dataclass
class BookRow:
    pk: int
    title: str
    author: str
    publisher: str | None
    year: int | None
    isbn: str | None
    book_type: str | None
    douban_intro: str
    author_intro: str
    store_uuid: str | None

    @property
    def track(self) -> str:
        return "A" if len(self.douban_intro) >= TRACK_A_MIN_DOUBAN else "B"

    def to_payload(self) -> dict:
        intro = self.douban_intro
        truncated = len(intro) > DOUBAN_INTRO_CAP
        payload = {
            "pk": self.pk,
            "title": self.title,
            "author": self.author,
            "publisher": self.publisher or None,
            "year": self.year,
            "isbn": self.isbn or None,
            "book_type": self.book_type or None,
            "store_uuid": self.store_uuid,
            "douban_intro": intro[:DOUBAN_INTRO_CAP],
            "author_intro": self.author_intro[:DOUBAN_INTRO_CAP],
        }
        if truncated:
            payload["douban_intro_truncated"] = True
        return payload


def store_uuid(conn: sqlite3.Connection) -> str | None:
    has_metadata = conn.execute(
        "SELECT 1 FROM sqlite_master WHERE name='Z_METADATA' AND type='table'"
    ).fetchone()
    if has_metadata:
        row = conn.execute("SELECT Z_UUID FROM Z_METADATA LIMIT 1").fetchone()
        return row[0] if row else None
    return None


def load_books(db: Path, *, only_empty: bool) -> list[BookRow]:
    conn = connect(db, readonly=True)
    source_uuid = store_uuid(conn)
    where = ""
    if only_empty:
        where = "WHERE ZBOOKINTRODUCTION IS NULL OR ZBOOKINTRODUCTION = ''"
    rows = conn.execute(
        f"""
        SELECT Z_PK, ZTITLE, ZAUTHOR, ZPUBLISHER, ZPUBLISHDATE, ZISBN, ZBOOKTYPE,
               ZBOOKDESCRIPTION, ZAUTHORDESCRIPTION
        FROM ZBOOK {where} ORDER BY Z_PK
        """
    ).fetchall()
    conn.close()
    return [
        BookRow(
            pk=r["Z_PK"],
            title=r["ZTITLE"] or "",
            author=r["ZAUTHOR"] or "",
            publisher=r["ZPUBLISHER"],
            year=publish_year(r["ZPUBLISHDATE"]),
            isbn=r["ZISBN"],
            book_type=r["ZBOOKTYPE"],
            douban_intro=(r["ZBOOKDESCRIPTION"] or "").strip(),
            author_intro=(r["ZAUTHORDESCRIPTION"] or "").strip(),
            store_uuid=source_uuid,
        )
        for r in rows
    ]


def chunk(items: list, size: int) -> list[list]:
    return [items[i : i + size] for i in range(0, len(items), size)]


def cmd_export_batches(args: argparse.Namespace) -> int:
    books = load_books(args.db, only_empty=args.only_empty)
    track_a = [b for b in books if b.track == "A"]
    track_b = [b for b in books if b.track == "B"]

    batches: list[tuple[str, list[BookRow]]] = []
    for group in chunk(track_a, BATCH_SIZE_TRACK_A):
        batches.append(("A", group))
    for group in chunk(track_b, BATCH_SIZE_TRACK_B):
        batches.append(("B", group))

    manifest = []
    for index, (track, group) in enumerate(batches, start=1):
        batch_id = f"{index:03d}"
        write_json(
            batch_path("in", batch_id),
            {
                "batch_id": batch_id,
                "track": track,
                "books": [b.to_payload() for b in group],
            },
        )
        manifest.append({"batch_id": batch_id, "track": track, "count": len(group)})

    write_json(WORKDIR / "manifest.json", manifest)
    print(f"共 {len(books)} 本：track A {len(track_a)} 本、track B {len(track_b)} 本")
    print(f"切成 {len(batches)} 批 → {WORKDIR / 'in'}")
    print(f"清单 → {WORKDIR / 'manifest.json'}")
    return 0


# --------------------------------------------------------------------------- #
# 4. merge —— 收集 agent 输出、逐条校验、产出待写回集合与失败清单
# --------------------------------------------------------------------------- #


def cmd_merge(args: argparse.Namespace) -> int:
    sys.path.insert(0, str(Path(__file__).parent))
    # 延迟导入，让前几步不依赖它
    from validate import duplicate_pks, normalize_indent, validate_intro

    merged = WORKDIR / "merged.json"
    # A previous successful run must not remain publishable after this one fails.
    merged.unlink(missing_ok=True)
    manifest = json.loads((WORKDIR / "manifest.json").read_text(encoding="utf-8"))
    inputs = {
        m["batch_id"]: json.loads(
            batch_path("in", m["batch_id"]).read_text(encoding="utf-8")
        )
        for m in manifest
    }

    accepted: list[dict] = []
    insufficient: list[dict] = []
    rejected: list[dict] = []
    missing_batches: list[str] = []

    for m in manifest:
        batch_id = m["batch_id"]
        out_path = batch_path("out", batch_id)
        if not out_path.exists():
            missing_batches.append(batch_id)
            continue
        try:
            payload = json.loads(out_path.read_text(encoding="utf-8"))
        except json.JSONDecodeError as exc:
            rejected.append(
                {"batch_id": batch_id, "pk": None, "reasons": [f"JSON 解析失败: {exc}"]}
            )
            missing_batches.append(batch_id)
            continue

        if payload.get("batch_id") != batch_id:
            rejected.append({"batch_id": batch_id, "pk": None, "reasons": ["输出批次编号不一致"]})
            continue
        by_pk = {b["pk"]: b for b in inputs[batch_id]["books"]}
        results_in_batch = payload.get("results", [])
        for dupe_pk in duplicate_pks(
            r.get("pk") for r in results_in_batch if r.get("pk") is not None
        ):
            rejected.append(
                {
                    "batch_id": batch_id,
                    "pk": dupe_pk,
                    "title": by_pk.get(dupe_pk, {}).get("title", ""),
                    "reasons": ["同一个 pk 写了多段（并发撞车），需删到只剩一段"],
                }
            )
        seen: set[int] = set()
        for result in results_in_batch:
            pk = result.get("pk")
            source = by_pk.get(pk)
            if source is None:
                rejected.append(
                    {"batch_id": batch_id, "pk": pk, "reasons": ["pk 不在该批次输入里"]}
                )
                continue
            seen.add(pk)
            if result.get("title") != source["title"]:
                rejected.append({"batch_id": batch_id, "pk": pk, "reasons": ["输出书名与批次输入不一致"]})
                continue
            if result.get("status") == "insufficient_data":
                insufficient.append(
                    {
                        "batch_id": batch_id,
                        "pk": pk,
                        "title": source["title"],
                        "note": result.get("note", ""),
                    }
                )
                continue

            reasons = validate_intro(
                result.get("intro", ""),
                title=source["title"],
                douban_intro=source.get("douban_intro", ""),
            )
            if reasons:
                rejected.append(
                    {
                        "batch_id": batch_id,
                        "pk": pk,
                        "title": source["title"],
                        "reasons": reasons,
                    }
                )
            else:
                # 缩进统一成标杆样板的半角空格：agent 可能用全角/多空格/tab，
                # 2904 条里混着几种缩进在详情页上很难看
                accepted.append(
                    {
                        "pk": pk,
                        **{key: source[key] for key in WRITE_IDENTITY if key in source},
                        "store_uuid": source.get("store_uuid"),
                        "intro": normalize_indent(result["intro"]),
                    }
                )

        for pk in sorted(set(by_pk) - seen):
            rejected.append(
                {
                    "batch_id": batch_id,
                    "pk": pk,
                    "title": by_pk[pk]["title"],
                    "reasons": ["agent 输出里漏了这本"],
                }
            )

    write_json(
        WORKDIR / "merge_report.json",
        {
            "accepted": len(accepted),
            "insufficient": insufficient,
            "rejected": rejected,
            "missing_batches": missing_batches,
        },
    )

    print(f"通过 {len(accepted)} 条")
    print(f"资料不足留空 {len(insufficient)} 条")
    print(f"打回 {len(rejected)} 条")
    if missing_batches:
        print(f"缺输出的批次 {len(missing_batches)} 个: {', '.join(missing_batches)}")
    if rejected or missing_batches:
        print("合并未完成，请按 merge_report.json 修订后重试", file=sys.stderr)
        return 1
    staging = merged.with_suffix(".tmp")
    write_json(staging, accepted)
    staging.replace(merged)
    print(f"→ {merged} / {WORKDIR / 'merge_report.json'}")
    return 0


# --------------------------------------------------------------------------- #
# 3b. status —— 一眼看全局进度（跑上百批时反复要看）
# --------------------------------------------------------------------------- #


def cmd_status(args: argparse.Namespace) -> int:
    sys.path.insert(0, str(Path(__file__).parent))
    from validate import (
        PLAGIARISM_RUN,
        char_count,
        longest_common_run,
        strip_for_compare,
        title_mismatch,
        validate_intro,
    )

    # 「贴线」审计区间：红线内但仍可能是照搬。实测有 agent 靠删一个字
    # （`所能产生`→`所产生`、插入一个`都`）把 40+ 压到 30+ 蒙过红线。
    # 但 30–39 也确实有不可回避的合理残留 —— 机构专名并列、书名加版次、
    # 带引号的具名引文。所以只列出来供抽查，不打回。
    near_floor = 30

    manifest = json.loads((WORKDIR / "manifest.json").read_text(encoding="utf-8"))

    done_batches = 0
    total_books = sum(m["count"] for m in manifest)
    drafted = validated = rejected = 0
    lengths: list[int] = []
    problems: list[str] = []
    mismatches: list[str] = []
    near_line: list[str] = []
    # 「资料不足」留空是契约里的合法结果（ingest-text / merge 都这么认）。
    # 早先 status 对空正文跑 validate_intro，把它们混进「待修（硬打回）」，
    # 同一份稿件三个命令给出三种结论，跑批时会误判进度。
    insufficient_rows: list[str] = []

    for m in manifest:
        batch_id, expected = m["batch_id"], m["count"]
        draft = WORKDIR / "text" / f"batch_{batch_id}.txt"
        out = batch_path("out", batch_id)

        n_draft = 0
        if draft.exists():
            n_draft = len(parse_text_draft(draft.read_text(encoding="utf-8")))
        drafted += n_draft

        if not out.exists():
            if n_draft and args.verbose:
                print(
                    f"  batch_{batch_id} ({m['track']}): 稿件 {n_draft}/{expected}，未 ingest"
                )
            continue

        src = {
            b["pk"]: b
            for b in json.loads(batch_path("in", batch_id).read_text(encoding="utf-8"))[
                "books"
            ]
        }
        results = json.loads(out.read_text(encoding="utf-8"))["results"]
        bad = 0
        skipped = 0
        for r in results:
            book = src.get(r["pk"], {})
            if r.get("status") == "insufficient_data":
                skipped += 1
                insufficient_rows.append(
                    f"  batch_{batch_id} pk={r['pk']} {book.get('title', '?')[:16]}"
                )
                continue
            reasons = validate_intro(
                r.get("intro", ""),
                title=book.get("title", ""),
                douban_intro=book.get("douban_intro", ""),
            )
            lengths.append(char_count(r.get("intro", "")))
            if reasons:
                bad += 1
                problems.append(
                    f"  batch_{batch_id} pk={r['pk']} {book.get('title', '?')[:16]}: "
                    f"{'; '.join(reasons)[:100]}"
                )
            note = title_mismatch(
                book.get("title", ""), r.get("intro", "").split("\n")[0]
            )
            if note:
                mismatches.append(f"  batch_{batch_id} pk={r['pk']}: {note}")

            douban = book.get("douban_intro", "")
            if douban and r.get("intro"):
                run = longest_common_run(
                    strip_for_compare(r["intro"]), strip_for_compare(douban)
                )
                if near_floor <= run < PLAGIARISM_RUN:
                    near_line.append(
                        f"  batch_{batch_id} pk={r['pk']} "
                        f"{book.get('title', '?')[:16]}: 重合 {run} 字"
                    )
        validated += len(results) - bad - skipped
        rejected += bad
        if len(results) == expected and bad == 0:
            done_batches += 1
        elif args.verbose:
            print(
                f"  batch_{batch_id} ({m['track']}): {len(results)}/{expected} 段，打回 {bad}"
            )

    print(f"批次   {done_batches}/{len(manifest)} 批完成且全通过")
    print(
        f"藏书   {validated}/{total_books} 本已通过校验（打回 {rejected}，稿件累计 {drafted} 段）"
    )
    if lengths:
        print(
            f"字数   最短 {min(lengths)}，最长 {max(lengths)}，"
            f"平均 {sum(lengths) // len(lengths)}（标杆样板 694）"
        )
    if insufficient_rows:
        print(
            f"\n资料不足留空 {len(insufficient_rows)} 条（契约认可的合法结果，不是待修）:"
        )
        for line in insufficient_rows[: args.limit]:
            print(line)
        if len(insufficient_rows) > args.limit:
            print(f"  …另有 {len(insufficient_rows) - args.limit} 条")
    if problems:
        print(f"\n待修 {len(problems)} 条（硬打回）:")
        for line in problems[: args.limit]:
            print(line)
        if len(problems) > args.limit:
            print(f"  …另有 {len(problems) - args.limit} 条，加 --limit 看更多")
    if near_line:
        print(
            f"\n贴线待抽查 {len(near_line)} 条"
            f"（重合 {near_floor}–{PLAGIARISM_RUN - 1} 字，不打回）:"
        )
        for line in near_line[: args.limit]:
            print(line)
        if len(near_line) > args.limit:
            print(f"  …另有 {len(near_line) - args.limit} 条，加 --limit 看更多")
    if mismatches:
        print(
            f"\n待人工确认 {len(mismatches)} 条（书名对不上，多为繁简/中译名，不打回）:"
        )
        for line in mismatches[: args.limit]:
            print(line)
        if len(mismatches) > args.limit:
            print(f"  …另有 {len(mismatches) - args.limit} 条，加 --limit 看更多")
    return 0


# --------------------------------------------------------------------------- #
# 4b. ingest-text —— 把纯文本稿转成 out/batch_NNN.json
# --------------------------------------------------------------------------- #

# 纯文本稿的分隔行：`### <pk>`
PK_HEADER = re.compile(r"^###\s+(\d+)\s*$")


def parse_text_draft(text: str) -> list[dict]:
    """解析 `### <pk>` 分隔的纯文本稿。

    直接手写 JSON 要为每段正文转义几十个 \\n，既费 token 又容易写坏；
    纯文本稿由脚本转 JSON，转义交给 json.dumps。
    """
    entries: list[dict] = []
    pk: int | None = None
    buffer: list[str] = []

    def flush() -> None:
        if pk is None:
            return
        body = "\n".join(buffer).strip("\n")
        if body:
            entries.append({"pk": pk, "intro": body})

    for line in text.split("\n"):
        match = PK_HEADER.match(line)
        if match:
            flush()
            pk = int(match.group(1))
            buffer = []
        elif pk is not None:
            buffer.append(line)
    flush()
    return entries


def cmd_ingest_text(args: argparse.Namespace) -> int:
    """转 JSON **并当场校验**。

    agent 的自检循环就跑这一条命令，所以质量闸门必须长在这里 —— 实测：
    自发跑过校验器的两个批次 0 打回，没跑的三个批次出了 9 条抄袭。
    只报"缺几段"不报"哪段不合格"，等于把问题推到事后返工。
    """
    sys.path.insert(0, str(Path(__file__).parent))
    from validate import duplicate_pks, title_mismatch, validate_intro

    batch_id = args.batch_id
    draft = args.draft or (WORKDIR / "text" / f"batch_{batch_id}.txt")
    source = json.loads(batch_path("in", batch_id).read_text(encoding="utf-8"))
    books = {b["pk"]: b for b in source["books"]}

    entries = parse_text_draft(draft.read_text(encoding="utf-8"))
    seen = {e["pk"] for e in entries}

    from validate import is_insufficient

    results = [
        {
            "pk": e["pk"],
            "title": books.get(e["pk"], {}).get("title", ""),
            "status": "insufficient_data" if is_insufficient(e["intro"]) else "ok",
            "intro": "" if is_insufficient(e["intro"]) else e["intro"],
            **({"note": e["intro"].strip()} if is_insufficient(e["intro"]) else {}),
        }
        for e in entries
    ]
    write_json(batch_path("out", batch_id), {"batch_id": batch_id, "results": results})

    missing = sorted(set(books) - seen)
    extra = sorted(seen - set(books))
    dupes = duplicate_pks(e["pk"] for e in entries)
    print(f"批次 {batch_id}: 输入 {len(books)} 本，稿件 {len(entries)} 段")
    if missing:
        print(f"缺 {len(missing)} 段: {missing}")
    if extra:
        print(f"多出（pk 不在该批次）: {extra}")
    if dupes:
        print(f"重复 {len(dupes)} 个 pk（同一本写了多段，要删到只剩一段）: {dupes}")
        print("  多半是两个 agent 并发写了同一份稿件。merge 会让后写的那份静默覆盖，")
        print("  所以必须在这一步修掉，别指望下游发现。")

    problems: list[str] = []
    insufficient = 0
    for r in results:
        if r["status"] == "insufficient_data":
            insufficient += 1
            continue
        book = books.get(r["pk"], {})
        for reason in validate_intro(
            r["intro"],
            title=book.get("title", ""),
            douban_intro=book.get("douban_intro", ""),
        ):
            problems.append(f"  pk={r['pk']} {book.get('title', '?')[:20]}: {reason}")

    if insufficient:
        print(f"其中 {insufficient} 段标为「资料不足」留空（track B 的合法结果）")

    if problems:
        print(f"\n不合格 {len(problems)} 条，必须改掉:")
        for line in problems:
            print(line)
        print("\n提示：「与豆瓣简介连续重合 N 字」= 抄了原料里的句子，把那一条重写；")
        print("     「篇幅过短」= 把该段补到 700 字以上。改完再跑本命令。")
    else:
        print("校验：全部合格")

    for r in results:
        note = title_mismatch(
            books.get(r["pk"], {}).get("title", ""), r["intro"].split("\n")[0]
        )
        if note:
            print(f"（供参考，不必改）pk={r['pk']}: {note}")

    return 0 if not missing and not extra and not problems and not dupes else 1


# --------------------------------------------------------------------------- #
# 5. write-db —— 按主键精确写回
# --------------------------------------------------------------------------- #


WRITE_IDENTITY = {
    "title": "ZTITLE", "author": "ZAUTHOR", "isbn": "ZISBN", "publisher": "ZPUBLISHER",
    "weread_id": "ZWEREADBOOKID", "book_type": "ZBOOKTYPE",
}


def legacy_inputs(directory: Path) -> dict:
    """Resolve older title-only merged rows against the input from that same run."""
    manifest = json.loads((directory / "manifest.json").read_text(encoding="utf-8"))
    books = {}
    for item in manifest:
        batch_id = item["batch_id"]
        if not re.fullmatch(r"[0-9]+", batch_id):
            raise ValueError("批次编号无效")
        batch = json.loads((directory / "in" / f"batch_{batch_id}.json").read_text(encoding="utf-8"))
        if batch["batch_id"] != batch_id or len(batch["books"]) != item["count"]:
            raise ValueError("输入批次与清单不一致")
        for book in batch["books"]:
            if book["pk"] in books:
                raise ValueError("输入批次有重复主键")
            books[book["pk"]] = book
    return books


def cmd_write_db(args: argparse.Namespace) -> int:
    try:
        records = json.loads(args.merged.read_text(encoding="utf-8"))
        if not isinstance(records, list):
            raise ValueError("合并文件格式无效")
        inputs = legacy_inputs(args.merged.parent) if any("author" not in r for r in records) else {}
        with closing(connect(args.db)) as conn, conn:
            conn.execute("BEGIN IMMEDIATE")
            source_uuid = store_uuid(conn)
            updates = []
            seen = set()
            for record in records:
                pk = record["pk"]
                if type(pk) is not int or pk in seen or not isinstance(record["intro"], str):
                    raise ValueError("主键重复或记录格式无效")
                seen.add(pk)
                identity = record if "author" in record else inputs[pk]
                if not identity.get("title") or identity["title"] != record["title"] or "author" not in identity:
                    raise ValueError(f"主键 {pk} 缺少可核对的书目身份")
                if identity.get("store_uuid") and identity["store_uuid"] != source_uuid:
                    raise ValueError("数据库标识与生成批次时不同")
                columns = [WRITE_IDENTITY[key] for key in WRITE_IDENTITY if key in identity]
                row = conn.execute(
                    f"SELECT {', '.join(columns)} FROM ZBOOK WHERE Z_PK = ?", (pk,)
                ).fetchone()
                if row is None or any((row[col] or "") != (identity[key] or "")
                                      for key, col in WRITE_IDENTITY.items() if key in identity):
                    raise ValueError(f"主键 {pk} 的书目与输入不一致")
                updates.append((record["intro"], pk))
            written = conn.executemany("UPDATE ZBOOK SET ZBOOKINTRODUCTION=? WHERE Z_PK=?", updates)
            if written.rowcount != len(updates):
                raise ValueError("写入行数与批次不符")
    except (OSError, sqlite3.Error, ValueError, TypeError, KeyError) as exc:
        print(f"写回已取消：{exc}", file=sys.stderr)
        return 1
    print(f"写回 {len(updates)} 行")
    return 0

# --------------------------------------------------------------------------- #
# 6. checkpoint —— 把 WAL 并回主文件，保证成品是自包含单文件
# --------------------------------------------------------------------------- #


def cmd_checkpoint(args: argparse.Namespace) -> int:
    conn = connect(args.db)
    mode = conn.execute("PRAGMA journal_mode").fetchone()[0]
    conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    conn.commit()
    conn.close()

    removed = []
    for suffix in ("-wal", "-shm"):
        sidecar = Path(str(args.db) + suffix)
        if sidecar.exists():
            size = sidecar.stat().st_size
            if size > 0 and suffix == "-wal":
                print(f"{sidecar.name} 仍有 {size} 字节未并入，中止", file=sys.stderr)
                return 1
            sidecar.unlink()
            removed.append(sidecar.name)

    print(f"journal_mode={mode}，checkpoint 完成，清掉边车: {removed or '无'}")
    return 0


# --------------------------------------------------------------------------- #
# 7. export-xlsx —— 给用户下载的成品表
# --------------------------------------------------------------------------- #


def _write_intro_xlsx(path: Path, records: list[dict], *, sheet_title: str) -> None:
    from openpyxl import Workbook
    from openpyxl.styles import Alignment, Font

    wb = Workbook()
    ws = wb.active
    ws.title = sheet_title
    # 前 5 个表头必须与 ExcelImportExportService.parseIntroductionEntries 读的列名完全一致，
    # 否则 App 的「导入 AI介绍」认不出来
    headers = ["书名", "作者", "出版社", "ISBN", "微信读书ID", "AI介绍", "字数"]
    ws.append(headers)
    for cell in ws[1]:
        cell.font = Font(bold=True)

    for row_number, record in enumerate(records, start=2):
        intro = record.get("intro") or ""
        ws.append(
            [
                record.get("title") or "",
                record.get("author") or "",
                record.get("publisher") or "",
                record.get("isbn") or "",
                record.get("weread_id") or "",
                intro,
                len(intro),
            ]
        )

        for column in range(1, 7):
            ws.cell(row_number, column).data_type = "s"

    widths = {"A": 32, "B": 20, "C": 22, "D": 18, "E": 14, "F": 100, "G": 8}
    for column, width in widths.items():
        ws.column_dimensions[column].width = width
    for row in ws.iter_rows(min_row=2, min_col=6, max_col=6):
        for cell in row:
            cell.alignment = Alignment(wrap_text=True, vertical="top")
    ws.freeze_panes = "A2"

    path.parent.mkdir(parents=True, exist_ok=True)
    wb.save(path)


def cmd_export_xlsx(args: argparse.Namespace) -> int:
    conn = connect(args.db, readonly=True)
    rows = conn.execute(
        """
        SELECT ZTITLE, ZAUTHOR, ZPUBLISHER, ZISBN, ZWEREADBOOKID, ZBOOKINTRODUCTION
        FROM ZBOOK ORDER BY Z_PK
        """
    ).fetchall()
    conn.close()

    records = [
        {
            "title": r["ZTITLE"],
            "author": r["ZAUTHOR"],
            "publisher": r["ZPUBLISHER"],
            "isbn": r["ZISBN"],
            "weread_id": r["ZWEREADBOOKID"],
            "intro": r["ZBOOKINTRODUCTION"] or "",
        }
        for r in rows
    ]
    if args.skip_empty:
        records = [r for r in records if r["intro"]]

    _write_intro_xlsx(args.out, records, sheet_title="AI介绍")
    print(f"导出 {len(records)} 行 → {args.out}")
    return 0


# --------------------------------------------------------------------------- #
# 8. verify —— 证明只有 AI介绍 变了，别的字段一个都没动
# --------------------------------------------------------------------------- #


def sql_identifier(name: str) -> str:
    return '"' + name.replace('"', '""') + '"'


def library_differences(conn: sqlite3.Connection) -> list[str]:
    def schema(database: str) -> list[tuple]:
        return [tuple(r) for r in conn.execute(
            f"SELECT type, name, tbl_name, sql FROM {database}.sqlite_schema "
            "WHERE name NOT GLOB 'sqlite_*' ORDER BY type, name"
        )]

    original = schema("orig")
    if schema("main") != original:
        return ["书库结构不同"]
    differences = []
    for kind, name, _, _ in original:
        if kind != "table":
            continue
        columns = [r["name"] for r in conn.execute("SELECT name FROM pragma_table_info(?)", (name,))
                   if not (name == "ZBOOK" and r["name"] == "ZBOOKINTRODUCTION")]
        fields = ", ".join(sql_identifier(c) for c in columns)
        table = sql_identifier(name)

        def values(database: str) -> str:
            # Some relationship tables have no primary key. Preserve repeated rows too.
            return f"SELECT {fields}, count(*) FROM {database}.{table} GROUP BY {fields}"

        different = any(conn.execute(
            f"SELECT 1 FROM ({values(first)} EXCEPT {values(second)}) LIMIT 1"
        ).fetchone() for first, second in [("main", "orig"), ("orig", "main")])
        if different:
            differences.append(f"{name} 有简介之外的数据变更")
    return differences


def cmd_verify(args: argparse.Namespace) -> int:
    # 只读打开 WAL 库也可能创建边车，因此先检查成品原本的状态。
    failures = []
    for suffix in ("-wal", "-shm"):
        sidecar = Path(str(args.db) + suffix)
        if sidecar.exists() and sidecar.stat().st_size > 0:
            failures.append(f"成品旁残留非空边车 {sidecar.name}，请先运行 checkpoint")
    try:
        with closing(connect(args.db, readonly=True)) as conn:
            conn.execute("ATTACH DATABASE ? AS orig", (args.original.resolve().as_uri() + "?mode=ro",))
            conn.execute("BEGIN")
            failures.extend(library_differences(conn))
            changed = conn.execute(
                "SELECT count(*) FROM main.ZBOOK w JOIN orig.ZBOOK o USING(Z_PK) "
                "WHERE w.ZBOOKINTRODUCTION IS NOT o.ZBOOKINTRODUCTION"
            ).fetchone()[0]
            print(f"ZBOOKINTRODUCTION 变更 {changed} 行")
    except (sqlite3.Error, OSError) as exc:
        failures.append(str(exc))
    if failures:
        print("校验失败：" + "；".join(failures), file=sys.stderr)
        return 1
    print("校验通过：业务表只有 AI介绍 可以不同，无边车残留")
    return 0


# --------------------------------------------------------------------------- #
# 9. publish —— 复制成品到 iCloud 目录
# --------------------------------------------------------------------------- #


def cmd_publish(args: argparse.Namespace) -> int:
    args.dest.mkdir(parents=True, exist_ok=True)
    for source in args.files:
        target = args.dest / source.name
        shutil.copy2(source, target)
        size = os.path.getsize(target) / 1_048_576
        print(f"{target}  ({size:.1f} MB)")
    return 0


# --------------------------------------------------------------------------- #


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    work = WORKDIR / "work.sqlite"

    p = sub.add_parser("archive", help="导出现有 AI介绍 存档")
    p.add_argument("--db", type=Path, default=work)
    p.add_argument(
        "--out-json", type=Path, default=WORKDIR / "archive" / "old_intros.json"
    )
    p.add_argument(
        "--out-xlsx", type=Path, default=WORKDIR / "archive" / "旧AI介绍_存档.xlsx"
    )
    p.set_defaults(func=cmd_archive)

    p = sub.add_parser("clear", help="清空 ZBOOKINTRODUCTION")
    p.add_argument("--db", type=Path, default=work)
    p.set_defaults(func=cmd_clear)

    p = sub.add_parser("export-batches", help="切批产出 agent 输入")
    p.add_argument("--db", type=Path, default=work)
    p.add_argument(
        "--only-empty",
        action="store_true",
        help="只处理 AI介绍 为空的书（增量补新书用）",
    )
    p.set_defaults(func=cmd_export_batches)

    p = sub.add_parser("status", help="一眼看全局进度与待修条目")
    p.add_argument(
        "-v", "--verbose", action="store_true", help="逐批列出未完成/有打回的批次"
    )
    p.add_argument(
        "--limit", type=int, default=15, help="最多列出多少条待修（默认 15）"
    )
    p.set_defaults(func=cmd_status)

    p = sub.add_parser(
        "ingest-text", help="把 `### <pk>` 分隔的纯文本稿转成 out/batch_NNN.json"
    )
    p.add_argument("batch_id")
    p.add_argument("--draft", type=Path, default=None)
    p.set_defaults(func=cmd_ingest_text)

    p = sub.add_parser("merge", help="收集校验 agent 输出")
    p.set_defaults(func=cmd_merge)

    p = sub.add_parser("write-db", help="按主键写回数据库")
    p.add_argument("--db", type=Path, default=work)
    p.add_argument("--merged", type=Path, default=WORKDIR / "merged.json")
    p.set_defaults(func=cmd_write_db)

    p = sub.add_parser("checkpoint", help="WAL 并回主文件并清边车")
    p.add_argument("--db", type=Path, default=work)
    p.set_defaults(func=cmd_checkpoint)

    p = sub.add_parser("export-xlsx", help="导出成品 xlsx")
    p.add_argument("--db", type=Path, default=work)
    p.add_argument("--out", type=Path, default=WORKDIR / "AI介绍.xlsx")
    p.add_argument("--skip-empty", action="store_true", help="不导出 AI介绍 为空的行")
    p.set_defaults(func=cmd_export_xlsx)

    p = sub.add_parser("verify", help="与原始库比对，证明只有 AI介绍 变了")
    p.add_argument("--db", type=Path, default=work)
    p.add_argument("--original", type=Path, default=WORKDIR / "original.sqlite")
    p.set_defaults(func=cmd_verify)

    p = sub.add_parser("publish", help="复制成品到 iCloud 目录")
    p.add_argument("files", type=Path, nargs="+")
    p.add_argument("--dest", type=Path, required=True)
    p.set_defaults(func=cmd_publish)

    args = parser.parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
