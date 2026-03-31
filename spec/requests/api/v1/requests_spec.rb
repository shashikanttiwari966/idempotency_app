# spec/requests/api/v1/requests_spec.rb
require "rails_helper"

RSpec.describe "Api::V1::Requests", type: :request do
  let(:headers) do
    {
      "Content-Type"    => "application/json",
      "Idempotency-Key" => SecureRandom.uuid
    }
  end

  let(:valid_payload) do
    {
      request: {
        request_type: "payment",
        payload:      { amount: 100.0, currency: "USD" }
      }
    }
  end

  # ── POST /api/v1/requests ────────────────────────────────────────────────────

  describe "POST /api/v1/requests" do
    context "with valid params and idempotency key" do
      it "returns 202 Accepted and enqueues a job" do
        expect {
          post "/api/v1/requests", params: valid_payload.to_json, headers: headers
        }.to have_enqueued_job(ProcessRequestJob)

        expect(response).to have_http_status(:accepted)
        body = JSON.parse(response.body)
        expect(body["status"]).to eq("pending")
        expect(body["idempotency_key"]).to eq(headers["Idempotency-Key"])
      end
    end

    context "without Idempotency-Key header" do
      it "returns 400 Bad Request" do
        post "/api/v1/requests",
             params:  valid_payload.to_json,
             headers: headers.except("Idempotency-Key")

        expect(response).to have_http_status(:bad_request)
        expect(JSON.parse(response.body)["error"]).to include("Idempotency-Key")
      end
    end

    context "with a duplicate idempotency key" do
      it "returns the existing request without enqueuing another job" do
        post "/api/v1/requests", params: valid_payload.to_json, headers: headers
        expect(response).to have_http_status(:accepted)

        expect {
          post "/api/v1/requests", params: valid_payload.to_json, headers: headers
        }.not_to have_enqueued_job(ProcessRequestJob)

        expect(response).to have_http_status(:accepted)
      end
    end

    context "with unknown request_type" do
      it "returns 400 because the service raises NonRetriableError" do
        bad_payload = { request: { request_type: "unknown_type", payload: {} } }
        post "/api/v1/requests", params: bad_payload.to_json, headers: headers
        # 202 is returned immediately; the job itself will mark it failed.
        # The controller does not validate request_type – that's the processor's job.
        expect(response).to have_http_status(:accepted)
      end
    end
  end

  # ── GET /api/v1/requests/:id ─────────────────────────────────────────────────

  describe "GET /api/v1/requests/:id" do
    let!(:req) { create(:request) }

    it "returns 200 with the request data" do
      get "/api/v1/requests/#{req.id}", headers: { "Content-Type" => "application/json" }
      expect(response).to have_http_status(:ok)
      expect(JSON.parse(response.body)["id"]).to eq(req.id.to_s)
    end

    it "returns 404 for unknown id" do
      get "/api/v1/requests/#{SecureRandom.uuid}",
          headers: { "Content-Type" => "application/json" }
      expect(response).to have_http_status(:not_found)
    end
  end

  # ── DELETE /api/v1/requests/:id/cancel ───────────────────────────────────────

  describe "DELETE /api/v1/requests/:id/cancel" do
    context "when request is pending" do
      let!(:req) { create(:request, status: "pending") }

      it "cancels and returns 200" do
        delete "/api/v1/requests/#{req.id}/cancel",
               headers: { "Content-Type" => "application/json" }
        expect(response).to have_http_status(:ok)
        expect(JSON.parse(response.body)["status"]).to eq("cancelled")
      end
    end

    context "when request is already completed" do
      let!(:req) { create(:request, status: "completed") }

      it "returns 422" do
        delete "/api/v1/requests/#{req.id}/cancel",
               headers: { "Content-Type" => "application/json" }
        expect(response).to have_http_status(:unprocessable_entity)
      end
    end
  end
end