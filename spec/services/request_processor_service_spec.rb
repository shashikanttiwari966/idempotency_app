# spec/services/request_processor_service_spec.rb
require "rails_helper"

RSpec.describe RequestProcessorService do
  def make_request(type, payload = {})
    build(:request, request_type: type, payload: payload)
  end

  describe ".call" do
    context "payment" do
      it "returns a result hash with transaction_id" do
        req = make_request("payment", { "amount" => 50.0 })
        allow_any_instance_of(described_class).to receive(:simulate_latency)
        allow_any_instance_of(described_class).to receive(:simulate_downstream_failure!)

        result = described_class.call(req)
        expect(result[:transaction_id]).to be_present
        expect(result[:amount]).to eq(50.0)
      end

      it "raises NonRetriableError when amount is 0" do
        req = make_request("payment", { "amount" => 0 })
        expect { described_class.call(req) }
          .to raise_error(RequestProcessorService::NonRetriableError, /positive/)
      end
    end

    context "notification" do
      it "returns message_id and recipient" do
        req = make_request("notification", { "recipient" => "a@b.com" })
        allow_any_instance_of(described_class).to receive(:simulate_latency)

        result = described_class.call(req)
        expect(result[:recipient]).to eq("a@b.com")
        expect(result[:message_id]).to be_present
      end

      it "raises NonRetriableError when recipient is missing" do
        req = make_request("notification", {})
        expect { described_class.call(req) }
          .to raise_error(RequestProcessorService::NonRetriableError, /recipient/)
      end
    end

    context "unknown request_type" do
      it "raises NonRetriableError" do
        req = make_request("unknown_type")
        expect { described_class.call(req) }
          .to raise_error(RequestProcessorService::NonRetriableError, /Unknown request_type/)
      end
    end
  end
end