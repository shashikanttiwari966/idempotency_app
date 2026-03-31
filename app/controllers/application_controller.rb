class ApplicationController < ActionController::API
  rescue_from ActionController::ParameterMissing do |e|
    render json: { error: e.message }, status: :bad_request
  end
 
  rescue_from ActiveRecord::RecordNotFound do |e|
    render json: { error: "Record not found" }, status: :not_found
  end
 
  rescue_from StandardError do |e|
    Rails.logger.error("[ApplicationController] Unhandled error: #{e.class} – #{e.message}\n#{e.backtrace&.first(5)&.join("\n")}")
    render json: { error: "Internal server error" }, status: :internal_server_error
  end
end