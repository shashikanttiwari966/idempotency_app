FactoryBot.define do
  factory :request do
    idempotency_key { SecureRandom.uuid }
    request_type    { "payment" }
    payload         { { "amount" => 100.0, "currency" => "USD" } }
    status          { "pending" }
    max_attempts    { 3 }
    attempt_count   { 0 }
  end
end