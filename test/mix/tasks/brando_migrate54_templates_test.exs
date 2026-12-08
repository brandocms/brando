defmodule Mix.Tasks.Brando.Migrate54TemplatesTest do
  # Not async: Igniter's formatter puts the project's config into the application environment
  # (:brando)
  use ExUnit.Case, async: false

  import Igniter.Test

  alias Mix.Tasks.Brando.Migrate54

  @navigation_path "lib/lett_web/components/partials/navigation.html.heex"

  test "rewrites navigation item reads inside a generator over the navigation's items" do
    navigation = """
    <section class="main">
      <ul>
        <%= for item <- @navigation.items do %>
          <%= if item.status == :published do %>
            <li>
              <a class={Brando.HTML.active(@conn, "\#{item.url}/*")} href={item.url}>
                <%= item.title %>
              </a>
            </li>
          <% end %>
        <% end %>
      </ul>
    </section>
    """

    igniter = migrate(%{@navigation_path => navigation})

    assert source(igniter, @navigation_path) == """
           <section class="main">
             <ul>
               <%= for item <- @navigation.items do %>
                 <%= if item.status == :published do %>
                   <li>
                     <a class={Brando.HTML.active(@conn, "\#{Brando.HTML.get_menu_item_url(item)}/*")} href={Brando.HTML.get_menu_item_url(item)}>
                       <%= Brando.HTML.get_menu_item_text(item) %>
                     </a>
                   </li>
                 <% end %>
               <% end %>
             </ul>
           </section>
           """

    refute Enum.any?(igniter.warnings, &(&1 =~ "Navigation items"))

    rerun = igniter |> apply_igniter!() |> include_test_files() |> Migrate54.igniter()
    assert_unchanged(rerun, [@navigation_path])
  end

  test "rewrites :for item reads, sub-items and their reads" do
    navigation = """
    <li :for={item <- @menu.items}>
      <a href={item.url} target={item.open_in_new_window && "_blank"}>{item.title}</a>
      <ul :if={item.items != []}>
        <li :for={child <- item.items}><a href={child.url}>{child.title}</a></li>
      </ul>
    </li>
    """

    igniter = migrate(%{@navigation_path => navigation})

    assert source(igniter, @navigation_path) == """
           <li :for={item <- @menu.items}>
             <a href={Brando.HTML.get_menu_item_url(item)} target={Brando.HTML.get_menu_item_target_blank(item) && "_blank"}>{Brando.HTML.get_menu_item_text(item)}</a>
             <ul :if={item.children != []}>
               <li :for={child <- item.children}><a href={Brando.HTML.get_menu_item_url(child)}>{Brando.HTML.get_menu_item_text(child)}</a></li>
             </ul>
           </li>
           """
  end

  test "lists navigation item reads it cannot tell apart from other data" do
    navigation = """
    <a :for={item <- @navigation.items} href={item.url}>{item.title}</a>
    <a :for={item <- @products} href={item.url}>{item.title}</a>
    """

    in_text = """
    <%= for item <- @navigation.items do %>
      <p>Link: item.url</p><a href={item.url}></a>
    <% end %>
    """

    text_path = "lib/lett_web/components/partials/footer.html.heex"
    igniter = migrate(%{@navigation_path => navigation, text_path => in_text})

    assert_unchanged(igniter, [@navigation_path])

    assert source(igniter, text_path) == """
           <%= for item <- @navigation.items do %>
             <p>Link: item.url</p><a href={Brando.HTML.get_menu_item_url(item)}></a>
           <% end %>
           """

    assert_has_warning(igniter, fn warning ->
      warning =~ "Navigation items" and
        warning =~ "#{@navigation_path}:1: <a :for={item <- @navigation.items} href={item.url}>" and
        warning =~ "#{text_path}:2: <p>Link: item.url</p>"
    end)
  end

  test "lists navigation reads when the file binds the name in a pattern elsewhere" do
    for other <- [
          "<p :for={{item, index} <- Enum.with_index(@products)}>{index}: {item.title}</p>",
          "<%= with %{product: item} = @featured do %><%= item.title %><% end %>",
          "<%= Enum.map(@products, fn {item, _} -> item.title end) %>",
          "<%= case @featured do %><% {:ok, item} -> %><%= item.title %><% end %>"
        ] do
      navigation = """
      <a :for={item <- @navigation.items} href={item.url}>{item.title}</a>
      #{other}
      """

      igniter = migrate(%{@navigation_path => navigation})

      assert_unchanged(igniter, [@navigation_path])
      assert_has_warning(igniter, &(&1 =~ "Navigation items" and &1 =~ "#{@navigation_path}:1:"))
    end
  end

  test "only lists item reads when the application has a schema of its own with items" do
    navigation = """
    <li :for={dish <- @menu.items}>{dish.title}</li>
    """

    schema = """
    defmodule Lett.Restaurant.Menu do
      use Ecto.Schema

      schema "menus" do
        has_many :items, Lett.Restaurant.Dish
      end
    end
    """

    igniter = migrate(%{@navigation_path => navigation, "lib/lett/restaurant/menu.ex" => schema})

    assert_unchanged(igniter, [@navigation_path])
    assert_has_warning(igniter, &(&1 =~ "Navigation items" and &1 =~ "#{@navigation_path}:1:"))
  end

  test "lists an item's reads in the component it is passed to" do
    component = """
    defmodule LettWeb.Navigation do
      use Phoenix.Component

      def navigation(assigns) do
        ~H\"\"\"
        <.nav_item :for={item <- @navigation.items} item={item} />
        \"\"\"
      end

      def nav_item(assigns) do
        ~H\"\"\"
        <a href={@item.url}>{@item.title}</a>
        \"\"\"
      end
    end
    """

    path = "lib/lett_web/components/navigation.ex"
    igniter = migrate(%{path => component})

    assert_unchanged(igniter, [path])
    assert_has_warning(igniter, &(&1 =~ "Navigation items" and &1 =~ "#{path}:12: <a href={@item.url}>"))
  end

  @controller_path "lib/lett_web/controllers/page_controller.ex"

  @controller """
  defmodule LettWeb.PageController do
    use BrandoWeb, :controller

    alias Brando.Pages

    def index(conn, _params) do
      language = Map.get(conn.assigns, :language)

      page_opts = %{
        matches: %{uri: "index", language: language},
        status: :published,
        preload: [:alternate_entries],
        cache: {:ttl, :infinite}
      }

      with {:ok, page} <- Pages.get_page(page_opts) do
        conn
        |> assign(:page, page)
        |> render(page.template)
      end
    end

    def show(conn, %{"path" => path}) when is_list(path) do
      language = Map.get(conn.assigns, :language)

      page_opts = %{
        matches: %{path: path, language: language},
        status: :published,
        preload: [:alternate_entries],
        cache: {:ttl, :infinite}
      }

      with {:ok, page} <- Pages.get_page(page_opts) do
        render(conn, page.template, page: page)
      end
    end
  end
  """

  @header """
  <header
    data-nav
    class={render_classes(["light-header": assigns[:page] && Brando.Pages.get_var(@page, "light_header")])}>
  </header>
  """

  test "adds :vars to the page loads when a template reads the page's vars" do
    igniter = migrate(%{@navigation_path => @header, @controller_path => @controller})

    controller = source(igniter, @controller_path)
    assert count(controller, "preload: [:alternate_entries, :vars],") == 2
    refute controller =~ "preload: [:alternate_entries],"
    assert_unchanged(igniter, [@navigation_path])
    refute Enum.any?(igniter.warnings, &(&1 =~ "Page vars"))

    assert_has_notice(igniter, fn notice ->
      notice =~ "added `:vars`" and notice =~ "#{@controller_path}:16" and notice =~ "#{@controller_path}:33"
    end)

    rerun = igniter |> apply_igniter!() |> include_test_files() |> Migrate54.igniter()
    assert_unchanged(rerun, [@controller_path, @navigation_path])
    refute Enum.any?(rerun.warnings, &(&1 =~ "Page vars"))
  end

  test "adds a preload to a page load written with a map and none" do
    controller = """
    defmodule LettWeb.PageController do
      def index(conn, _params) do
        {:ok, page} = Brando.Pages.get_page(%{matches: %{uri: "index"}, status: :published})
        render(conn, :index, page: page)
      end
    end
    """

    igniter = migrate(%{@navigation_path => @header, @controller_path => controller})

    assert source(igniter, @controller_path) =~
             ~s|Brando.Pages.get_page(%{matches: %{uri: "index"}, status: :published, preload: [:vars]})|
  end

  test "keeps listing page var reads when a page load cannot be updated" do
    controller = """
    defmodule LettWeb.PageController do
      alias Brando.Pages

      def index(conn, _params), do: load(conn, %{matches: %{uri: "index"}, preload: [:alternate_entries]})

      defp load(conn, opts) do
        {:ok, page} = Pages.get_page(opts)
        render(conn, :index, page: page)
      end
    end
    """

    igniter = migrate(%{@navigation_path => @header, @controller_path => controller})

    assert_unchanged(igniter, [@controller_path])

    assert_has_warning(igniter, fn warning ->
      warning =~ "Page vars" and warning =~ "stays listed after you add the preload" and
        warning =~ "#{@navigation_path}:3:" and
        warning =~ "#{@controller_path}:7: `opts` is not assigned one map in the same function"
    end)
  end

  test "adds :vars to a piped page load, and keeps listing the reads for one it cannot read" do
    controller =
      @controller
      |> String.replace(
        "with {:ok, page} <- Pages.get_page(page_opts) do\n      render(",
        "with {:ok, page} <- page_opts |> Pages.get_page() do\n      render("
      )
      |> String.replace("  alias Brando.Pages\n", "  alias Brando.Pages\n  import Brando.Pages, only: [get_page: 1]\n")
      |> String.replace(
        "with {:ok, page} <- Pages.get_page(page_opts) do\n      conn",
        "with {:ok, page} <- get_page(page_opts) do\n      conn"
      )

    igniter = migrate(%{@navigation_path => @header, @controller_path => controller})

    controller = source(igniter, @controller_path)
    assert controller =~ "preload: [:alternate_entries],"
    assert count(controller, "preload: [:alternate_entries, :vars],") == 1
    assert controller =~ "page_opts |> Pages.get_page()"

    assert_has_warning(igniter, fn warning ->
      warning =~ "#{@navigation_path}:3:" and
        warning =~ "#{@controller_path}:17: a `get_page` call the task cannot read" and
        not (warning =~ "#{@controller_path}:5:")
    end)
  end

  # koi's 0.53 layouts module: the page comes from `assigns[:page]`, and the
  # controllers build their options in a `page_opts` binding first.
  @layouts_path "lib/lett_web/layouts.ex"

  @layouts """
  defmodule LettWeb.Layouts do
    use BrandoWeb, :html

    def build_menu_style(assigns) do
      if assigns[:page] do
        fg_color = Brando.Pages.get_var(assigns[:page], "color_menu_fg")
        if fg_color, do: "--color_fg: \#{fg_color};", else: ""
      else
        ""
      end
    end
  end
  """

  @article_controller_path "lib/lett_web/controllers/article_controller.ex"

  @article_controller """
  defmodule LettWeb.ArticleController do
    use BrandoWeb, :controller
    alias Brando.Pages

    def list(conn, _params) do
      language = conn.assigns.language

      page_opts = %{
        matches: %{uri: "article_listing", language: language},
        status: :published
      }

      with {:ok, page} <- Pages.get_page(page_opts) do
        conn
        |> assign(:page, page)
        |> render(:list)
      end
    end
  end
  """

  test "adds :vars to the page loads when a module reads vars on assigns[:page]" do
    igniter =
      migrate(%{
        @layouts_path => @layouts,
        @controller_path => @controller,
        @article_controller_path => @article_controller
      })

    assert count(source(igniter, @controller_path), "preload: [:alternate_entries, :vars],") == 2
    assert source(igniter, @article_controller_path) =~ "status: :published,\n      preload: [:vars]\n    }"
    assert_unchanged(igniter, [@layouts_path])
    refute Enum.any?(igniter.warnings, &(&1 =~ "Page vars"))

    assert_has_notice(igniter, fn notice ->
      notice =~ "added `:vars`" and notice =~ "#{@article_controller_path}:13" and notice =~ "#{@controller_path}:16"
    end)
  end

  test "lists the page loads, with what to add, when vars are read on something other than the page" do
    helper = """
    defmodule LettWeb.Helpers do
      def heading(entry), do: Brando.Pages.get_var(entry, "heading")
    end
    """

    igniter = migrate(%{"lib/lett_web/helpers.ex" => helper, @article_controller_path => @article_controller})

    assert_unchanged(igniter, [@article_controller_path])

    assert_has_warning(igniter, fn warning ->
      warning =~ "lib/lett_web/helpers.ex:2: def heading(entry)" and
        warning =~ "#{@article_controller_path}:13: `Pages.get_page/1`" and
        warning =~ "preload: [:vars]"
    end)
  end

  # As koi had them on 0.53: the router plugs the fragments in as
  # `@partials`, a controller assigns `get_fragments/1`'s map.
  @fragment_router """
  defmodule LettWeb.Router do
    use LettWeb, :router

    pipeline :browser do
      plug :accepts, ["html"]
      plug Brando.Plug.Fragment, parent_key: "partials", as: :partials
    end
  end
  """

  @fragment_controller """
  defmodule LettWeb.PageController do
    use LettWeb, :controller
    alias Brando.Pages

    def index(conn, %{"language" => language}) do
      fragment_opts = %{filter: %{parent_key: "index", language: language}}

      with {:ok, index_fragments} <- Pages.get_fragments(fragment_opts) do
        conn
        |> assign(:index_fragments, index_fragments)
        |> render(:index)
      end
    end
  end
  """

  @footer_path "lib/lett_web/components/partials/footer.html.heex"
  @router_path "lib/lett_web/router.ex"
  @index_path "lib/lett_web/controllers/page_html/index.html.heex"

  test "points fragment map reads at rendered_blocks, and lists the map reads it cannot tell" do
    footer = """
    <footer b-section="general-nedersteFooter">
      <%= @partials["footer"] %>
    </footer>

    <%= @partials["newsletter"].html |> replace_csrf_token() |> raw %>
    <%= @partials["contact"].html |> replace_csrf_token() |> raw %>
    """

    index = """
    <%= raw(@index_fragments["intro"].html) %>
    <div>{@products["intro"].html}</div>
    """

    igniter =
      migrate(%{
        @footer_path => footer,
        @router_path => @fragment_router,
        @controller_path => @fragment_controller,
        @index_path => index
      })

    assert source(igniter, @footer_path) == """
           <footer b-section="general-nedersteFooter">
             <%= @partials["footer"] %>
           </footer>

           <%= @partials["newsletter"].rendered_blocks |> replace_csrf_token() |> raw %>
           <%= @partials["contact"].rendered_blocks |> replace_csrf_token() |> raw %>
           """

    assert source(igniter, @index_path) == """
           <%= raw(@index_fragments["intro"].rendered_blocks) %>
           <div>{@products["intro"].html}</div>
           """

    assert_has_notice(igniter, fn notice ->
      notice =~ "#{@footer_path}:5:" and notice =~ "#{@footer_path}:6:" and notice =~ "#{@index_path}:1:"
    end)

    assert_has_warning(igniter, &(&1 =~ ~s|#{@index_path}:2: <div>{@products["intro"].html}</div>|))

    rerun = igniter |> apply_igniter!() |> include_test_files() |> Migrate54.igniter()
    assert_unchanged(rerun, [@footer_path, @index_path])
  end

  test "rewrites a fragments variable only in the function that binds it" do
    controller = """
    defmodule LettWeb.PartsController do
      alias Brando.Pages

      def fragment(opts) do
        {:ok, parts} = Pages.get_fragments(opts)
        parts["intro"].html
      end

      def custom do
        parts = %{"x" => %{html: "custom"}}
        parts["x"].html
      end
    end
    """

    path = "lib/lett_web/controllers/parts_controller.ex"
    igniter = migrate(%{path => controller})
    migrated = source(igniter, path)

    assert migrated =~ ~s|parts["intro"].rendered_blocks|
    assert migrated =~ ~s|parts["x"].html|
    assert_has_warning(igniter, &(&1 =~ ~s|#{path}:11: parts["x"].html|))
  end

  test "lists, and leaves, a fragments variable that the function binds again" do
    controller = """
    defmodule LettWeb.PartsController do
      alias Brando.Pages

      def fragment(opts, custom_maps) do
        {:ok, parts} = Pages.get_fragments(opts)
        Enum.map(custom_maps, fn parts -> parts["x"].html end)
      end
    end
    """

    path = "lib/lett_web/controllers/parts_controller.ex"
    igniter = migrate(%{path => controller})

    assert_unchanged(igniter, [path])
    assert_has_warning(igniter, &(&1 =~ ~s|#{path}:6: Enum.map(custom_maps, fn parts -> parts["x"].html end)|))
  end

  test "lists, and leaves, reads of an assign another module gives other data over several lines" do
    other = """
    defmodule LettWeb.ShopController do
      use LettWeb, :controller

      def index(conn, _params) do
        conn
        |> assign(
          # Not fragments
          :partials,
          %{"newsletter" => %{html: "Shop"}}
        )
        |> render(:index)
      end
    end
    """

    footer = ~s|<%= @partials["newsletter"].html \|> raw %>\n|

    igniter =
      migrate(%{
        @footer_path => footer,
        @router_path => @fragment_router,
        "lib/lett_web/controllers/shop_controller.ex" => other
      })

    assert_unchanged(igniter, [@footer_path])
  end

  test "lists, and leaves, reads of an assign that is also given other data" do
    other = """
    defmodule LettWeb.ShopController do
      use LettWeb, :controller

      def index(conn, _params) do
        conn
        |> assign(:partials, %{"intro" => %{html: "Shop"}})
        |> render(:index)
      end
    end
    """

    footer = ~s|<%= @partials["newsletter"].html \|> raw %>\n|

    igniter =
      migrate(%{
        @footer_path => footer,
        @router_path => @fragment_router,
        "lib/lett_web/controllers/shop_controller.ex" => other
      })

    assert_unchanged(igniter, [@footer_path])
    assert_has_warning(igniter, &(&1 =~ ~s|#{@footer_path}:1: <%= @partials["newsletter"].html \|> raw %>|))
  end

  defp count(content, pattern), do: content |> String.split(pattern) |> length() |> Kernel.-(1)

  defp migrate(files) do
    [app_name: :lett, files: files]
    |> test_project()
    |> include_test_files()
    |> Migrate54.igniter()
  end

  defp source(igniter, path), do: igniter.rewrite |> Rewrite.source!(path) |> Rewrite.Source.get(:content)

  defp include_test_files(igniter) do
    Enum.reduce(Map.keys(igniter.assigns.test_files), igniter, &Igniter.include_existing_file(&2, &1))
  end
end
