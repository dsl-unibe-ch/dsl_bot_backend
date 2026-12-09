"""Tests for customer_id-based customer resolution in the API (DSLBOT-38/53).

The backend no longer identifies customers by origin URL and never falls back
to another customer: unknown IDs are 404, inactive ones 403.
"""

from __future__ import annotations

import uuid
from typing import TYPE_CHECKING
from unittest.mock import MagicMock, patch

import pytest
from fastapi.testclient import TestClient

from app.customer_registry import CustomerRegistryEntry

# Importing the router builds a Kafka log producer; no broker exists in unit tests.
with patch("kafka.KafkaProducer", MagicMock()):
    from app.api.v1.routers import main as router

if TYPE_CHECKING:
    from collections.abc import Iterator


NOT_FOUND = 404
FORBIDDEN = 403
UNPROCESSABLE = 422
OK = 200


def _entry(customer_id: str, status: str = "active") -> CustomerRegistryEntry:
    return CustomerRegistryEntry.model_validate(
        {
            "CUSTOMER_ID": customer_id,
            "CUSTOMER_FULL_NAME": f"Customer {customer_id}",
            "CUSTOMER_CONTACT_EMAIL": f"{customer_id}@example.org",
            "CUSTOMER_ROOT_URLS": f'["https://{customer_id}.example.org/"]',
            "BACKEND_PROMPT": "secret prompt",
            "BACKEND_AGENTIC_MAX_NUM_RETRIEVALS": "3",
            "BACKEND_AGENTIC_MAX_NUM_ACTIONS": "12",
            "BACKEND_AGENTIC_MAX_LATENCY": "8",
            "BACKEND_AGENTIC_MAX_TOKEN_BUDGET": "10000",
            "BACKEND_AGENTIC_RECURSION_LIMIT": "25",
            "BACKEND_ENABLE_AGENTIC_SEARCH": "true",
            "ETL_ENABLED": "false",
            "FRONTEND_ORIGIN": f"https://chat-{customer_id}.example.org",
            "FRONTEND_LOGIN_REQUIRED": "true",
            "SEARCH_INDEX_NAME": f"index-{customer_id}",
            "LIFECYCLE_STATUS": status,
        }
    )


REGISTRY = {
    "default": _entry("default"),
    "bnf": _entry("bnf"),
    "paused": _entry("paused", status="archived"),
}


@pytest.fixture
def client() -> Iterator[tuple[TestClient, MagicMock, MagicMock]]:
    """Return a test client with a fake registry, ChatBot and session store."""
    chatbot_cls = MagicMock()

    def make_chatbot(customer_name: str) -> MagicMock:
        bot = MagicMock()
        bot.initialize_agent_wrapper.return_value = router.StartSessionResponse(
            session_id=uuid.uuid4(), customer_name=customer_name
        )
        return bot

    chatbot_cls.side_effect = make_chatbot
    store = MagicMock()
    with (
        patch("app.customer_config._load_all_customer_configs", return_value=REGISTRY),
        patch.object(router, "ChatBot", chatbot_cls),
        patch.object(router, "session_store", store),
    ):
        yield TestClient(router.app), chatbot_cls, store


@pytest.mark.parametrize("customer_id", ["default", "bnf"])
def test_initialize_agent_uses_exact_customer_id(client, customer_id: str) -> None:
    test_client, chatbot_cls, _ = client
    response = test_client.get("/initialize-agent", params={"customer_id": customer_id})
    assert response.status_code == OK
    assert response.json()["customer_name"] == customer_id
    chatbot_cls.assert_called_once_with(customer_name=customer_id)
    assert "session_id" in response.cookies


def test_initialize_agent_unknown_customer_is_404_without_fallback(client) -> None:
    test_client, chatbot_cls, _ = client
    response = test_client.get("/initialize-agent", params={"customer_id": "nope"})
    assert response.status_code == NOT_FOUND
    assert "nope" in response.json()["detail"]
    chatbot_cls.assert_not_called()


def test_initialize_agent_inactive_customer_is_403(client) -> None:
    test_client, chatbot_cls, _ = client
    response = test_client.get("/initialize-agent", params={"customer_id": "paused"})
    assert response.status_code == FORBIDDEN
    chatbot_cls.assert_not_called()


@pytest.mark.parametrize(
    "params", [{}, {"customer_id": ""}, {"origin": "https://bnf.example.org/"}]
)
def test_initialize_agent_requires_customer_id(client, params: dict) -> None:
    """Origin URLs are no longer accepted for identification."""
    test_client, chatbot_cls, _ = client
    response = test_client.get("/initialize-agent", params=params)
    assert response.status_code == UNPROCESSABLE
    chatbot_cls.assert_not_called()


def test_customer_id_is_not_normalized(client) -> None:
    """Exact match only: case or whitespace variants are unknown customers."""
    test_client, _, _ = client
    for variant in ["BNF", " bnf", "'bnf'"]:
        response = test_client.get("/initialize-agent", params={"customer_id": variant})
        assert response.status_code == NOT_FOUND, variant


def test_invoke_agent_rejects_session_of_now_inactive_customer(client) -> None:
    test_client, chatbot_cls, store = client
    store.load_session.return_value = {
        "customer_name": "paused",
        "index_name": "index-paused",
        "chat_history": [],
        "interaction_count": 0,
    }
    test_client.cookies.set("session_id", str(uuid.uuid4()))
    response = test_client.post("/invoke-agent", json={"text": "hi"})
    assert response.status_code == FORBIDDEN
    chatbot_cls.assert_not_called()


def test_send_feedback_uses_session_customer_not_request(client) -> None:
    test_client, _, store = client
    store.load_session.return_value = {
        "customer_name": "bnf",
        "index_name": "index-bnf",
        "chat_history": [],
        "interaction_count": 2,
    }
    test_client.cookies.set("session_id", str(uuid.uuid4()))
    with patch.object(router.Feedback, "send_feedback_wrapper", autospec=True) as send:
        send.return_value = router.FeedbackResponse(message="ok")
        response = test_client.post(
            "/send-feedback",
            json={
                "rating": 1,
                "comments": "",
                "origin": "https://default.example.org/",
            },
        )
    assert response.status_code == OK
    kwargs = send.call_args.kwargs
    assert kwargs["customer_name"] == "bnf"
    assert kwargs["index_name"] == "index-bnf"


def test_public_config_returns_only_public_fields(client) -> None:
    test_client, _, _ = client
    response = test_client.get("/customers/bnf/config")
    assert response.status_code == OK
    assert response.json() == {
        "customer_id": "bnf",
        "full_name": "Customer bnf",
        "login_required": True,
    }
    body = response.text
    for private in ["secret prompt", "index-bnf", "bnf@example.org"]:
        assert private not in body


@pytest.mark.parametrize(
    ("customer_id", "status"), [("nope", NOT_FOUND), ("paused", FORBIDDEN)]
)
def test_public_config_unknown_or_inactive(
    client, customer_id: str, status: int
) -> None:
    test_client, _, _ = client
    response = test_client.get(f"/customers/{customer_id}/config")
    assert response.status_code == status
