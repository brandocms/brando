defmodule Brando.Content.ModuleChangesRenderTest do
  # A module that pages use can't go to the trash; restoring one renders
  # again the entries whose blocks use it, and tells the Release changes
  # screen, as a delete does (#3882). With Villain's production query caching on, so a
  # render reads the cached modules.
  # Not async: writes the shared cache
  use Brando.ConnCase, async: false

  alias Brando.Authorization.Boundary
  alias Brando.Factory
  alias Brando.Pages.Page

  setup do
    put_test_env(:villain_query_cache, true)
    Cachex.clear(:query)

    on_exit(fn ->
      Cachex.clear(:query)
    end)

    user = Factory.insert(:random_user)
    module = Factory.insert(:module, code: "<p>teaser</p>", vars: [], refs: [])
    %{user: user, module: module}
  end

  for {argument, reason} <- [{"entry.absent", "Missing"}, {"entry", "Invalid"}] do
    @tag :capture_log
    test "#{reason} interpolation value (#{argument}) keeps the previous stored HTML", c do
      page = page!(c.user, c.module)
      before = rendered(page)
      assert before =~ "teaser"

      c.module
      |> Ecto.Changeset.change(
        code: "{{ t.welcome | interpolate: name: #{unquote(argument)} }}",
        translations: %{"welcome" => %{"en" => "Welcome, %{name}"}}
      )
      |> Brando.Repo.update!()
      |> Brando.Cache.Query.evict()

      assert {:error, {:render_failed, [%{kind: :render, message: message}]}} =
               Brando.Content.Blocks.render_entry(Page, page.id)

      assert message =~ "#{unquote(reason)} interpolation argument name for t.welcome [en]"
      assert rendered(page) == before
    end
  end

  @tag :capture_log
  test "a stale translation key fails without replacing the stored HTML", c do
    page = page!(c.user, c.module)
    before = rendered(page)
    assert before =~ "teaser"

    c.module
    |> Ecto.Changeset.change(
      code: "{{ t.greetng | interpolate: name: entry.title }}",
      translations: %{"greeting" => %{"en" => "Welcome, %{name}"}}
    )
    |> Brando.Repo.update!()
    |> Brando.Cache.Query.evict()

    assert {:error, {:render_failed, [%{kind: :render, message: message}]}} =
             Brando.Content.Blocks.render_entry(Page, page.id)

    assert message =~ "interpolate expects a translation string"
    assert rendered(page) == before
  end

  describe "putting a module in the trash" do
    test "is refused while a page uses it, and queues nothing", c do
      page = page!(c.user, c.module)

      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:error, :module_in_use} = Brando.Content.delete_module(c.module.id, c.user)
        assert all_enqueued(worker: Brando.Worker.EntryRenderer) == []
      end)

      assert %{deleted_at: nil} = Brando.Repo.get!(Brando.Content.Module, c.module.id)
      assert rendered(page) =~ "<p>teaser</p>"
    end

    test "goes when only a page in the trash uses it", c do
      page = page!(c.user, c.module)
      {:ok, _} = Brando.Pages.delete_page(page.id, c.user)

      assert {:ok, %{deleted_at: %DateTime{}}} = Brando.Content.delete_module(c.module.id, c.user)
    end

    test "goes when nothing uses it, and queues no render", c do
      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, _} = Brando.Content.delete_module(c.module.id, c.user)
        assert all_enqueued(worker: Brando.Worker.EntryRenderer) == []
      end)
    end

    @tag :capture_log
    test "keeps the page intact until restoring the module queues a successful render", c do
      page = page!(c.user, c.module)
      {:ok, trashed_page} = Brando.Pages.delete_page(page.id, c.user)
      {:ok, deleted} = Brando.Content.delete_module(c.module.id, c.user)
      # As a site has it from before a restore checked the page's modules
      {:ok, _} = Brando.Repo.restore(trashed_page)
      before = rendered(page)
      assert before =~ "<p>teaser</p>"
      assert {:error, {:render_failed, [%{kind: :missing_module}]}} = Brando.Content.Blocks.render_entry(Page, page.id)
      assert rendered(page) == before
      assert %{rows: [%{failure: %{"kind" => "missing_module"}}]} = Brando.Content.RenderState.list()

      job = queues_render(page, fn -> Boundary.restore(c.user, deleted) end)

      assert {:ok, _} = perform_job(Brando.Worker.EntryRenderer, job.args)
      assert %{rows: []} = Brando.Content.RenderState.list()
      assert rendered(page) =~ "<p>teaser</p>"
    end

    test "and restoring it tells the Release changes screen", c do
      {:ok, deleted} = Brando.Content.delete_module(c.module.id, c.user)
      Phoenix.PubSub.subscribe(Brando.pubsub(), Brando.Content.Definitions.topic())

      assert {:ok, _} = Boundary.restore(c.user, deleted)
      assert_received {:definitions_changed, _prefix}
    end
  end

  defp queues_render(page, change) do
    Oban.Testing.with_testing_mode(:manual, fn ->
      assert {:ok, _} = change.()
      assert [job] = all_enqueued(worker: Brando.Worker.EntryRenderer, args: %{entry_id: page.id})
      job
    end)
  end

  # A page whose one block uses `module`; rendered
  defp page!(user, module) do
    block = %{type: :module, module_id: module.id, source: source(), uid: "block-#{System.unique_integer([:positive])}"}

    changeset =
      %Page{}
      |> Page.changeset(Factory.params_for(:page), user)
      |> Ecto.Changeset.put_assoc(:entry_blocks, [%{block: block}])
      |> Map.put(:action, :insert)

    {:ok, page} = Brando.Pages.create_page(changeset, user)
    {:ok, page} = Brando.Content.Blocks.render_entry(Page, page.id)
    page
  end

  defp rendered(page), do: Brando.Pages.get_page!(page.id).rendered_blocks

  defp source, do: "Elixir.Brando.Pages.Page.Blocks"
end
