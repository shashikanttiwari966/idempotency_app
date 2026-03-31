# Responsibilities
# ─────────────────
# 1. Acquire an atomic DB lock so only ONE worker processes each request.
# 2. Check cancellation before doing any real work.
# 3. Delegate to a typed processor service.
# 4. Mark the request completed or failed.
# 5. Decide whether to re-enqueue (retry) without creating duplicate jobs.
#
class ProcessRequestJob < ApplicationJob
  queue_as :default

  # Sidekiq retry is intentionally disabled here because WE manage retries
  # explicitly via the Request#attempt_count / max_attempts pattern.
  # This prevents Sidekiq from enqueuing duplicate jobs on crash.
  sidekiq_options retry: false

  # ── Entry point ────────────────────────────────────────────────────────────
  def perform(request_id)
    request_record = Request.find_by(id: request_id)

    unless request_record
      Rails.logger.error("[ProcessRequestJob] id=#{request_id} not found, skipping")
      return
    end

    log_prefix = "[ProcessRequestJob] id=#{request_id} key=#{request_record.idempotency_key}"

    # ── Guard: already in a terminal state ────────────────────────────────────
    if request_record.terminal?
      Rails.logger.info("#{log_prefix} already #{request_record.status}, skipping")
      return
    end

    # ── Guard: attempts exhausted ─────────────────────────────────────────────
    unless request_record.retriable? || request_record.pending?
      Rails.logger.warn("#{log_prefix} not retriable (status=#{request_record.status} attempts=#{request_record.attempt_count}/#{request_record.max_attempts})")
      return
    end

    worker_id = "#{Socket.gethostname}-#{Process.pid}-#{job_id}"

    # ── Atomic lock acquisition ───────────────────────────────────────────────
    unless request_record.acquire_lock!(worker_id)
      Rails.logger.warn("#{log_prefix} could not acquire lock (concurrent worker?), skipping")
      return
    end

    Rails.logger.info("#{log_prefix} locked by #{worker_id}, attempt #{request_record.attempt_count}/#{request_record.max_attempts}")

    # Re-load after the UPDATE so we have the latest attempt_count
    request_record.reload

    # ── Cancellation check (after lock – user may have cancelled while queued) ─
    if request_record.cancelled?
      Rails.logger.info("#{log_prefix} cancelled before processing started")
      return
    end

    # ── Process ───────────────────────────────────────────────────────────────
    result = RequestProcessorService.call(request_record)

    request_record.complete!(result)
    Rails.logger.info("#{log_prefix} completed successfully")

  rescue RequestProcessorService::NonRetriableError => e
    # Downstream said: do not retry (e.g. validation, auth error).
    Rails.logger.error("#{log_prefix} non-retriable failure: #{e.message}")
    request_record.fail!(e.message)
    # Do NOT re-enqueue.

  rescue StandardError => e
    Rails.logger.error("#{log_prefix} failure (attempt #{request_record&.attempt_count}): #{e.class} – #{e.message}")
    Rails.logger.error(e.backtrace&.first(10)&.join("\n"))

    request_record&.fail!(e.message)

    if request_record&.retriable?
      delay = backoff_delay(request_record.attempt_count)
      Rails.logger.info("#{log_prefix} re-enqueuing in #{delay}s")
      self.class.set(wait: delay.seconds).perform_later(request_id)
    else
      Rails.logger.error("#{log_prefix} max attempts reached, giving up")
    end
  end

  private

  # Exponential back-off with jitter: 5s, ~15s, ~35s …
  def backoff_delay(attempt)
    base = (5 * (2**(attempt - 1))).clamp(5, 300)
    base + rand(0..5)
  end
end