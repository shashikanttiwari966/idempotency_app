# spec/models/request_spec.rb
require "rails_helper"

RSpec.describe Request, type: :model do
  subject(:req) { build(:request) }

  # ── Validations ─────────────────────────────────────────────────────────────
  it { is_expected.to validate_presence_of(:idempotency_key) }
  it { is_expected.to validate_presence_of(:request_type) }
  it { is_expected.to validate_inclusion_of(:status).in_array(Request::STATUSES) }

  describe "uniqueness of idempotency_key" do
    before { create(:request, idempotency_key: "dup-key") }

    it "rejects a duplicate key" do
      dupe = build(:request, idempotency_key: "dup-key")
      expect(dupe).not_to be_valid
      expect(dupe.errors[:idempotency_key]).to include("has already been taken")
    end
  end

  # ── Status helpers ───────────────────────────────────────────────────────────
  Request::STATUSES.each do |status|
    it "responds to #{status}? predicate" do
      req.status = status
      expect(req.public_send(:"#{status}?")).to be true
    end
  end

  describe "#terminal?" do
    it "is true for completed" do
      expect(build(:request, status: "completed")).to be_terminal
    end

    it "is true for cancelled" do
      expect(build(:request, status: "cancelled")).to be_terminal
    end

    it "is false for pending" do
      expect(build(:request, status: "pending")).not_to be_terminal
    end
  end

  describe "#retriable?" do
    it "is true when failed and attempts remain" do
      req = build(:request, status: "failed", attempt_count: 1, max_attempts: 3)
      expect(req).to be_retriable
    end

    it "is false when attempts exhausted" do
      req = build(:request, status: "failed", attempt_count: 3, max_attempts: 3)
      expect(req).not_to be_retriable
    end
  end

  # ── Atomic lock ──────────────────────────────────────────────────────────────
  describe "#acquire_lock!" do
    let!(:req) { create(:request, status: "pending", attempt_count: 0, max_attempts: 3) }

    it "returns true and transitions to processing for the first caller" do
      expect(req.acquire_lock!("worker-1")).to be true
      req.reload
      expect(req.status).to eq("processing")
      expect(req.locked_by).to eq("worker-1")
      expect(req.attempt_count).to eq(1)
    end

    it "returns false for a second concurrent caller" do
      req.acquire_lock!("worker-1")
      expect(req.acquire_lock!("worker-2")).to be false
    end

    it "returns false when attempts exhausted" do
      req.update!(attempt_count: 3, max_attempts: 3)
      expect(req.acquire_lock!("worker-1")).to be false
    end
  end

  # ── Scopes ───────────────────────────────────────────────────────────────────
  describe ".stale_locked" do
    it "returns processing requests with old locked_at" do
      stale = create(:request, status: "processing", locked_at: 15.minutes.ago)
      fresh = create(:request, status: "processing", locked_at: 2.minutes.ago)
      expect(Request.stale_locked).to include(stale)
      expect(Request.stale_locked).not_to include(fresh)
    end
  end

  # ── Cancel ───────────────────────────────────────────────────────────────────
  describe "#cancel!" do
    it "cancels a pending request" do
      req = create(:request, status: "pending")
      expect(req.cancel!).to be true
      expect(req.reload.status).to eq("cancelled")
    end

    it "cannot cancel a completed request" do
      req = create(:request, status: "completed")
      expect(req.cancel!).to be false
    end
  end
end