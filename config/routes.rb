Rails.application.routes.draw do
    namespace :api do
    namespace :v1 do
      resources :requests, only: %i[create show] do
        member do
          delete :cancel
        end
      end
    end
  end
 
  # Health check (useful for load balancers / k8s probes)
  get "/health", to: proc { [200, { "Content-Type" => "application/json" }, ['{"status":"ok"}']] }
end
