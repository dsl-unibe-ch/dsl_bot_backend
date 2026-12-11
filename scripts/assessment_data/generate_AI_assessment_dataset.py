"""Generate answerable Q&A assessment dataset from knowledge base."""

import argparse
import json
import logging
from concurrent.futures import ThreadPoolExecutor, as_completed

import pandas as pd
from openai import AzureOpenAI
from pydantic import BaseModel

from app.config import Settings
from tests.dataset_config import (
    answerable_questions_source_path,
    generated_answerable_questions_path,
)

logger = logging.getLogger("assessment-dataset-generator")
logger.setLevel(logging.DEBUG)
logger.propagate = False
_handler = logging.StreamHandler()
_handler.setLevel(logging.DEBUG)
_handler.setFormatter(logging.Formatter("%(levelname)s: %(message)s"))
logger.addHandler(_handler)

NUMBER_OF_QUESTIONS = 100
# Small chunks keep each call fast (less input, fewer output tokens) and spread
# questions across all documents. Chunks are processed in parallel.
MAX_CHARS_PER_CHUNK = 80_000
MAX_WORKERS = 6
# Per-request timeout; the client retries a timed-out request (max_retries=2).
REQUEST_TIMEOUT_SECONDS = 300


class SupportingSource(BaseModel):
    """Source document and its supporting passages selected by the model."""

    document_id: str
    supporting_sentences: list[str]


class QuestionAnswer(BaseModel):
    """Answerable question with ground-truth answer and supporting sentences."""

    question: str
    answer: str
    supporting_sources: list[SupportingSource]


class QuestionAnswerList(BaseModel):
    """List of answerable Q&A pairs."""

    questions_answers: list[QuestionAnswer]


def make_client(config: Settings) -> AzureOpenAI:
    """Create Azure OpenAI client."""
    return AzureOpenAI(
        azure_endpoint=config.AZURE_OPENAI_ENDPOINT,
        api_key=config.AZURE_OPENAI_PRIMARY_KEY,
        api_version=config.AZURE_OPENAI_CHAT_API_VERSION,
        timeout=REQUEST_TIMEOUT_SECONDS,
    )


def _split_into_chunks(texts: list[str], max_chars: int) -> list[str]:
    """Bucket rows into chunks where each chunk's combined text stays under max_chars."""
    chunks: list[str] = []
    current: list[str] = []
    current_len = 0
    for text in texts:
        text_len = len(text) + 2  # +2 for the "\n\n" separator
        if current_len + text_len > max_chars and current:
            chunks.append("\n\n".join(current))
            current = [text]
            current_len = text_len
        else:
            current.append(text)
            current_len += text_len
    if current:
        chunks.append("\n\n".join(current))
    return chunks


def _generate_from_chunk(
    text: str,
    *,
    sources_by_id: dict[str, dict],
    client: AzureOpenAI,
    config: Settings,
    n_questions: int,
) -> list[dict]:
    """Call the LLM for a single text chunk."""
    # Previous prompt (kept for reference):
    # prompt = (
    #     f"Generate {n_questions} relevant questions and their answers "
    #     "based on the provided source documents. "
    #     "Every answer must be directly supported by the text — do not include questions "
    #     "whose answers are not present. "
    #     "For each answer, list the supporting sources using only document_id values "
    #     "from the provided documents. For each source, extract the verbatim "
    #     "supporting sentences from that document. "
    #     "Return only the structured JSON — no extra commentary."
    # )

    prompt = f"""Generate {n_questions} relevant questions and their answers based on the provided source documents.
                Every answer must be directly supported by the text — do not include questions whose answers are not present.
                For each answer, list the supporting sources using only document_id values from the provided documents.
                For each source, extract the verbatim supporting sentences from that document.
                Return only the structured JSON — no extra commentary.

                The questions should sound like real people contacting BNF, rather than
                questions from a textbook or an examination.

                Imagine different realistic users, where supported by the source documents:
                - A person looking for work who wants to understand whether BNF suits their situation.
                - Someone referred by the RAV or another institution who needs to know the next steps.
                - A participant asking about their project, courses, advice or practical arrangements.
                - An adviser from a referring institution asking about registration or requirements.
                - An organisation interested in hosting a BNF project.

                Prefer practical questions where someone wants to:
                - Check whether an offer or requirement applies to their personal situation.
                - Understand how to register and what documents to provide.
                - Find the right contact or responsible institution.
                - Understand the next step, timing, costs or conditions.
                - Resolve a concrete question about participation or a project.

                Vary the wording and level of detail. Include both short everyday questions
                and questions that briefly describe a personal situation.

                Avoid exam-style wording such as:
                "List the requirements for..."
                "According to the document..."
                "What does the text state about..."
                """
    completion = client.beta.chat.completions.parse(
        model=config.AZURE_OPENAI_CHAT_DEPLOYMENT,
        messages=[
            {"role": "system", "content": prompt},
            {"role": "user", "content": text},
        ],
        response_format=QuestionAnswerList,
        temperature=0,
    )
    parsed = completion.choices[0].message.parsed
    if parsed is None:
        return []
    cases = []
    for qa in parsed.questions_answers:
        supporting_sources = []
        for source in qa.supporting_sources:
            known = sources_by_id.get(source.document_id)
            if known is None:
                logger.warning(
                    "Dropping unknown document_id %r returned by the model",
                    source.document_id,
                )
                continue
            supporting_sources.append(
                {
                    "document_id": source.document_id,
                    "title": known["title"],
                    "url": known["url"],
                    "supporting_sentences": source.supporting_sentences,
                }
            )
        if not supporting_sources:
            continue
        cases.append(
            {
                "question": qa.question,
                "groundtruth_answer": qa.answer,
                "supporting_sentences": [
                    sentence
                    for source in supporting_sources
                    for sentence in source["supporting_sentences"]
                ],
                "supporting_sources": supporting_sources,
            }
        )
    return cases


def generate_answerable_questions(
    sources: list[dict], *, client: AzureOpenAI, config: Settings
) -> list[dict]:
    """Generate answerable Q&A pairs while retaining their source documents."""
    sources_by_id = {source["document_id"]: source for source in sources}
    texts = [json.dumps(source, ensure_ascii=False) for source in sources]
    chunks = _split_into_chunks(texts, MAX_CHARS_PER_CHUNK)

    # Distribute questions so the per-chunk counts sum to exactly NUMBER_OF_QUESTIONS.
    base, extra = divmod(NUMBER_OF_QUESTIONS, len(chunks))
    questions_per_chunk = [base + (1 if i < extra else 0) for i in range(len(chunks))]
    jobs = [
        (i, chunk, n)
        for i, (chunk, n) in enumerate(zip(chunks, questions_per_chunk, strict=True))
        if n > 0
    ]

    logger.info(
        "Generating %d Q&A from %d chunk(s) with %d parallel workers",
        NUMBER_OF_QUESTIONS,
        len(jobs),
        min(MAX_WORKERS, len(jobs)),
    )

    results: dict[int, list[dict]] = {}
    failed: list[int] = []
    with ThreadPoolExecutor(max_workers=MAX_WORKERS) as pool:
        futures = {
            pool.submit(
                _generate_from_chunk,
                chunk,
                sources_by_id=sources_by_id,
                client=client,
                config=config,
                n_questions=n,
            ): (i, len(chunk), n)
            for i, chunk, n in jobs
        }
        for future in as_completed(futures):
            i, chunk_len, n = futures[future]
            try:
                results[i] = future.result()
            except Exception:
                logger.exception("Chunk %d/%d failed", i + 1, len(chunks))
                failed.append(i + 1)
                continue
            logger.info(
                "Chunk %d/%d (%d chars): got %d/%d questions [%d/%d chunks done]",
                i + 1,
                len(chunks),
                chunk_len,
                len(results[i]),
                n,
                len(results) + len(failed),
                len(jobs),
            )

    if failed:
        logger.warning("Failed chunks: %s", sorted(failed))

    # Keep output order stable (by chunk), regardless of completion order.
    return [case for i in sorted(results) for case in results[i]]


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Generate answerable Q&A dataset from knowledge base."
    )
    parser.add_argument(
        "--customer-name",
        required=True,
        help="Customer name",
    )
    args = parser.parse_args()
    customer_name = args.customer_name

    config = Settings()  # type: ignore[call-arg]

    source_path = answerable_questions_source_path(customer_name)
    output_path = generated_answerable_questions_path(customer_name)

    logger.info("Reading source: %s", source_path)
    if not source_path.exists():
        raise FileNotFoundError(
            f"Source workbook not found: {source_path}\n"
            f"Expected: tests/data/{customer_name}/processed_data.xlsx"
        )

    df = pd.read_excel(source_path)
    if "text" not in df.columns:
        raise ValueError(
            f"Expected a 'text' column in {source_path}, found: {list(df.columns)}"
        )

    sources = (
        df[["DocumentID", "Title", "Link", "text"]]
        .dropna(subset=["text"])
        .fillna("")
        .rename(columns={"DocumentID": "document_id", "Title": "title", "Link": "url"})
        .to_dict(orient="records")
    )
    total_chars = sum(len(source["text"]) for source in sources)
    logger.info("Loaded %d rows, total text length: %d chars", len(sources), total_chars)

    client = make_client(config)
    cases = generate_answerable_questions(sources, client=client, config=config)
    logger.info("Generated %d answerable questions", len(cases))

    output_path.parent.mkdir(parents=True, exist_ok=True)
    with output_path.open("w", encoding="utf-8") as f:
        for case in cases:
            f.write(json.dumps(case, ensure_ascii=False) + "\n")
    logger.info("Written: %s", output_path)

    logger.info("Done")


if __name__ == "__main__":
    main()
