Rails.application.routes.draw do
  resource  :session
  resource  :registration, only: %i[ new create ]
  resources :passwords, param: :token

  # Admin panel
  namespace :admin do
    resources :users do
      member do
        post :invite
        patch :update_password
      end
    end
    namespace :youtube do
      get    "connect",    to: "auth#connect",    as: :connect
      get    "callback",   to: "auth#callback",   as: :callback
      delete "disconnect", to: "auth#disconnect", as: :disconnect
    end
    namespace :tiktok do
      get    "connect",       to: "auth#connect",       as: :connect
      get    "callback",      to: "auth#callback",      as: :callback
      post   "refresh_token", to: "auth#refresh_token", as: :refresh_token
      post   "mode",          to: "auth#set_mode",      as: :mode
      delete "disconnect",    to: "auth#disconnect",    as: :disconnect
    end
    namespace :instagram do
      get    "connect",        to: "auth#connect",        as: :connect
      get    "callback",       to: "auth#callback",       as: :callback
      post   "select_account", to: "auth#select_account", as: :select_account
      post   "refresh_token",  to: "auth#refresh_token",  as: :refresh_token
      delete "disconnect",     to: "auth#disconnect",     as: :disconnect
    end
  end

  # Model index pages
  resources :users,            only: [ :index, :show, :edit, :update ]
  resources :media_assets,     only: [ :index, :show, :new, :create, :edit, :update ] do
    member do
      patch :archive
      patch :unarchive
    end
    collection do
      patch :bulk_archive
      patch :bulk_unarchive
    end
  end
  namespace :media_assets do
    resources :direct_uploads, only: [ :create ]
  end
  resources :planned_posts,    only: [ :index, :show, :edit, :update ] do
    member do
      post :publish
      post :verify
      post :mark_posted
      get :audio_search
      get :collaborator_search
    end
    collection do
      patch :bulk_reschedule
      delete :bulk_destroy
    end
  end
  resources :social_templates, only: [ :index, :show, :new, :create, :edit, :update, :destroy ]
  resources :known_people,     only: [ :index, :show, :new, :create, :edit, :update, :destroy ]
  resources :insights,         only: [ :index, :show ]
  get "llm_costs", to: "llm_costs#index", as: :llm_costs
  resources :sessions,         only: [ :index ]

  # LLM chat
  get    "chat",          to: "chats#chat",           as: :chat
  post   "chat/messages", to: "chats#create_message", as: :chat_messages
  get    "chat/messages", to: "chats#messages"
  post   "chat/model",    to: "chats#select_model",   as: :chat_model
  delete "chat",          to: "chats#destroy",        as: :destroy_chat

  # Public legal pages — must stay reachable without authentication because
  # Meta, Google and TikTok fetch them during app review.
  get "tos",     to: "pages#tos",     as: :tos
  get "privacy", to: "pages#privacy", as: :privacy

  # Reveal health status on /up that returns 200 if the app boots with no exceptions, otherwise 500.
  # Can be used by load balancers and uptime monitors to verify that the app is live.
  get "up" => "rails/health#show", as: :rails_health_check

  # PWA files from app/views/pwa/*. The manifest and service worker have to be
  # reachable without a session: iOS fetches them before the user signs in, and
  # a redirect to the login page would register a service worker that is an
  # HTML document.
  get "manifest" => "rails/pwa#manifest", as: :pwa_manifest
  get "service-worker" => "rails/pwa#service_worker", as: :pwa_service_worker

  # Web Push endpoint registration (one row per browser, per user).
  resources :push_subscriptions, only: %i[create destroy], param: :endpoint

  # API endpoints
  namespace :api do
    resources :planned_posts, only: [ :index, :show, :create, :update, :destroy ] do
      collection do
        post :bulk_create
      end
    end
    resources :media_assets, only: [ :index, :show ] do
      member do
        patch :archive
        patch :unarchive
      end
    end
  end

  # Public product overview. Platform app reviewers open the site's root URL and
  # reject a bare sign-in redirect, so unauthenticated visitors get a real page;
  # signed-in users are bounced on to the dashboard by PagesController#home.
  root to: "pages#home"

   # Mission Control
   mount MissionControl::Jobs::Engine, at: "/jobs"
end
