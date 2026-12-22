"""Upload the saved AI-generated assessment dataset to Langfuse."""

import argparse
import json
import logging

from langfuse._client.client import Langfuse as LangfuseClient

from app.config import Settings
from scripts.assessment_data.langfuse_sync import delete_removed_items, stable_item_id
from tests.dataset_config import (
    generated_answerable_questions_path,
    langfuse_answerable_dataset_name,
)

logger = logging.getLogger(__name__)


def upload_to_langfuse(
    cases: list[dict],
    *,
    customer_name: str,
    dataset_name: str,
    config: Settings,
) -> None:
    """Make the Langfuse dataset match the saved JSONL.

    The question text is the stable key: reruns update items instead of
    duplicating them, and questions no longer in the file are deleted.
    """
    langfuse = LangfuseClient(
        public_key=config.LANGFUSE_PUBLIC_KEY,
        secret_key=config.LANGFUSE_API_KEY,
        host=config.LANGFUSE_HOST,
    )
    try:
        langfuse.create_dataset(
            name=dataset_name,
            description=f"Answerable Q&A pairs generated from the {customer_name} knowledge base.",
        )
        logger.info("Created Langfuse dataset '%s'", dataset_name)
    except Exception:
        logger.info("Langfuse dataset '%s' already exists, continuing...", dataset_name)

    keep_ids: set[str] = set()
    for case in cases:
        item_id = stable_item_id(dataset_name, case["question"])
        keep_ids.add(item_id)
        langfuse.create_dataset_item(
            dataset_name=dataset_name,
            id=item_id,
            input={"question": case["question"]},
            expected_output={"groundtruth_answer": case["groundtruth_answer"]},
            metadata={
                "customer_name": customer_name,
                "supporting_sources": case["supporting_sources"],
            },
        )
    deleted = delete_removed_items(langfuse, dataset_name, keep_ids)
    langfuse.flush()
    logger.info(
        "Uploaded %d cases to Langfuse dataset '%s', deleted %d",
        len(cases),
        dataset_name,
        deleted,
    )



def main() -> None:
    """Read the saved JSONL and upload it without generating new questions."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--customer-name", required=True, help="Customer name")
    args = parser.parse_args()
    customer_name = args.customer_name
    logging.basicConfig(level=logging.INFO, format="%(levelname)s: %(message)s")

    source_path = generated_answerable_questions_path(customer_name)
    with source_path.open(encoding="utf-8") as source:
        cases = [json.loads(line) for line in source if line.strip()]

    config = Settings()  # type: ignore[call-arg]
    upload_to_langfuse(
        cases,
        customer_name=customer_name,
        dataset_name=langfuse_answerable_dataset_name(customer_name),
        config=config,
    )


if __name__ == "__main__":
    main()
