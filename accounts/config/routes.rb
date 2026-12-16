Rails.application.routes.draw do
  root "accounts#show"
  get "/account", to: "accounts#show"
  resource :account_deletion, only: %i[new create]
  post "/account_deletion/portal", to: "account_deletions#portal", as: :account_deletion_portal
  resource :registration, only: %i[new create]
  get "/signup", to: "registrations#new"
  resource :session, only: %i[new create show destroy]
  post "/logout", to: "sessions#destroy"
  post "/mac/interactions", to: "mac_interactions#create", format: false

  get "/verification/new", to: "verifications#new"
  post "/verification/resend", to: "verifications#resend_email"
  get "/verification", to: "verifications#show"
  post "/verification", to: "verifications#confirm"
  resource :password_reset, only: %i[new create edit]
  get "/forgot-password", to: "password_resets#new"
  post "/password_reset/complete", to: "password_resets#complete"
  post "/workspace_grants", to: "workspace_grants#create"
  post "/workspace_grants/redeem", to: "workspace_grants#redeem"
  get "/subscription", to: "subscriptions#show"
  get "/subscription/plans", to: "subscription_plans#index"
  get "/subscription/checkout", to: "subscriptions#checkout"
  post "/subscription/checkout", to: "subscriptions#create_checkout"
  delete "/subscription/checkout", to: "subscriptions#destroy_checkout"
  delete "/subscription/checkout/:attempt", to: "subscriptions#cancel_checkout_attempt"
  post "/subscription/portal", to: "subscriptions#create_portal"
  get "/subscription/receipts", to: "subscriptions#receipts"
  post "/subscription/review", to: "subscriptions#review"
  post "/subscription/confirm", to: "subscriptions#confirm"
  post "/subscription/plan", to: "subscriptions#change_plan"
  post "/subscription/cancel", to: "subscriptions#cancel"
  get "/subscription/return", to: "subscription_returns#show", as: :subscription_return
  post "/stripe/webhook", to: "stripe_webhooks#create"
  # Hosted apps (FR-182, FR-183; docs/hosted-apps/hosting-api.md).
  get "/hosting/gate", to: "hosting_gates#show", as: :hosting_gate
  post "/hosting/gate", to: "hosting_gates#create"
  # The Mac's native session buys a hosting token; the session check accepts
  # only such a token (HostingToken).
  post "/hosting_tokens", to: "hosting_tokens#create"
  post "/hosting/v1/sessions/check", to: "hosting_session_checks#check_session"
  get "/hosting/v1/accounts/:account_id/live-apps-limit", to: "hosting_calls#live_apps_limit", constraints: { account_id: /[^\/]+/ }
  post "/hosting/v1/gate-codes/redeem", to: "hosting_calls#redeem_gate_code"
  namespace :admin do
    root "users#index"
    resources :subscription_revocations, only: %i[index show] do
      post :retry_settlement, on: :member
    end
    resources :users, only: %i[index show edit update destroy] do
      resource :subscription_revocation, only: %i[new create]
      member do
        get :plans
        get :change_plan, action: :review_plan
        post :change_plan, action: :review_plan
        patch :change_plan
        get :lock, action: :confirm_lock
        patch :lock
        patch :unlock
        get :confirm_delete
        get :apps
        get :image
        put :image, action: :upload_image
        delete :image, action: :remove_image
      end
    end
    resources :apps, only: %i[index show] do
      member do
        post :make_private
        get :allow_share, action: :confirm_allow_share
        post :allow_share
        get :take_down, action: :confirm_take_down
        post :take_down
        get :rename, action: :confirm_rename
        post :rename
      end
    end
    resource :settings, only: %i[show update]
    resources :plans, param: :key, only: %i[index new create edit update] do
      post :move, on: :member
    end
    match "(*path)", to: "base#not_found", via: :all
  end
  get "/up", to: "rails/health#show"
end
