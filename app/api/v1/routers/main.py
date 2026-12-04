# Copyright (c) 2026, University of Bern, Data Science Lab
"""Endpoints for the Bot."""

import logging
import tomllib
from pathlib import Path
from typing import Annotated
from uuid import UUID  # noqa: TC003

from fastapi import Cookie, FastAPI, HTTPException, Query, Request, Response
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse

from app.agent import session_store
from app.agent.chatbot_agent import ChatBot

# Runtime imports (not TYPE_CHECKING): FastAPI/Pydantic must resolve these
# annotations at runtime to build request/response models, but Python 3.14's
# deferred annotation evaluation (PEP 649) means TYPE_CHECKING-only imports
# aren't available when that happens.
from app.agent.feedback import Feedback  # noqa: TC001
from app.agent.query import QueryInput, QueryOutput  # noqa: TC001
from app.agent.schemas import (
    FeedbackResponse,
    PublicCustomerConfig,
    StartSessionResponse,
)
from app.config import settings
from app.customer_config import (
    CustomerConfig,
    CustomerNotActiveError,
    CustomerNotFoundError,
    all_frontend_urls,
    get_active_customer_config,
)

logger = logging.getLogger("Bot")


def get_version() -> str:
    """Read version from pyproject.toml."""
    pyproject_path = Path(__file__).parents[4] / "pyproject.toml"
    with pyproject_path.open("rb") as f:
        data = tomllib.load(f)
    return data["project"]["version"]


app = FastAPI(
    title=settings.APP_TITLE,
    description=settings.APP_DESCRIPTION,
    docs_url=settings.DOCS_URL,
    redoc_url=settings.REDOC_URL,
)
app.add_middleware(
    CORSMiddleware,
    allow_origins=all_frontend_urls(),
    allow_credentials=settings.ALLOWED_CREDENTIALS,
    allow_methods=settings.ALLOWED_METHODS,
    allow_headers=settings.ALLOWED_HEADERS,
)


@app.exception_handler(Exception)
def unhandled_exception_handler(request: Request, exc: Exception) -> JSONResponse:
    """Log unexpected exceptions with stack traces."""
    logger.error(
        "Unhandled exception at %s",
        request.url.path,
        exc_info=exc,
    )
    return JSONResponse(
        status_code=500,
        content={"detail": "Internal server error"},
    )


def _require_active_customer(customer_id: str) -> CustomerConfig:
    """Return an active customer's config or raise the matching HTTP error.

    Unknown customers are 404 and inactive customers are 403. There is no
    fallback customer: the frontend shows a "customer not resolved" error.
    """
    try:
        return get_active_customer_config(customer_id)
    except CustomerNotFoundError as exc:
        raise HTTPException(status_code=404, detail=str(exc)) from exc
    except CustomerNotActiveError as exc:
        raise HTTPException(status_code=403, detail=str(exc)) from exc


@app.get("/health")
def health_check() -> dict:
    """Health check endpoint for Kubernetes probes and monitoring."""
    return {"status": "healthy", "version": get_version()}


@app.get("/initialize-agent")
def initialize_agent(
    response: Response,
    customer_id: Annotated[str, Query(min_length=1)],
) -> StartSessionResponse:
    """Create a new chatbot session and set a session cookie.

    This endpoint initializes a new ChatBot instance, stores it in the session dictionary,
    and sets a ``session_id`` cookie so the browser automatically identifies itself in
    subsequent requests (/invoke-agent, /send-feedback).

    Args:
        response: Response used to set the session cookie.
        customer_id: Exact registry customer ID. Unknown -> 404, inactive -> 403.

    Returns:
        StartSessionResponse: An object containing the generated session_id and customer_name.
    """  # noqa: E501
    customer_config = _require_active_customer(customer_id)
    chatbot = ChatBot(customer_name=customer_config.CUSTOMER_ID)
    result = chatbot.initialize_agent_wrapper()
    response.set_cookie(
        key="session_id",
        value=str(result.session_id),
        httponly=True,
        samesite=settings.COOKIE_SAMESITE,
        secure=settings.COOKIE_SECURE,
        max_age=settings.REDIS_SESSION_TTL_SECONDS,
    )
    return result


@app.post("/invoke-agent")
def invoke_agent(
    query: QueryInput, session_id: Annotated[UUID | None, Cookie()] = None
) -> QueryOutput:
    """Query the chatbot for an answer using the session cookie and user input.

    Session identified via the ``session_id`` cookie set by GET /initialize-agent.

    Args:
        query (QueryInput): The user's question.
        session_id: Extracted automatically from the ``session_id`` cookie.

    Returns:
        QueryOutput: The chatbot's response including sources.
    """
    if session_id is None:
        raise HTTPException(
            status_code=401,
            detail="No session cookie found. Call GET /initialize-agent first.",
        )
    state = session_store.load_session(session_id)
    if state is None:
        raise HTTPException(
            status_code=404,
            detail="Session not found. Call GET /initialize-agent to start a session.",
        )
    _require_active_customer(state["customer_name"])
    chatbot = ChatBot(customer_name=state["customer_name"])
    chatbot.chat_history = state["chat_history"]
    chatbot.interaction_count = state["interaction_count"]
    return chatbot.invoke_agent_wrapper(query, session_id)


@app.post("/send-feedback")
def send_feedback(
    feedback: Feedback,
    session_id: Annotated[UUID | None, Cookie()] = None,
) -> FeedbackResponse:
    """Submit user feedback for a chatbot session.

    The session is identified via the ``session_id`` cookie set by GET /initialize-agent.

    Args:
        feedback (Feedback): The feedback object containing rating and optional comments.
        session_id: Extracted automatically from the ``session_id`` cookie.

    Returns:
        FeedbackResponse: Confirmation message if feedback is stored successfully.
    """  # noqa: E501
    if session_id is None:
        raise HTTPException(
            status_code=401,
            detail="No session cookie found. Call GET /initialize-agent first.",
        )
    state = session_store.load_session(session_id)
    if state is None:
        raise HTTPException(status_code=404, detail="Session not found.")
    return feedback.send_feedback_wrapper(
        session_id,
        state["interaction_count"],
        index_name=state["index_name"],
        customer_name=state["customer_name"],
    )


@app.get("/customers/{customer_id}/config")
def get_public_customer_config(customer_id: str) -> PublicCustomerConfig:
    """Return the frontend-safe configuration of an active customer.

    Only public fields are returned: never prompts, index names, contact
    details, Key Vault references or infrastructure settings.
    """
    config = _require_active_customer(customer_id)
    return PublicCustomerConfig(
        customer_id=config.CUSTOMER_ID,
        full_name=config.CUSTOMER_FULL_NAME,
        login_required=config.FRONTEND_LOGIN_REQUIRED,
    )
