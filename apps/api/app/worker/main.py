from __future__ import annotations

import argparse
import logging
import signal
import smtplib
import threading
import time
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from typing import Any, Protocol

from azure.core.exceptions import AzureError
from opentelemetry import metrics, trace
from opentelemetry.metrics import Counter, Histogram
from pydantic import ValidationError

from app.config import Settings, get_settings
from app.cu import ContentUnderstandingError, CuClient
from app.db import DataStore, DocumentNotFoundError, create_data_store
from app.judge import (
    JUDGE_INSTRUCTIONS,
    JudgeClient,
    JudgeError,
    JudgeNotConfiguredError,
    build_judge_review,
    build_user_message,
    collect_flagged_fields,
)
from app.mail import MailMessage, get_mail_sender
from app.models import (
    ArrayField,
    BusinessProcessDocument,
    Field,
    JobDocument,
    JobQueueMessage,
    JobStatus,
    JudgeReview,
    ObjectField,
)
from app.observability import (
    correlation_scope,
    init_observability,
    record_duration_span,
    set_span_attributes,
)
from app.pricing import estimate_document_cost_usd
from app.storage import BlobService, QueueService
from app.worker.result_mapping import MappedJobResult, ResultMappingError, map_analysis_result

logger = logging.getLogger(__name__)
tracer = trace.get_tracer(__name__)
_meter = metrics.get_meter(__name__)
_jobs_processed_counter: Counter = _meter.create_counter(
    "worker.jobs_processed",
    description="Number of queue messages the worker finished handling, by outcome.",
)
_job_duration_histogram: Histogram = _meter.create_histogram(
    "worker.job_duration_seconds",
    unit="s",
    description="Time spent handling a single queue message end to end.",
)
_job_cost_counter: Counter = _meter.create_counter(
    "worker.job_cost_usd",
    unit="usd",
    description=(
        "Estimated Azure AI Content Understanding cost incurred per successfully "
        "processed document (see app.pricing for the per-page rate assumptions)."
    ),
)
_pipeline_duration_histogram: Histogram = _meter.create_histogram(
    "worker.job_pipeline_duration_seconds",
    unit="s",
    description=(
        "End-to-end time from job trigger to completion (submittedAt -> "
        "completedAt) for successfully processed jobs, by process and detected form."
    ),
)
_jobs_needs_review_counter: Counter = _meter.create_counter(
    "worker.jobs_needs_review",
    description=(
        "Number of successfully processed jobs flagged for human review because "
        "one or more extracted fields were below the confidence threshold."
    ),
)
_jobs_unclassified_counter: Counter = _meter.create_counter(
    "worker.jobs_unclassified",
    description=(
        "Number of successfully processed jobs that could not be classified "
        "into any of the process's configured form types."
    ),
)
_pages_processed_counter: Counter = _meter.create_counter(
    "worker.pages_processed",
    description="Number of document pages processed by Content Understanding, by process and detected form.",
)
_emails_sent_counter: Counter = _meter.create_counter(
    "worker.notification_emails_sent",
    description="Number of review-needed notification emails successfully sent, by process and recipient.",
)
_emails_failed_counter: Counter = _meter.create_counter(
    "worker.notification_emails_failed",
    description="Number of review-needed notification emails that failed to send, by process and recipient.",
)

DEFAULT_VISIBILITY_TIMEOUT_SECONDS = 300
DEFAULT_JOB_TIMEOUT_SECONDS = 600
MAX_DEQUEUE_ATTEMPTS = 3
IDLE_SLEEP_SECONDS = 2.0


class TerminalJobError(RuntimeError):
    pass


class AnalysisClient(Protocol):
    def analyze_binary(
        self,
        analyzer_id: str,
        content: bytes,
        *,
        content_type: str = "application/octet-stream",
    ) -> str: ...

    def get_analyzer_result(self, operation_id: str) -> dict[str, Any]: ...

    def close(self) -> None: ...


@dataclass(frozen=True)
class WorkerConfig:
    visibility_timeout_seconds: int = DEFAULT_VISIBILITY_TIMEOUT_SECONDS
    job_timeout_seconds: float = DEFAULT_JOB_TIMEOUT_SECONDS
    max_dequeue_attempts: int = MAX_DEQUEUE_ATTEMPTS
    idle_sleep_seconds: float = IDLE_SLEEP_SECONDS


@dataclass(frozen=True)
class WorkerDependencies:
    settings: Settings
    data_store: DataStore
    blob: BlobService
    queue: QueueService
    cu_client: AnalysisClient
    judge_client: JudgeClient | None = None


def create_dependencies(settings: Settings | None = None) -> WorkerDependencies:
    resolved_settings = settings or get_settings()
    store = create_data_store(resolved_settings)
    blob = BlobService(resolved_settings)
    queue = QueueService(resolved_settings)
    cu_client = CuClient(resolved_settings)
    judge_client: JudgeClient | None = None
    if resolved_settings.judge_enabled:
        try:
            judge_client = JudgeClient(resolved_settings)
        except JudgeNotConfiguredError:
            logger.warning(
                "JUDGE_ENABLED is true but the judge could not be configured; "
                "continuing without judge pre-judgements.",
                exc_info=True,
            )
    store.ensure_schema()
    blob.ensure_container()
    queue.ensure_queue()
    return WorkerDependencies(
        settings=resolved_settings,
        data_store=store,
        blob=blob,
        queue=queue,
        cu_client=cu_client,
        judge_client=judge_client,
    )


def close_dependencies(dependencies: WorkerDependencies) -> None:
    dependencies.cu_client.close()
    if dependencies.judge_client is not None:
        dependencies.judge_client.close()


def _install_stop_handlers(stop: threading.Event) -> None:
    """Request a graceful stop on SIGTERM/SIGINT.

    The in-flight message is finished (or, if the container is killed first, it
    becomes visible again after the visibility timeout and is redelivered; the
    handler is idempotent for already-succeeded jobs), then the loop exits.
    """

    def _handle(signum: int, _frame: object) -> None:
        logger.info("Received signal %s; finishing the current message then stopping.", signum)
        stop.set()

    for sig in (signal.SIGTERM, signal.SIGINT):
        try:
            signal.signal(sig, _handle)
        except ValueError:  # not in the main thread (e.g. tests)
            pass


def run_worker(
    *,
    once: bool = False,
    config: WorkerConfig | None = None,
    stop: threading.Event | None = None,
) -> int:
    init_observability(service_name="enterprise-idp-worker", settings=get_settings())
    dependencies = create_dependencies()
    resolved_config = config or WorkerConfig()
    stop_event = stop or threading.Event()
    if stop is None:
        _install_stop_handlers(stop_event)
    try:
        reconcile_running_jobs(dependencies, config=resolved_config)
        while not stop_event.is_set():
            processed = process_next_message(dependencies, config=resolved_config)
            if once:
                return 0
            if not processed:
                stop_event.wait(resolved_config.idle_sleep_seconds)
        logger.info("Worker stopped cleanly.")
        return 0
    finally:
        close_dependencies(dependencies)


def process_next_message(
    dependencies: WorkerDependencies,
    *,
    config: WorkerConfig | None = None,
) -> bool:
    resolved_config = config or WorkerConfig()
    messages = dependencies.queue.receive_messages(
        max_messages=1,
        visibility_timeout=resolved_config.visibility_timeout_seconds,
    )
    if not messages:
        return False

    queue_message = messages[0]
    try:
        payload = JobQueueMessage.model_validate_json(queue_message.content)
    except ValidationError:
        logger.exception("Discarding invalid queue message.")
        dependencies.queue.delete_message(queue_message)
        return True

    attempt = int(queue_message.dequeue_count or 1)
    started_at = time.perf_counter()
    with correlation_scope(payload.correlationId), tracer.start_as_current_span(
        "worker.dequeue"
    ) as span:
        set_span_attributes(
            span,
            correlation_id=payload.correlationId,
            job_id=payload.jobId,
            process_id=payload.processId,
        )
        logger.info(
            "Dequeued job %s for process %s attempt=%s",
            payload.jobId,
            payload.processId,
            attempt,
        )
        try:
            terminal = handle_queue_message(
                dependencies,
                payload=payload,
                attempt=attempt,
                config=resolved_config,
            )
            outcome = "success" if terminal else "retry"
        except Exception:
            logger.exception("Unexpected worker failure while handling job %s.", payload.jobId)
            terminal = False
            outcome = "error"

    _jobs_processed_counter.add(1, {"outcome": outcome, "process_id": payload.processId})
    _job_duration_histogram.record(
        time.perf_counter() - started_at,
        {"outcome": outcome, "process_id": payload.processId},
    )

    if terminal:
        dependencies.queue.delete_message(queue_message)
    return True


def handle_queue_message(
    dependencies: WorkerDependencies,
    *,
    payload: JobQueueMessage,
    attempt: int,
    config: WorkerConfig,
) -> bool:
    if attempt > config.max_dequeue_attempts:
        mark_missing_or_failed_job(
            dependencies,
            process_id=payload.processId,
            job_id=payload.jobId,
            attempt=attempt,
            error=(
                "Job exceeded the maximum dequeue attempts before processing could begin."
            ),
        )
        return True

    job = try_read_job(dependencies, process_id=payload.processId, job_id=payload.jobId)
    if job is None:
        logger.info("Discarding orphaned queue message for missing job %s.", payload.jobId)
        return True

    process = try_read_process(dependencies, process_id=payload.processId)
    if process is None:
        logger.info("Discarding queue message for missing process %s.", payload.processId)
        return True

    if job.status == JobStatus.SUCCEEDED:
        logger.info("Discarding duplicate queue message for already-succeeded job %s.", payload.jobId)
        return True

    if attempt >= config.max_dequeue_attempts and job.status == JobStatus.FAILED:
        return True

    with tracer.start_as_current_span("job.persist") as span:
        set_span_attributes(
            span,
            correlation_id=payload.correlationId,
            job_id=job.id,
            process_id=job.processId,
        )
        running_job = dependencies.data_store.upsert_job(
            job.model_copy(
                update={
                    "status": JobStatus.RUNNING,
                    "attempts": max(job.attempts, attempt),
                    "error": None,
                    "completedAt": None,
                }
            )
        )
    logger.info(
        "Persisted job %s for process %s status_transition=%s->%s",
        running_job.id,
        running_job.processId,
        job.status.value,
        running_job.status.value,
    )

    try:
        content = dependencies.blob.download_bytes(payload.blobPath)
    except AzureError as exc:
        mark_terminal_failure(
            dependencies,
            running_job,
            error=f"Failed to download the source document: {exc}",
        )
        return True

    try:
        with tracer.start_as_current_span("cu.analyze.submit") as span:
            set_span_attributes(
                span,
                correlation_id=payload.correlationId,
                job_id=running_job.id,
                process_id=running_job.processId,
            )
            operation_id = dependencies.cu_client.analyze_binary(
                payload.routingAnalyzerId,
                content,
                content_type=running_job.contentType,
            )
            logger.info(
                "Submitted CU analysis for job %s process %s analyzer_id=%s operation_id=%s",
                running_job.id,
                running_job.processId,
                payload.routingAnalyzerId,
                operation_id,
            )
        with tracer.start_as_current_span("cu.analyze.poll") as span:
            set_span_attributes(
                span,
                correlation_id=payload.correlationId,
                job_id=running_job.id,
                process_id=running_job.processId,
            )
            result_body = poll_for_result(
                dependencies.cu_client,
                operation_id=operation_id,
                job_timeout_seconds=config.job_timeout_seconds,
            )
            logger.info(
                "CU analysis completed for job %s process %s operation_id=%s status=%s",
                running_job.id,
                running_job.processId,
                operation_id,
                result_body.get("status"),
            )
        mapped_result = map_analysis_result(
            result_body,
            allowed_analyzers=process.allowedAnalyzers,
            confidence_threshold=payload.confidenceThreshold,
        )
    except TerminalJobError as exc:
        mark_terminal_failure(dependencies, running_job, error=str(exc))
        return True
    except (ContentUnderstandingError, ResultMappingError, AzureError) as exc:
        if attempt >= config.max_dequeue_attempts:
            mark_terminal_failure(
                dependencies,
                running_job.model_copy(update={"attempts": max(running_job.attempts, attempt)}),
                error=f"Job exhausted retries after worker failure: {exc}",
            )
            return True
        with tracer.start_as_current_span("job.persist") as span:
            set_span_attributes(
                span,
                correlation_id=payload.correlationId,
                job_id=running_job.id,
                process_id=running_job.processId,
            )
            dependencies.data_store.upsert_job(
                running_job.model_copy(
                    update={
                        "status": JobStatus.QUEUED,
                        "attempts": max(running_job.attempts, attempt),
                        "error": str(exc),
                        "completedAt": None,
                    }
                )
            )
        logger.warning("Returning job %s to queued state after failure: %s", payload.jobId, exc)
        return False
    finalize_success(
        dependencies,
        job=running_job.model_copy(update={"attempts": max(running_job.attempts, attempt)}),
        process=process,
        payload=payload,
        mapped_result=mapped_result,
    )
    return True


def poll_for_result(
    cu_client: AnalysisClient,
    *,
    operation_id: str,
    job_timeout_seconds: float,
) -> dict[str, Any]:
    deadline = time.monotonic() + job_timeout_seconds
    started_at = time.monotonic()

    while True:
        result = cu_client.get_analyzer_result(operation_id)
        status = result.get("status")
        if status == "Succeeded":
            return result
        if status == "Failed":
            raise TerminalJobError(_operation_error_message(result))
        if time.monotonic() >= deadline:
            raise TerminalJobError("Content Understanding analysis timed out.")

        elapsed = time.monotonic() - started_at
        time.sleep(2 if elapsed < 30 else 5)


def reconcile_running_jobs(
    dependencies: WorkerDependencies,
    *,
    config: WorkerConfig | None = None,
) -> None:
    resolved_config = config or WorkerConfig()
    cutoff = datetime.now(UTC) - timedelta(seconds=resolved_config.job_timeout_seconds)
    stuck_jobs = dependencies.data_store.list_running_jobs_before(cutoff)
    if not stuck_jobs:
        return

    logger.info("Reconciling %s stuck running job(s).", len(stuck_jobs))
    for job in stuck_jobs:
        if job.attempts >= max(1, resolved_config.max_dequeue_attempts - 1):
            mark_terminal_failure(
                dependencies,
                job,
                error="Job remained stuck in running after reconciliation retry.",
            )
            continue

        with tracer.start_as_current_span("job.persist") as span:
            set_span_attributes(
                span,
                correlation_id=job.correlationId,
                job_id=job.id,
                process_id=job.processId,
            )
            dependencies.data_store.upsert_job(
                job.model_copy(
                    update={
                        "status": JobStatus.QUEUED,
                        "error": None,
                        "completedAt": None,
                    }
                )
            )
        logger.info(
            "Persisted reconciled job %s for process %s status_transition=%s->%s",
            job.id,
            job.processId,
            job.status.value,
            JobStatus.QUEUED.value,
        )


def finalize_success(
    dependencies: WorkerDependencies,
    *,
    job: JobDocument,
    process: BusinessProcessDocument,
    payload: JobQueueMessage,
    mapped_result: MappedJobResult,
) -> None:
    notification_sent = job.notificationSent
    if mapped_result.confidence_violations and not notification_sent and not (
        dependencies.settings.smtp_host
    ):
        logger.info("SMTP_HOST is not set; skipping review email for job %s.", job.id)
    elif mapped_result.confidence_violations and not notification_sent:
        try:
            with tracer.start_as_current_span("notify.email") as span:
                set_span_attributes(
                    span,
                    correlation_id=payload.correlationId,
                    job_id=job.id,
                    process_id=job.processId,
                )
                logger.info(
                    "Sending notification email for job %s process %s violation_paths=%s",
                    job.id,
                    job.processId,
                    mapped_result.confidence_violations,
                )
                send_notification_email(
                    dependencies.settings,
                    process=process,
                    job=job,
                    violations=mapped_result.confidence_violations,
                )
            notification_sent = True
            _emails_sent_counter.add(
                1, {"process_id": job.processId, "recipient": process.ownerEmail}
            )
        except (OSError, smtplib.SMTPException):
            logger.exception("Failed to send notification email for job %s.", job.id)
            _emails_failed_counter.add(
                1, {"process_id": job.processId, "recipient": process.ownerEmail}
            )

    field_summaries = summarize_fields_for_logging(mapped_result.fields)
    judge_review = run_judge(
        dependencies,
        job=job,
        payload=payload,
        mapped_result=mapped_result,
    )
    with tracer.start_as_current_span("job.persist") as span:
        set_span_attributes(
            span,
            correlation_id=payload.correlationId,
            job_id=job.id,
            process_id=job.processId,
        )
        dependencies.data_store.upsert_job(
            job.model_copy(
                update={
                    "status": JobStatus.SUCCEEDED,
                    "completedAt": datetime.now(UTC),
                    "detectedForm": mapped_result.detected_form,
                    "detectedFormName": mapped_result.detected_form_name,
                    "unclassified": mapped_result.unclassified,
                    "pages": mapped_result.pages,
                    "fields": mapped_result.fields,
                    "confidenceViolations": mapped_result.confidence_violations,
                    "notificationSent": notification_sent,
                    "judge": judge_review,
                    "error": None,
                    "attempts": max(job.attempts, 1),
                }
            )
        )
    logger.info(
        "Persisted job %s for process %s status=%s detected_form=%s "
        "field_count=%s field_summaries=%s violation_count=%s notification_sent=%s",
        job.id,
        job.processId,
        JobStatus.SUCCEEDED.value,
        mapped_result.detected_form,
        len(field_summaries),
        field_summaries,
        len(mapped_result.confidence_violations),
        notification_sent,
    )
    form_labels = {
        "process_id": job.processId,
        "detected_form": mapped_result.detected_form or "unclassified",
    }
    _job_cost_counter.add(estimate_document_cost_usd(len(mapped_result.pages)), form_labels)
    _pages_processed_counter.add(len(mapped_result.pages), form_labels)
    _pipeline_duration_histogram.record(
        (datetime.now(UTC) - job.submittedAt).total_seconds(), form_labels
    )
    # Also recorded as a span with the job's real elapsed wall-clock
    # interval (submittedAt -> now), not just an OTel histogram: Azure
    # Monitor's custom-metrics exporter drops histogram bucket boundaries,
    # so true p50/p95 cannot be reconstructed from the metric above in
    # production — this span's `DurationMs` can be percentile-queried
    # directly in Application Insights (see docs/spec/TECHNOLOGY.md
    # "Dashboards").
    record_duration_span(
        tracer,
        "job.pipeline",
        start_time=job.submittedAt,
        attributes=form_labels,
    )
    if mapped_result.confidence_violations:
        _jobs_needs_review_counter.add(1, form_labels)
    if mapped_result.unclassified:
        _jobs_unclassified_counter.add(1, {"process_id": job.processId})


def run_judge(
    dependencies: WorkerDependencies,
    *,
    job: JobDocument,
    payload: JobQueueMessage,
    mapped_result: MappedJobResult,
) -> JudgeReview | None:
    """Best-effort Foundry AI Agent Judge pre-judgement for low-confidence
    fields. Returns `None` whenever there is nothing to judge or the judge
    is unavailable/disabled; any judge failure is caught here and never
    fails the job or blocks the pipeline — the job proceeds exactly as it
    would without a judge, just without a recommendation pill."""
    if dependencies.judge_client is None or not mapped_result.confidence_violations:
        return None
    if not mapped_result.markdown:
        logger.info("Skipping judge for job %s: no OCR/markdown evidence available.", job.id)
        return None

    flagged_fields = collect_flagged_fields(
        mapped_result.fields,
        confidence_violations=mapped_result.confidence_violations,
        max_fields=dependencies.settings.judge_max_fields,
    )
    if not flagged_fields:
        return None

    with tracer.start_as_current_span("judge.adjudicate") as span:
        set_span_attributes(
            span,
            correlation_id=payload.correlationId,
            job_id=job.id,
            process_id=job.processId,
        )
        span.set_attribute("judge.field_count", len(flagged_fields))
        try:
            user_message = build_user_message(mapped_result.markdown, flagged_fields)
            raw_reply = dependencies.judge_client.adjudicate(
                instructions=JUDGE_INSTRUCTIONS, user_message=user_message
            )
            review = build_judge_review(
                raw_reply,
                flagged_fields={field.path: field.value for field in flagged_fields},
                model=dependencies.settings.judge_model_deployment,
                evaluated_at=datetime.now(UTC),
            )
        except JudgeError as exc:
            last_error = getattr(exc, "last_error", None)
            logger.warning(
                "Judge adjudication failed for job %s: %s (last_error=%s)",
                job.id,
                exc,
                last_error,
                exc_info=True,
            )
            span.set_attribute("judge.status", "failed")
            return JudgeReview(
                status="failed",
                recommendation="unknown",
                findings=[],
                evaluatedAt=datetime.now(UTC),
                model=dependencies.settings.judge_model_deployment,
                error=f"{exc} (last_error={last_error})" if last_error else str(exc),
            )
        span.set_attribute("judge.status", review.status.value)
        span.set_attribute("judge.recommendation", review.recommendation.value)
        logger.info(
            "Judge adjudicated job %s process %s status=%s recommendation=%s finding_count=%s",
            job.id,
            job.processId,
            review.status.value,
            review.recommendation.value,
            len(review.findings),
        )
        return review



def mark_terminal_failure(
    dependencies: WorkerDependencies,
    job: JobDocument,
    *,
    error: str,
) -> None:
    with tracer.start_as_current_span("job.persist") as span:
        set_span_attributes(
            span,
            correlation_id=job.correlationId,
            job_id=job.id,
            process_id=job.processId,
        )
        dependencies.data_store.upsert_job(
            job.model_copy(
                update={
                    "status": JobStatus.FAILED,
                    "completedAt": datetime.now(UTC),
                    "error": error,
                }
            )
        )
    logger.error(
        "Persisted job %s for process %s status=%s error=%s",
        job.id,
        job.processId,
        JobStatus.FAILED.value,
        error,
    )


def mark_missing_or_failed_job(
    dependencies: WorkerDependencies,
    *,
    process_id: str,
    job_id: str,
    attempt: int,
    error: str,
) -> None:
    job = try_read_job(dependencies, process_id=process_id, job_id=job_id)
    if job is None:
        return
    mark_terminal_failure(
        dependencies,
        job.model_copy(update={"attempts": max(job.attempts, attempt)}),
        error=error,
    )


def try_read_job(
    dependencies: WorkerDependencies,
    *,
    process_id: str,
    job_id: str,
) -> JobDocument | None:
    try:
        return dependencies.data_store.read_job(process_id, job_id)
    except DocumentNotFoundError:
        return None


def try_read_process(
    dependencies: WorkerDependencies,
    *,
    process_id: str,
) -> BusinessProcessDocument | None:
    try:
        return dependencies.data_store.read_process(process_id)
    except DocumentNotFoundError:
        return None


def send_notification_email(
    settings: Settings,
    *,
    process: BusinessProcessDocument,
    job: JobDocument,
    violations: list[str],
) -> None:
    review_url = f"{settings.web_origin.rstrip('/')}/processes/{process.id}/jobs/{job.id}"
    body = "\n".join(
        [
            "The following extracted fields were below the configured average confidence threshold:",
            "",
            f"Process: {process.name}",
            f"Job ID: {job.id}",
            f"File: {job.fileName}",
            "",
            *[f"- {path}" for path in violations],
            "",
            f"Review this document: {review_url}",
        ]
    )
    message = MailMessage(
        to=process.ownerEmail,
        subject=f"[Enterprise IDP] Review needed for {job.fileName}",
        body=body,
        sender=settings.mail_from_address,
    )
    get_mail_sender(settings).send(message)


def summarize_fields_for_logging(fields: list[Field]) -> list[dict[str, object]]:
    summaries: list[dict[str, object]] = []
    for field in fields:
        _collect_field_summaries(field, summaries=summaries)
    return summaries


def _collect_field_summaries(field: Field, *, summaries: list[dict[str, object]]) -> None:
    if isinstance(field, ArrayField):
        for item in field.items or []:
            _collect_field_summaries(item, summaries=summaries)
        return
    if isinstance(field, ObjectField):
        for child in (field.properties or {}).values():
            _collect_field_summaries(child, summaries=summaries)
        return
    summaries.append(
        {
            "path": field.path,
            "type": field.type,
            "confidence": field.confidence,
            "page": field.page,
        }
    )


def _operation_error_message(result: dict[str, Any]) -> str:
    raw_error = result.get("error")
    if isinstance(raw_error, dict):
        code = raw_error.get("code")
        message = raw_error.get("message")
        if isinstance(code, str) and isinstance(message, str):
            return f"{code}: {message}"
        if isinstance(message, str):
            return message
    raw_message = result.get("message")
    if isinstance(raw_message, str) and raw_message:
        return raw_message
    return "Content Understanding analysis failed."


def _parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Enterprise IDP worker")
    parser.add_argument(
        "--once",
        action="store_true",
        help="Process at most one visible queue message, then exit.",
    )
    return parser.parse_args()


def main() -> int:
    args = _parse_args()
    return run_worker(once=args.once)


if __name__ == "__main__":
    raise SystemExit(main())
