# Dispatches to the correct handler based on request_type.
# Every handler must return a plain Hash on success or raise on failure.
#
# Raising NonRetriableError tells the job NOT to schedule another attempt.
# Any other StandardError is treated as transient and WILL be retried (up to max_attempts).
#
class RequestProcessorService
  # Raised when retrying would be pointless (auth failure, bad payload, etc.)
  class NonRetriableError < StandardError; end

  HANDLERS = {
    "payment"      => :process_payment,
    "notification" => :process_notification,
    "report"       => :process_report
  }.freeze

  def self.call(request_record)
    new(request_record).call
  end

  def initialize(request_record)
    @request = request_record
  end

  def call
    handler = HANDLERS[@request.request_type]
    raise NonRetriableError, "Unknown request_type: #{@request.request_type}" unless handler

    send(handler)
  end

  private

  # ── Handlers ────────────────────────────────────────────────────────────────

  def process_payment
    payload = @request.payload
    amount  = payload["amount"].to_f

    raise NonRetriableError, "amount must be positive" unless amount.positive?

    # Simulate downstream latency
    simulate_latency(1..3)

    # Simulate intermittent downstream failure (~20% of the time) so retry logic is exercised
    simulate_downstream_failure!(probability: 0.2)

    {
      transaction_id: SecureRandom.hex(12),
      amount:         amount,
      currency:       payload["currency"] || "USD",
      processed_at:   Time.current.iso8601
    }
  end

  def process_notification
    payload = @request.payload
    raise NonRetriableError, "recipient is required" if payload["recipient"].blank?

    simulate_latency(0.5..1.5)

    {
      message_id:  SecureRandom.uuid,
      recipient:   payload["recipient"],
      channel:     payload["channel"] || "email",
      sent_at:     Time.current.iso8601
    }
  end

  def process_report
    simulate_latency(2..5)   # reports are slow

    {
      report_id:    SecureRandom.uuid,
      generated_at: Time.current.iso8601,
      row_count:    rand(100..10_000)
    }
  end

  # ── Simulation helpers ───────────────────────────────────────────────────────

  def simulate_latency(range)
    sleep(rand(range))
  end

  # Raises a transient RuntimeError with the given probability.
  def simulate_downstream_failure!(probability: 0.2)
    if rand < probability
      raise "Downstream service temporarily unavailable (simulated)"
    end
  end
end