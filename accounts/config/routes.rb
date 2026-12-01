Rails.application.routes.draw do
  root "accounts#show"
  get "/account", to: "accounts#show"
  resource :account_deletion, only: %i[new create]
  resource :registration, only: %i[new create]
  get "/signup", to: "registrations#new"
  resource :session, only: %i[new create show destroy]
  post "/logout", to: "sessions#destroy"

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
  post "/subscription/checkout", to: "subscriptions#create_checkout"
  delete "/subscription/checkout", to: "subscriptions#destroy_checkout"
  post "/subscription/portal", to: "subscriptions#create_portal"
  get "/subscription/receipts", to: "subscriptions#receipts"
  post "/subscription/plan", to: "subscriptions#change_plan"
  post "/subscription/cancel", to: "subscriptions#cancel"
  get "/subscription/return", to: "subscription_returns#show", as: :subscription_return
  post "/stripe/webhook", to: "stripe_webhooks#create"
  namespace :admin do
    root "users#index"
    resources :users, only: %i[index show edit update destroy] do
      member do
        get :change_plan, action: :review_plan
        patch :change_plan
        get :lock, action: :confirm_lock
        patch :lock
        patch :unlock
        get :confirm_delete
        get :image
        put :image, action: :upload_image
        delete :image, action: :remove_image
      end
    end
    resource :settings, only: %i[show update]
    match "(*path)", to: "base#not_found", via: :all
  end
  get "/up", to: "rails/health#show"
end
