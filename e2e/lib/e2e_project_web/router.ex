defmodule E2eProjectWeb.Router do
  use BrandoWeb, :router

  import Brando.Plug.I18n
  import Brando.Router
  import Phoenix.LiveDashboard.Router
  import Plug.BasicAuth
  import BrandoAdmin.UserAuth

  @sql_sandbox Application.compile_env(:e2e_project, :sql_sandbox) || false

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_flash
    plug RemoteIp
    plug :put_locale
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug :put_extra_secure_browser_headers
    plug PlugHeartbeat
    plug Brando.Plug.Tenant
    plug Brando.Plug.Identity
    plug Brando.Plug.Navigation, key: "main", as: :navigation
    plug Brando.Plug.Fragment, parent_key: "partials", as: :partials
    # Frontend edit mode for signed-in admins, when switched on in config
    # (`config :brando, Brando.FrontendEdit, enabled: true`).
    plug Brando.Plug.FrontendEdit
    # plug :put_meta, %{
    #   "google-site-verification" => "GSV"
    # }
  end

  pipeline :browser_api do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug Brando.Plug.Tenant
    # plug :put_extra_secure_browser_headers
  end

  pipeline :basic_httpauth do
    plug :basic_auth, username: "admin", password: "JM6wBszRWc"
  end

  if @sql_sandbox do
    forward "/__e2e", Brando.Plug.E2ETest

    scope "/e2e" do
      post "/setup_fixtures/:name", E2EFixtureController, :setup
      post "/login/:email", E2EFixtureController, :login
      post "/drafts/:action", E2EFixtureController, :drafts
      post "/user-directory/:action", E2EFixtureController, :user_directory
      post "/two-factor/:action", E2EFixtureController, :two_factor
      post "/image-creator/:image_id", E2EFixtureController, :image_creator
      post "/admin-workspace-fixtures", E2EFixtureController, :admin_workspaces
      post "/synchronized-translation", E2EFixtureController, :synchronized_translation
      post "/synchronized-translation-refs", E2EFixtureController, :synchronized_translation_refs
      post "/authorization-sites/:action", E2EAuthorizationController, :run
      post "/webhook-receiver/:inbox", E2EWebhookReceiverController, :receive_delivery
      get "/webhook-receiver/:inbox", E2EWebhookReceiverController, :list
      post "/mcp/:action", E2EFixtureController, :mcp
      post "/field-ai/:action", E2EFixtureController, :field_ai
      post "/collaborative-text/:action", E2EFixtureController, :collaborative_text
      post "/synchronized-pages/:action", E2EFixtureController, :synchronized_pages
      post "/translated-page", E2EFixtureController, :translated_page
      post "/alt-text-image", E2EFixtureController, :alt_text_image
      post "/text-sinks/:action", E2EFixtureController, :text_sinks
      post "/work/:action", E2EFixtureController, :work
      # Bunny's tus endpoint (E2EFakeBunny); Plug.Head serves HEAD as a GET.
      post "/bunny/tus", E2EFakeBunnyTusController, :create
      get "/bunny/tus/:id", E2EFakeBunnyTusController, :show
      patch "/bunny/tus/:id", E2EFakeBunnyTusController, :update
      post "/seeded-media", E2EFixtureController, :seeded_media
    end
  end

  scope "/__dashboard" do
    pipe_through [:browser, :basic_httpauth]
    live_dashboard "/", metrics: E2eProjectWeb.Telemetry
  end

  admin_routes do
    if @sql_sandbox do
      live "/__change_tracking", E2eProjectAdmin.ChangeTrackingLive
      live "/__string_list", E2eProjectAdmin.StringListLive
    end

    live "/", E2eProjectAdmin.DashboardLive

    scope "/projects", E2eProjectAdmin.Projects do
      live "/clients", ClientListLive
      live "/clients/create", ClientFormLive, :create
      live "/clients/update/:entry_id", ClientFormLive, :update
      live "/clients/create/transformer", ClientTransformerFormLive, :transformer_create
      live "/clients/transformer/:entry_id", ClientTransformerFormLive, :transformer
      live "/clients/transformer/:entry_id/grid", ClientTransformerFormLive, :transformer_grid
      live "/clients/transformer/:entry_id/created", ClientTransformerFormLive, :transformer_create
      live "/clients/related_rows/:entry_id", ClientRelatedRowsFormLive, :update
      live "/clients/create/unset-status", ClientUnsetStatusFormLive, :create
      live "/clients/create/radio-status", ClientRadioStatusFormLive, :create
      live "/clients/update/:entry_id/radio-status", ClientRadioStatusFormLive, :update
      live "/categories", CategoryListLive
      live "/categories/create", CategoryFormLive, :create
      live "/categories/create/unset-status", CategoryUnsetStatusFormLive, :create
      live "/categories/update/:entry_id", CategoryFormLive, :update
      live "/projects", ProjectListLive
      live "/projects/create", ProjectFormLive, :create
      live "/projects/update/:entry_id", ProjectFormLive, :update
      live "/projects/plain/:entry_id", PlainProjectFormLive, :update
      live "/projects/locked/:entry_id", LockedProjectFormLive, :update
      live "/inline_rows/update/:entry_id", InlineRowFormLive, :update
      live "/inline_rows/client/:entry_id", InlineRowClientFormLive, :update
      live "/inline_rows/create/defaults", InlineRowDefaultsFormLive, :create
    end

    scope "/sync_test", E2eProjectAdmin.SyncTest do
      live "/articles", ArticleListLive
      live "/articles/create", ArticleFormLive, :create
      live "/articles/update/:entry_id", ArticleFormLive, :update
    end

    scope "/prices", E2eProjectAdmin.Prices do
      live "/price_categories", PriceCategoryListLive
      live "/price_categories/create", PriceCategoryFormLive, :create
      live "/price_categories/update/:entry_id", PriceCategoryFormLive, :update
    end
  end

  # The remote MCP endpoint, off until turned on under Configuration →
  # Integrations (Brando.MCP).
  mcp_routes()

  scope "/coming-soon", E2eProjectWeb do
    pipe_through :browser_api
    get "/", LockdownController, :index
    post "/", LockdownController, :unlock
  end

  scope "/api", E2eProjectWeb do
    pipe_through :browser_api
    # get "/projects/all/:page", PostController, :api_get
  end

  pipeline :json_api do
    plug :accepts, ["json"]
    plug BrandoJsonApi.Plug.RateLimit
    plug BrandoGraphql.Plug.RateLimit
  end

  scope "/api/v1", E2eProjectWeb.API do
    pipe_through :json_api

    import BrandoJsonApi.Router
    json_api_resources("/projects", ProjectController)
  end

  scope "/api" do
    pipe_through :json_api

    forward "/graphql", Absinthe.Plug,
      schema: E2eProjectWeb.API.GraphqlSchema,
      json_codec: Jason
  end

  pipeline :lockdown do
    plug Brando.Plug.Lockdown
  end

  scope "/" do
    pipe_through [:browser, :lockdown]
    get "/new/redirect", E2eProjectWeb.PageController, :redirect_success
    get "/project/:slug", E2eProjectWeb.ProjectController, :detail
    page_routes()
  end
end
