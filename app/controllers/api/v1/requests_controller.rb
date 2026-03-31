module Api
  module V1
    class RequestsController < ApplicationController
      before_action :set_request, only: %i[show cancel]

      # POST /api/v1/requests
      # Idempotent: safe to call multiple times with the same idempotency_key.
      def create
        idempotency_key = require_idempotency_key!
        return if performed?  # header was missing → 400 already sent

        # ── Duplicate detection ──────────────────────────────────────────────
        existing = Request.find_by(idempotency_key: idempotency_key)

        if existing
          # Return the current state of the original request; never reprocess.
          Rails.logger.info("[RequestsController] Duplicate key=#{idempotency_key} status=#{existing.status}")
          status_code = existing.completed? ? :ok : :accepted
          render json: serialize(existing), status: status_code
          return
        end

        # ── Create new request ───────────────────────────────────────────────
        request_record = Request.new(
          idempotency_key: idempotency_key,
          request_type:    create_params[:request_type],
          payload:         create_params[:payload] || {},
          max_attempts:    create_params[:max_attempts] || 3
        )

        unless request_record.save
          render json: { error: request_record.errors.full_messages.join(", ") }, status: :bad_request
          return
        end

        # ── Enqueue background job ───────────────────────────────────────────
        ProcessRequestJob.perform_later(request_record.id.to_s)

        Rails.logger.info("[RequestsController] Enqueued id=#{request_record.id} key=#{idempotency_key}")
        render json: serialize(request_record), status: :accepted

      rescue ActiveRecord::RecordNotUnique
        # Race: two concurrent requests with the same key hit the DB at the same time.
        # The unique index will reject the second INSERT; we gracefully recover.
        existing = Request.find_by!(idempotency_key: idempotency_key)
        Rails.logger.warn("[RequestsController] Race on key=#{idempotency_key}, returning existing")
        render json: serialize(existing), status: :conflict
      end

      # GET /api/v1/requests/:id
      def show
        render json: serialize(@request_record), status: :ok
      end

      # DELETE /api/v1/requests/:id
      def cancel
        if @request_record.terminal?
          render json: {
            error: "Cannot cancel a #{@request_record.status} request",
            status: @request_record.status
          }, status: :unprocessable_entity
          return
        end

        if @request_record.cancel!
          Rails.logger.info("[RequestsController] Cancelled id=#{@request_record.id}")
          render json: serialize(@request_record), status: :ok
        else
          render json: { error: "Cancellation failed" }, status: :internal_server_error
        end
      end

      private

      def set_request
        @request_record = Request.find(params[:id])
      rescue ActiveRecord::RecordNotFound
        render json: { error: "Request not found" }, status: :not_found
      end

      def create_params
        params.require(:request).permit(:request_type, :max_attempts, payload: {})
      end

      def require_idempotency_key!
        key = request.headers["Idempotency-Key"].presence
        unless key
          render json: { error: "Missing required header: Idempotency-Key" }, status: :bad_request
        end
        key
      end

      def serialize(req)
        {
          id:              req.id,
          idempotency_key: req.idempotency_key,
          status:          req.status,
          request_type:    req.request_type,
          payload:         req.payload,
          result:          req.result,
          error_message:   req.error_message,
          attempt_count:   req.attempt_count,
          max_attempts:    req.max_attempts,
          created_at:      req.created_at,
          updated_at:      req.updated_at,
          completed_at:    req.completed_at,
          cancelled_at:    req.cancelled_at
        }
      end
    end
  end
end