Rails.application.configure do
  config.lograge.enabled = true
  config.lograge.formatter = Lograge::Formatters::Json.new

  config.lograge.custom_options = lambda do |event|
    {
      request_id:      event.payload[:headers]&.fetch("X-Request-Id", nil),
      idempotency_key: event.payload[:headers]&.fetch("Idempotency-Key", nil),
      params:          event.payload[:params]&.except("controller", "action", "format")
    }.compact
  end
end