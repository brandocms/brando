defmodule Brando.Drafts.MediaTest do
  use Brando.ConnCase, async: true

  alias Brando.Drafts
  alias Brando.Drafts.Modules
  alias Brando.Drafts.Params
  alias Brando.Drafts.Restore
  alias Brando.Factory
  alias Brando.Pages.Page
  alias Brando.Repo
  alias Ecto.Changeset

  defmodule TaggedEntry do
    @moduledoc false
    use Ecto.Schema

    schema "entries" do
      field :title, :string
      many_to_many :tags, Brando.Pages.Page, join_through: "entry_tags", on_replace: :delete
    end
  end

  test "a handover passes an invalid many-to-many id list and unrelated edits through to the cast" do
    entry = %TaggedEntry{tags: []}
    params = %{"title" => "Edited", "tags" => ["-1"]}
    relation = %{type: :many_to_many, name: :tags, opts: %{cast: true, module: Page}}

    changeset =
      entry
      |> Changeset.cast(params, [:title])
      |> then(&Brando.Blueprint.Relations.run_cast_relation(relation, &1, nil))

    assert changeset.errors[:tags]
    captured = Params.snapshot(changeset) |> Map.take(Map.keys(params))
    assert captured == params
    assert Restore.reconcile(captured, entry) == params
    assert Brando.Drafts.Media.filter(entry, captured) == {params, []}
  end

  setup do
    user = Factory.insert(:random_user)
    page = Factory.insert(:page, creator: user)
    {:ok, page} = Brando.Blueprint.EntryQuery.get(Page, page.id)
    [_first_image, second_image] = images = [Factory.insert(:image), Factory.insert(:image)]
    video = Factory.insert(:video)

    file =
      Repo.insert!(%Brando.Files.File{
        filename: "draft.pdf",
        mime_type: "application/pdf",
        filesize: 42,
        config_target: "default",
        creator_id: user.id
      })

    refs =
      Enum.map([{"photo", "picture"}, {"clip", "video"}, {"collection", "gallery"}], fn {name, type} ->
        %{name: name, uid: Brando.Utils.generate_uid(), data: %{type: type, data: %{}}}
      end)

    vars =
      Enum.map([{"photo_var", :image}, {"clip_var", :video}, {"download", :file}], fn {key, type} ->
        %{key: key, label: key, type: type}
      end)

    {:ok, module} = Brando.Content.create_module(Factory.params_for(:module, refs: refs, vars: vars), user)

    block =
      BrandoAdmin.Components.Form.BlockField.build_block(
        module.id,
        user.id,
        nil,
        Page.__schema__(:association, :entry_blocks).queryable,
        :module
      )
      |> Params.snapshot()

    block =
      block
      |> Map.update!("refs", fn refs ->
        Enum.map(refs, fn
          %{"name" => "photo"} = ref ->
            ref |> Map.put("image_id", hd(images).id) |> put_in(["data", "data", "title"], "Usage caption")

          %{"name" => "clip"} = ref ->
            ref |> Map.put("video_id", video.id) |> put_in(["data", "data", "autoplay"], true)

          %{"name" => "collection"} = ref ->
            Map.put(ref, "gallery", %{
              "config_target" => "default",
              "gallery_objects" => [
                %{
                  "image_id" => hd(images).id,
                  "sequence" => 0,
                  "config" => %{"caption" => "Gallery caption", "focal" => %{"x" => 25, "y" => 70}}
                },
                %{"video_id" => video.id, "sequence" => 1, "config" => %{"autoplay" => true}},
                %{"image_id" => second_image.id, "sequence" => 2, "config" => %{}}
              ]
            })
        end)
      end)
      |> Map.update!("vars", fn vars ->
        Enum.map(vars, fn
          %{"key" => "photo_var"} = var -> Map.put(var, "image_id", hd(images).id)
          %{"key" => "clip_var"} = var -> Map.put(var, "video_id", video.id)
          %{"key" => "download"} = var -> Map.put(var, "file_id", file.id)
        end)
      end)

    {:ok, user: user, page: page, images: images, video: video, asset_file: file, block: block}
  end

  defp recover(ctx, page, row) do
    fields = %{"blocks" => [row]}
    payload = %{"main" => %{}, "blocks" => fields, "modules" => Modules.manifest(fields)}
    identity = Drafts.identity(Page, page.id, ctx.user.id)
    id = Ecto.UUID.generate()

    assert {:ok, _} =
             Drafts.write(
               identity,
               id,
               1,
               payload,
               Drafts.fingerprint(page),
               Brando.Blueprint.Snapshot.get_current_version(Page)
             )

    assert {:ok, cs, [], []} = Restore.prepare_copy(Drafts.get(identity, id), page, Page, ctx.user)
    assert cs.valid?, inspect(Changeset.traverse_errors(cs, &inspect/1))
    cs
  end

  defp asset_counts,
    do: Enum.map([Brando.Images.Image, Brando.Videos.Video, Brando.Files.File], &Repo.aggregate(&1, :count))

  defp block(page), do: hd(page.entry_blocks).block
  defp ref(page, name), do: Enum.find(block(page).refs, &(&1.name == name))

  test "JSON recovery preserves media refs, vars, usage overrides and a new mixed gallery", ctx do
    counts = asset_counts()
    join = Page.__schema__(:association, :entry_blocks).queryable
    row = join.changeset(struct(join), %{"block" => ctx.block}, ctx.user.id, true) |> Params.snapshot()
    restored = recover(ctx, ctx.page, row)
    Repo.update!(restored)
    {:ok, page} = Brando.Blueprint.EntryQuery.get(Page, ctx.page.id)
    assert ref(page, "photo").image_id == hd(ctx.images).id
    assert ref(page, "photo").data.data.title == "Usage caption"
    assert ref(page, "clip").video_id == ctx.video.id
    assert ref(page, "clip").data.data.autoplay
    vars = Map.new(block(page).vars, &{&1.key, &1})
    assert vars["photo_var"].image_id == hd(ctx.images).id
    assert vars["clip_var"].video_id == ctx.video.id
    assert vars["download"].file_id == ctx.asset_file.id
    objects = ref(page, "collection").gallery.gallery_objects

    [first_image, second_image] = ctx.images

    assert Enum.map(objects, &{&1.image_id, &1.video_id, &1.sequence}) == [
             {first_image.id, nil, 0},
             {nil, ctx.video.id, 1},
             {second_image.id, nil, 2}
           ]

    assert hd(objects).config["caption"] == "Gallery caption"
    assert hd(objects).config["focal"] == %{"x" => 25, "y" => 70}
    assert asset_counts() == counts
    assert Repo.get!(Brando.Images.Image, hd(ctx.images).id).title == hd(ctx.images).title
  end

  test "persisted gallery recovery keeps owned IDs, changed order, deletions and resets", ctx do
    row = %{"block" => ctx.block}
    ctx |> recover(ctx.page, row) |> Repo.update!()
    {:ok, page} = Brando.Blueprint.EntryQuery.get(Page, ctx.page.id)
    gallery = ref(page, "collection").gallery
    [first, video, last] = gallery.gallery_objects
    counts = asset_counts()
    row = Params.snapshot(hd(page.entry_blocks))

    row =
      update_in(row, ["block", "refs"], fn refs ->
        Enum.map(refs, fn
          %{"name" => "photo"} = ref ->
            Map.put(ref, "image_id", nil)

          %{"name" => "clip"} = ref ->
            Map.put(ref, "video_id", nil)

          %{"name" => "collection"} = ref ->
            put_in(ref, ["gallery", "gallery_objects"], [
              Params.snapshot(last) |> Map.put("sequence", 0),
              Params.snapshot(video) |> Map.put("sequence", 1)
            ])
        end)
      end)

    row =
      update_in(
        row,
        ["block", "vars"],
        &Enum.map(&1, fn var -> Map.merge(var, %{"image_id" => nil, "video_id" => nil, "file_id" => nil}) end)
      )

    ctx |> recover(page, row) |> Repo.update!()
    {:ok, recovered} = Brando.Blueprint.EntryQuery.get(Page, page.id)
    assert ref(recovered, "collection").gallery.id == gallery.id
    assert Enum.map(ref(recovered, "collection").gallery.gallery_objects, & &1.id) == [last.id, video.id]
    assert Repo.get(Brando.Galleries.GalleryObject, first.id) == nil
    assert ref(recovered, "photo").image_id == nil
    assert ref(recovered, "clip").video_id == nil
    assert Enum.all?(block(recovered).vars, &(is_nil(&1.image_id) && is_nil(&1.video_id) && is_nil(&1.file_id)))
    assert asset_counts() == counts
  end

  # What an editor changed in one of them has its ID as its name, and nothing else of it
  test "one of two variables with one key keeps the image it has saved, as a cell of a row does", ctx do
    [one, two] = for _ <- 1..2, do: Brando.Factory.insert(:image, creator_id: ctx.user.id).id

    vars =
      for {id, image} <- [{5, one}, {6, two}],
          do: %Brando.Content.Var{id: id, key: "photo", type: :image, image_id: image}

    row = %Brando.Content.TableRow{id: 9, sync_uid: "r", vars: vars}
    saved = %Brando.Content.Block{id: 1, uid: "a", vars: vars, refs: [], table_rows: [row], children: []}
    changed = [%{"twin_id" => "6", "image_id" => 0}]
    params = %{"vars" => changed, "table_rows" => [%{"sync_uid" => "r", "vars" => changed}]}

    {kept, [_, _]} = Brando.Drafts.Media.filter_block(saved, params)
    assert %{"vars" => [%{"image_id" => ^two}], "table_rows" => [%{"vars" => [%{"image_id" => ^two}]}]} = kept
  end

  test "a copy filters files and videos even when block inputs have moved, retaining saved associations and params",
       ctx do
    ctx |> recover(ctx.page, %{"block" => ctx.block}) |> Repo.update!()
    {:ok, page} = Brando.Blueprint.EntryQuery.get(Page, ctx.page.id)
    picked = Factory.insert(:video, remote_id: "replacement")
    file = Repo.insert!(%Brando.Files.File{filename: "gone.pdf", filesize: 1, config_target: "default"})

    row =
      page.entry_blocks
      |> hd()
      |> Params.snapshot()
      |> update_in(["block", "refs"], fn refs ->
        refs
        |> Enum.reverse()
        |> Enum.map(fn
          %{"name" => "clip"} = ref -> Map.put(ref, "video_id", picked.id)
          ref -> ref
        end)
      end)
      |> update_in(["block", "vars"], fn vars ->
        vars
        |> Enum.reverse()
        |> Enum.map(fn
          %{"key" => "download"} = var -> Map.put(var, "file_id", to_string(file.id))
          %{"key" => "clip_var"} = var -> Map.put(var, "video_id", picked.id)
          var -> var
        end)
      end)

    fields = %{"blocks" => [row]}

    draft = %{
      format_version: 1,
      base_fingerprint: Drafts.fingerprint(page),
      schema_version: Brando.Blueprint.Snapshot.get_current_version(Page),
      payload: %{"main" => %{}, "blocks" => fields, "modules" => Modules.manifest(fields)}
    }

    Repo.delete!(file)
    picked |> Changeset.change(deleted_at: DateTime.utc_now(:second)) |> Repo.update!()
    assert {:ok, cs, [], missing} = Restore.prepare_copy(draft, page, Page, ctx.user, [])
    assert length(missing) == 3
    [join] = Changeset.get_assoc(cs, :entry_blocks)
    block = Changeset.get_assoc(join, :block)
    assert Enum.find(block.params["vars"], &(&1["key"] == "download"))["file_id"] == ctx.asset_file.id
    restored = Changeset.apply_changes(cs)
    assert ref(restored, "clip").video.id == ctx.video.id
    vars = Map.new(block(restored).vars, &{&1.key, &1})
    assert vars["download"].file.id == ctx.asset_file.id
    assert vars["clip_var"].video.id == ctx.video.id

    # A pending version's changeset is built in the same place, and keeps its selection
    refs = [Access.key(:entry_blocks), Access.all(), Access.key(:block), Access.key(:refs), Access.all()]
    version = update_in(page, refs, &if(&1.name == "clip", do: %{&1 | video_id: picked.id}, else: &1))
    assert {:ok, cs, []} = Restore.prepare_version(version, page, Page.__form__(:default), ctx.user)
    assert ref(Changeset.apply_changes(cs), "clip").video.id == picked.id
  end

  test "put_assoc captures selection and removal as library FKs for every media type", ctx do
    for {field, asset} <- [image: hd(ctx.images), video: ctx.video, file: ctx.asset_file] do
      fk = :"#{field}_id"
      empty = struct(Brando.Content.Ref, %{field => nil})
      selected = empty |> Changeset.change() |> Changeset.put_assoc(field, asset) |> Params.snapshot()
      assert selected[to_string(fk)] == asset.id
      refute Map.has_key?(selected, to_string(field))
      loaded = struct(Brando.Content.Ref, %{field => asset, fk => asset.id})
      cleared = loaded |> Changeset.change() |> Changeset.put_assoc(field, nil) |> Params.snapshot()
      assert cleared[to_string(fk)] == nil
    end
  end
end
