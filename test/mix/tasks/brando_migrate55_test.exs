defmodule Mix.Tasks.Brando.Migrate55Test do
  # Not async: Igniter's formatter puts the project's config into the application environment
  # (:swoosh)
  use ExUnit.Case, async: false

  import Igniter.Test

  import Brando.Migrate55Project,
    only: [
      migrate: 1,
      migrate: 2,
      migrate_files: 2,
      source: 2,
      assert_idempotent: 2,
      include_test_files: 1,
      legacy_task: 1
    ]

  alias Brando.Migrate55Project
  alias Mix.Tasks.Brando.Migrate54
  alias Mix.Tasks.Brando.Migrate55

  @blueprint_054 Migrate55Project.blueprint_054()
  @blueprint_path Migrate55Project.blueprint_path()
  @brando_config Migrate55Project.brando_config()
  @brando_config_path Migrate55Project.brando_config_path()
  @config Migrate55Project.config()
  @config_path Migrate55Project.config_path()
  @deployment_config Migrate55Project.deployment_config()
  @deployment_config_path Migrate55Project.deployment_config_path()
  @fabfile_path Migrate55Project.fabfile_path()
  @gettext_script_path Migrate55Project.gettext_script_path()
  @legacy_task_path Migrate55Project.legacy_task_path()
  @package_json Migrate55Project.package_json()
  @package_json_path Migrate55Project.package_json_path()
  @vite_config_path Migrate55Project.vite_config_path()

  @florist_config_path "florist.config.exs"
  @archive_path "priv/brando/legacy_tasks/brando.upgrade.ex.disabled"

  @blueprint_053 """
  defmodule LegacyApp.Projects.Project do
    use Brando.Blueprint,
      application: "LegacyApp",
      domain: "Projects",
      schema: "Project",
      singular: "project",
      plural: "projects"

    use Brando.Datasource

    trait Brando.Trait.Villain

    attribute :data, :villain

    datasources do
      list :all, {__MODULE__, :list_all, [status: :published]}
    end

    listings do
      listing do
        listing_query %{order: "asc title"}
        filters [[label: "Title", filter: "title"]]
        component &__MODULE__.listing_row/1
      end
    end

    forms do
      form default_params: %{status: :draft} do
        fieldset [size: :half] do
          input :title, :text
        end
      end
    end

    def list_all(_module, _language, _vars), do: []

    def listing_row(assigns) do
      ~H\"""
      <.update_link entry={@entry}>{@entry.title}</.update_link>
      \"""
    end
  end
  """

  test "upgrades an application that 0.54 left behind without blocking issues" do
    igniter = migrate(@blueprint_054)
    blueprint = source(igniter, @blueprint_path)

    assert igniter.issues == []

    assert blueprint =~ "import Brando.Blueprint.Listings.Components.Core"
    assert blueprint =~ "import Brando.Blueprint.Listings.Components.Cover, only: [cover: 1]"
    refute blueprint =~ "Listings.Components.Children"
    assert blueprint =~ ~r/type[ (]:list/
    assert blueprint =~ ~r/trait[ (]Brando\.Trait\.Blocks/

    assert source(igniter, @config_path) =~ "config :swoosh, api_client: Swoosh.ApiClient.Req"
    live_view_version = to_string(Application.spec(:phoenix_live_view, :vsn))

    assert source(igniter, @package_json_path) =~
             ~s("phoenix_live_view": "#{live_view_version}")

    assert source(igniter, @package_json_path) =~ ~s("unrelated": "1.0.0")

    vite_config = source(igniter, @vite_config_path)
    assert vite_config =~ "sourcemap: 'hidden', // we want"
    assert vite_config =~ "devSourcemap: true"

    assert_creates(igniter, @florist_config_path, fn config ->
      assert config =~ "project_name(\"legacy_app\")"
      refute config =~ "legacy-secret"
    end)

    script = source(igniter, @gettext_script_path)
    assert script =~ "set -euo pipefail"
    refute script =~ "Processing file:"

    assert_rms(igniter, @legacy_task_path)
    assert_creates(igniter, @archive_path, fn archive -> assert archive == legacy_task("0.54") end)
  end

  test "says when assets/backend does not build its CSS with Brando's native EuropaCSS yet" do
    legacy = ~s({"devDependencies": {"@brandocms/europacss": "^0.13.1", "vite": "^5.0.0"}})
    igniter = migrate(@blueprint_054, %{"assets/backend/package.json" => legacy})

    assert_has_notice(igniter, fn notice ->
      notice =~ "does not build the admin's CSS with Brando's native EuropaCSS packages yet" and
        notice =~ "builds with the legacy @brandocms/europacss ^0.13.1" and
        notice =~ "@brandocms/vite-plugin-europacss is not a dependency" and
        notice =~ "mix brando.gen.backend --upgrade"
    end)

    # The source migration leaves the package alone: the backend upgrade owns it.
    assert_unchanged(igniter, "assets/backend/package.json")

    current = Jason.encode!(%{"devDependencies" => Brando.EuropaCSS.pins()})
    igniter = migrate(@blueprint_054, %{"assets/backend/package.json" => current})
    refute Enum.any?(igniter.notices, &(&1 =~ "native EuropaCSS"))
  end

  test "is idempotent" do
    first_pass = migrate(@blueprint_054)

    second_pass =
      first_pass
      |> apply_igniter!()
      |> include_test_files()
      |> Migrate55.igniter()

    assert second_pass.issues == []
    assert_unchanged(second_pass)
    assert_has_notice(second_pass, &String.contains?(&1, "No consumer-owned brando.upgrade task"))
  end

  test "continues from migrate54 on 0.53 source without blocking issues" do
    igniter =
      @blueprint_053
      |> migrate_files(%{@legacy_task_path => nil, @gettext_script_path => nil})
      |> Migrate54.igniter()
      |> apply_igniter!()
      |> include_test_files()
      |> Migrate55.igniter()

    assert igniter.issues == []
    blueprint = source(igniter, @blueprint_path)
    assert blueprint =~ "import Brando.Blueprint.Listings.Components.Core"
    assert blueprint =~ "trait(Brando.Trait.Blocks)"
    assert_unchanged(igniter, @gettext_script_path)
    assert_has_notice(igniter, &String.contains?(&1, "No consumer-owned brando.upgrade task"))
  end

  test "recognizes every upgrade task Brando ever installed" do
    igniter = migrate(@blueprint_054, %{@legacy_task_path => legacy_task("0.55-dev")})

    assert igniter.issues == []
    assert_rms(igniter, @legacy_task_path)
  end

  test "blocks instead of discarding a customized upgrade task" do
    customized = String.replace(legacy_task("0.54"), "def run(_) do", "def run(_) do\n    IO.puts(\"custom\")")
    igniter = migrate(@blueprint_054, %{@legacy_task_path => customized})

    assert Enum.any?(igniter.issues, &String.contains?(&1, "customized or unrecognized"))
    assert igniter.rms == []
  end

  test "preserves an existing Florist configuration" do
    existing_config = "use Florist.DSL\nproject_name \"already_configured\"\n"
    igniter = migrate(@blueprint_054, %{@florist_config_path => existing_config})

    assert source(igniter, @florist_config_path) == existing_config
    assert_unchanged(igniter, @florist_config_path)
  end

  test "warns without creating a Florist configuration from an incomplete legacy pair" do
    igniter = migrate(@blueprint_054, %{@fabfile_path => nil})

    refute Map.has_key?(igniter.rewrite.sources, @florist_config_path)
    assert_has_warning(igniter, &String.contains?(&1, "both legacy `deployment.cfg` and `fabfile.py` are required"))
  end

  test "preserves an explicitly configured Swoosh client" do
    existing_config = """
    import Config

    config :legacy_app, ecto_repos: [LegacyApp.Repo]
    config :swoosh, api_client: false
    """

    config = @blueprint_054 |> migrate(%{@config_path => existing_config}) |> source(@config_path)

    assert config =~ "config :swoosh, api_client: false"
    refute config =~ "Swoosh.ApiClient.Req"
  end

  test "starts the endpoint last, so it drains its sockets before presence stops" do
    application = """
    defmodule LegacyApp.Application do
      use Application

      def start(_type, _args) do
        children = [
          LegacyApp.Repo,
          # Start the endpoint
          LegacyAppWeb.Endpoint,
          {Phoenix.PubSub, name: LegacyApp.PubSub},
          LegacyApp.Presence,
          Brando
        ]

        Supervisor.start_link(children, strategy: :one_for_one)
      end
    end
    """

    igniter = migrate(@blueprint_054, %{"lib/legacy_app/application.ex" => application})
    upgraded = source(igniter, "lib/legacy_app/application.ex")

    assert [_, after_brando] = String.split(upgraded, ~r/^\s*Brando,?$/m, parts: 2)
    assert after_brando =~ "# Start the endpoint\n"
    assert after_brando =~ "LegacyAppWeb.Endpoint"
    assert upgraded =~ ~r/LegacyApp\.Repo,\s+\{Phoenix\.PubSub/
  end

  test "the Florist conversion reads the legacy .envrc, nginx and supervisord files" do
    igniter =
      migrate(@blueprint_054, %{
        @deployment_config_path => String.replace(@deployment_config, "https://example.com", "http://somesite.com"),
        ".envrc.prod" => ~s(export BRANDO_URL_HOST="www.legacy-app.no"\nexport BRANDO_URL_PORT="443"\n),
        "etc/supervisord/prod.conf" => ~s([program:legacy_app_prod]\nenvironment=PORT="8123"\n)
      })

    assert_creates(igniter, @florist_config_path, fn config ->
      assert config =~ ~s(set(:domain, "www.legacy-app.no"\))
      assert config =~ "set(:blue_port, 8123)"
    end)

    assert_has_warning(igniter, &String.contains?(&1, "from .envrc.prod (BRANDO_URL_HOST)"))
    assert_has_warning(igniter, &String.contains?(&1, "runs under supervisord"))
  end

  test "adds the health plug Florist checks to the endpoint, before the router" do
    endpoint_path = "lib/legacy_app_web/endpoint.ex"

    endpoint = """
    defmodule LegacyAppWeb.Endpoint do
      use Phoenix.Endpoint, otp_app: :legacy_app

      plug Plug.Session, @session_options
      plug LegacyAppWeb.Router
    end
    """

    igniter = migrate(@blueprint_054, %{endpoint_path => endpoint})
    # The test project's formatter has no Phoenix locals_without_parens.
    assert source(igniter, endpoint_path) =~
             ~r/plug\(?Brando.Plug.IndexNow\)?\n\s*plug\(?Brando.Plug.Health\)?\n\s*plug\(?LegacyAppWeb.Router/

    rerun = igniter |> apply_igniter!() |> include_test_files() |> Migrate55.igniter()
    assert_unchanged(rerun, endpoint_path)

    # An endpoint that already has the plugs is not rewritten (or reformatted).
    has_plugs = """
    defmodule LegacyAppWeb.Endpoint do
      use Phoenix.Endpoint, otp_app: :legacy_app
      socket "/__livepreview/socket", BrandoAdmin.LivePreviewSocket, websocket: [check_origin: false], longpoll: false
      plug Brando.Plug.Markdown
      plug Brando.Plug.IndexNow
      plug Brando.Plug.Health
      plug LegacyAppWeb.Router
    end
    """

    assert_unchanged(migrate(@blueprint_054, %{endpoint_path => has_plugs}), endpoint_path)

    # Only when the task creates the Florist configuration.
    existing = migrate(@blueprint_054, %{endpoint_path => endpoint, @florist_config_path => "use Florist.DSL\n"})
    refute source(existing, endpoint_path) =~ "Brando.Plug.Health"
  end

  test "adds the Markdown and IndexNow plugs to the endpoint, before the router" do
    endpoint_path = "lib/legacy_app_web/endpoint.ex"

    endpoint = """
    defmodule LegacyAppWeb.Endpoint do
      use Phoenix.Endpoint, otp_app: :legacy_app

      plug Plug.Session, @session_options
      plug LegacyAppWeb.Router
    end
    """

    # No Florist conversion, so no health plug.
    files = %{endpoint_path => endpoint, @deployment_config_path => nil, @fabfile_path => nil}
    igniter = migrate(@blueprint_054, files)

    # The test project's formatter has no Phoenix locals_without_parens.
    assert source(igniter, endpoint_path) =~
             ~r/plug\(?Plug.Session, @session_options\)?\n\s*plug\(?Brando.Plug.Markdown\)?\n\s*plug\(?Brando.Plug.IndexNow\)?\n\s*plug\(?LegacyAppWeb.Router/

    rerun = igniter |> apply_igniter!() |> include_test_files() |> Migrate55.igniter()
    assert_unchanged(rerun, endpoint_path)

    # A plug the endpoint already has stays where it is, once.
    has_markdown = """
    defmodule LegacyAppWeb.Endpoint do
      use Phoenix.Endpoint, otp_app: :legacy_app

      plug Brando.Plug.Markdown, except: ["/admin", "/api", "/docs"]
      plug Plug.Session, @session_options
      plug LegacyAppWeb.Router
    end
    """

    contents = migrate(@blueprint_054, %{files | endpoint_path => has_markdown}) |> source(endpoint_path)
    assert length(String.split(contents, "Brando.Plug.Markdown")) == 2
    assert contents =~ ~s|Brando.Plug.Markdown, except: ["/admin", "/api", "/docs"]|

    assert contents =~
             ~r/plug\(?Plug.Session, @session_options\)?\n\s*plug\(?Brando.Plug.IndexNow\)?\n\s*plug\(?LegacyAppWeb.Router/

    without_endpoint = migrate(@blueprint_054, Map.delete(files, endpoint_path))
    assert_has_warning(without_endpoint, &(&1 =~ "add `plug Brando.Plug.Markdown` and"))
  end

  # Sandboxed live previews load the site's module scripts and fonts
  # cross-origin; SiteAssets sends them with the header that allows it.
  test "adds the SiteAssets plug to the endpoint, right before Plug.Static" do
    endpoint_path = "lib/legacy_app_web/endpoint.ex"

    endpoint = """
    defmodule LegacyAppWeb.Endpoint do
      use Phoenix.Endpoint, otp_app: :legacy_app

      plug Plug.Static, at: "/", from: :legacy_app
      plug Plug.Session, @session_options
      plug LegacyAppWeb.Router
    end
    """

    files = %{endpoint_path => endpoint, @deployment_config_path => nil, @fabfile_path => nil}
    igniter = migrate(@blueprint_054, files)

    assert source(igniter, endpoint_path) =~
             ~r/plug\(?Brando.Plug.SiteAssets\)?\n\s*plug\(?Plug.Static, at: "\/", from: :legacy_app\)?/

    rerun = igniter |> apply_igniter!() |> include_test_files() |> Migrate55.igniter()
    assert_unchanged(rerun, endpoint_path)

    no_static = """
    defmodule LegacyAppWeb.Endpoint do
      use Phoenix.Endpoint, otp_app: :legacy_app

      plug Plug.Session, @session_options
      plug LegacyAppWeb.Router
    end
    """

    igniter = migrate(@blueprint_054, %{files | endpoint_path => no_static})
    refute source(igniter, endpoint_path) =~ "Brando.Plug.SiteAssets"
    assert_has_warning(igniter, &(&1 =~ "add `plug Brando.Plug.SiteAssets`"))
  end

  # Sandboxed live previews connect from origin `null`, which the admin
  # socket refuses: they have a socket of their own
  test "mounts the live preview socket after the admin socket" do
    endpoint_path = "lib/legacy_app_web/endpoint.ex"

    endpoint = """
    defmodule LegacyAppWeb.Endpoint do
      use Phoenix.Endpoint, otp_app: :legacy_app

      socket "/admin/socket", BrandoAdmin.AdminSocket, websocket: true, longpoll: true

      plug Plug.Session, @session_options
      plug LegacyAppWeb.Router
    end
    """

    files = %{endpoint_path => endpoint, @deployment_config_path => nil, @fabfile_path => nil}
    igniter = migrate(@blueprint_054, files)

    assert source(igniter, endpoint_path) =~
             ~r{socket\(?"/admin/socket", BrandoAdmin.AdminSocket, websocket: true, longpoll: true\)?\n\s*socket\(?\s*"/__livepreview/socket",\s*BrandoAdmin.LivePreviewSocket,\s*websocket: \[check_origin: false\],\s*longpoll: false\s*\)?}

    rerun = igniter |> apply_igniter!() |> include_test_files() |> Migrate55.igniter()
    assert_unchanged(rerun, endpoint_path)

    # Already mounted, with options of its own: left as it is
    mounted = """
    defmodule LegacyAppWeb.Endpoint do
      use Phoenix.Endpoint, otp_app: :legacy_app

      socket "/__livepreview/socket", BrandoAdmin.LivePreviewSocket,
        websocket: [check_origin: false, connect_info: [:user_agent]],
        longpoll: false

      plug LegacyAppWeb.Router
    end
    """

    contents = migrate(@blueprint_054, %{files | endpoint_path => mounted}) |> source(endpoint_path)
    assert length(String.split(contents, "/__livepreview/socket")) == 2
    assert contents =~ "connect_info: [:user_agent]"

    # No admin socket: after `use Phoenix.Endpoint`, where sockets go
    no_admin_socket = """
    defmodule LegacyAppWeb.Endpoint do
      use Phoenix.Endpoint, otp_app: :legacy_app

      plug Plug.Session, @session_options
      plug LegacyAppWeb.Router
    end
    """

    assert migrate(@blueprint_054, %{files | endpoint_path => no_admin_socket}) |> source(endpoint_path) =~
             ~r{otp_app: :legacy_app\n\n\s*socket\(?\s*"/__livepreview/socket",\s*BrandoAdmin.LivePreviewSocket,.*?\n\s*plug\(?Plug.Session}s

    # The endpoint cannot be found: the warning carries the exact line
    without_endpoint = migrate(@blueprint_054, Map.delete(files, endpoint_path))
    assert_has_warning(without_endpoint, &(&1 =~ BrandoAdmin.LivePreviewSocket.endpoint_line()))
  end

  test "points Brando at the application's mailer" do
    mailer = "defmodule LegacyApp.Mailer do\n  use Swoosh.Mailer, otp_app: :legacy_app\nend\n"
    igniter = migrate(@blueprint_054, %{"lib/legacy_app/mailer.ex" => mailer})

    assert source(igniter, @brando_config_path) =~ "mailer: LegacyApp.Mailer"
    assert_has_warning(igniter, &String.contains?(&1, "config :brando, Brando.Mailer, from:"))
  end

  test "leaves the mailer alone when the application has chosen one" do
    chosen = @brando_config <> "\nconfig :brando, mailer: LegacyApp.Notifications.Mailer\n"
    mailer = "defmodule LegacyApp.Mailer do\n  use Swoosh.Mailer, otp_app: :legacy_app\nend\n"
    igniter = migrate(@blueprint_054, %{"lib/legacy_app/mailer.ex" => mailer, @brando_config_path => chosen})
    brando = source(igniter, @brando_config_path)

    assert brando =~ "config :brando, mailer: LegacyApp.Notifications.Mailer\n"
    refute brando =~ "mailer: LegacyApp.Mailer"
    # The sender `mix brando.doctor` asks for goes in with it.
    assert brando =~ ~s|config :brando, Brando.Mailer, from: {"LegacyApp", "noreply@example.com"}|

    sent = chosen <> ~s|\nconfig :brando, Brando.Mailer, from: {"Lett", "post@studio.test"}\n|
    igniter = migrate(@blueprint_054, %{"lib/legacy_app/mailer.ex" => mailer, @brando_config_path => sent})
    assert_unchanged(igniter, @brando_config_path)

    # A real sender is set, so nothing asks to replace a placeholder.
    refute Enum.any?(igniter.warnings, &(&1 =~ "noreply@example.com"))
    assert_has_warning(igniter, &(&1 =~ "the mailer's production adapter in `config/runtime.exs`"))

    # A placeholder in development, but production sends from a real one.
    environments = %{
      "lib/legacy_app/mailer.ex" => mailer,
      @brando_config_path => chosen,
      "config/dev.exs" => ~s|import Config\nconfig :brando, Brando.Mailer, from: {"Lett", "noreply@example.com"}\n|,
      "config/runtime.exs" => """
      import Config

      if config_env() == :prod do
        config :brando, Brando.Mailer, from: {"Lett", "post@studio.test"}
      end
      """
    }

    igniter = migrate(@blueprint_054, environments)
    refute Enum.any?(igniter.warnings, &(&1 =~ "noreply@example.com"))

    # A placeholder still is.
    placeholder = chosen <> ~s|\nconfig :brando, Brando.Mailer, from: {"Lett", "noreply@example.com"}\n|
    igniter = migrate(@blueprint_054, %{"lib/legacy_app/mailer.ex" => mailer, @brando_config_path => placeholder})
    assert_has_warning(igniter, &(&1 =~ "in place of the\n    `noreply@example.com` placeholder"))
  end

  describe "image text reads" do
    @hero_blueprint String.replace(@blueprint_054, "attribute :title, :string", """
                    attribute :title, :string

                      assets do
                        asset :hero, :image
                      end
                    """)

    test "lists code that reads an image's texts as strings, using the Blueprints' own asset names" do
      view = """
      defmodule LegacyAppWeb.ProjectHTML do
        use LegacyAppWeb, :html

        def show(assigns) do
          ~H\"\"\"
          <img alt={@project.cover.alt} />
          <p>{@project.hero.title}</p>
          <p>{@project.title}</p>
          <p>{Brando.Images.text(@project.cover, :credits, "no")}</p>
          \"\"\"
        end
      end
      """

      igniter = migrate(@hero_blueprint, %{"lib/legacy_app_web/project_html.ex" => view})

      assert_has_warning(igniter, fn warning ->
        String.contains?(warning, "language → text") and
          String.contains?(warning, "lib/legacy_app_web/project_html.ex:6: <img alt={@project.cover.alt} />") and
          String.contains?(warning, "lib/legacy_app_web/project_html.ex:7: <p>{@project.hero.title}</p>") and
          not String.contains?(warning, ":8:") and not String.contains?(warning, ":9:")
      end)

      # Report only: the file is untouched.
      assert source(igniter, "lib/legacy_app_web/project_html.ex") == view
    end

    test "stays quiet when nothing reads them" do
      igniter = migrate(@blueprint_054)
      refute Enum.any?(igniter.warnings, &String.contains?(&1, "language → text"))
    end
  end

  describe "Villain parsers" do
    @parser_path "lib/legacy_app/villain/parser.ex"

    defp migrate_parser(files) do
      migrate(@blueprint_054, files)
    end

    # Compiles the rewritten parser and returns its diagnostics.
    defp compile_diagnostics(source) do
      {_result, diagnostics} =
        Code.with_diagnostics(fn ->
          modules = Code.compile_string(source, @parser_path)
          for {module, _} <- modules, do: :code.delete(module) and :code.purge(module)
        end)

      diagnostics
    end

    test "a 0.54 parser override gets back what the old __using__ gave it, and compiles cleanly" do
      # A production site's parser before the upgrade: a slideshow override rendering
      # ~H with Brando.HTML's <.picture>.
      original = File.read!("test/fixtures/villain_parser/parser_054.ex.txt")

      # As it was, it no longer compiles: ~H and <.picture> came from __using__.
      assert_raise CompileError, fn -> Code.with_diagnostics(fn -> Code.compile_string(original) end) end

      igniter = migrate_parser(%{@parser_path => original})
      upgraded = source(igniter, @parser_path)

      assert upgraded =~ ~r/use Brando.Villain.Parser\n\s*use Phoenix.Component\n\s*import Brando.HTML\n/
      refute upgraded =~ "import Phoenix.HTML"
      assert compile_diagnostics(upgraded) == []

      assert_has_warning(igniter, &String.contains?(&1, "LegacyApp.Villain.Parser.slideshow/2 overrides no block"))

      rerun = igniter |> apply_igniter!() |> include_test_files() |> Migrate55.igniter()
      assert_unchanged(rerun, @parser_path)
    end

    test "imports and aliases are added only when the parser uses them" do
      plain_path = "lib/legacy_app/villain/plain_parser.ex"

      igniter =
        migrate_parser(%{
          @parser_path => """
          defmodule LegacyApp.Villain.Parser do
            use Brando.Villain.Parser

            def text(%{text: text}, _opts), do: text |> Utils.slugify() |> raw()

            def html(%{text: text}, _opts), do: truncate(text, 20)

            def header(data, opts) when is_map(data), do: Brando.Villain.Parser.header(data, opts)

            def helper(a, b), do: private(a, b)
            defp private(a, b), do: {a, b}
          end
          """,
          plain_path => """
          defmodule LegacyApp.Villain.PlainParser do
            use Brando.Villain.Parser
            use Phoenix.Component
            alias LegacyApp.Utils

            def text(data, _opts) do
              assigns = %{data: data}
              ~H"<p>{Utils.title(@data.text)}</p>"
            end
          end
          """
        })

      upgraded = source(igniter, @parser_path)
      assert upgraded =~ "import Brando.HTML"
      assert upgraded =~ "import Phoenix.HTML"
      assert upgraded =~ "alias Brando.Utils"
      refute upgraded =~ "use Phoenix.Component"
      refute upgraded =~ "alias Brando.Content"
      assert compile_diagnostics(upgraded) == []

      # Already has Phoenix.Component, renders no Brando.HTML component, and
      # its Utils is its own alias.
      assert_unchanged(igniter, plain_path)

      assert_has_warning(igniter, &String.contains?(&1, "LegacyApp.Villain.Parser.helper/2"))
      refute Enum.any?(igniter.warnings, &String.contains?(&1, ".header/2"))
      refute Enum.any?(igniter.warnings, &String.contains?(&1, ".private/2"))
      refute Enum.any?(igniter.warnings, &String.contains?(&1, "PlainParser"))
    end
  end

  test "gives a Plural-Forms rule that ran into the next header line a line of its own" do
    # koi's 0.53 backend catalogs, written by Poedit 3.0.1
    po = fn header_lines ->
      ~s|# A comment\nmsgid ""\nmsgstr ""\n"Language: no\\n"\n| <>
        header_lines <> ~s|\n#: lib/koi/team/member.ex:121\nmsgid "Hello"\nmsgstr "Hei"\n|
    end

    paths = %{
      next_header: "priv/gettext/backend/no/LC_MESSAGES/default.po",
      repeated_header: "priv/gettext/backend/no/LC_MESSAGES/menus.po",
      split_name: "priv/gettext/backend/no/LC_MESSAGES/articles_article_forms.po",
      stray_line: "priv/gettext/backend/no/LC_MESSAGES/projects_project_forms.po",
      complete: "priv/gettext/backend/en/LC_MESSAGES/default.po"
    }

    rule = ~s|"Plural-Forms: nplurals=2; plural=(n != 1);\\n"\n|
    poedit_330 = ~s|"X-Generator: Poedit 3.3.2\\n"\n|

    igniter =
      migrate(@blueprint_054, %{
        paths.next_header => po.(~s|"Plural-Forms: nplurals=2; plural=(n != 1);"\n"X-Generator: Poedit 3.0.1\\n"\n|),
        paths.repeated_header =>
          po.(~s|"Plural-Forms: nplurals=2; plural=(n != 1);"\n"X-Generator: Poedit 3.0.1;\\n"\n| <> poedit_330),
        paths.split_name =>
          po.(~s|"Plural-Forms: nplurals=2; plural=(n != 1);X-"\n"Generator: Poedit 3.0.1;\\n"\n| <> poedit_330),
        paths.stray_line =>
          po.(~s|"Plural-Forms: nplurals=2; plural=(n != 1);X-Generator: Poedit "\n"3.0.1;\\n"\n| <> poedit_330),
        paths.complete => po.(rule <> poedit_330)
      })

    assert source(igniter, paths.next_header) == po.(rule <> ~s|"X-Generator: Poedit 3.0.1\\n"\n|)

    for path <- [paths.repeated_header, paths.split_name, paths.stray_line] do
      assert source(igniter, path) == po.(rule <> poedit_330)
    end

    assert_unchanged(igniter, paths.complete)

    for path <- [paths.next_header, paths.stray_line] do
      assert {:ok, %Expo.PluralForms{nplurals: 2}} =
               igniter
               |> source(path)
               |> Expo.PO.parse_string!()
               |> Expo.Messages.get_header("Plural-Forms")
               |> Enum.join()
               |> Expo.PluralForms.parse()
    end

    assert_has_notice(igniter, fn notice ->
      notice =~ "ran into the next header line" and notice =~ "#{paths.next_header}\n" and
        notice =~ ~s|#{paths.stray_line} (removed "X-Generator: Poedit 3.0.1;")|
    end)

    assert_idempotent(igniter, Map.values(paths))
  end

  test "writes get_entries_from_identifiers' preloads as options, and lists a call it cannot" do
    # koi's Project selection datasource
    path = "lib/legacy_app/projects/featured.ex"

    featured = """
    defmodule LegacyApp.Projects.Featured do
      alias Brando.Content

      def get(identifiers) do
        Brando.Content.get_entries_from_identifiers(
          identifiers,
          [:categories, :cover, :palette]
        )
      end

      def piped(identifiers), do: identifiers |> Content.get_entries_from_identifiers([:cover])
      def mapped(identifiers), do: Content.get_entries_from_identifiers(identifiers, %{preload: [:cover]})
      def given(identifiers, preloads), do: Content.get_entries_from_identifiers(identifiers, preloads)
    end
    """

    igniter = migrate(@blueprint_054, %{path => featured})
    migrated = source(igniter, path)

    assert migrated =~ "%{preload: [:categories, :cover, :palette]}"
    assert migrated =~ "identifiers |> Content.get_entries_from_identifiers(%{preload: [:cover]})"
    assert migrated =~ "Content.get_entries_from_identifiers(identifiers, %{preload: [:cover]})"
    assert migrated =~ "Content.get_entries_from_identifiers(identifiers, preloads)"
    refute migrated =~ ~r/get_entries_from_identifiers\([^%]*\[:/

    assert_has_warning(igniter, fn warning ->
      warning =~ "get_entries_from_identifiers" and warning =~ "#{path}:13" and
        warning =~ "%{preload: preloads}"
    end)

    assert_idempotent(igniter, path)
  end

  test "rewrites get_entries_from_identifiers only where Content is Brando.Content" do
    path = "lib/legacy_app/featured.ex"

    featured = """
    # alias Brando.Content
    defmodule LegacyApp.Featured do
      alias Brando.Content

      def a(ids), do: Content.get_entries_from_identifiers(ids, [:cover])
      def b(ids), do: ids |> Brando.Content.get_entries_from_identifiers(%{preload: [:cover]})
    end

    defmodule LegacyApp.Shop do
      alias LegacyApp.Content

      def c(ids), do: Content.get_entries_from_identifiers(ids, [:price])
    end

    defmodule LegacyApp.Plain do
      def d(ids), do: Content.get_entries_from_identifiers(ids, [:price])
    end
    """

    igniter = migrate(@blueprint_054, %{path => featured})
    migrated = source(igniter, path)

    assert migrated =~ "def a(ids), do: Content.get_entries_from_identifiers(ids, %{preload: [:cover]})"
    assert migrated =~ "def c(ids), do: Content.get_entries_from_identifiers(ids, [:price])"
    assert migrated =~ "def d(ids), do: Content.get_entries_from_identifiers(ids, [:price])"

    # Nothing to list: the piped call already passes options, and the others
    # are not Brando's.
    refute Enum.any?(igniter.warnings, &(&1 =~ "get_entries_from_identifiers"))
  end

  describe "redundant `use Phoenix.Component`" do
    # koi's 0.53 controller HTML modules
    @page_html_path "lib/legacy_app_web/controllers/page_html.ex"
    @page_html """
    defmodule LegacyAppWeb.PageHTML do
      use BrandoWeb, :html
      use Phoenix.Component
      import LegacyAppWeb.Components
      embed_templates "page_html/*"
    end
    """

    @web_path "lib/legacy_app_web.ex"
    @web """
    defmodule LegacyAppWeb do
      def html do
        quote do
          use Phoenix.Component
          import Phoenix.HTML
        end
      end

      def controller do
        quote do
          use Phoenix.Controller, formats: [:html]
        end
      end

      defmacro __using__(which) when is_atom(which), do: apply(__MODULE__, which, [])
    end
    """

    test "drops it after a `use` that already brings Phoenix.Component in" do
      own = """
      defmodule LegacyAppWeb.ArticleHTML do
        use LegacyAppWeb, :html
        use Phoenix.Component
      end
      """

      controller = """
      defmodule LegacyAppWeb.Partials do
        use LegacyAppWeb, :controller
        use Phoenix.Component
      end
      """

      igniter =
        migrate(@blueprint_054, %{
          @page_html_path => @page_html,
          @web_path => @web,
          "lib/legacy_app_web/controllers/article_html.ex" => own,
          "lib/legacy_app_web/partials.ex" => controller
        })

      assert source(igniter, @page_html_path) == """
             defmodule LegacyAppWeb.PageHTML do
               use BrandoWeb, :html
               import LegacyAppWeb.Components
               embed_templates "page_html/*"
             end
             """

      refute source(igniter, "lib/legacy_app_web/controllers/article_html.ex") =~ "use Phoenix.Component"
      assert source(igniter, "lib/legacy_app_web/partials.ex") =~ "use Phoenix.Component"

      assert_has_notice(igniter, &(&1 =~ "#{@page_html_path}:3" and &1 =~ "use Phoenix.Component"))
      assert_idempotent(igniter, @page_html_path)
    end

    test "keeps one that comes before the `use` that brings it in" do
      first = """
      defmodule LegacyAppWeb.CardHTML do
        use Phoenix.Component

        attr :title, :string
        def card(assigns), do: ~H"<h2>{@title}</h2>"

        use BrandoWeb, :html
      end
      """

      path = "lib/legacy_app_web/components/card_html.ex"
      igniter = migrate(@blueprint_054, %{path => first})

      assert source(igniter, path) =~ "use Phoenix.Component\n"
      refute Enum.any?(igniter.notices, &(&1 =~ path))
    end
  end

  describe "DashboardLive" do
    @dashboard_path "lib/legacy_app_admin/live/dashboard_live.ex"

    # koi's: the old installer's, without its Gettext import
    @old_dashboard """
    defmodule LegacyAppAdmin.DashboardLive do
      use BrandoAdmin.LiveView.Listing, schema: nil
      alias BrandoAdmin.Components.Content

      def render(assigns) do
        ~H\"\"\"
        <Content.header title="Dashboard" subtitle={@current_user.name} />
        \"\"\"
      end
    end
    """

    test "replaces the old installer's DashboardLive, which renders only a header" do
      with_import =
        String.replace(@old_dashboard, "Content\n", "Content\n  import LegacyAppAdmin.Gettext\n")

      for dashboard <- [@old_dashboard, with_import] do
        igniter = migrate(@blueprint_054, %{@dashboard_path => dashboard})
        replaced = source(igniter, @dashboard_path)

        assert replaced =~ "defmodule LegacyAppAdmin.DashboardLive do"
        assert replaced =~ "alias BrandoAdmin.Components.Dashboard"
        assert replaced =~ ~s(<.live_component module={Dashboard} id="admin-dashboard")
        refute replaced =~ "Content.header"
        assert_has_notice(igniter, &(&1 =~ "#{@dashboard_path} was the old installer's DashboardLive"))
        assert_idempotent(igniter, @dashboard_path)
      end
    end

    test "formats the DashboardLive it writes, as the application's formatter does" do
      formatter = """
      [
        plugins: [Phoenix.LiveView.HTMLFormatter],
        inputs: ["*.{heex,ex,exs}", "{config,lib,test}/**/*.{heex,ex,exs}"]
      ]
      """

      igniter = migrate(@blueprint_054, %{@dashboard_path => @old_dashboard, ".formatter.exs" => formatter})

      assert source(igniter, @dashboard_path) =~ """
                 ~H\"\"\"
                 <.live_component
                   module={Dashboard}
                   id="admin-dashboard"
                   current_user={@current_user}
                   authorization={@authorization}
                 />
                 \"\"\"
             """
    end

    test "lists a DashboardLive that renders a header and something else" do
      edited =
        String.replace(
          @old_dashboard,
          ~s(<Content.header title="Dashboard" subtitle={@current_user.name} />),
          ~s(<Content.header title="Dashboard" subtitle={@current_user.name} />\n    <p>Velkommen</p>)
        )

      igniter = migrate(@blueprint_054, %{@dashboard_path => edited})

      assert_unchanged(igniter, @dashboard_path)
      assert_has_warning(igniter, &(&1 =~ "#{@dashboard_path} renders `Content.header`"))
    end
  end

  describe "reloadable_apps" do
    # koi's 0.53 config/dev.exs
    defp dev_config(apps) do
      """
      import Config

      config :legacy_app, LegacyAppWeb.Endpoint,
        http: [port: 4000],
        live_reload: [
          patterns: [
            ~r"priv/gettext/.*(po)$"
          ]
        ],
        # reloadable_compilers: [:gettext, :phoenix, :elixir],
        reloadable_apps: #{apps}

      config :logger, :console, format: "[$level] $message\\n"
      """
    end

    test "drops reloadable_apps that name Brando, and lists it" do
      igniter = migrate(@blueprint_054, %{"config/dev.exs" => dev_config("[:legacy_app, :brando]")})
      dev = source(igniter, "config/dev.exs")

      refute dev =~ "reloadable_apps"
      assert dev =~ ~S|~r"priv/gettext/.*(po)$"|
      assert dev =~ ~S|config :logger, :console, format: "[$level] $message\n"|

      # Line 13: the mailer step adds its adapter config above the endpoint's.
      assert_has_notice(igniter, fn notice ->
        notice =~ "Removed Brando and the Hex and git dependencies" and
          notice =~ "config/dev.exs:13: reloadable_apps: [:legacy_app, :brando]"
      end)

      assert_idempotent(igniter, "config/dev.exs")
    end

    test "keeps a path dependency the team edits alongside the application" do
      mix_exs = """
      defmodule LegacyApp.MixProject do
        use Mix.Project

        def project do
          [app: :legacy_app, version: "0.1.0", deps: deps()]
        end

        defp deps do
          [
            {:brando, path: "../brando", override: true},
            {:fehn, path: "../fehn"},
            {:jason, "~> 1.4"},
            {:lettering, github: "lett/lettering"}
          ]
        end
      end
      """

      igniter =
        migrate(@blueprint_054, %{
          "mix.exs" => mix_exs,
          "config/dev.exs" => dev_config("[:legacy_app, :brando, :fehn, :jason, :lettering]")
        })

      assert source(igniter, "config/dev.exs") =~ "reloadable_apps: [:legacy_app, :fehn]\n"

      assert_has_notice(igniter, fn notice ->
        notice =~ "reloadable_apps: [:legacy_app, :brando, :fehn, :jason, :lettering]" and
          notice =~ "now [:legacy_app, :fehn]" and notice =~ "which you may edit alongside it"
      end)

      assert_idempotent(igniter, "config/dev.exs")
    end

    test "drops a list of dependencies only" do
      dev = @blueprint_054 |> migrate(%{"config/dev.exs" => dev_config("[:brando]")}) |> source("config/dev.exs")
      refute dev =~ "reloadable_apps"
    end

    test "leaves the application's own name, and an empty list, alone" do
      for apps <- ["[:legacy_app]", "[]"] do
        igniter = migrate(@blueprint_054, %{"config/dev.exs" => dev_config(apps)})
        assert source(igniter, "config/dev.exs") =~ "reloadable_apps: #{apps}\n"
        refute Enum.any?(igniter.notices, &(&1 =~ "reloadable_apps"))
      end
    end
  end

  test "completes Plural-Forms headers Gettext 1.0 cannot parse" do
    po = fn plural_forms ->
      """
      msgid ""
      msgstr ""
      "Language: no\\n"
      "Plural-Forms: #{plural_forms}\\n"

      msgid "Hello"
      msgstr "Hei"
      """
    end

    paths = %{
      rule_missing: "priv/gettext/backend/no/LC_MESSAGES/default.po",
      semicolon_missing: "priv/gettext/en/LC_MESSAGES/default.po",
      complete: "priv/gettext/sv/LC_MESSAGES/default.po",
      unknown_two_forms: "priv/gettext/frontend/dk/LC_MESSAGES/default.po",
      unknown_semicolon_missing: "priv/gettext/xx/LC_MESSAGES/default.po",
      unknown_three_forms: "priv/gettext/yy/LC_MESSAGES/default.po"
    }

    three_forms = "nplurals=3; plural=(n==1 ? 0 : n==2 ? 1 : 2)"

    igniter =
      migrate(@blueprint_054, %{
        paths.rule_missing => po.("nplurals=2;"),
        paths.semicolon_missing => po.("nplurals=2; plural=(n != 1)"),
        paths.complete => po.("nplurals=2; plural=(n != 1);"),
        paths.unknown_two_forms => po.("nplurals=2;"),
        paths.unknown_semicolon_missing => po.(three_forms),
        paths.unknown_three_forms => po.("nplurals=3;")
      })

    assert source(igniter, paths.rule_missing) == po.("nplurals=2; plural=(n != 1);")
    assert source(igniter, paths.semicolon_missing) == po.("nplurals=2; plural=(n != 1);")
    assert_unchanged(igniter, [paths.complete, paths.unknown_three_forms])

    # A locale Gettext does not know: the two-form rule for nplurals=2, with a
    # warning to check it, and a missing `;` added to a rule that has one.
    assert source(igniter, paths.unknown_two_forms) == po.("nplurals=2; plural=(n != 1);")

    assert_has_warning(
      igniter,
      &(String.contains?(&1, paths.unknown_two_forms) and String.contains?(&1, "did you mean da?") and
          String.contains?(&1, "check that it fits"))
    )

    assert source(igniter, paths.unknown_semicolon_missing) == po.(three_forms <> ";")
    refute Enum.any?(igniter.warnings, &String.contains?(&1, paths.unknown_semicolon_missing))

    assert_has_warning(
      igniter,
      &(String.contains?(&1, paths.unknown_three_forms) and String.contains?(&1, "yy is not a locale Gettext knows."))
    )

    rerun = igniter |> apply_igniter!() |> include_test_files() |> Migrate55.igniter()

    assert_unchanged(rerun, [
      paths.rule_missing,
      paths.semicolon_missing,
      paths.unknown_two_forms,
      paths.unknown_semicolon_missing
    ])
  end

  describe "Blueprint translations" do
    defp catalog(locale, messages) do
      body =
        Enum.map_join(messages, "\n", fn
          {msgid, msgstr} ->
            ~s|msgid "#{msgid}"\nmsgstr "#{msgstr}"\n|

          {msgid, plural, [one, other]} ->
            ~s|msgid "#{msgid}"\nmsgid_plural "#{plural}"\nmsgstr[0] "#{one}"\nmsgstr[1] "#{other}"\n|
        end)

      ~s|msgid ""\nmsgstr ""\n"Language: #{locale}\\n"\n"Plural-Forms: nplurals=2; plural=(n != 1);\\n"\n\n| <> body
    end

    defp translations(contents) do
      contents
      |> Expo.PO.parse_string!()
      |> Map.fetch!(:messages)
      |> Map.new(fn
        %Expo.Message.Singular{msgid: msgid, msgstr: msgstr} ->
          {IO.iodata_to_binary(msgid), IO.iodata_to_binary(msgstr)}

        %Expo.Message.Plural{msgid: msgid, msgstr: msgstr} ->
          {IO.iodata_to_binary(msgid), Map.new(msgstr, fn {i, s} -> {i, IO.iodata_to_binary(s)} end)}
      end)
    end

    @backend_no "priv/gettext/backend/no/LC_MESSAGES"
    @frontend_no "priv/gettext/frontend/no/LC_MESSAGES"

    test "copies the old per-context domains' translations into the Blueprint's 0.55 domain" do
      igniter =
        migrate(@blueprint_054, %{
          "#{@backend_no}/projects_project_naming.po" =>
            catalog("no", [{"project", "prosjekt"}, {"projects", "prosjekter"}]),
          "#{@backend_no}/projects_project_forms.po" =>
            catalog("no", [
              {"Title", "Overskrift"},
              {"%{count} image", "%{count} images", ["%{count} bilde", "%{count} bilder"]}
            ]),
          "#{@backend_no}/projects_project_listings.po" =>
            catalog("no", [{"Title", "Tittel"}, {"Delete project", "Slett prosjekt"}, {"Status", ""}]),
          "priv/gettext/backend/en/LC_MESSAGES/projects_project_naming.po" => catalog("en", [{"project", ""}]),
          "#{@backend_no}/unrelated_forms.po" => catalog("no", [{"Send", "Send"}]),
          "#{@frontend_no}/projects_project.po" => catalog("no", [{"project", ""}, {"Title", "Navn"}]),
          "#{@frontend_no}/projects_project_naming.po" => catalog("no", [{"project", "prosjekt"}, {"Title", "Tittel"}])
        })

      assert_creates(igniter, "#{@backend_no}/projects_project.po", fn contents ->
        assert contents =~ ~s|"Plural-Forms: nplurals=2; plural=(n != 1);\\n"|

        assert translations(contents) == %{
                 "project" => "prosjekt",
                 "projects" => "prosjekter",
                 "Title" => "Overskrift",
                 "%{count} image" => %{0 => "%{count} bilde", 1 => "%{count} bilder"},
                 "Delete project" => "Slett prosjekt"
               }
      end)

      refute_creates(igniter, "priv/gettext/backend/en/LC_MESSAGES/projects_project.po")
      refute_creates(igniter, "#{@backend_no}/unrelated.po")

      assert translations(source(igniter, "#{@frontend_no}/projects_project.po")) == %{
               "project" => "prosjekt",
               "Title" => "Navn"
             }

      assert_has_warning(igniter, fn warning ->
        warning =~ "translated differently" and
          warning =~ ~s(#{@backend_no}/projects_project.po: "Title" kept "Overskrift", not "Tittel") and
          warning =~ ~s(#{@frontend_no}/projects_project.po: "Title" kept "Navn", not "Tittel")
      end)

      rerun = igniter |> apply_igniter!() |> include_test_files() |> Migrate55.igniter()
      assert_unchanged(rerun, ["#{@backend_no}/projects_project.po", "#{@frontend_no}/projects_project.po"])
    end

    test "copies only into the catalogs of the Gettext backend the Blueprint translates through" do
      # koi's two backends, as migrate54 leaves them
      backends = """
      defmodule LegacyAppWeb.Gettext do
        use Gettext.Backend, otp_app: :legacy_app, priv: "priv/gettext/frontend"
      end

      defmodule LegacyAppAdmin.Gettext do
        use Gettext.Backend, otp_app: :legacy_app, priv: "priv/gettext/backend"
      end
      """

      blueprint =
        String.replace(
          @blueprint_054,
          "attribute :title, :string",
          ~s|attribute :title, :string\n\n  forms do\n    form do\n      tab t("Content") do\n      end\n    end\n  end|
        )

      igniter =
        migrate(blueprint, %{
          "lib/legacy_app_web/gettext.ex" => backends,
          "#{@backend_no}/projects_project_naming.po" => catalog("no", [{"project", "prosjekt"}]),
          "#{@frontend_no}/projects_project_naming.po" => catalog("no", [{"project", "prosjekt"}]),
          "#{@frontend_no}/default.po" => catalog("no", [{"Content", "Innhold"}]),
          "#{@backend_no}/default.po" => catalog("no", [{"Content", "Innhold"}])
        })

      assert_creates(igniter, "#{@backend_no}/projects_project.po", fn contents ->
        assert translations(contents) == %{"project" => "prosjekt", "Content" => "Innhold"}
      end)

      refute_creates(igniter, "#{@frontend_no}/projects_project.po")
    end

    test "reads a backend's catalog directory from the application's config" do
      backends = """
      defmodule LegacyAppWeb.Gettext do
        use Gettext.Backend, otp_app: :legacy_app
      end

      defmodule LegacyAppAdmin.Gettext do
        use Gettext.Backend, otp_app: :legacy_app
      end
      """

      config =
        @config <>
          """

          config :legacy_app, LegacyAppWeb.Gettext, priv: "priv/gettext/frontend"
          config :legacy_app, LegacyAppAdmin.Gettext, priv: "priv/gettext/backend"
          """

      igniter =
        migrate(@blueprint_054, %{
          @config_path => config,
          "lib/legacy_app_web/gettext.ex" => backends,
          "#{@backend_no}/projects_project_naming.po" => catalog("no", [{"project", "prosjekt"}]),
          "#{@frontend_no}/projects_project_naming.po" => catalog("no", [{"project", "prosjekt"}])
        })

      assert_creates(igniter, "#{@backend_no}/projects_project.po")
      refute_creates(igniter, "#{@frontend_no}/projects_project.po")

      # A directory the task cannot read copies everywhere, as before.
      dynamic = String.replace(config, ~s(priv: "priv/gettext/backend"), ~s|priv: System.get_env("CATALOGS")|)

      igniter =
        migrate(@blueprint_054, %{
          @config_path => dynamic,
          "lib/legacy_app_web/gettext.ex" => backends,
          "#{@backend_no}/projects_project_naming.po" => catalog("no", [{"project", "prosjekt"}]),
          "#{@frontend_no}/projects_project_naming.po" => catalog("no", [{"project", "prosjekt"}])
        })

      assert_creates(igniter, "#{@backend_no}/projects_project.po")
      assert_creates(igniter, "#{@frontend_no}/projects_project.po")

      # Commented-out config is not config.
      commented =
        String.replace(
          config,
          ~s(config :legacy_app, LegacyAppAdmin.Gettext, priv: "priv/gettext/backend"),
          ~s(config :legacy_app, LegacyAppAdmin.Gettext, priv: "priv/gettext/backend"\n# config :legacy_app, LegacyAppAdmin.Gettext, priv: "priv/gettext/old")
        )

      igniter =
        migrate(@blueprint_054, %{
          @config_path => commented,
          "lib/legacy_app_web/gettext.ex" => backends,
          "#{@backend_no}/projects_project_naming.po" => catalog("no", [{"project", "prosjekt"}]),
          "#{@frontend_no}/projects_project_naming.po" => catalog("no", [{"project", "prosjekt"}])
        })

      assert_creates(igniter, "#{@backend_no}/projects_project.po")
      refute_creates(igniter, "#{@frontend_no}/projects_project.po")
    end

    test "carries translations to every directory a config file names for the backend" do
      backends = """
      defmodule LegacyAppAdmin.Gettext do
        use Gettext.Backend, otp_app: :legacy_app
      end
      """

      # The directory the environments load comes from brando.exs; test.exs,
      # which the task does not run with, names another.
      brando = @brando_config <> ~s|\nconfig :legacy_app, LegacyAppAdmin.Gettext, priv: "priv/gettext/backend"\n|

      igniter =
        migrate(@blueprint_054, %{
          @brando_config_path => brando,
          "config/test.exs" => ~s|import Config\nconfig :legacy_app, LegacyAppAdmin.Gettext, priv: "priv/gettext/test"\n|,
          "lib/legacy_app_admin/gettext.ex" => backends,
          "#{@backend_no}/projects_project_naming.po" => catalog("no", [{"project", "prosjekt"}])
        })

      assert_creates(igniter, "#{@backend_no}/projects_project.po")
    end

    test "the copied translations survive the merge of the extracted template" do
      igniter =
        migrate(@blueprint_054, %{
          "#{@backend_no}/projects_project_naming.po" => catalog("no", [{"project", "prosjekt"}]),
          "#{@backend_no}/projects_project_listings.po" => catalog("no", [{"Delete project", "Slett prosjekt"}])
        })

      directory = Path.join(System.tmp_dir!(), "brando-gettext-carry-#{System.unique_integer([:positive])}")
      File.mkdir_p!(directory)
      on_exit(fn -> File.rm_rf!(directory) end)

      po = Path.join(directory, "no/LC_MESSAGES/projects_project.po")
      pot = Path.join(directory, "projects_project.pot")
      File.mkdir_p!(Path.dirname(po))
      File.write!(po, source(igniter, "#{@backend_no}/projects_project.po"))

      File.write!(pot, """
      msgid ""
      msgstr ""

      #: lib/legacy_app/projects/project.ex
      #, elixir-autogen, elixir-format
      msgid "Delete project"
      msgstr ""

      #: lib/legacy_app/projects/project.ex
      #, elixir-autogen, elixir-format
      msgid "Title"
      msgstr ""

      #: lib/legacy_app/projects/project.ex
      #, elixir-autogen, elixir-format
      msgid "project"
      msgstr ""
      """)

      ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Gettext.Merge.run([directory, "--locale", "no", "--no-fuzzy"]) end)

      assert translations(File.read!(po)) == %{
               "Delete project" => "Slett prosjekt",
               "Title" => "",
               "project" => "prosjekt"
             }
    end
  end

  test "reports only the 0.55 manual workflow" do
    igniter = migrate(@blueprint_054)

    assert_has_notice(igniter, &String.contains?(&1, "Continue in this order"))
    assert_has_notice(igniter, &String.contains?(&1, "mix brando.gen.migrations"))
    assert_has_notice(igniter, &String.contains?(&1, "mix brando.gen.blueprint_migration --all` to plan"))
    assert_has_notice(igniter, &(&1 =~ ~r/mix brando.identifiers.sync`\s+and `mix brando.images.adopt`/))
    assert_has_notice(igniter, &String.contains?(&1, "Created `florist.config.exs`"))
    assert_has_notice(igniter, &String.contains?(&1, "Archived the recognized legacy task"))
    assert_has_warning(igniter, &String.contains?(&1, "Manual 0.55 decisions remain"))
    assert_has_warning(igniter, &String.contains?(&1, "persist_identifier"))
    assert_has_warning(igniter, &String.contains?(&1, "*_identifiers"))
    assert_has_warning(igniter, &String.contains?(&1, "phoenix_live_view"))
    assert_has_warning(igniter, &String.contains?(&1, "Form.Primitives"))
    assert_has_warning(igniter, &String.contains?(&1, "key_available?/2"))
    assert_has_warning(igniter, &String.contains?(&1, "config_target"))
    assert_has_warning(igniter, &String.contains?(&1, "oban_job_state"))
    assert_has_warning(igniter, &String.contains?(&1, "Database passwords are intentionally not written"))
    refute Enum.any?(igniter.warnings, &String.contains?(&1, "Manual 0.54 decisions"))
    refute Enum.any?(igniter.warnings, &String.contains?(&1, "Brando.Type.Video"))
    refute Enum.any?(igniter.tasks, &match?({"igniter.update_gettext", _}, &1))
  end

  test "leaves installed packages under assets/ alone" do
    installed = "assets/backend/node_modules/some-hooks/package.json"
    igniter = migrate(@blueprint_054, %{installed => @package_json})

    live_view_version = to_string(Application.spec(:phoenix_live_view, :vsn))
    assert source(igniter, @package_json_path) =~ ~s("phoenix_live_view": "#{live_view_version}")
    assert source(igniter, installed) == @package_json
  end
end
