defmodule Brando.Drafts.FrozenDraftsTest do
  # What is stored of an editor's work in an entry's fields and rows, and the rows that
  # tell what became of a draft, as they were written once
  # (`test/fixtures/frozen_drafts`). They are written like that today, and what was
  # written like that is read. Work in blocks: `BlockField.FrozenDraftsTest`, which says
  # what the examples are for, and when `FREEZE=1` may write them again.
  use Brando.ConnCase, async: true, group: :shared_locks

  import Brando.Test.RecoveryDrafts, only: [draft: 3, flush: 2, identity: 1, settled: 2, store: 2, store: 3]
  import Ecto.Query, only: [from: 2]

  alias Brando.Drafts
  alias Brando.Drafts.RecoveryDraft
  alias Brando.Drafts.RecoveryEdit
  alias Brando.EditSession.Entry
  alias Brando.EditSession.Recovery
  alias Brando.EditSession.Rows
  alias Brando.Factory
  alias Brando.SyncTest.Article
  alias Brando.Test.RecoveryDrafts

  @dir Path.expand("../../fixtures/frozen_drafts", __DIR__)

  defp read(name), do: @dir |> Path.join(name <> ".json") |> File.read!() |> Jason.decode!()

  # Whether `now` is the example `name`, as the database has it. One that is written again
  # has a line for each thing that is `depth` levels in.
  defp assert_written(name, now, depth) do
    now = now |> Jason.encode!() |> Jason.decode!()
    if System.get_env("FREEZE"), do: @dir |> Path.join(name <> ".json") |> RecoveryDrafts.freeze!(now, depth)

    assert now == read(name)
  end

  @ann %{user_id: 1, form: :default}
  @bob %{user_id: 2, form: :default}
  @quotes [:quotes]
  @photos [:photos, "id-9", :gallery_objects]

  defp type(key, value, initial \\ nil), do: %{key: key, value: value, initial: initial, source: :input, identity: nil}
  defp set(key, value, initial \\ nil), do: %{type(key, value, initial) | source: :action}
  defp member(list, row, value, was), do: set(Rows.member(list, row), value, was)

  defp place(list, row, anchor, seen) do
    initial = Enum.filter(seen, &String.starts_with?(&1, "id-"))
    set(Rows.order(list), nil, initial) |> Map.delete(:value) |> Map.merge(%{place: {row, anchor}, base: seen})
  end

  defp add(list, row, anchor, seen), do: [member(list, row, :present, :absent), place(list, row, anchor, seen)]

  defp edit(text, edits, client), do: text |> Entry.edit(List.wrap(edits), client, 1) |> elem(2)

  test "work in an entry's fields, rows and pictures is written as it was" do
    text =
      nil
      |> edit([type(:title, "Ann's", "Saved"), type(:year, 2027, 2026), type(:featured, false, true)], @ann)
      |> edit([type({:summary, "en"}, "Ann's", ""), type(:subtitle, nil, "Saved"), set(:cover_id, 40)], @ann)
      |> edit(add(@quotes, "new-1", "id-1", ~w(id-1 id-2)), @ann)
      |> edit(type(Rows.leaf(@quotes, "new-1", :text), "Ann's"), @ann)
      |> edit(type(Rows.leaf(@quotes, "id-1", {:label, "en"}), "Ann's", "Saved"), @ann)
      |> edit(member(@quotes, "id-2", :absent, :present), @ann)
      |> edit(Map.put(place(@photos, "id-4", nil, ~w(id-3 id-4)), :move?, true), @ann)
      |> edit(add(@photos, "new-2", "id-4", ~w(id-4 id-3)), @ann)
      |> edit(set(Rows.leaf(@photos, "new-2", :image_id), 40), @ann)
      |> edit(type(Rows.leaf(@photos, "id-3", {:config, "alt"}), "Ann's", "Saved"), @ann)
      |> edit(type(:title, "Bob's", "Saved"), @bob)

    {_, text} = Entry.reserve(text, %{{@quotes, "new-1"} => 12}, @ann, 1)
    {flushes, _} = Recovery.plan(Recovery.new(), Recovery.entry_work(text), %{})

    written =
      for %{account: {who, _form}, edits: edits} <- flushes, into: %{} do
        fields = ~w(address value base label operation)a
        {if(who == 1, do: "ann", else: "bob"), edits |> Enum.sort_by(& &1.address) |> Enum.map(&Map.take(&1, fields))}
      end

    payload = %{"names" => Recovery.names(text), "actions" => Recovery.actions(text)[{1, "default"}]}
    assert_written("entry", %{"edits" => written, "payload" => payload}, 3)
  end

  test "work in an entry's fields, rows and pictures is given back" do
    %{"edits" => %{"ann" => edits}, "payload" => payload} = read("entry")
    edits = for %{"address" => address, "value" => value} <- edits, do: %RecoveryEdit{address: address, value: value}
    %{fields: fields, rows: %{"own" => rows, "names" => names}} = Recovery.given(edits, payload)

    assert Enum.map(fields, &Tuple.delete_at(&1, 0)) == [
             {"cover_id", nil, 40},
             {"featured", nil, false},
             {"subtitle", nil, nil},
             {"summary", "en", "Ann's"},
             {"year", nil, 2027}
           ]

    assert names == [[["quotes"], "new-1", "id-12"]]
    quotes = ["quotes"]
    photos = ["photos", "id-9", "gallery_objects"]

    assert Enum.map(rows, &{&1["list"], &1["op"], &1["row"], &1["name"] || &1["after"], &1["value"]}) == [
             {quotes, "add", "new-1", "id-1", nil},
             {quotes, "type", "id-1", ["label", "en"], "Ann's"},
             {quotes, "type", "new-1", "text", "Ann's"},
             {quotes, "remove", "id-2", nil, nil},
             {photos, "add", "new-2", "id-4", nil},
             {photos, "move", "id-4", nil, nil},
             {photos, "type", "id-3", ["config", "alt"], "Ann's"},
             {photos, "type", "new-2", "image_id", 40}
           ]
  end

  describe "the rows of drafts" do
    setup do
      owner = Factory.insert(:random_user)
      article = Article.changeset(%Article{}, article("Saved"), owner)
      %{owner: owner, entry: Repo.insert!(article)}
    end

    # One that is written to, a new entry's, two working copies that are over, and one
    # that another went on from
    @names ["work", "new work", "copy", "saved copy", "first", "next", "writer", "creation", "copy-1", "copy-2"]
    @ids @names |> Enum.with_index() |> Map.new(fn {name, n} -> {name, "d0000000-0000-4000-8000-00000000000#{n}"} end)

    defp article(title), do: %{title: title, slug: String.downcase(title), language: "en", status: "draft"}
    defp id(name), do: Map.fetch!(@ids, name)
    defp title(text, operation), do: RecoveryDrafts.edit("title", text, operation)

    defp drafts(c) do
      own = fn entry, name, attrs -> {name, draft(entry, c.owner, [id: id(name), writer: id("writer")] ++ attrs)} end

      Map.new([
        own.(c.entry, "work",
          payload: %{
            "names" => [[["quotes"], "new-1", "id-12"]],
            "actions" => ["cover_id"],
            "modules" => ["local:5"],
            "gone" => [["blocks", "a"]]
          }
        ),
        own.(Article, "new work", creation_id: id("creation")),
        own.(c.entry, "copy", copy_id: id("copy-1"), payload: %{"working_copy" => %{"revision" => 3}}),
        own.(c.entry, "saved copy", copy_id: id("copy-2")),
        own.(c.entry, "first", []),
        own.(c.entry, "next", [])
      ])
    end

    defp first_save(c, new) do
      new = flush(new, [settled("title", 1)])
      %Article{} |> Article.changeset(article("New"), c.owner) |> Drafts.first_save(new) |> Repo.insert()
    end

    defp activate(copy), do: Repo.transaction(fn -> Drafts.end_copy(copy) end) |> elem(1)

    defp save(c, copy),
      do: c.entry |> Ecto.Changeset.change(title: "Copied") |> Drafts.collect([flush(copy, [])], copy) |> Repo.update()

    test "are written as they were", c do
      %{"work" => work, "new work" => new, "copy" => copy, "first" => first, "next" => next} = drafts = drafts(c)
      subtitle = RecoveryDrafts.edit("subtitle", "Ann's", 2, base: "saved", label: "Saved")
      store(work, [title("Ann's", 1), subtitle])
      store(work, [settled("title", 1)])

      store(new, [title("New", 1)])
      {:ok, article} = first_save(c, new)
      store(new, [settled("title", 1)])

      store(copy, [title("In a copy", 1)])
      :ok = activate(copy)
      {:ok, _} = save(c, drafts["saved copy"])

      store(first, [title("Saved", 1)])
      store(first, [settled("title", 1)])
      store(next, [title("Went on", 2)], continues: first.id)

      assert_written("drafts", dump(c, article), 1)
    end

    defp dump(c, article) do
      names = Map.new(@ids, fn {name, id} -> {id, name} end)
      entries = %{c.entry.id => "entry", article.id => "new entry"}

      value = fn
        :entry_id, id -> entries[id]
        :id, id -> names[id] || "receipt"
        :owner_id, _id -> "ann"
        _field, %DateTime{} -> "then"
        _field, value -> if(is_binary(value), do: names[value] || value, else: value)
      end

      fields = fn %schema{} = row, but ->
        for field <- schema.__schema__(:fields) -- but, into: %{}, do: {field, value.(field, Map.fetch!(row, field))}
      end

      drafts = Repo.all(from(d in RecoveryDraft, where: d.owner_id == ^c.owner.id, preload: :edits))

      for %{edits: edits} = draft <- Enum.sort_by(drafts, &{names[&1.id], &1.copy_id}) do
        edits = for edit <- Enum.sort_by(edits, & &1.address), do: fields.(edit, [:draft_id])
        draft |> fields.([]) |> Map.put(:edits, edits)
      end
    end

    test "are read as they were", c do
      new_entry = Repo.insert!(Article.changeset(%Article{}, article("New"), c.owner))
      insert!(c, new_entry, read("drafts"))
      %{"work" => work, "new work" => new, "first" => first} = drafts = drafts(c)

      # What is on offer: the ones that are open, with what is in them
      offers = Drafts.Store.offers(identity(work))

      assert %{"work" => offer, "next" => next} =
               Map.new(offers, fn offer -> {@names |> Enum.find(&(id(&1) == offer.id)), offer} end)

      assert length(offers) == 2
      assert [%{address: ["subtitle"], value: %{"subtitle" => "Ann's"}, base: "saved", label: "Saved"}] = offer.edits
      assert offer.payload == work.payload
      assert [%{value: %{"title" => "Went on"}}] = next.edits

      # Where a page goes on that still has the one before it
      assert %{id: id} = Drafts.Store.follow(identity(first), first.id)
      assert id == next.id
      assert Drafts.Store.streams(identity(first), first.id) == %{["title"] => %{"page" => 2}}
      assert {:error, :closed} = store(first, [title("Late", 3)])

      # A new entry is saved once, and so is a working copy
      assert {:error, refused} = first_save(c, new)
      assert Drafts.saved_entry(refused) == new_entry.id
      assert activate(drafts["copy"]) == {:error, :copy_over}
      assert {:error, refused} = save(c, drafts["saved copy"])
      assert Drafts.copy_over?(refused)
    end

    defp insert!(c, new_entry, drafts) do
      entries = %{"entry" => c.entry.id, "new entry" => new_entry.id}

      value = fn
        "entry_id", name -> entries[name]
        "id", "receipt" -> Ecto.UUID.generate()
        "owner_id", _name -> c.owner.id
        _field, "then" -> DateTime.utc_now()
        _field, name when is_map_key(@ids, name) -> id(name)
        _field, value -> value
      end

      fields = &Map.new(&1, fn {field, held} -> {String.to_existing_atom(field), value.(field, held)} end)

      for %{"edits" => edits} = draft <- drafts do
        draft = draft |> Map.delete("edits") |> fields.()
        Repo.insert!(struct!(RecoveryDraft, Map.update!(draft, :status, &String.to_existing_atom/1)))
        for edit <- edits, do: Repo.insert!(struct!(RecoveryEdit, Map.put(fields.(edit), :draft_id, draft.id)))
      end
    end
  end
end
