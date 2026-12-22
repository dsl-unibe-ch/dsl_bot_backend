# Copyright (c) 2026, University of Bern, Data Science Lab
"""Download a Langfuse dataset or experiment to a local Excel file.

dataset    one row per item: input, expected_output, metadata.
experiment one row per item: input, output, expected_output, scores
           (value and judge comment) and latency in seconds.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import logging
from typing import TYPE_CHECKING

import pandas as pd
from langfuse import Langfuse

from app.config import settings
from tests.dataset_config import LANGFUSE_DATASETS_DIR, LANGFUSE_EXPERIMENTS_DIR

if TYPE_CHECKING:
    from pathlib import Path

LOGGER = logging.getLogger(__name__)
# The experiments API requires a lower time bound; this one covers everything.
EARLIEST = dt.datetime(2020, 1, 1, tzinfo=dt.UTC)
PAGE_SIZE = 100
EXCEL_CELL_LIMIT = 32_000  # Excel refuses cells longer than 32,767 characters.


def _client() -> Langfuse:
    return Langfuse(
        public_key=settings.LANGFUSE_PUBLIC_KEY,
        secret_key=settings.LANGFUSE_API_KEY,
        base_url=settings.LANGFUSE_HOST,
        tracing_enabled=False,
    )


def _parse(value: object) -> object:
    """Experiment items return input/output as JSON strings; decode them."""
    if isinstance(value, str):
        try:
            return json.loads(value)
        except json.JSONDecodeError:
            return value
    return value


def _cell(value: object) -> object:
    """Make a value fit one Excel cell: lists as JSON text, long text cut."""
    if isinstance(value, (list, dict)):
        value = json.dumps(value, ensure_ascii=False, default=str)
    if isinstance(value, str) and len(value) > EXCEL_CELL_LIMIT:
        value = value[:EXCEL_CELL_LIMIT] + " …[truncated]"
    return value


def _write_xlsx(rows: list[dict], path: Path) -> None:
    """One row per item; nested fields become columns (input.question, ...)."""
    df = pd.json_normalize(rows).map(_cell)
    # Reading order: id, question, expected answer, bot answer, then the rest.
    first = ("id", "input.", "expected_output.", "output.")
    df = df[
        sorted(
            df.columns,
            key=lambda c: next(
                (i for i, p in enumerate(first) if c == p or c.startswith(p)),
                len(first),
            ),
        )
    ]
    path.parent.mkdir(parents=True, exist_ok=True)
    df.to_excel(path, index=False)
    LOGGER.info("Wrote %d rows to %s", len(df), path)


def download_dataset(client: Langfuse, name: str) -> list[dict]:
    """Return all items of a dataset."""
    rows, page = [], 1
    while True:
        response = client.api.dataset_items.list(
            dataset_name=name, page=page, limit=PAGE_SIZE
        )
        rows += [
            {
                "id": item.id,
                "input": item.input,
                "expected_output": item.expected_output,
                "metadata": item.metadata,
            }
            for item in response.data
        ]
        if page >= response.meta.total_pages:
            return rows
        page += 1


def _score_details(client: Langfuse, score_ids: list[str]) -> dict[str, object]:
    """Fetch scores by ID; the experiment items API omits the judge comment."""
    details = {}
    for start in range(0, len(score_ids), PAGE_SIZE):
        chunk = score_ids[start : start + PAGE_SIZE]
        response = client.api.scores.get_many(
            id=",".join(chunk), fields="details", limit=PAGE_SIZE
        )
        details.update({score.id: score for score in response.data})
    return details


def download_experiment(client: Langfuse, name: str) -> list[dict]:
    """Return all items of an experiment, i.e. one run of a dataset."""
    items, cursor = [], None
    while True:
        response = client.api.experiments.list_items(
            from_start_time=EARLIEST,
            experiment_name=name,
            fields="core,io,scores",
            limit=PAGE_SIZE,
            cursor=cursor,
        )
        items += response.data
        cursor = response.meta.cursor if response.meta else None
        if not cursor or not response.data:
            break
    if not items:
        msg = f"No experiment named {name!r} found."
        raise SystemExit(msg)

    scores = _score_details(client, [s.id for i in items for s in i.scores or []])
    rows = []
    for item in items:
        row = {
            "input": _parse(item.input),
            "expected_output": _parse(item.expected_output),
            "output": _parse(item.output),
        }
        for ref in item.scores or []:
            score = scores.get(ref.id, ref)
            row[score.name] = score.value
            row[f"{score.name}_comment"] = getattr(score, "comment", None)
        row["latency_seconds"] = round(
            (item.end_time - item.start_time).total_seconds(), 1
        )
        row["trace_id"] = item.trace_id
        rows.append(row)
    return sorted(rows, key=_question_id)


def _question_id(row: dict) -> int:
    """Sort key: the item's question_id, 0 when it has none."""
    inp = row["input"]
    qid = inp.get("question_id") if isinstance(inp, dict) else None
    return qid if isinstance(qid, int) else 0


def main() -> None:
    """Download one dataset or one experiment by name."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("kind", choices=["dataset", "experiment"])
    parser.add_argument("name", help="Dataset name or experiment (run) name")
    args = parser.parse_args()
    logging.basicConfig(level=logging.INFO, format="%(levelname)s: %(message)s")

    client = _client()
    try:
        if args.kind == "dataset":
            rows = download_dataset(client, args.name)
            path = LANGFUSE_DATASETS_DIR / f"{args.name}.xlsx"
        else:
            rows = download_experiment(client, args.name)
            path = LANGFUSE_EXPERIMENTS_DIR / f"{args.name}.xlsx"
    finally:
        client.shutdown()
    _write_xlsx(rows, path)


if __name__ == "__main__":
    main()
