defmodule BrandoAdmin.Components.Form.BlockField.FrozenDraftsTest do
  # What two editors, Ann and Bob, have stored of their work in blocks, as it was
  # written once (`test/fixtures/frozen_drafts/blocks.json`): with every kind of edit a
  # block's draft can hold (`Recovery`). Work written today is written like that, and
  # what was written like that is put back.
  #
  # Nothing of it has been released. Until then a draft may be written in another way, and
  # `FREEZE=1 mix test` with this file writes the examples again: read what has changed in
  # them. Afterwards they are what is stored on sites, and have to be put back as they are.
  use ExUnit.Case, async: true

  alias Brando.Content.Block
  alias Brando.Content.BlockIdentifier
  alias Brando.Content.Ref
  alias Brando.Content.TableRow
  alias Brando.Content.Var
  alias Brando.Galleries.Gallery
  alias Brando.Galleries.GalleryObject
  alias Brando.Pages.Page
  alias Brando.Villain.Blocks
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias BrandoAdmin.Components.Form.BlockField.Recovery

  @path Path.expand("../../../../fixtures/frozen_drafts/blocks.json", __DIR__)
  @accounts %{"ann" => {1, "default"}, "bob" => {2, "default"}}

  ## The saved blocks

  defp rows do
    text = %Blocks.TextBlock{type: "text", data: %Blocks.TextBlock.Data{text: "<p>Saved</p>"}}
    titles = for {uid, image} <- [{"title-1", "20"}, {"title-2", "30"}], do: title(uid, image, "Saved")
    data = %Blocks.GalleryBlock{type: "gallery", data: %Blocks.GalleryBlock.Data{gallery_object_overrides: titles}}

    [
      root(1, "a",
        description: "Saved",
        refs: [
          %Ref{id: 1, uid: "body-1", name: "body", sequence: 0, data: text},
          %Ref{
            id: 2,
            uid: "it-1",
            name: "it",
            sequence: 1,
            data: data,
            gallery_id: 9,
            gallery: gallery([{3, 20}, {4, 30}])
          }
        ],
        vars: [var(1, "heading", "Saved"), var(2, "lead", "Saved")],
        table_rows: [row(1, "row-1", "Saved"), row(2, "row-2", "Saved")],
        block_identifiers: [%BlockIdentifier{id: 1, identifier_id: 70, sequence: 0}],
        identifier_metas: %{"70" => %{"label" => "Saved", "icon" => "saved"}}
      ),
      root(2, "box", type: :container, children: [block(21, "x"), block(22, "y")]),
      root(3, "bin", type: :container, children: [block(31, "z")]),
      root(4, "last", description: "Saved", vars: [var(3, "photo", nil), var(4, "photo", nil)])
    ]
  end

  defp root(id, uid, fields), do: %{id: id, block: block(id * 10, uid, fields)}

  defp block(id, uid, fields \\ []) do
    none = [type: :module, module_id: 5, children: [], refs: [], vars: [], table_rows: [], block_identifiers: []]
    struct!(%Block{id: id, uid: uid}, Keyword.merge(none, fields))
  end

  defp var(id, key, value), do: %Var{id: id, key: key, type: :string, value: value}
  defp row(id, uid, name), do: %TableRow{id: id, sync_uid: uid, vars: [var(id && id * 100, "name", name)]}

  defp title(uid, image, title),
    do: %Blocks.GalleryObjectOverride{uid: uid, object_id: image, object_type: :image, title: title}

  # A saved picture by its id, and a new one by the uid it was picked with
  defp gallery(pictures) do
    objects =
      for {name, image} <- pictures,
          do: struct!(%GalleryObject{image_id: image}, if(is_binary(name), do: [uid: name], else: [id: name]))

    %Gallery{id: 9, config_target: "default", gallery_objects: objects}
  end

  ## What Ann and Bob do

  @heading {:at, "vars", {"key", "heading"}, [%{"id" => 1, "key" => "heading"}, %{"id" => 2, "key" => "lead"}]}
  @body {:map, "data", %{"type" => "text", "data" => %{}}}

  defp set(uid \\ "a", path, value), do: {:set_field, uid, ["block" | path], value, nil}
  defp list(uid \\ "a", path, before, now), do: set(uid, path, {:list, before, now})

  defp table(rows), do: Ops.block_params(block(10, "a", table_rows: rows))["table_rows"]
  # As the "Add row" button makes it, without what is empty in it
  defp new_row(uid, name), do: %{"sync_uid" => uid, "vars" => [%{"key" => "name", "type" => "string", "value" => name}]}

  defp cell(uid, cells \\ []),
    do: [{:at, "table_rows", {"sync_uid", uid}, []}, {:at, "vars", {"key", "name"}, cells}, "value"]

  defp saved_rows, do: hd(rows()).block.table_rows

  # What an editor's form sends when it shows `now` where it showed `before`
  defp form(before, now) do
    changesets =
      for fields <- [before, now],
          do: Ecto.Changeset.change(%Page.Blocks{block_id: 10, block: struct!(hd(rows()).block, fields)})

    {:ok, op} = apply(Ops, :field_op, changesets ++ ["a"])
    op
  end

  # The refs with these pictures, and with the titles of those that have one
  defp with_pictures(pictures, titles \\ []) do
    [body, it] = hd(rows()).block.refs
    titles = for {uid, image, title} <- titles, do: title(uid, image, title)
    it = put_in(it.data.data.gallery_object_overrides, it.data.data.gallery_object_overrides ++ titles)
    [refs: [body, %{it | gallery: gallery(pictures)}]]
  end

  defp alt_text(picture, text) do
    gallery = [{:at, "refs", {"uid", "it-1"}, []}, {:map, "gallery", %{"id" => 9}}]
    set(gallery ++ [{:at, "gallery_objects", picture, []}, "config"], %{"alt" => text})
  end

  defp new_ref(uid, text),
    do: %{"uid" => uid, "name" => "body", "data" => %{"type" => "text", "data" => %{"text" => text}}}

  # Each is an editor's op, in the order they came
  defp examples do
    anns = [new_row("anns", "Ann's")]

    new = %{
      "uid" => "n",
      "type" => "module",
      "module_id" => 5,
      "refs" => [new_ref("n-body", "Ann's")],
      "table_rows" => anns
    }

    %{"refs" => saved_refs, "vars" => vars} = Ops.block_params(hd(rows()).block)

    %{
      "values" => [
        ann: set(["description"], nil),
        ann: set(["active"], false),
        ann: set([@heading, "value"], "Ann's"),
        ann:
          set(
            "last",
            [
              {:at, "vars", {"twin_id", "4"},
               for(id <- [3, 4], do: %{"id" => id, "key" => "photo", "twin_id" => "#{id}"})},
              "image_id"
            ],
            40
          ),
        ann: set([{:at, "refs", {"uid", "body-1"}, []}, @body, "data", "text"], "<p>Ann's</p>"),
        bob: set("last", ["description"], "Bob's")
      ],
      "text both have typed in" => [
        ann: set([{:at, "refs", {"uid", "body-1"}, []}, @body, "data", "text"], "<p>Ann's</p>"),
        both: set([{:at, "refs", {"uid", "body-1"}, []}, @body, "data", "text"], "<p>Ann's and Bob's</p>")
      ],
      "what a selection says of an entry" => [
        ann: set([{:merge, "identifier_metas"}, "70", "label"], "Ann's"),
        bob: set([{:merge, "identifier_metas"}, "70", "icon"], Brando.Content.IdentifierMetas.removed())
      ],
      "rows added, taken out and moved" => [
        ann: list(["table_rows"], table(saved_rows()), [new_row("new", "Ann's") | table(saved_rows())]),
        bob: set(cell("new"), "Bob's"),
        bob:
          list(["block_identifiers"], [%{"id" => 1, "identifier_id" => 70}], [
            %{"identifier_id" => 71},
            %{"id" => 1, "identifier_id" => 70}
          ]),
        ann: list(["vars"], vars, List.delete_at(vars, 1))
      ],
      "pictures" => [
        ann:
          form(with_pictures([{3, 20}, {4, 30}]), with_pictures([{4, 30}, {"new", 40}], [{"title-new", "40", "Ann's"}])),
        bob: alt_text({"uid", "g4"}, "Bob's")
      ],
      "a picture of an image that a saved one has" => [
        ann: form(with_pictures([{3, 20}, {4, 30}]), with_pictures([{3, 20}, {4, 30}, {"new", 20}])),
        bob: alt_text({"uid", "new"}, "Bob's")
      ],
      "what was in rows that somebody has taken out" => [
        ann: set(cell("row-2", [%{"id" => 200, "key" => "name"}]), "Ann's"),
        ann: set([@heading, "value"], "Ann's"),
        bob: list(["table_rows"], table(saved_rows()), table([hd(saved_rows())])),
        bob: list(["vars"], vars, tl(vars))
      ],
      "refs that are reset" => [
        ann: list(["refs"], saved_refs, [new_ref("body-2", "Default") | tl(saved_refs)]),
        ann: set([{:at, "refs", {"uid", "body-2"}, []}, "data", "data", "text"], "<p>Ann's</p>"),
        bob: set([{:at, "refs", {"uid", "body-2"}, []}, "description"], "Bob's"),
        ann:
          list(["refs"], [new_ref("body-2", "<p>Ann's</p>") | tl(saved_refs)], [
            new_ref("body-3", "Default") | tl(saved_refs)
          ])
      ],
      "a new block with a colleague's work in it" => [
        ann: {:insert, "n", 1, %{"block" => new}},
        bob: list("n", ["table_rows"], anns, anns ++ [new_row("bobs", "Bob's")]),
        bob: set("n", ["anchor"], "bobs")
      ],
      "blocks moved and taken out" => [
        ann: {:move_to_parent, "x", "bin", 1},
        bob: {:delete, "box"},
        ann: {:move, "last", 0},
        ann: {:insert_child, "bin", "c", 0, %{"uid" => "c", "type" => "module", "module_id" => 5}}
      ]
    }
  end

  defp state(ops) do
    for {{who, op}, n} <- Enum.with_index(ops, 1), reduce: Ops.from_entry_blocks(rows()) do
      state -> apply!(state, op, if(who == :both, do: {:merged, by("bob", n)}, else: by(to_string(who), n)))
    end
  end

  defp apply!(state, op, by) do
    {:ok, state} = Ops.apply_op(state, op, by)
    state
  end

  defp by(who, n), do: Authors.operation(elem(@accounts[who], 0), :default, "#{who}:#{n}")

  # What the session stores of it, by account and block, as the database has it
  defp written(state) do
    gone = Ops.taken_out(state) ++ Enum.map(Ops.rows_out(state), &Tuple.delete_at(&1, 3))

    authors =
      for {_state, authors, _by} <- gone, reduce: state.authors do
        all -> Map.merge(authors, all, fn _uid, a, b -> Map.merge(a, b) end)
      end

    work = Recovery.work(:blocks, state, Ops.from_entry_blocks(rows()), Recovery.saved_parts(rows(), authors))

    for {who, account} <- @accounts, into: %{} do
      {who, for({[_, _, uid], %{read: read}} <- work[account] || %{}, into: %{}, do: {uid, elem(read.(), 0)})}
    end
    |> Jason.encode!()
    |> Jason.decode!()
  end

  defp read, do: @path |> File.read!() |> Jason.decode!()

  test "work is written as it was" do
    now = Map.new(examples(), fn {name, ops} -> {name, ops |> state() |> written()} end)
    if System.get_env("FREEZE"), do: File.write!(@path, Jason.encode!(now, pretty: true) <> "\n")
    for {name, work} <- read(), do: assert({name, now[name]} == {name, work})
    assert Map.keys(now) == Map.keys(read())
  end

  # Ann's and then Bob's on the saved blocks. It is the same work then.
  test "work is put back as it was" do
    stored = read()

    {again, left} =
      stored
      |> Enum.map(fn {name, work} ->
        {state, left} =
          for who <- ["ann", "bob"], reduce: {Ops.from_entry_blocks(rows()), %{}} do
            {state, left} ->
              {ops, rest} = Recovery.restore_parts(work[who], rows(), state, account: @accounts[who])
              state = Enum.reduce(ops, state, fn {_uid, op}, state -> apply!(state, op, by(who, "again")) end)
              {state, if(rest == %{}, do: left, else: Map.put(left, who, rest))}
          end

        {{name, written(state)}, {name, left}}
      end)
      |> Enum.unzip()

    again = Map.new(again)
    left = Map.reject(Map.new(left), fn {_name, left} -> left == %{} end)

    # The ref Bob was in is Ann's next one by now, which his goes in
    assert [%{"at" => [["refs", "uid", "body-3"], "description"], "value" => "Bob's"}] =
             again["refs that are reset"]["bob"]["a"]["fields"]

    # The text is Ann's again. That it was Bob's too waits for a save.
    both = "text both have typed in"
    assert again[both] == %{"ann" => stored[both]["ann"], "bob" => %{}}
    assert left == %{both => %{"bob" => stored[both]["bob"]}}

    for {name, work} <- Map.drop(again, [both, "refs that are reset"]), do: assert({name, work} == {name, stored[name]})
  end
end
