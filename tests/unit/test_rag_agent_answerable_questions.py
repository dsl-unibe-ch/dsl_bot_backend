"""Test RAG agent correctness on each suite in CORRECTNESS_SUITES (Langfuse)."""

import os
from collections.abc import Callable
from typing import Any

import pytest
from langchain_openai import AzureChatOpenAI
from langfuse import get_client as get_langfuse_client
from langfuse.experiment import Evaluation

from app.config import settings
from tests.conftest import experiment_run_name, invoke_agent
from tests.dataset_config import CORRECTNESS_SUITES

_CUSTOMER_GUIDELINES: dict[str, str] = {
    "bnf": (
        "- If the question is not related to BNF Nationales Qualifizierungsprogramm  (e.g., IT, HR, holidays),"
        " apologize and offer to help with something else.\n"
        " refer the user to: info.bnf@unibe.ch"
    ),
}

_PROMPT_TEMPLATE = """You are an expert data labeler evaluating model outputs for correctness. Your task is to assign a score based on the following rubric:

    <Rubric>
    A correct answer:
    - Provides accurate and complete information
    - Contains no factual errors
    - Addresses all parts of the question
    - Is logically consistent
    - Uses precise and accurate terminology

    When scoring, you should penalize:
    - Factual errors or inaccuracies
    - Incomplete or partial answers
    - Misleading or ambiguous statements
    - Incorrect terminology
    - Logical inconsistencies
    - Missing key information

    Note that the RAG agent has these additional behavioral guidelines:
    - If the question is vague, ask the user for more specific information.
    {customer_guidelines}

        Make sure to follow these guidelines when evaluating the agent's responses.
    </Rubric>

    <Instructions>
    - Carefully read the input and output
    - Check for factual accuracy and completeness
    - Focus on correctness of information rather than style or verbosity
    </Instructions>

    <Reminder>
    The goal is to evaluate factual correctness and completeness of the response.
    </Reminder>

    <input>
    {{inputs}}
    </input>

    <output>
    {{outputs}}
    </output>

    Use the reference outputs below to help you evaluate the correctness of the response:

    <reference_outputs>
    {{reference_outputs}}
    </reference_outputs>
    """  # noqa: E501


@pytest.fixture(scope="session")
def prompt() -> str:
    """Construct the customer-specific prompt for the correctness evaluator."""
    customer = os.environ.get("CUSTOMER_NAME", "").strip() or settings.FALLBACK_CUSTOMER_ID
    guidelines = _CUSTOMER_GUIDELINES.get(customer)
    return _PROMPT_TEMPLATE.format(customer_guidelines=guidelines)


@pytest.mark.langfuse
@pytest.mark.parametrize("suite", list(CORRECTNESS_SUITES))
def test_correctness_experiment(
    suite: str,
    correctness_evaluator: Callable[..., Any],
    judge_model: AzureChatOpenAI,  # noqa: ARG001
    prompt: str,  # noqa: ARG001
) -> None:
    """Run one correctness suite as a Langfuse experiment."""
    customer = os.environ.get("CUSTOMER_NAME", "").strip() or settings.FALLBACK_CUSTOMER_ID
    dataset_name = CORRECTNESS_SUITES[suite]["dataset_name"](customer)
    min_accuracy = CORRECTNESS_SUITES[suite]["min_accuracy"]
    langfuse = get_langfuse_client()

    try:
        dataset = langfuse.get_dataset(dataset_name)
    except Exception as exc:
        pytest.skip(f"Could not load Langfuse dataset '{dataset_name}': {exc}")

    if not dataset.items:
        pytest.skip(f"Langfuse dataset '{dataset_name}' is empty.")

    def task(*, item, **_kwargs) -> dict:  # type: ignore[misc]
        question = item.input["question"]
        output = invoke_agent(question, customer_name=customer)
        return {
            "agent_output": output["output"],
            "sources": [
                {
                    "document_url": s.document_url,
                    "document_location": s.document_location,
                    "page_content": s.page_content,
                    "score": s.score,
                }
                for s in (output.get("sources") or [])
            ],
        }

    def evaluator_correctness(
        *, input, output, expected_output, **_kwargs
    ) -> Evaluation:  # type: ignore[misc]
        result = correctness_evaluator(
            inputs=input["question"],
            outputs=output["agent_output"],
            reference_outputs=expected_output["groundtruth_answer"],
        )
        return Evaluation(
            name="correctness",
            value=float(result["score"]),
            comment=result.get("comment"),
        )

    result = langfuse.run_experiment(
        name=dataset_name,
        run_name=experiment_run_name(),
        data=dataset.items,
        task=task,
        evaluators=[evaluator_correctness],
    )

    scores = [
        float(e.value)  # type: ignore[arg-type]
        for ir in result.item_results
        for e in ir.evaluations
        if e.name == "correctness"
    ]

    if result.experiment_url:
        print(f"\nLangfuse experiment: {result.experiment_url}")

    if scores:
        accuracy = sum(scores) / len(scores)
        print(  # noqa: T201
            f"\n{suite} correctness: {accuracy:.1%} "
            f"({int(sum(scores))}/{len(scores)})"
        )
        if min_accuracy is not None and accuracy < min_accuracy:
            pytest.fail(
                f"Correctness accuracy {accuracy:.1%} < {min_accuracy:.0%} threshold "
                f"({int(sum(scores))}/{len(scores)} correct)",
                pytrace=False,
            )
