defmodule Brando.Content.UsageTest do
  # Not async: creates tenant schemas
  use ExUnit.Case, async: false
  use Brando.ConnCase

  import Ecto.Query

  alias Brando.BlockFixtures
  alias Brando.Content.Block
  alias Brando.Content.TableRow
  alias Brando.Content.Usage
  alias Brando.Content.Var
  alias Brando.Drafts.EntryDraft
  alias Brando.Factory
  alias Brando.Pages.Page
  alias Brando.RowsTest.Ledger
  alias Brando.RowsTest.LedgerLine
  alias Brando.Videos

  test "a video is used by the page owning the block it sits in, and by galleries holding it" do
    page = Factory.insert(:page, title: "Om oss")
    Brando.Content.create_identifier(Page, page)

    in_block = Factory.insert(:video)
    in_gallery = Factory.insert(:video)
    unused = Factory.insert(:video)

    source = "Elixir.Brando.Pages.Page.Blocks"
    root = Brando.Repo.insert!(%Block{type: :container, source: source, uid: "rootblock00000000000001"})
    child = Brando.Repo.insert!(%Block{type: :module, source: source, parent_id: root.id, uid: "childblock0000000000001"})
    Brando.Repo.insert!(%Page.Blocks{entry_id: page.id, block_id: root.id, sequence: 0})
    Factory.insert(:ref, block_id: child.id, video_id: in_block.id)

    gallery = Factory.insert(:gallery)
    Factory.insert(:gallery_object, gallery_id: gallery.id, video_id: in_gallery.id)

    usage = Usage.list(:video, [in_block.id, in_gallery.id, unused.id])

    assert [%{label: "Om oss"}] = usage[in_block.id]
    assert [%{label: label}] = usage[in_gallery.id]
    assert label =~ "#{gallery.id}"
    refute Map.has_key?(usage, unused.id)

    {:ok, videos} = Videos.list_videos(%{filter: %{unused: "true"}})
    ids = Enum.map(videos, & &1.id)
    assert unused.id in ids
    refute in_block.id in ids
    refute in_gallery.id in ids
  end

  test "an image is used by a video it is the thumbnail of, named by the video's title" do
    image = Factory.insert(:image)
    unused = Factory.insert(:image)
    video = Factory.insert(:video, title: "Example Hotel", thumbnail_id: image.id)

    assert [%{label: "Example Hotel", url: url}] = Usage.list(:image, [image.id, unused.id])[image.id]
    assert url =~ "#{video.id}"
    assert image.id in Usage.used_ids(:image)
    refute unused.id in Usage.used_ids(:image)

    {:ok, images} = Brando.Images.list_images(%{filter: %{unused: "true"}})
    assert unused.id in Enum.map(images, & &1.id)
    refute image.id in Enum.map(images, & &1.id)
  end

  test "list_owners/2 names the entries showing a gallery, not the gallery" do
    {page, block} = BlockFixtures.page_block("Acme rebrand")
    image = Factory.insert(:image)
    gallery = Factory.insert(:gallery)
    Factory.insert(:gallery_object, gallery_id: gallery.id, image_id: image.id)
    Factory.insert(:ref, block_id: block.id, gallery_id: gallery.id)

    assert [%{label: "Acme rebrand", url: url}] = Usage.list_owners(:image, [image.id])[image.id]
    assert url =~ "#{page.id}"
    assert [%{label: label}] = Usage.list(:image, [image.id])[image.id]
    assert label =~ "#{gallery.id}"
  end

  test "put/2 fills in each entry's usage, empty where it is used nowhere" do
    image = Factory.insert(:image)
    assert [%{usage: []}] = Usage.put([image], :image)
  end

  defp media_file,
    do: Brando.Repo.insert!(%Brando.Files.File{filename: "prices.pdf", filesize: 1, config_target: "default"})

  test "an image, a video and a file in a table block's row are used by the page owning the block" do
    {_page, block} = BlockFixtures.page_block("Downloads")
    row = Brando.Repo.insert!(%TableRow{block_id: block.id, sequence: 0})
    assets = [image: Factory.insert(:image), video: Factory.insert(:video), file: media_file()]

    for {kind, asset} <- assets do
      Brando.Repo.insert!(
        struct(Var, [
          {:"#{kind}_id", asset.id},
          type: kind,
          key: "#{kind}",
          label: %{"en" => "Download"},
          table_row_id: row.id
        ])
      )

      assert [%{label: "Downloads"}] = Usage.list(kind, [asset.id])[asset.id]
      assert asset.id in Usage.used_ids(kind)
    end

    {:ok, files} = Brando.Files.list_files(%{filter: %{unused: "true"}})
    refute assets[:file].id in Enum.map(files, & &1.id)
  end

  test "an entry in the trash still uses its assets, though Used in leaves it out" do
    {page, block} = BlockFixtures.page_block("Old campaign")
    in_block = Factory.insert(:video)
    Factory.insert(:ref, block_id: block.id, video_id: in_block.id)
    thumbnail = Factory.insert(:image)
    Factory.insert(:video, thumbnail_id: thumbnail.id, deleted_at: DateTime.utc_now())

    Brando.Repo.update_all(from(p in Page, where: p.id == ^page.id), set: [deleted_at: DateTime.utc_now()])

    assert Usage.list(:video, [in_block.id]) == %{}
    assert Usage.list(:image, [thumbnail.id]) == %{}
    assert in_block.id in Usage.used_ids(:video)
    assert thumbnail.id in Usage.used_ids(:image)
  end

  test "a variable of a page in the trash still uses its image, though Used in leaves the page out" do
    page = Factory.insert(:page, title: "Old campaign")
    Brando.Content.create_identifier(Page, page)
    in_var = Factory.insert(:image)
    in_gallery = Factory.insert(:image)
    gallery = Factory.insert(:gallery)
    Factory.insert(:gallery_object, gallery_id: gallery.id, image_id: in_gallery.id)

    for {key, asset} <- [image: [image_id: in_var.id], gallery: [gallery_id: gallery.id]] do
      Brando.Repo.insert!(
        struct(Var, [{:type, key}, {:key, "#{key}"}, {:label, %{"en" => "Hero"}}, {:page_id, page.id} | asset])
      )
    end

    assert [%{label: "Old campaign"}] = Usage.list(:image, [in_var.id])[in_var.id]
    Brando.Repo.update_all(from(p in Page, where: p.id == ^page.id), set: [deleted_at: DateTime.utc_now()])

    assert Usage.list(:image, [in_var.id]) == %{}
    assert Usage.owners(:image, [in_var.id, in_gallery.id]) == %{}
    assert Usage.list_owners(:image, [in_var.id, in_gallery.id]) == %{}
    assert Usage.placements(:image, [in_var.id]) == []

    assert Usage.owners(:image, [in_var.id, in_gallery.id], include_deleted: true) ==
             %{in_var.id => [{Page, page.id}], in_gallery.id => [{Page, page.id}]}

    assert in_var.id in Usage.used_ids(:image)
    assert Usage.used?(:image, in_var.id)
  end

  test "a global set is named by its label, in its language" do
    set = Factory.insert(:global_set, label: "Vinterkampanje", key: "winter", language: "no", vars: [])
    image = Factory.insert(:image)

    Brando.Repo.insert!(%Var{
      type: :image,
      key: "hero",
      label: %{"no" => "Hero"},
      global_set_id: set.id,
      image_id: image.id
    })

    assert [%{label: "Vinterkampanje", language: :no}] = Usage.list(:image, [image.id])[image.id]
  end

  describe "a table whose rows have no id" do
    setup do
      ledger = Brando.Repo.insert!(%Ledger{title: "Ledger"})
      row = fn attrs -> Brando.Repo.insert!(struct(line(ledger), attrs)) end
      [image, in_gallery, unused] = for _ <- 1..3, do: Factory.insert(:image)
      gallery = Factory.insert(:gallery)
      Factory.insert(:gallery_object, gallery_id: gallery.id, image_id: in_gallery.id)
      for _ <- 1..2, do: row.(receipt_id: image.id)
      row.(pictures_id: gallery.id)
      %{image: image, in_gallery: in_gallery, gallery: gallery, unused: unused}
    end

    defp line(ledger), do: %LedgerLine{ledger_id: ledger.id, module_id: Factory.insert(:module).id}

    test "uses its assets, by the name of what it holds and without a link", c do
      ids = [c.image.id, c.in_gallery.id, c.unused.id]
      by_type = %{label: "Ledger_line", type: "Ledger_line", url: nil, cover: nil, status: nil, language: nil}
      assert Usage.list(:image, [c.image.id, c.unused.id]) == %{c.image.id => [by_type]}
      assert Usage.list(:gallery, [c.gallery.id]) == %{c.gallery.id => [by_type]}
      assert Usage.list_owners(:image, ids) == %{c.image.id => [by_type], c.in_gallery.id => [by_type]}
      assert Usage.owners(:image, [c.image.id]) == %{c.image.id => [{LedgerLine, nil}]}
      assert Usage.placements(:image, [c.image.id]) == [{c.image.id, :direct}]
      assert Usage.states([{LedgerLine, nil}]) == %{}
      [usage] = Usage.list(:image, [c.image.id])[c.image.id]
      assert Usage.untitled?({LedgerLine, nil}, usage)

      {:ok, images} = Brando.Images.list_images(%{filter: %{unused: "true"}})
      assert Enum.map(images, & &1.id) == [c.unused.id]
      assert Usage.used?(:image, c.image.id)
      refute Usage.used?(:image, c.unused.id)
    end

    test "keeps an asset that an entry's field lets go of", c do
      assert Usage.used_elsewhere?(:gallery, c.gallery.id, {Page, :gallery_id, 1})
      refute Usage.used_elsewhere?(:image, c.unused.id, {Page, :meta_image_id, 1})
    end

    test "is no entry to render again when its image changes", c do
      assert Brando.Images.Rerender.entries([c.image.id, c.in_gallery.id]) == %{}
      video = Factory.insert(:video, thumbnail_id: c.image.id)
      assert {[], _} = Brando.Videos.Rerender.dependencies([video.id])
    end
  end

  test "an asset an open recovery draft holds is used; a discarded draft's is not" do
    user = Factory.insert(:random_user)
    [in_ref, in_field, discarded] = for _ <- 1..3, do: Factory.insert(:image)

    draft = fn payload, extra ->
      Brando.Repo.insert!(
        struct(
          %EntryDraft{
            id: Ecto.UUID.generate(),
            scope: Brando.Drafts.scope(),
            owner_id: user.id,
            entry_type: "Elixir.Brando.Pages.Page",
            form_name: "page_form",
            generation: 1,
            base_fingerprint: "x",
            payload: payload,
            checksum: "x",
            expires_at: DateTime.add(DateTime.utc_now(), 3600)
          },
          extra
        )
      )
    end

    draft.(%{"blocks" => [%{"block" => %{"refs" => [%{"image_id" => in_ref.id}]}}], "meta_image_id" => in_field.id}, [])
    draft.(%{"meta_image_id" => discarded.id}, discarded_at: DateTime.utc_now())

    used = Usage.used_ids(:image)
    assert in_ref.id in used
    assert in_field.id in used
    refute discarded.id in used
  end

  test "an asset an unsaved edit holds is used until the edit is saved or discarded" do
    import Brando.Test.RecoveryDrafts

    user = Factory.insert(:random_user)
    [in_field, in_block, in_payload, saved] = for _ <- 1..4, do: Factory.insert(:image)
    draft = %{draft(Factory.insert(:page), user) | payload: %{"modules" => [%{"image_id" => in_payload.id}]}}

    {:ok, :open} =
      store(draft, [
        edit("meta_image_id", in_field.id, 1),
        edit("block", %{"refs" => [%{"image_id" => in_block.id}]}, 2),
        edit("image_id", saved.id, 3),
        settled("image_id", 3)
      ])

    [offer] = Brando.Drafts.Store.offers(identity(draft))
    :ok = Brando.Drafts.dismiss(offer)
    held = MapSet.new([in_field.id, in_block.id, in_payload.id])

    used = :image |> Usage.used_ids() |> MapSet.new()
    assert MapSet.subset?(held, used)
    refute saved.id in used

    :ok = Brando.Drafts.discard(offer)
    assert MapSet.disjoint?(held, MapSet.new(Usage.used_ids(:image)))
  end

  test "a module's or table template's default value is a use, though not shown in Used in" do
    module = Factory.insert(:module)
    template = Brando.Repo.insert!(%Brando.Content.TableTemplate{uid: Brando.Utils.generate_uid(), name: "Prices"})
    [image, video, file] = [Factory.insert(:image), Factory.insert(:video), media_file()]
    ref_image = Factory.insert(:image)

    Brando.Repo.insert!(%Var{
      type: :image,
      key: "hero",
      label: %{"en" => "Hero"},
      module_id: module.id,
      image_id: image.id
    })

    Brando.Repo.insert!(%Var{
      type: :video,
      key: "film",
      label: %{"en" => "Film"},
      table_template_id: template.id,
      video_id: video.id
    })

    Brando.Repo.insert!(%Var{
      type: :file,
      key: "sheet",
      label: %{"en" => "Sheet"},
      module_id: module.id,
      file_id: file.id
    })

    Factory.insert(:ref, module_id: module.id, image_id: ref_image.id)

    assert image.id in Usage.used_ids(:image)
    assert ref_image.id in Usage.used_ids(:image)
    assert video.id in Usage.used_ids(:video)
    assert file.id in Usage.used_ids(:file)
    assert Usage.list(:image, [image.id]) == %{}
  end

  describe "tenancy" do
    @prefix "tenant_usage_production"
    @cache {Usage, :asset_fields, @prefix}

    setup do
      put_test_env(:tenancy_mode, :multi)
      :persistent_term.erase(@cache)
      on_exit(fn -> :persistent_term.erase(@cache) end)
      BrandoIntegration.Repo.query!(~s(CREATE SCHEMA "#{@prefix}"))

      # Not every table: projects, say, has not been migrated in this site.
      for table <- ~w(files videos content_blocks content_refs content_vars content_table_rows content_identifiers) do
        BrandoIntegration.Repo.query!(~s|CREATE TABLE "#{@prefix}".#{table} (LIKE public.#{table} INCLUDING ALL)|)
      end

      :ok
    end

    test "Blueprint asset fields are looked up in the site's own schema" do
      Brando.Tenant.with_prefix(@prefix, fn ->
        file = media_file()
        unused = media_file()
        video = Brando.Repo.insert!(%Brando.Videos.Video{type: :upload, file_id: file.id})

        assert [%{url: url}] = Usage.list(:file, [file.id, unused.id])[file.id]
        assert url =~ "#{video.id}"
        assert file.id in Usage.used_ids(:file)
        refute unused.id in Usage.used_ids(:file)
      end)
    end
  end

  describe "assets in blocks under tenancy" do
    @block_prefix "tenant_usage_blocks"

    setup do
      put_test_env(:tenancy_mode, :multi)
      on_exit(fn -> :persistent_term.erase({Usage, :asset_fields, @block_prefix}) end)
      BrandoIntegration.Repo.query!(~s(CREATE SCHEMA "#{@block_prefix}"))

      for table <-
            ~w(images videos files pages pages_blocks pages_alternates content_blocks content_refs content_vars content_table_rows content_identifiers content_block_identifiers content_modules galleries_gallery_objects synctest_articles) do
        BrandoIntegration.Repo.query!(~s|CREATE TABLE "#{@block_prefix}".#{table} (LIKE public.#{table} INCLUDING ALL)|)
      end

      %{user: Factory.insert(:random_user)}
    end

    test "video renders and cached field owners stay in the current environment", c do
      alias Brando.Cache.Query
      alias Brando.SyncTest.Article
      alias Brando.Tenant

      preserve_query_cache(Article)
      other = "tenant_usage_preview"
      id = System.unique_integer([:positive])
      query = {:single, Article.__schema__(:source), %{matches: %{id: id}}}

      for prefix <- [other, @block_prefix] do
        Tenant.with_prefix(prefix, fn -> Query.put(Query.hash_query(query), prefix, :infinite, id) end)
      end

      Tenant.with_prefix(@block_prefix, fn ->
        video = Brando.Repo.insert!(Factory.build(:video))
        Brando.Repo.insert!(%Article{id: id, title: "Film", slug: "film", clip_id: video.id, creator_id: c.user.id})

        identifier =
          Brando.Repo.insert!(%Brando.Content.Identifier{
            schema: Article,
            entry_id: id,
            title: "Film",
            language: :en,
            status: :published,
            updated_at: DateTime.utc_now(:second)
          })

        page =
          Brando.Repo.insert!(%Page{
            title: "Here",
            uri: "here",
            template: "default.html",
            language: :en,
            creator_id: c.user.id
          })

        block = Brando.Repo.insert!(%Block{type: :module, source: Page.Blocks, uid: Brando.Utils.generate_uid()})
        Brando.Repo.insert!(%Page.Blocks{entry_id: page.id, block_id: block.id, sequence: 0})
        Brando.Repo.insert!(%Brando.Content.BlockIdentifier{block_id: block.id, identifier_id: identifier.id})

        Oban.Testing.with_testing_mode(:manual, fn ->
          jobs = Brando.Content.Blocks.render_entries_with_video_id(video.id)
          assert Enum.all?(jobs, fn {:ok, job} -> job.args["tenant_prefix"] == @block_prefix end)
          entries = for {:ok, job} <- jobs, do: {job.args["schema"], job.args["entry_id"]}
          assert Enum.sort(entries) == Enum.sort([{to_string(Article), id}, {to_string(Page), page.id}])
        end)

        assert {:miss, _, _} = Query.try_cache(query, true)
      end)

      assert {:hit, ^other} = Tenant.with_prefix(other, fn -> Query.try_cache(query, true) end)
    end

    test "a block's variables and refs use their images, videos and files in the site's own schema", c do
      Brando.Tenant.with_prefix(@block_prefix, fn ->
        page =
          Brando.Repo.insert!(%Page{
            title: "Om oss",
            uri: "om-oss",
            language: :en,
            template: "default.html",
            creator_id: c.user.id
          })

        Brando.Repo.insert!(%Brando.Content.Identifier{
          schema: Page,
          entry_id: page.id,
          title: "Om oss",
          status: :published,
          language: :en,
          updated_at: DateTime.utc_now(:second)
        })

        source = "Elixir.Brando.Pages.Page.Blocks"
        block = Brando.Repo.insert!(%Block{type: :module, source: source, uid: Brando.Utils.generate_uid()})
        Brando.Repo.insert!(%Page.Blocks{entry_id: page.id, block_id: block.id, sequence: 0})

        assets = [
          image: fn -> Brando.Repo.insert!(Factory.build(:image)) end,
          video: fn -> Brando.Repo.insert!(Factory.build(:video)) end,
          file: &media_file/0
        ]

        for {kind, new} <- assets do
          [in_var, in_ref, unused] = [new.(), new.(), new.()]

          Brando.Repo.insert!(
            struct(Var, [
              {:"#{kind}_id", in_var.id},
              type: kind,
              key: "#{kind}",
              label: %{"en" => "A"},
              block_id: block.id
            ])
          )

          Brando.Repo.insert!(Map.put(Factory.build(:ref, block_id: block.id), :"#{kind}_id", in_ref.id))

          used = Usage.used_ids(kind)
          assert in_var.id in used
          assert in_ref.id in used
          refute unused.id in used
          assert [%{label: "Om oss"}] = Usage.list(kind, [in_ref.id])[in_ref.id]

          # What the library's Not in use filter, and so Delete unused, lists
          list = %{
            image: &Brando.Images.list_images/1,
            video: &Brando.Videos.list_videos/1,
            file: &Brando.Files.list_files/1
          }

          {:ok, listed} = list[kind].(%{filter: %{unused: "true"}, select: [:id]})
          assert Enum.map(listed, & &1.id) == [unused.id]
        end
      end)
    end
  end
end
