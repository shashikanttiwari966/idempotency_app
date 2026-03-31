# spec/jobs/process_request_job_spec.rb
require "rails_helper"

RSpec.describe ProcessRequestJob, type: :job do
  let(:request_record) { create(:request, status: "pending", attempt_count: 0) }

  describe "#perform" do
    context "when request does not exist" do
      it "logs and returns without raising" do
        expect { described_class.new.perform("non-existent-id") }.not_to raise_error
      end
    end

    context "when request is already terminal" do
      it "skips processing for completed requests" do
        request_record.update!(status: "completed")
        expect(RequestProcessorService).not_to receive(:call)
        described_class.new.perform(request_record.id.to_s)
      end

      it "skips processing for cancelled requests" do
        request_record.update!(status: "cancelled")
        expect(RequestProcessorService).not_to receive(:call)
        described_class.new.perform(request_record.id.to_s)
      end
    end

    context "when processing succeeds" do
      before do
        allow(RequestProcessorService).to receive(:call).and_return({ result: "ok" })
      end

      it "marks request as completed" do
        described_class.new.perform(request_record.id.to_s)
        expect(request_record.reload.status).to eq("completed")
      end
    end

    context "when a non-retriable error is raised" do
      before do
        allow(RequestProcessorService).to receive(:call)
          .and_raise(RequestProcessorService::NonRetriableError, "bad payload")
      end

      it "marks as failed and does NOT re-enqueue" do
        expect(ProcessRequestJob).not_to receive(:perform_later)
        described_class.new.perform(request_record.id.to_s)
        expect(request_record.reload.status).to eq("failed")
        expect(request_record.error_message).to eq("bad payload")
      end
    end

    context "when a transient error is raised and retries remain" do
      before do
        allow(RequestProcessorService).to receive(:call).and_raise(RuntimeError, "timeout")
        allow(request_record).to receive(:retriable?).and_return(true)
      end

      it "marks as failed and re-enqueues with delay" do
        expect(ProcessRequestJob).to receive(:set).and_call_original
        described_class.new.perform(request_record.id.to_s)
        expect(request_record.reload.status).to eq("failed")
      end
    end

    context "concurrent lock contention" do
      it "does not process if lock cannot be acquired" do
        # Simulate another worker holding the lock
        request_record.update!(status: "processing", locked_by: "other-worker", locked_at: 1.minute.ago)
        expect(RequestProcessorService).not_to receive(:call)
        described_class.new.perform(request_record.id.to_s)
      end
    end
  end
end