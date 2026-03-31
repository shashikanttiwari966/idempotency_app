# Runs periodically (e.g. every 5 minutes via Sidekiq-Cron or Heroku Scheduler).
# Detects requests that are still "processing" but whose worker died
# and re-queues them so they are not permanently stuck.
#
class StaleLockCleanupJob < ApplicationJob
  queue_as :maintenance

  def perform
    stale = Request.stale_locked

    if stale.empty?
      Rails.logger.info("[StaleLockCleanupJob] No stale locks found")
      return
    end

    Rails.logger.warn("[StaleLockCleanupJob] Found #{stale.count} stale lock(s)")

    stale.each do |req|
      Rails.logger.warn("[StaleLockCleanupJob] Releasing stale lock id=#{req.id} locked_by=#{req.locked_by} locked_at=#{req.locked_at}")

      # Reset to failed so the retry path in ProcessRequestJob can re-queue it
      req.update_columns(
        status:    "failed",
        locked_at: nil,
        locked_by: nil,
        error_message: "Stale lock detected – worker likely crashed"
      )

      if req.retriable?
        ProcessRequestJob.perform_later(req.id.to_s)
        Rails.logger.info("[StaleLockCleanupJob] Re-enqueued id=#{req.id}")
      else
        Rails.logger.error("[StaleLockCleanupJob] id=#{req.id} exhausted retries, left as failed")
      end
    end
  end
end