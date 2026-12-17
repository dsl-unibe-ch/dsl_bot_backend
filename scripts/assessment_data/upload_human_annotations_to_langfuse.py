# Copyright (c) 2026, University of Bern, Data Science Lab
"""Extract human-annotated Excel cases, save JSON, and upload to Langfuse.
"""

from __future__ import annotations

import argparse
import json
import logging
import os
from pathlib import Path
from uuid import NAMESPACE_URL, uuid5

import pandas as pd
from dotenv import dotenv_values
from langfuse import Langfuse
from langfuse.api import DatasetStatus, NotFoundError

from tests.dataset_config import (
    generated_human_annotations_path,
    human_annotations_source_path,
    langfuse_human_annotated_dataset_name,
)

LOGGER = logging.getLogger(__name__)
REPO_ROOT = Path(__file__).resolve().parents[2]
REQUIRED_COLUMNS = ("Question/Prompt", "Question ID", "Expected Answer")


def extract_cases(
    source: Path,
    sheet_name: str = "Content Testing",
) -> list[dict[str, object]]:
    """Read reviewed answers and remove incomplete rows and duplicate IDs."""
    df = pd.read_excel(source, sheet_name=sheet_name, dtype=object)
    df.columns = df.columns.str.strip()
    df = df[list(REQUIRED_COLUMNS)]
    df = df.dropna()
    df = df.drop_duplicates(subset=["Question ID"])
    df = df.rename(
        columns={
            "Question/Prompt": "question",
            "Question ID": "question_id",
            "Expected Answer": "groundtruth_answer",
        },
    )
    cases = df.to_dict(orient="records")
    for case in cases:
        case["supporting_sentences"] = ["na"]
    return cases


def _archive_removed_items(
    client: Langfuse, dataset_name: str, keep_ids: set[str]
) -> int:
    """Archive active items that are no longer in the source workbook.

    Items are archived, not deleted, so earlier experiment runs stay readable.
    """
    archived = 0
    page = 1
    while True:
        response = client.api.dataset_items.list(
            dataset_name=dataset_name, page=page, limit=100
        )
        for item in response.data:
            if item.id in keep_ids or item.status == DatasetStatus.ARCHIVED:
                continue
            client.create_dataset_item(
                dataset_name=dataset_name,
                id=item.id,
                input=item.input,
                expected_output=item.expected_output,
                metadata=item.metadata,
                status=DatasetStatus.ARCHIVED,
            )
            LOGGER.info("Archived item %s (no longer in source).", item.input)
            archived += 1
        if page >= response.meta.total_pages:
            return archived
        page += 1


def upload_to_langfuse(cases: list[dict[str, object]], dataset_name: str) -> None:
    """Make the Langfuse dataset match the source.

    Stable IDs make reruns update items instead of duplicating them; items that
    left the source are archived.
    """
    env_name = os.environ.get("ENV", "dev")
    values = {**dotenv_values(REPO_ROOT / f".env.{env_name}"), **os.environ}
    client = Langfuse(
        public_key=values["LANGFUSE_PUBLIC_KEY"],
        secret_key=values["LANGFUSE_API_KEY"],
        base_url=values["LANGFUSE_HOST"],
        tracing_enabled=False,
    )
    try:
        try:
            client.get_dataset(dataset_name)
        except NotFoundError:
            client.create_dataset(
                name=dataset_name,
                description="Human-annotated questions and expected answers.",
            )
        keep_ids: set[str] = set()
        for case in cases:
            item_id = str(
                uuid5(
                    NAMESPACE_URL,
                    json.dumps([dataset_name, case["question_id"]], ensure_ascii=False),
                ),
            )
            keep_ids.add(item_id)
            client.create_dataset_item(
                dataset_name=dataset_name,
                id=item_id,
                status=DatasetStatus.ACTIVE,
                input={
                    "question": case["question"],
                    "question_id": case["question_id"],
                },
                expected_output={
                    "groundtruth_answer": case["groundtruth_answer"],
                    "supporting_sentences": case["supporting_sentences"],
                },
                metadata={"question_id": case["question_id"]},
            )
        archived = _archive_removed_items(client, dataset_name, keep_ids)
    finally:
        client.shutdown()
    LOGGER.info(
        "Uploaded %d cases to Langfuse dataset %r, archived %d.",
        len(cases),
        dataset_name,
        archived,
    )


def main() -> None:
    """Convert the workbook and upload its cases without generating answers."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--customer-name",
        required=True,
        help="Customer name",
    )
    args = parser.parse_args()
    customer_name = args.customer_name
    logging.basicConfig(level=logging.INFO, format="%(levelname)s: %(message)s")
    source_path = human_annotations_source_path(customer_name)
    output_path = generated_human_annotations_path(customer_name)

    cases = extract_cases(source_path)
    output_path.parent.mkdir(parents=True, exist_ok=True)
    with output_path.open("w", encoding="utf-8") as output:
        json.dump(cases, output, ensure_ascii=False, indent=2, allow_nan=False)
        output.write("\n")
    LOGGER.info("Wrote %d cases to %s.", len(cases), output_path)
    if cases:
        upload_to_langfuse(cases, langfuse_human_annotated_dataset_name(customer_name))
    else:
        LOGGER.warning("No reference answers available; nothing uploaded.")


if __name__ == "__main__":
    main()
