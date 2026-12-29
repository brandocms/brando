alias BrandoIntegration.Repo, as: Repo

:erlang.system_flag(:backtrace_depth, 30)

# Async tests start while the rest of the test files still compile, and the
# compiler keeps the code server busy. A test whose transaction is the first
# to call a module then waits for it to load with its connection checked
# out, and after 15 s the connection is closed under it. Loaded here, no
# test waits for a module.
for {app, _description, _vsn} <- Application.loaded_applications(),
    {:ok, modules} <- [:application.get_key(app, :modules)] do
  :code.ensure_modules_loaded(modules)
end

# A second run of the same partition can outlive this one. Each removes only
# the directory it created. Child processes use the same configured root.
run_dir = Path.join(System.tmp_dir!(), "brando-test-" <> Base.url_encode64(:crypto.strong_rand_bytes(12)))
File.mkdir!(run_dir)
System.at_exit(fn _status -> File.rm_rf!(run_dir) end)
media_path = Path.join(run_dir, "media")
File.mkdir!(media_path)
System.put_env("BRANDO_TEST_MEDIA_PATH", media_path)
Application.put_env(:brando, :media_path, media_path)

# Emptied and seeded first, unless another session uses the database
:ok = Brando.Test.Database.start_repo!()

{:ok, _} = Application.ensure_all_started(:ex_machina)

defmodule BrandoIntegration.Presence do
  @moduledoc false
  use BrandoAdmin.Presence,
    otp_app: :brando,
    pubsub_server: BrandoIntegration.PubSub,
    presence: __MODULE__
end

# Presence has to be running, not merely defined: `BrandoAdmin.Hooks.handle_params/3`
# tracks every mounted admin LiveView, so without it `Brando.LiveCase` mounts die
# on a missing ETS table.
Supervisor.start_link(
  [
    {Phoenix.PubSub, name: BrandoIntegration.PubSub, pool_size: 1},
    Brando,
    BrandoIntegration.Presence
  ],
  strategy: :one_for_one
)

# The admin nav LiveView (mounted by the admin root layout) calls
# `<admin_module>.Menus.__menus__/0`, so a routed admin request needs one to exist.
defmodule BrandoIntegrationAdmin.Menus do
  @moduledoc false
  use BrandoAdmin.Menu

  menus do
    menu_item Brando.Pages.Page
  end
end

defmodule BrandoIntegrationWeb.Gettext do
  @moduledoc false
  use Gettext.Backend, otp_app: :brando, priv: "priv/gettext/frontend"
end

defmodule BrandoIntegrationAdmin.Gettext do
  @moduledoc false
  use Gettext.Backend, otp_app: :brando, priv: "priv/gettext/backend"
end

defmodule BrandoIntegrationWeb.Villain.Filters do
  @moduledoc false
  use Brando.Villain.Filters
end

# Articles in three languages (test/support/three_language_articles.exs): the
# installation's two and German, for the compile of that file only. The
# traits' protocols are consolidated by now, so their implementations for
# these articles are left out, quietly.
languages = Application.fetch_env!(:brando, :languages)
Application.put_env(:brando, :languages, languages ++ [[value: "de", text: "Deutsch"]])
Code.put_compiler_option(:ignore_already_consolidated, true)

try do
  Code.require_file("support/three_language_articles.exs", __DIR__)
after
  Code.put_compiler_option(:ignore_already_consolidated, false)
  Application.put_env(:brando, :languages, languages)
end

defmodule Brando.Villain.ParserTest.Parser do
  @moduledoc false
  use Brando.Villain.Parser
end

# Basic test repo
defmodule BrandoIntegrationWeb.Endpoint do
  use Phoenix.Endpoint,
    otp_app: :brando

  socket "/admin/socket", BrandoIntegration.AdminSocket,
    websocket: true,
    longpoll: false

  socket "/__livepreview/socket", BrandoAdmin.LivePreviewSocket,
    websocket: [check_origin: false],
    longpoll: false

  plug Plug.Session,
    store: :cookie,
    key: "_test",
    signing_salt: "signingsalt"

  plug Brando.Plug.LivePreview

  plug Plug.Static,
    at: "/",
    from: :brando,
    gzip: false,
    only: ~w(css images js fonts favicon.ico robots.txt),
    cache_control_for_vsn_requests: nil,
    cache_control_for_etags: nil

  # Routing the test endpoint is what makes `Phoenix.LiveViewTest.live/2` usable
  # against the real admin LiveViews (see `Brando.LiveCase`). Without it the
  # endpoint answers nothing and every mounted-form test has to fake the socket.
  plug BrandoIntegrationWeb.Router
end

defmodule BrandoIntegration.Authorization do
  @moduledoc false
  use Brando.Authorization

  types([{"User", Brando.Users.User}])

  # Rules for :superuser
  rules :superuser do
    can :manage, :all
  end
end

defmodule BrandoIntegration.AdminSocket do
  @moduledoc """
  Socket specs for System and Stats channels.
  """
  use Phoenix.Socket

  ## Channels
  channel "user:*", BrandoAdmin.UserChannel
  channel "live_preview:*", BrandoAdmin.LivePreviewChannel

  @doc """
  Connect socket with token
  """
  @impl true
  def connect(%{"token" => _jwt}, socket) do
    {:ok, socket}
  end

  def connect(_params, _socket) do
    # if we get here, we did not authenticate
    :error
  end

  # Socket id's are topics that allow you to identify all sockets for a given user:
  #
  #     def id(socket), do: "users_socket:#{socket.assigns.user_id}"
  #
  # Would allow you to broadcast a "disconnect" event and terminate
  # all active sockets and channels for a given user:
  #
  #     AlexArkWeb.Endpoint.broadcast("users_socket:#{user.id}", "disconnect", %{})
  #
  # Returning `nil` makes this socket anonymous.
  @impl true
  def id(_socket), do: nil
end

defmodule BrandoIntegrationWeb.PageHTML do
  use Phoenix.Component

  embed_templates "fixtures/templates/page_html/*"
end

defmodule BrandoIntegrationWeb.Layouts do
  @moduledoc false
  use Phoenix.Component

  def app(assigns) do
    ~H"""
    <html>
      <head></head>
      <body>
        {@inner_content}
      </body>
    </html>
    """
  end

  def blocks(%{entry: %{uri: "review-footer"}} = assigns) do
    content = ~H"""
    {@inner_content}
    <footer>{Brando.Pages.render_fragment("index", "footer", :en)}</footer>
    """

    app(%{assigns | inner_content: content})
  end

  def blocks(assigns), do: app(assigns)

  def localized(assigns) do
    ~H"""
    <html>
      <head></head>
      <body>
        <header>{@greeting}</header>
        {@inner_content}
        <footer>{@farewell}</footer>
      </body>
    </html>
    """
  end

  def titled(assigns) do
    ~H"""
    <html>
      <head></head>
      <body>
        <header>{@heading}</header>
        {@inner_content}
      </body>
    </html>
    """
  end

  def head(assigns) do
    ~H"""
    <html>
      <head><Brando.Meta.HTML.render_meta conn={@conn} /></head>
      <body>
        {@inner_content}
      </body>
    </html>
    """
  end
end

defmodule BrandoIntegrationWeb.ArticleHTML do
  @moduledoc false
  use Phoenix.Component

  def titled(assigns) do
    ~H"""
    <main>
      <h1>{@entry.title}</h1>
    </main>
    """
  end

  def related(assigns) do
    ~H"""
    <main>
      <h1>{@entry.title}</h1>
      <ul>
        <li :for={row <- @entry.related_entries}>{row.identifier.title}</li>
      </ul>
      <nav>
        <a :for={alternate <- @entry.alternate_entries}>{alternate.title}</a>
      </nav>
      <figure :if={match?(%Brando.Galleries.Gallery{}, @entry.photos)}>
        <span :for={photo <- @entry.photos.gallery_objects} data-image-id={photo.image_id}></span>
      </figure>
    </main>
    """
  end
end

defmodule BrandoIntegrationWeb.BrochureHTML do
  @moduledoc false
  use Phoenix.Component

  def sections(assigns) do
    ~H"""
    <main>
      <h2 :for={section <- @entry.sections}>{section.heading} {section.cover && section.cover.path}</h2>
      <h3 :if={@entry.feature}>{@entry.feature.title}</h3>
    </main>
    """
  end
end

defmodule BrandoIntegrationWeb.LivePreview do
  @moduledoc false
  use Brando.LivePreview
  import Ecto.Query, only: [from: 2]

  # Pages have no `key`: the default view fails on purpose, as a site's view
  # can, and the tests of how a failed render is shown use it. They capture
  # the KeyError it logs.
  preview_target Brando.Pages.Page do
    template fn e -> {BrandoIntegrationWeb.PageHTML, "#{e.key}.html"} end
    layout {BrandoIntegrationWeb.Layouts, "app"}
    template_section fn entry -> entry.key end

    assign :restaurants, fn _ -> __MODULE__.list_restaurants!() end
    assign :employees, fn _ -> __MODULE__.list_employees!() end
  end

  preview_target Brando.Pages.Page do
    name :listing
    depends_on([Brando.Pages.Page, Brando.Navigation.Menu, Brando.Sites.GlobalSet])
    label "Listing"
    description "The edited page among other pages"
    template {BrandoIntegrationWeb.PageHTML, "listing"}
    layout {BrandoIntegrationWeb.Layouts, "app"}
    reassign_on_change [{:employees, [:title]}]

    assign :employees, fn entry ->
      if entry.uri == "impact-listing" do
        {:ok, pages} = Brando.Pages.list_pages(%{filter: %{uri: "impact-"}})
        menu = Brando.Cache.Navigation.get("main", "en")
        text = get_in(Brando.Cache.Globals.get("en"), ["settings", "tagline", Access.key(:value)])
        rows = Enum.map(pages, &%{name: [&1.title, Phoenix.HTML.raw(&1.rendered_blocks)]})
        [%{name: menu && menu.title}, %{name: text} | rows]
      else
        [%{id: entry.id, name: entry.title}]
      end
    end
  end

  preview_target Brando.Pages.Page do
    name :blocks
    depends_on([Brando.Pages.Fragment])
    label "Blocks"
    description "The page's rendered blocks"
    template {BrandoIntegrationWeb.PageHTML, "blocks"}
    layout {BrandoIntegrationWeb.Layouts, "blocks"}
  end

  preview_target Brando.Pages.Page do
    name :broken
    template fn _ -> raise "Broken preview template" end
    layout {BrandoIntegrationWeb.Layouts, "app"}
    assign :employees, fn _ -> [%{id: 0, name: "Failed view"}] end
  end

  preview_target Brando.Pages.Page do
    name :localized
    label "Localized"
    description "The page with a header and footer in its language"
    template {BrandoIntegrationWeb.PageHTML, "blocks"}
    layout {BrandoIntegrationWeb.Layouts, "localized"}
    rerender_on_change [[:language], [:vars], [:meta_image]]
    reassign_on_change [{:greeting, [:language]}, {:farewell, [:language]}, {:farewell, [:vars]}]
    assign :greeting, fn _, language -> "greeting:#{language}" end

    assign :farewell, fn entry, language ->
      Enum.join(["farewell:#{language}" | for(%{key: k} when is_binary(k) <- entry.vars, do: k)], " ")
    end
  end

  # An album's transformer rows (TransformerSavesTest)
  preview_target Brando.TransformerSaveTest.Album do
    template {BrandoIntegrationWeb.PageHTML, "rows"}
    layout {BrandoIntegrationWeb.Layouts, "app"}
  end

  # The current site's frontend (`Brando.Site.Frontend`) picks the layout and
  # the template, and gives its assigns
  preview_target Brando.Pages.Page do
    name :site
    label "Site"
    layout fn _ -> Brando.Site.Frontend.root_layout({BrandoIntegrationWeb.Layouts, :app}) end
    template fn page -> {Brando.Site.Frontend.page_html(), page.template} end
    template_prop :page
    site_assigns(true)
  end

  # Fragments of the page's language, as the target `mix brando.install`
  # writes: `Brando.Pages.get_fragments/1` raises for a `nil` language
  preview_target Brando.Pages.Page do
    name :partials
    label "Partials"
    template {BrandoIntegrationWeb.PageHTML, "blocks"}
    layout {BrandoIntegrationWeb.Layouts, "app"}

    assign :partials, fn _entry, language ->
      {:ok, partials} = Brando.Pages.get_fragments(%{filter: %{parent_key: "partials", language: language}})
      partials
    end
  end

  # The page's meta tags, as a site's head renders them (PreviewProposalTest)
  preview_target Brando.Pages.Page do
    name :head
    label "Head"
    template {BrandoIntegrationWeb.PageHTML, "blocks"}
    layout {BrandoIntegrationWeb.Layouts, "head"}
  end

  # The page's published children only (PreviewProposalTest)
  preview_target Brando.Pages.Page do
    name :children
    label "Children"
    template {BrandoIntegrationWeb.PageHTML, "children"}
    layout {BrandoIntegrationWeb.Layouts, "app"}
    schema_preloads children: from(p in Brando.Pages.Page, where: p.status == :published)
  end

  # The article's related entries, by their identifiers, and its alternates
  # (PreviewProposalTest, RenderSavedTest)
  preview_target Brando.SyncTest.Article do
    name :related
    label "Related"
    template {BrandoIntegrationWeb.ArticleHTML, "related"}
    layout {BrandoIntegrationWeb.Layouts, "app"}
  end

  # The same, with the list named by the target (PreviewProposalTest)
  preview_target Brando.SyncTest.Article do
    name :related_named
    label "Related, named"
    template {BrandoIntegrationWeb.ArticleHTML, "related"}
    layout {BrandoIntegrationWeb.Layouts, "app"}
    schema_preloads [:related_entries]
  end

  # The brochure's embedded rows (EmbeddedRowSequencesTest)
  preview_target Brando.RowsTest.Brochure do
    label "Sections"
    template {BrandoIntegrationWeb.BrochureHTML, "sections"}
    layout {BrandoIntegrationWeb.Layouts, "app"}
  end

  # A type with a record policy (PreviewProposalTest)
  preview_target Brando.SyncPolicyTest.Article do
    template {BrandoIntegrationWeb.ArticleHTML, "titled"}
    layout {BrandoIntegrationWeb.Layouts, "titled"}
    assign :heading, fn entry -> "heading:#{entry.title}" end
  end

  # A schema without block fields, whose layout reads the title
  preview_target Brando.MetaDrawerTest.ActionsArticle do
    template {BrandoIntegrationWeb.ArticleHTML, "titled"}
    layout {BrandoIntegrationWeb.Layouts, "titled"}
    rerender_on_change [[:title], [:meta_description]]
    reassign_on_change [{:heading, [:title]}]
    assign :heading, fn entry -> "heading:#{entry.title}" end
  end

  def list_restaurants! do
    [
      %{id: 1, name: "Oslo"},
      %{id: 2, name: "Bergen"}
    ]
  end

  def list_employees! do
    [
      %{id: 1, name: "Todd"},
      %{id: 2, name: "Rod"}
    ]
  end
end

defmodule CompileTimeAssertions do
  @moduledoc false
  defmodule DidNotRaise, do: defstruct(message: nil)

  defmacro assert_compile_time_raise(expected_exception, expected_message, fun) do
    actual_exception =
      try do
        Code.eval_quoted(fun)
        %DidNotRaise{}
      rescue
        e -> e
      end

    quote do
      assert unquote(actual_exception.__struct__) == unquote(expected_exception)
      assert unquote(actual_exception.message) =~ unquote(expected_message)
    end
  end
end

defmodule BrandoIntegration.TestCase do
  @moduledoc false
  use ExUnit.CaseTemplate

  using do
    quote do
      import Ecto.Query

      alias Ecto.Integration.Repo, as: Repo

      require Repo
    end
  end
end

defmodule BrandoIntegration.ModuleWithDatasource do
  @moduledoc false
  use Brando.Blueprint,
    application: "BrandoIntegration",
    domain: "Tests",
    schema: "ModuleWithDatasource",
    singular: "module_with_datasource",
    plural: "modules_with_datasource",
    gettext_module: Brando.Gettext

  require Ecto.Query

  attributes do
    attribute :title, :string
  end

  datasources do
    datasource :all do
      type :list
      list(fn _, _, _ -> {:ok, [1, 2, 3]} end)
    end

    datasource :featured do
      type :selection

      list(fn _schema, _language, _vars ->
        {:ok, [%{id: 1, label: "label 1"}, %{id: 2, label: "label 2"}]}
      end)

      get(fn _identifiers ->
        {:ok, [%{id: 1, label: "label 1", more: true}, %{id: 2, label: "label 2", more: true}]}
      end)
    end

    # Pages, chosen by their identifiers, as a site's featured-entries
    # datasource lists them.
    datasource :chosen_pages do
      type :selection
      list(fn _schema, language, _vars -> Brando.Content.list_identifiers([Brando.Pages.Page], %{language: language}) end)
      get(fn identifiers -> {:ok, identifiers} end)
    end

    # One page, chosen from the same options.
    datasource :chosen_page do
      type :single
      list(fn _schema, language, _vars -> Brando.Content.list_identifiers([Brando.Pages.Page], %{language: language}) end)
      get(fn identifier -> {:ok, identifier} end)
    end

    # Pages' identifiers straight from the table, as a site's own datasource
    # may list them, without the admin's read filter.
    datasource :page_identifiers do
      type :selection

      list(fn _schema, _language, _vars ->
        {:ok,
         Brando.Repo.all(
           Ecto.Query.from(i in Brando.Content.Identifier, where: i.schema == ^Brando.Pages.Page, order_by: i.id)
         )}
      end)

      get(fn identifiers -> {:ok, identifiers} end)
    end
  end
end

# The S3 seam (`Brando.CDN.Client`). Tests that touch a bucket set expectations
# on this; everything else never reaches it, because the default config disables
# the CDN entirely.
Mox.defmock(Brando.CDN.Client.Mock, for: Brando.CDN.Client)

# `render_async/2`, `assert_patch/2`, `assert_push/3` and friends default to
# this timeout. A longer one only slows an assertion that fails anyway. On a
# busy machine a LiveView went more than a second without handling the
# message a test sent it; 5 s is what `Phoenix.LiveViewTest` gives a view to
# answer the call behind every render. `refute_receive` keeps its 100 ms.
ExUnit.start(assert_receive_timeout: 5_000)

# test/mix and test/brando/migrations run only when named, or with
# `--include gated` (CONTRIBUTING.md)
:ok = Brando.Test.GatedSuites.configure()

# Its handler stays for the run: adding one per capture raced the others
:ok = Brando.Test.OwnLog.install()

# What put_test_env/2 sets for one test (Brando.Test.ScopedEnv)
:ok = Brando.Test.ScopedEnv.install()

# priv/repo/seeds.exs creates the identity and SEO rows that the Permalink,
# IdentityServices and SEO tests read. These two cache fills are the only
# queries the check needs.
if Brando.Cache.Identity.set() == %{} or Brando.Cache.SEO.set() == %{} do
  Mix.raise(
    "The test database #{BrandoIntegration.Repo.config()[:database]} is not seeded; " <>
      "rebuild it with `MIX_ENV=test mix ecto.reset` (drop, create, migrate, seed)."
  )
end

# Renders read globals, menus and palettes too, and fill them from the
# database when cold: warm here, from the seeded rows, a test that renders
# without a database reads them. A test with a sandbox reads and fills its
# own copy (Brando.Test.ScopedEnv), so nothing else fills this one.
Brando.Cache.Globals.set()
Brando.Cache.Navigation.set()
Brando.Cache.Palettes.set()

# ReqLLM's model catalogue loads on its first lookup, which takes seconds on a
# loaded runner. Loaded here, no test pays for it inside a timed wait.
{:ok, _} = LLMDB.load()

fixture_src = Path.expand(".", __DIR__) <> "/fixtures/sample.jpg"

File.mkdir_p!(Path.join([media_path, "images", "avatars"]))
File.cp!(fixture_src, Path.join([media_path, "images", "avatars", "27i97a.jpeg"]))

Ecto.Adapters.SQL.Sandbox.mode(BrandoIntegration.Repo, :manual)

# The presence tracker's own connection while the async tests run, again in
# each round of --repeat-until-failure (the first synchronous test stops it)
Brando.Test.PresenceSandbox.start()
ExUnit.after_suite(fn _result -> Brando.Test.PresenceSandbox.start() end)

Brando.endpoint().start_link()
