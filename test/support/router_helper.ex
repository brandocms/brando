defmodule BrandoIntegrationWeb.Projects.ProjectListLive do
  use BrandoAdmin.LiveView.Listing, schema: Brando.BlueprintTest.Project

  alias BrandoAdmin.Components.Content

  def render(assigns) do
    ~H"""
    <Content.header title="Projects" subtitle="Overview" />

    <.live_component
      module={Content.List}
      id={"content_listing_#{@schema}_default"}
      schema={@schema}
      current_user={@current_user}
      uri={@uri}
      params={@params}
      listing={:default}
    />
    """
  end
end

defmodule BrandoIntegration.LockdownController do
  use Phoenix.Controller, formats: [:html, :json]
  plug :put_layout, html: {Brando.LayoutView, :app}
end

defmodule BrandoIntegration.ProjectController do
  use Phoenix.Controller, formats: [:html, :json]
  plug :put_layout, html: {Brando.LayoutView, :app}

  def index(conn, _), do: send_resp(conn, 200, "index")
  def show(conn, _), do: send_resp(conn, 200, "show")
end

defmodule BrandoIntegrationWeb.PageController do
  use Phoenix.Controller, formats: [:html, :json]
  plug :put_layout, html: {Brando.LayoutView, :app}

  def index(conn, _), do: send_resp(conn, 200, "index")
  def show(conn, _), do: send_resp(conn, 200, "show")
end

defmodule RouterHelper do
  @moduledoc """
  Conveniences for testing routers and controllers.
  Must not be used to test endpoints as it does some
  pre-processing (like fetching params) which could
  skew endpoint tests.
  """

  import Plug.Conn,
    only: [
      fetch_query_params: 1,
      fetch_session: 1,
      put_private: 3
    ]

  alias Plug.Session

  @session Plug.Session.init(
             store: :cookie,
             key: "_app",
             encryption_salt: "yadayada",
             signing_salt: "yadayada"
           )

  defmacro __using__(_) do
    quote do
      import RouterHelper
    end
  end

  def with_session(conn) do
    conn
    |> with_secret_key_base
    |> Session.call(@session)
    |> fetch_session
  end

  defp with_secret_key_base(conn) do
    conn
    |> Map.put(:secret_key_base, String.duplicate("abcdefgh", 8))
  end

  def as_json(conn) do
    conn
    |> Plug.Conn.put_req_header("accept", "application/json")
  end

  def call(verb, path, params \\ nil) do
    Plug.Test.conn(verb, path, params)
  end

  def send_request(conn) do
    conn
    |> put_private(:phoenix_endpoint, Brando.endpoint())
    |> put_private(:plug_skip_csrf_protection, true)
    |> fetch_query_params
    |> Brando.router().call(Brando.router().init([]))
  end
end

defmodule BrandoAdmin.SyncTest.ArticleListLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Listing, schema: Brando.SyncTest.Article

  alias BrandoAdmin.Components.Content

  def render(assigns) do
    ~H"""
    <Content.header title="Articles" subtitle="Overview" />

    <.live_component
      module={Content.List}
      id={"content_listing_#{@schema}_default"}
      schema={@schema}
      current_user={@current_user}
      uri={@uri}
      params={@params}
      listing={:default}
    />
    """
  end
end

# A listing behind a record read policy: each editor reads only the articles
# they made (ListingDeletePermanentlyTest)
defmodule BrandoAdmin.SyncPolicyTest.ArticleListLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Listing, schema: Brando.SyncPolicyTest.Article

  def render(assigns), do: ~H""
end

defmodule Brando.Test.LiveViews do
  @moduledoc false
  use Phoenix.Component

  alias BrandoAdmin.Components.Content
  alias BrandoAdmin.Components.Form

  # Fixture arguments are constant. assign/3 would mark them changed on every render.
  def listing(assigns, listing \\ :default) do
    assigns = Map.put(assigns, :fixture_listing, listing)

    ~H"""
    <.live_component
      module={Content.List}
      id={"content_listing_#{@schema}_#{@fixture_listing}"}
      schema={@schema}
      current_user={@current_user}
      uri={@uri}
      params={@params}
      listing={@fixture_listing}
    />
    """
  end

  # The form hooks target <singular>_form even when the form has a name.
  def form(assigns, id, header, opts \\ []) do
    assigns = Map.put(assigns, :fixture, %{id: id, header: header, opts: opts})

    ~H"""
    <.live_component
      module={Form}
      id={@fixture.id}
      entry_id={@entry_id}
      current_user={@current_user}
      presences={@presences}
      schema={@schema}
      {@fixture.opts}
    >
      <:header>{@fixture.header}</:header>
    </.live_component>
    """
  end

  # Only these forms depend on changes to @live_action.
  def form_for_action(assigns, id, header) do
    assigns = Map.put(assigns, :fixture, %{id: id, header: header})

    ~H"""
    <.live_component
      module={Form}
      id={@fixture.id}
      name={@live_action}
      entry_id={@entry_id}
      current_user={@current_user}
      presences={@presences}
      schema={@schema}
    >
      <:header>{@fixture.header}</:header>
    </.live_component>
    """
  end
end

# A page listing with a delete of its own (`overrides`), default actions on
# (ListingDeletePermanentlyTest)
defmodule BrandoAdmin.OwnDeleteTest.PageListLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Listing, schema: Brando.Pages.Page, overrides: ~w(delete_entry)

  def render(assigns), do: Brando.Test.LiveViews.listing(assigns)

  def handle_event("delete_entry", _params, socket), do: {:noreply, socket}
end

defmodule BrandoAdmin.SyncTest.ArticleUserContextListLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Listing, schema: Brando.SyncTest.Article

  def render(assigns), do: Brando.Test.LiveViews.listing(assigns, :user_context)
end

defmodule BrandoAdmin.SyncTest.ArticleFiltersListLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Listing, schema: Brando.SyncTest.Article

  def render(assigns), do: Brando.Test.LiveViews.listing(assigns, :filters)
end

# A listing for an entry type with a status attribute and no Status trait
# (BrandoAdmin.StatusAttributeListingTest)
defmodule BrandoAdmin.StatusAttributeTest.NoticeListLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Listing, schema: Brando.StatusAttributeTest.Notice

  def render(assigns), do: Brando.Test.LiveViews.listing(assigns)
end

# A form for an entry type with a status attribute and no Status trait
# (Brando.Authorization.StatusAttributeTest)
defmodule BrandoAdmin.StatusAttributeTest.NoticeFormLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Form, schema: Brando.StatusAttributeTest.Notice

  def render(assigns), do: Brando.Test.LiveViews.form(assigns, "notice_form", "Notice")
end

defmodule BrandoAdmin.SelectCreateTest.CategoryFormLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Form, schema: Brando.SelectCreateTest.Category

  def render(assigns), do: Brando.Test.LiveViews.form(assigns, "category_form", "Category")
end

defmodule BrandoAdmin.UuidTest.NoteFormLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Form, schema: Brando.UuidTest.Note

  def render(assigns), do: Brando.Test.LiveViews.form(assigns, "note_form", "Note")
end

defmodule BrandoAdmin.SyncTest.ArticleFormLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Form, schema: Brando.SyncTest.Article

  def render(assigns), do: Brando.Test.LiveViews.form(assigns, "article_form", "Article")
end

defmodule BrandoAdmin.SlugScopeTest.IndependentLanguageArticleListLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Listing, schema: Brando.SlugScopeTest.IndependentLanguageArticle

  def render(assigns), do: Brando.Test.LiveViews.listing(assigns)
end

# The route a new translation redirects to; not rendered in tests
defmodule BrandoAdmin.SlugScopeTest.IndependentLanguageArticleFormLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Form, schema: Brando.SlugScopeTest.IndependentLanguageArticle

  def render(assigns), do: ~H"<div></div>"
end

defmodule BrandoAdmin.SlugScopeTest.IndependentTableArticleListLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Listing, schema: Brando.SlugScopeTest.IndependentTableArticle

  def render(assigns), do: Brando.Test.LiveViews.listing(assigns)
end

defmodule BrandoAdmin.RestoreTest.ProjectListLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Listing, schema: Brando.RestoreTest.Project

  def render(assigns), do: Brando.Test.LiveViews.listing(assigns)
end

# The route a new translation redirects to; not rendered in tests
defmodule BrandoAdmin.SlugScopeTest.IndependentTableArticleFormLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Form, schema: Brando.SlugScopeTest.IndependentTableArticle

  def render(assigns), do: ~H"<div></div>"
end

defmodule BrandoAdmin.SyncTest.ArticleLockedFormLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Form, schema: Brando.SyncTest.Article

  def render(assigns), do: Brando.Test.LiveViews.form(assigns, "article_form", "Article", name: :locked)
end

defmodule BrandoAdmin.SyncTest.ArticleLockedSlugFormLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Form, schema: Brando.SyncTest.Article

  def render(assigns), do: Brando.Test.LiveViews.form(assigns, "article_form", "Article", name: :locked_slug)
end

defmodule BrandoAdmin.SyncTest.ArticleNoBlocksFormLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Form, schema: Brando.SyncTest.Article

  def render(assigns), do: Brando.Test.LiveViews.form(assigns, "article_form", "Article", name: :no_blocks)
end

defmodule BrandoAdmin.SyncTest.ArticleNotesFormLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Form, schema: Brando.SyncTest.Article

  def render(assigns), do: Brando.Test.LiveViews.form(assigns, "article_form", "Article", name: :notes)
end

defmodule BrandoAdmin.SyncTest.ArticleElsewhereFormLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Form, schema: Brando.SyncTest.Article

  def render(assigns), do: Brando.Test.LiveViews.form(assigns, "article_form", "Article", name: :elsewhere)
end

defmodule BrandoAdmin.SavedElsewhereTest.ShelfFormLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Form, schema: Brando.SavedElsewhereTest.Shelf

  def render(assigns), do: Brando.Test.LiveViews.form_for_action(assigns, "shelf_form", "Shelf")
end

# The listing a save goes to; not rendered in tests
defmodule BrandoAdmin.TestForms.EventListLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Listing, schema: Brando.TestForms.Event

  def render(assigns), do: ~H""
end

defmodule BrandoAdmin.TestForms.EventFormLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Form, schema: Brando.TestForms.Event

  def render(assigns), do: Brando.Test.LiveViews.form(assigns, "event_form", "Event")
end

# The named forms of the event: `:body_status` and `:radio_status` with
# `layout={:settings}`
defmodule BrandoAdmin.TestForms.EventNamedFormLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Form, schema: Brando.TestForms.Event

  alias BrandoAdmin.Components.Form

  def render(assigns) do
    ~H"""
    <.live_component
      module={Form}
      id="event_form"
      name={@live_action}
      layout={if @live_action in [:body_status, :radio_status], do: :settings, else: :entry}
      entry_id={@entry_id}
      current_user={@current_user}
      presences={@presences}
      schema={@schema}
    >
      <:header>Event</:header>
    </.live_component>
    """
  end
end

defmodule BrandoAdmin.DependentIdentifiersTest.DependentChapterFormLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Form, schema: Brando.DependentIdentifiersTest.Chapter

  def render(assigns), do: Brando.Test.LiveViews.form(assigns, "chapter_form", "Chapter")
end

defmodule BrandoAdmin.TransformerSaveTest.AlbumFormLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Form, schema: Brando.TransformerSaveTest.Album

  def render(assigns), do: Brando.Test.LiveViews.form(assigns, "album_form", "Album")
end

defmodule BrandoAdmin.TransformerSaveTest.ShowreelFormLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Form, schema: Brando.TransformerSaveTest.Showreel

  def render(assigns), do: Brando.Test.LiveViews.form(assigns, "showreel_form", "Showreel")
end

defmodule BrandoAdmin.TransformerSaveTest.ReelFormLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Form, schema: Brando.TransformerSaveTest.Reel

  def render(assigns), do: Brando.Test.LiveViews.form(assigns, "reel_form", "Reel")
end

defmodule BrandoAdmin.RichTextRows.DisagreeingFormLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Form, schema: Brando.RichTextRows.Disagreeing

  def render(assigns), do: Brando.Test.LiveViews.form(assigns, "disagreeing_form", "Rows", name: :plain)
end

# Any form of the brochure, by the live action (EmbeddedRowSequencesTest)
defmodule BrandoAdmin.RowsTest.BrochureFormLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Form, schema: Brando.RowsTest.Brochure

  def render(assigns), do: Brando.Test.LiveViews.form(assigns, "brochure_form", "Brochure", name: assigns.live_action)
end

defmodule BrandoAdmin.RowsTest.TourFormLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Form, schema: Brando.RowsTest.Tour

  def render(%{live_action: action} = assigns) when action in [:create, :update],
    do: Brando.Test.LiveViews.form(assigns, "tour_form", "Tour")

  def render(assigns), do: Brando.Test.LiveViews.form(assigns, "tour_form", "Tour", name: assigns.live_action)
end

defmodule BrandoAdmin.RowsTest.LedgerFormLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Form, schema: Brando.RowsTest.Ledger

  def render(assigns), do: Brando.Test.LiveViews.form(assigns, "ledger_form", "Ledger")
end

# Any form of the note, by the live action (RichTextDefaultFormTest)
defmodule BrandoAdmin.RichTextDefaultFormTest.NoteFormLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Form, schema: Brando.RichTextDefaultFormTest.Note

  def render(assigns), do: Brando.Test.LiveViews.form_for_action(assigns, "note_form", "Note")
end

# Form `:media`, `:locked_media` or `:superuser_media` (LockedMediaDeliveriesTest), and
# others by the live action
defmodule BrandoAdmin.SyncTest.ArticleMediaFormLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Form, schema: Brando.SyncTest.Article

  def render(%{live_action: :settings} = assigns),
    do: Brando.Test.LiveViews.form(assigns, "article_form", "Article", name: :media, layout: :settings)

  def render(assigns), do: Brando.Test.LiveViews.form_for_action(assigns, "article_form", "Article")
end

defmodule BrandoAdmin.SyncTest.ArticleAuthorFormLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Form, schema: Brando.SyncTest.Article

  def render(assigns), do: Brando.Test.LiveViews.form(assigns, "article_form", "Article", name: :author)
end

# An application's own screens under Configuration (`BrandoAdmin.Menu.config_item/3`):
# one declares what it needs, the other declares nothing.
defmodule BrandoIntegrationAdmin.ShopSettingsLive do
  @moduledoc false
  use Phoenix.LiveView

  def __authorization__, do: {:read, :utilities}

  def render(assigns), do: ~H"<p>Shop settings</p>"
end

defmodule BrandoIntegrationAdmin.UndeclaredSettingsLive do
  @moduledoc false
  use Phoenix.LiveView

  def render(assigns), do: ~H"<p>Undeclared settings</p>"
end

# The dashboard as `mix brando.install` generates it
defmodule BrandoIntegrationAdmin.DashboardLive do
  @moduledoc false
  use BrandoAdmin.LiveView.Listing, schema: nil

  def render(assigns) do
    assigns = assign_new(assigns, :authorization, fn -> nil end)

    ~H"""
    <.live_component
      module={BrandoAdmin.Components.Dashboard}
      id="admin-dashboard"
      current_user={@current_user}
      authorization={@authorization}
    />
    """
  end
end

defmodule BrandoIntegrationWeb.Router do
  @moduledoc false
  use Phoenix.Router
  import Brando.Router
  import Brando.Plug.I18n
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug :accepts, ~w(html)
    plug :fetch_session
    plug :fetch_flash
  end

  admin_routes do
    live "/projects", BrandoIntegrationWeb.Projects.ProjectListLive
    live "/articles", BrandoAdmin.SyncTest.ArticleListLive
    live "/listing-only/placements", BrandoAdmin.ListingOnlyTest.PlacementListLive
    live "/policy-articles", BrandoAdmin.SyncPolicyTest.ArticleListLive
    live "/own-delete-pages", BrandoAdmin.OwnDeleteTest.PageListLive
    live "/slug-scope/language-articles", BrandoAdmin.SlugScopeTest.IndependentLanguageArticleListLive

    live "/slug-scope/language-articles/update/:entry_id",
         BrandoAdmin.SlugScopeTest.IndependentLanguageArticleFormLive,
         :update

    live "/slug-scope/table-articles", BrandoAdmin.SlugScopeTest.IndependentTableArticleListLive
    live "/restore/projects", BrandoAdmin.RestoreTest.ProjectListLive
    live "/slug-scope/table-articles/update/:entry_id", BrandoAdmin.SlugScopeTest.IndependentTableArticleFormLive, :update
    live "/articles/user-context", BrandoAdmin.SyncTest.ArticleUserContextListLive
    live "/articles/filters", BrandoAdmin.SyncTest.ArticleFiltersListLive
    live "/articles/create", BrandoAdmin.SyncTest.ArticleFormLive, :create
    live "/categories/create", BrandoAdmin.SelectCreateTest.CategoryFormLive, :create
    live "/categories/update/:entry_id", BrandoAdmin.SelectCreateTest.CategoryFormLive, :update
    live "/uuid-notes/update/:entry_id", BrandoAdmin.UuidTest.NoteFormLive, :update
    live "/status-attribute/notices", BrandoAdmin.StatusAttributeTest.NoticeListLive
    live "/status-attribute/notices/update/:entry_id", BrandoAdmin.StatusAttributeTest.NoticeFormLive, :update
    live "/articles/update/:entry_id", BrandoAdmin.SyncTest.ArticleFormLive, :update
    live "/articles/update/:entry_id/no-blocks", BrandoAdmin.SyncTest.ArticleNoBlocksFormLive, :update
    live "/articles/create/locked", BrandoAdmin.SyncTest.ArticleLockedFormLive, :create
    live "/articles/update/:entry_id/locked", BrandoAdmin.SyncTest.ArticleLockedFormLive, :update
    live "/articles/create/locked-slug", BrandoAdmin.SyncTest.ArticleLockedSlugFormLive, :create
    live "/articles/update/:entry_id/locked-slug", BrandoAdmin.SyncTest.ArticleLockedSlugFormLive, :update
    live "/articles/create/media", BrandoAdmin.SyncTest.ArticleMediaFormLive, :media
    live "/articles/update/:entry_id/media", BrandoAdmin.SyncTest.ArticleMediaFormLive, :media
    live "/articles/update/:entry_id/settings", BrandoAdmin.SyncTest.ArticleMediaFormLive, :settings
    live "/articles/update/:entry_id/locked_media", BrandoAdmin.SyncTest.ArticleMediaFormLive, :locked_media
    live "/articles/update/:entry_id/superuser_media", BrandoAdmin.SyncTest.ArticleMediaFormLive, :superuser_media
    live "/articles/update/:entry_id/places", BrandoAdmin.SyncTest.ArticleMediaFormLive, :places
    live "/articles/update/:entry_id/superuser_items", BrandoAdmin.SyncTest.ArticleMediaFormLive, :superuser_items
    live "/articles/update/:entry_id/superuser_checks", BrandoAdmin.SyncTest.ArticleMediaFormLive, :superuser_checks
    live "/articles/update/:entry_id/partial", BrandoAdmin.SyncTest.ArticleMediaFormLive, :partial
    live "/articles/create/locked_rows", BrandoAdmin.SyncTest.ArticleMediaFormLive, :locked_rows
    live "/articles/update/:entry_id/locked_rows", BrandoAdmin.SyncTest.ArticleMediaFormLive, :locked_rows
    live "/articles/update/:entry_id/superuser_rows", BrandoAdmin.SyncTest.ArticleMediaFormLive, :superuser_rows

    live "/articles/update/:entry_id/transformer_locked_items",
         BrandoAdmin.SyncTest.ArticleMediaFormLive,
         :transformer_locked_items

    live "/articles/update/:entry_id/rich_quotes", BrandoAdmin.SyncTest.ArticleMediaFormLive, :rich_quotes
    live "/articles/update/:entry_id/quote_listing", BrandoAdmin.SyncTest.ArticleMediaFormLive, :quote_listing
    live "/articles/update/:entry_id/entries", BrandoAdmin.SyncTest.ArticleMediaFormLive, :entries
    live "/articles/update/:entry_id/locked_entries", BrandoAdmin.SyncTest.ArticleMediaFormLive, :locked_entries
    live "/articles/update/:entry_id/policy_entries", BrandoAdmin.SyncTest.ArticleMediaFormLive, :policy_entries
    live "/articles/update/:entry_id/item_entries", BrandoAdmin.SyncTest.ArticleMediaFormLive, :item_entries
    live "/articles/update/:entry_id/bare_item_entries", BrandoAdmin.SyncTest.ArticleMediaFormLive, :bare_item_entries

    live "/articles/update/:entry_id/mixed_items", BrandoAdmin.SyncTest.ArticleMediaFormLive, :mixed_items

    live "/articles/update/:entry_id/transformer_item_entries",
         BrandoAdmin.SyncTest.ArticleMediaFormLive,
         :transformer_item_entries

    live "/articles/update/:entry_id/transformer_rich_items",
         BrandoAdmin.SyncTest.ArticleMediaFormLive,
         :transformer_rich_items

    live "/articles/update/:entry_id/transformer_unlisted_items",
         BrandoAdmin.SyncTest.ArticleMediaFormLive,
         :transformer_unlisted_items

    live "/articles/update/:entry_id/custom_item_entries", BrandoAdmin.SyncTest.ArticleMediaFormLive, :custom_item_entries
    live "/articles/update/:entry_id/author_entries", BrandoAdmin.SyncTest.ArticleMediaFormLive, :author_entries
    live "/articles/update/:entry_id/notes", BrandoAdmin.SyncTest.ArticleNotesFormLive, :update
    live "/articles/update/:entry_id/author", BrandoAdmin.SyncTest.ArticleAuthorFormLive, :update
    live "/articles/update/:entry_id/elsewhere", BrandoAdmin.SyncTest.ArticleElsewhereFormLive, :update
    live "/meta-articles/update/:entry_id", BrandoAdmin.MetaDrawerTest.ActionsArticleFormLive, :update
    live "/events", BrandoAdmin.TestForms.EventListLive
    live "/events/create", BrandoAdmin.TestForms.EventFormLive, :create
    live "/events/update/:entry_id", BrandoAdmin.TestForms.EventFormLive, :update
    live "/events/create/body-status", BrandoAdmin.TestForms.EventNamedFormLive, :body_status
    live "/events/create/radio-status", BrandoAdmin.TestForms.EventNamedFormLive, :radio_status
    live "/events/create/without-date", BrandoAdmin.TestForms.EventNamedFormLive, :without_date
    live "/shelves/update/:entry_id", BrandoAdmin.SavedElsewhereTest.ShelfFormLive, :default
    live "/shelves/update/:entry_id/title-only", BrandoAdmin.SavedElsewhereTest.ShelfFormLive, :title_only
    live "/albums/update/:entry_id", BrandoAdmin.TransformerSaveTest.AlbumFormLive, :update
    live "/chapters/update/:entry_id", BrandoAdmin.DependentIdentifiersTest.DependentChapterFormLive, :update
    live "/reels/create", BrandoAdmin.TransformerSaveTest.ReelFormLive, :create
    live "/reels/update/:entry_id", BrandoAdmin.TransformerSaveTest.ReelFormLive, :update
    live "/showreels/update/:entry_id", BrandoAdmin.TransformerSaveTest.ShowreelFormLive, :update
    live "/rich-rows/update/:entry_id", BrandoAdmin.RichTextRows.DisagreeingFormLive, :update
    live "/ledgers/create", BrandoAdmin.RowsTest.LedgerFormLive, :create
    live "/ledgers/update/:entry_id", BrandoAdmin.RowsTest.LedgerFormLive, :update
    live "/tours/create", BrandoAdmin.RowsTest.TourFormLive, :create
    live "/tours/update/:entry_id", BrandoAdmin.RowsTest.TourFormLive, :update
    live "/tours/update/:entry_id/cards", BrandoAdmin.RowsTest.TourFormLive, :cards
    live "/tours/update/:entry_id/grid_cards", BrandoAdmin.RowsTest.TourFormLive, :grid_cards
    live "/tours/update/:entry_id/locked_photos", BrandoAdmin.RowsTest.TourFormLive, :locked_photos
    live "/tours/update/:entry_id/title_only", BrandoAdmin.RowsTest.TourFormLive, :title_only
    live "/brochures/create", BrandoAdmin.RowsTest.BrochureFormLive, :default
    live "/brochures/create/starting", BrandoAdmin.RowsTest.BrochureFormLive, :starting
    live "/brochures/create/chapters", BrandoAdmin.RowsTest.BrochureFormLive, :chapters
    live "/brochures/update/:entry_id", BrandoAdmin.RowsTest.BrochureFormLive, :default
    live "/brochures/update/:entry_id/custom", BrandoAdmin.RowsTest.BrochureFormLive, :custom
    live "/brochures/update/:entry_id/title_only", BrandoAdmin.RowsTest.BrochureFormLive, :title_only
    live "/brochures/update/:entry_id/locked_pages", BrandoAdmin.RowsTest.BrochureFormLive, :locked_pages
    live "/brochures/update/:entry_id/locked_heading", BrandoAdmin.RowsTest.BrochureFormLive, :locked_heading
    live "/brochures/update/:entry_id/placed", BrandoAdmin.RowsTest.BrochureFormLive, :placed
    live "/brochures/update/:entry_id/conditional", BrandoAdmin.RowsTest.BrochureFormLive, :conditional
    live "/brochures/update/:entry_id/terms", BrandoAdmin.RowsTest.BrochureFormLive, :terms
    live "/brochures/update/:entry_id/nested", BrandoAdmin.RowsTest.BrochureFormLive, :nested
    live "/brochures/update/:entry_id/chapters", BrandoAdmin.RowsTest.BrochureFormLive, :chapters
    live "/brochures/update/:entry_id/slugs", BrandoAdmin.RowsTest.BrochureFormLive, :slugs
    live "/brochures/update/:entry_id/colors", BrandoAdmin.RowsTest.BrochureFormLive, :colors
    live "/rich-notes/update/:entry_id", BrandoAdmin.RichTextDefaultFormTest.NoteFormLive, :default
    live "/rich-notes/update/:entry_id/omitted", BrandoAdmin.RichTextDefaultFormTest.NoteFormLive, :omitted
    live "/rich-notes/update/:entry_id/plain", BrandoAdmin.RichTextDefaultFormTest.NoteFormLive, :plain
    live "/config/shop", BrandoIntegrationAdmin.ShopSettingsLive
    live "/config/undeclared", BrandoIntegrationAdmin.UndeclaredSettingsLive
    live "/dashboard", BrandoIntegrationAdmin.DashboardLive
  end

  # A form's page, in the layout the tests have it in
  Brando.Test.AdminPage.in_layout(__MODULE__)

  form_routes()
  mcp_routes()

  scope "/coming-soon" do
    get "/", BrandoIntegration.LockdownController, :index
    post "/", BrandoIntegration.LockdownController, :unlock
  end

  scope "/", assigns: %{language: "en"} do
    pipe_through :browser
    get "/projects", BrandoIntegration.ProjectController, :index
    get "/project/:uri", BrandoIntegration.ProjectController, :show
    get "/project/:uri/:id", BrandoIntegration.ProjectController, :show

    scope "/no", as: :no, assigns: %{language: "no"} do
      get "/prosjekter", BrandoIntegration.ProjectController, :index
      get "/prosjekt/:uri", BrandoIntegration.ProjectController, :show
      get "/prosjekt/:uri/:id", BrandoIntegration.ProjectController, :show
    end

    scope "/en", as: :en, assigns: %{language: "en"} do
      get "/projects", BrandoIntegration.ProjectController, :scoped_index
      get "/project/:uri", BrandoIntegration.ProjectController, :scoped_show
      get "/project/:uri/:id", BrandoIntegration.ProjectController, :scoped_show
      get "/project/:slug/:creator_slug/:property_name", BrandoIntegration.ProjectController, :show_fancy
    end

    page_routes()
  end
end
