# Copyright (c) 2026, University of Bern, Data Science Lab
"""Keep a Langfuse dataset identical to its local source file.

Used by every upload script: items get an ID derived from a stable key, so a
rerun updates them instead of adding duplicates, and items whose key is no
longer in the source are deleted.
"""

from __future__ import annotations

import json
import logging
from typing import TYPE_CHECKING
from uuid import NAMESPACE_URL, uuid5

if TYPE_CHECKING:
    from langfuse import Langfuse

LOGGER = logging.getLogger(__name__)


def stable_item_id(dataset_name: str, key: object) -> str:
    """Return the same item ID for the same dataset and key on every run."""
    name = json.dumps([dataset_name, key], ensure_ascii=False)
    return str(uuid5(NAMESPACE_URL, name))


def delete_removed_items(
    client: Langfuse, dataset_name: str, keep_ids: set[str]
) -> int:
    """Delete items whose ID is not in keep_ids; return how many were deleted."""
    stale = []
    page = 1
    while True:
        response = client.api.dataset_items.list(
            dataset_name=dataset_name, page=page, limit=100
        )
        stale += [item for item in response.data if item.id not in keep_ids]
        if page >= response.meta.total_pages:
            break
        page += 1
    for item in stale:
        client.api.dataset_items.delete(item.id)
        LOGGER.info("Deleted item %s (no longer in source).", item.input)
    return len(stale)
