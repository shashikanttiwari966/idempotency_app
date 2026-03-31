class Request < ApplicationRecord
  STATUSES = %w[pending processing completed failed cancelled].freeze
  TERMINAL_STATUSES = %w[completed cancelled].freeze
  LOCK_TIMEOUT = 10.minutes  # stale-lock detection threshold

  validates :idempotency_key, presence: true, uniqueness: true, length: { maximum: 255 }
  validates :status, inclusion: { in: STATUSES }
  validates :request_type, presence: true
  validates :attempt_count, numericality: { greater_than_or_equal_to: 0 }
  validates :max_attempts, numericality: { greater_than: 0 }

  scope :pending,    -> { where(status: "pending") }
  scope :processing, -> { where(status: "processing") }
  scope :completed,  -> { where(status: "completed") }
  scope :failed,     -> { where(status: "failed") }
  scope :cancelled,  -> { where(status: "cancelled") }
  scope :retriable,  -> { where(status: "failed").where("attempt_count < max_attempts") }

  # Stale locks: worker died without releasing the lock
  scope :stale_locked, -> {
    where(status: "processing")
      .where("locked_at < ?", LOCK_TIMEOUT.ago)
  }

  STATUSES.each do |s|
    define_method(:"#{s}?") { status == s }
  end

  def terminal?
    TERMINAL_STATUSES.include?(status)
  end

  def retriable?
    failed? && attempt_count < max_attempts
  end

  def exhausted?
    failed? && attempt_count >= max_attempts
  end

  # ── Atomic lock acquisition (prevents race conditions) ─────────────────────
  # Returns true only if THIS process successfully acquired the lock.
  # Uses a single UPDATE ... WHERE to guarantee atomicity.
  def acquire_lock!(worker_id)
    rows = self.class.where(id: id)
                     .where(status: %w[pending failed])
                     .where("attempt_count < max_attempts")
                     .update_all(
                       status: "processing",
                       locked_at: Time.current,
                       locked_by: worker_id,
                       attempt_count: attempt_count + 1
                     )
    rows == 1
  end

  # Release lock on success
  def complete!(result_data)
    update!(
      status: "completed",
      result: result_data,
      locked_at: nil,
      locked_by: nil,
      completed_at: Time.current
    )
  end

  # Release lock on failure; decide whether to re-queue
  def fail!(message)
    new_status = attempt_count >= max_attempts ? "failed" : "failed"
    update!(
      status: new_status,
      error_message: message,
      locked_at: nil,
      locked_by: nil
    )
  end

  def cancel!
    return false if terminal?
    update!(status: "cancelled", cancelled_at: Time.current, locked_at: nil, locked_by: nil)
  end
end