defmodule Brando.Content.VideoRerenderTenantTest do
  # Not async: creates two private tenant schemas in the sandbox.
  use Brando.ConnCase, async: false

  alias Brando.Content.Block
  alias Brando.Factory
  alias Brando.Pages.Page
  alias Brando.Repo
  alias Brando.SyncTest.Article
  alias Brando.Tenant
  alias Brando.Videos.Rerender

  @site "tenant_videocover_live"
  @other "tenant_othercover_live"

  defp listing(attrs) do
    Factory.build(
      :module,
      Keyword.merge(
        [datasource: true, datasource_module: to_string(Article), datasource_type: :list, datasource_query: "interviews"],
        attrs
      )
    )
    |> Repo.insert!()
  end

  defp page!(user, module, origin) do
    block =
      Repo.insert!(%Block{
        uid: Brando.Utils.generate_uid(),
        type: :module,
        source: Page.Blocks,
        creator_id: user.id,
        module_id: module.id,
        module_origin: origin
      })

    page = Repo.insert!(Factory.build(:page, creator: user))
    Repo.insert!(struct(Page.Blocks, %{entry_id: page.id, block_id: block.id, sequence: 0}))
    page.id
  end

  defp pages(video_id) do
    for {:ok, job} <- Rerender.queue(video_id),
        job.args["schema"] == to_string(Page) do
      {job.args["tenant_prefix"], job.args["entry_id"]}
    end
  end

  test "a video field follows shared list modules by origin and active override in this site only" do
    user = Factory.insert(:random_user)
    shared = listing([])
    public_only = listing([])
    overridden = listing(datasource: false)
    hidden = listing([])
    video = Factory.insert(:video)
    put_test_env(:tenancy_mode, :multi)
    on_exit(fn -> Brando.TenantCaches.clear([@site, @other]) end)

    [shared_page, _] =
      for prefix <- [@site, @other] do
        tenant_tables!(prefix)

        Tenant.with_prefix(prefix, fn ->
          Repo.insert!(Factory.build(:video, id: video.id))

          Repo.insert!(%Article{
            title: "Interview",
            slug: "interview",
            creator_id: user.id,
            language: :en,
            clip_id: video.id
          })

          page!(user, shared, :shared)
        end)
      end

    Oban.Testing.with_testing_mode(:manual, fn ->
      Tenant.with_prefix(@site, fn ->
        listing(id: shared.id, datasource: false)
        listing(id: hidden.id + 1, source_module_id: overridden.id)
        listing(id: hidden.id + 2, source_module_id: hidden.id, datasource: false)
        page!(user, shared, :local)
        page!(user, hidden, :shared)
        public_page = page!(user, public_only, :shared)
        override_page = page!(user, overridden, :shared)
        local_page = page!(user, listing(id: hidden.id), :local)

        assert pages(video.id) |> Enum.sort() ==
                 Enum.sort([{@site, public_page}, {@site, shared_page}, {@site, override_page}, {@site, local_page}])
      end)
    end)
  end

  test "a global video refreshes the current tenant's cache and pages after commit" do
    user = Factory.insert(:random_user)
    put_test_env(:tenancy_mode, :multi)
    on_exit(fn -> Brando.TenantCaches.clear([@site, @other]) end)

    title = fn -> Brando.Sites.global("en", "footer", "clip").video.title end

    [page_id, _] =
      for prefix <- [@site, @other] do
        tenant_tables!(prefix)

        Tenant.with_prefix(prefix, fn ->
          video = Repo.insert!(Factory.build(:video, id: 51, title: prefix))
          vars = [%Brando.Content.Var{key: "clip", type: :video, video_id: video.id}]
          Repo.insert!(Factory.build(:global_set, creator: user, language: :en, key: "footer", vars: vars))
          assert title.() == prefix
          module = Repo.insert!(Factory.build(:module, code: "{{ globals.footer.clip }}"))
          page!(user, module, :local)
        end)
      end

    Oban.Testing.with_testing_mode(:manual, fn ->
      Tenant.with_prefix(@site, fn ->
        Repo.transaction(fn ->
          Repo.get!(Brando.Videos.Video, 51) |> Ecto.Changeset.change(title: "Updated") |> Repo.update!()
          assert pages(51) == [{@site, page_id}]
          assert title.() == @site
        end)

        assert title.() == "Updated"
      end)

      assert Tenant.with_prefix(@other, title) == @other
    end)
  end
end
