defmodule BrandoAdmin.Components.Form.BlockField.SetFieldTest do
  # `{:set_field, ...}`/`{:set_fields, ...}`: the fields one event changed,
  # last arrival wins per field. Two editors in different fields of one
  # block both keep their changes, in a root (whose diff is cumulative) and
  # in a child (whose diff merges).
  # Grouped, one at a time, with the other modules that call
  # ProposalFixtures.context/0: its pages no longer share a URI (#4223), and
  # what else these modules share has not been audited
  use ExUnit.Case, async: true, group: :shared_locks
  use Brando.ConnCase

  alias Brando.BlockFixtures
  alias Brando.Content.Block
  alias Brando.Content.TableRow
  alias Brando.Drafts.Params
  alias BrandoAdmin.Components.Form.BlockField.Behind
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias Ecto.Changeset

  setup do
    c = Brando.ProposalFixtures.context()
    Brando.ProposalFixtures.multi_context(c)
  end

  defp rows(page) do
    import Ecto.Query

    Brando.Pages.Page.Blocks
    |> where([eb], eb.entry_id == ^page.id)
    |> order_by([eb], asc: eb.sequence, asc: eb.id)
    |> Brando.Repo.all()
    |> Brando.Repo.preload(
      block: [:vars, :refs, :table_rows, :block_identifiers, children: &Brando.Content.Blocks.preload_child_trees/1]
    )
  end

  defp apply!(state, op) do
    {:ok, state} = Ops.apply_op(state, op)
    state
  end

  # What a keystroke in one input of a block's form produces: the form's
  # params with that input changed, cast the way `validate_block` casts it.
  defp keystroke(%Block{} = block, user, path, value) do
    before = Changeset.change(block)
    params = before |> Params.snapshot() |> put_at(path, value)
    changeset = Block.block_changeset(block, params, user.id)
    {:ok, op} = Ops.field_op(before, changeset, block.uid)
    op
  end

  # `block` with its first var's options changed. A block save holds a var's
  # options to its definition (`Brando.Content.VarGuard`); the reducer merges
  # the list for a write that does change them.
  defp with_options(block, options) do
    [var | vars] = block.vars
    options = Enum.map(options, &Brando.Content.Var.Option.changeset(%Brando.Content.Var.Option{}, &1, :system))
    changed = var |> Changeset.change() |> Changeset.put_embed(:options, options)

    block |> Changeset.change() |> Changeset.put_assoc(:vars, [changed | Enum.map(vars, &Changeset.change/1)])
  end

  defp root_keystroke(entry_block, user, path, value) do
    before = Changeset.change(entry_block)
    params = before |> Params.snapshot() |> put_at(path, value)
    changeset = Brando.Pages.Page.Blocks.changeset(entry_block, params, user.id)
    {:ok, op} = Ops.field_op(before, changeset, entry_block.block.uid)
    op
  end

  defp put_at(params, [key], value), do: Map.put(params, key, value)

  defp put_at(params, [key, index | rest], value) when is_list(:erlang.map_get(key, params)) do
    Map.update!(params, key, &List.update_at(&1, String.to_integer(index), fn item -> put_at(item, rest, value) end))
  end

  defp put_at(params, [key | rest], value), do: Map.update!(params, key, &put_at(&1, rest, value))

  test "an input names its field by identity, with what an empty diff needs", c do
    [_intro, multi] = rows(c.work)
    alpha = hd(multi.block.children)
    info = Enum.find(alpha.refs, &(&1.name == "info"))

    op = keystroke(alpha, c.user, ["refs", "0", "data", "data", "text"], "<p>Alpha, edited</p>")

    assert {:set_field, uid, path, "<p>Alpha, edited</p>", nil} = op
    assert uid == alpha.uid
    assert [{:at, "refs", {"uid", ref}, skeleton}, {:map, "data", %{"type" => "text"}}, "data", "text"] = path
    assert ref == info.uid
    assert length(skeleton) == length(alpha.refs)
  end

  test "two editors in different fields of one child both keep their change", c do
    rows = rows(c.work)
    [_intro, multi] = rows
    alpha = hd(multi.block.children)

    text = keystroke(alpha, c.user, ["refs", "0", "data", "data", "text"], "<p>Text by A</p>")
    size = keystroke(alpha, c.user, ["vars", "0", "value"], "50")

    base = Ops.from_entry_blocks(rows)
    one_way = base |> apply!(text) |> apply!(size)
    other_way = base |> apply!(size) |> apply!(text)
    assert Ops.materialize_root(one_way, multi.block.uid) == Ops.materialize_root(other_way, multi.block.uid)

    BlockFixtures.save_from_ops!(c.work, rows, one_way, c.user)
    [_intro, multi] = rows(c.work)
    alpha = hd(multi.block.children)

    assert Enum.find(alpha.refs, &(&1.name == "info")).data.data.text == "<p>Text by A</p>"
    assert hd(alpha.vars).value == "50"
    # the other ref and the other children are untouched
    assert Enum.find(alpha.refs, &(&1.name == "clip")).video_id == c.video.id
    assert Enum.map(multi.block.children, &hd(&1.vars).value) == ["50", "100", "50"]
  end

  test "two editors in different fields of one root both keep their change", c do
    [intro | _] = rows = rows(c.work)

    description = root_keystroke(intro, c.user, ["block", "description"], "Intro, described")
    text = root_keystroke(intro, c.user, ["block", "refs", "0", "data", "data", "text"], "<p>Intro, edited</p>")

    ops = rows |> Ops.from_entry_blocks() |> apply!(text) |> apply!(description)
    BlockFixtures.save_from_ops!(c.work, rows, ops, c.user)

    [intro | _] = rows(c.work)
    assert intro.block.description == "Intro, described"
    assert hd(intro.block.refs).data.data.text == "<p>Intro, edited</p>"
  end

  test "the same field: the last to arrive wins, also back to the saved value", c do
    [intro | _] = rows = rows(c.work)
    path = ["block", "refs", "0", "data", "data", "text"]

    first = root_keystroke(intro, c.user, path, "<p>First</p>")
    second = root_keystroke(intro, c.user, path, "<p>Second</p>")
    # typed back from what the editor showed: the saved value is set too
    shown =
      Brando.Pages.Page.Blocks.changeset(
        intro,
        intro |> Changeset.change() |> Params.snapshot() |> put_at(path, "<p>Second</p>"),
        c.user.id
      )

    back_params = intro |> Changeset.change() |> Params.snapshot() |> put_at(path, "<p>Work intro</p>")
    {:ok, back} = Ops.field_op(shown, Brando.Pages.Page.Blocks.changeset(intro, back_params, c.user.id), intro.block.uid)

    ops = rows |> Ops.from_entry_blocks() |> apply!(first) |> apply!(second)

    assert get_in(ops.diffs, [intro.block.uid, "block", "refs"]) |> hd() |> get_in(["data", "data", "text"]) ==
             "<p>Second</p>"

    ops = apply!(ops, back)
    BlockFixtures.save_from_ops!(c.work, rows, ops, c.user)
    [intro | _] = rows(c.work)
    assert hd(intro.block.refs).data.data.text == "<p>Work intro</p>"
  end

  test "a change to more than one field sets each of them, and leaves the rest of the block alone", c do
    [intro | _] = rows = rows(c.work)
    before = Changeset.change(intro)

    # one field changed: a field op
    params = before |> Params.snapshot() |> put_at(["block", "description"], "One")
    one = Brando.Pages.Page.Blocks.changeset(intro, params, c.user.id)
    assert {:ok, {:set_field, _, ["block", "description"], "One", nil}} = Ops.field_op(before, one, intro.block.uid)

    # two changed in one event (a widget setting a value beside its own)
    params = put_at(params, ["block", "anchor"], "also")
    two = Brando.Pages.Page.Blocks.changeset(intro, params, c.user.id)
    assert {:ok, {:set_fields, uid, changes, nil}} = Ops.field_op(before, two, intro.block.uid)
    assert uid == intro.block.uid
    assert Enum.sort(changes) == [{["block", "anchor"], "also"}, {["block", "description"], "One"}]

    # #8: another editor's change to the text, applied first, is not undone
    text = root_keystroke(intro, c.user, ["block", "refs", "0", "data", "data", "text"], "<p>By B</p>")
    ops = rows |> Ops.from_entry_blocks() |> apply!(text) |> apply!({:set_fields, uid, changes, nil})
    BlockFixtures.save_from_ops!(c.work, rows, ops, c.user)

    [intro | _] = rows(c.work)
    assert {intro.block.description, intro.block.anchor} == {"One", "also"}
    assert hd(intro.block.refs).data.data.text == "<p>By B</p>"
  end

  test "nothing changed is no op, and render stamps are not fields", c do
    [intro | _] = rows(c.work)
    before = Changeset.change(intro)
    assert Ops.field_op(before, before, intro.block.uid) == {:ok, nil}

    stamped = Changeset.change(intro, block: Changeset.change(intro.block, rendered_html: "<p>x</p>"))
    assert Ops.field_op(before, stamped, intro.block.uid) == {:ok, nil}
  end

  # Each form is cast when its event arrives, and `Brando.Trait.Creator`
  # stamps the rows it edits with that second: two forms a second apart
  # differ there, though the editor changed nothing.
  test "the editor's stamps of two forms cast a second apart are not fields", c do
    [intro | _] = rows(c.work)
    at = DateTime.truncate(DateTime.utc_now(), :second)
    cast = &Changeset.change(intro, block: Changeset.change(intro.block, edited_at: &1, updated_by_id: c.user.id))
    assert Ops.field_op(cast.(at), cast.(DateTime.add(at, 1)), intro.block.uid) == {:ok, nil}
  end

  # #12: a list whose items have no identity was named by index, so an item
  # added or removed elsewhere moved every later change onto its neighbour.
  # A select var's options (an embed, no id) are named by their value. Set
  # whole, of two editors each adding one, one would lose theirs.
  test "a var's options are named by their value, and new table rows go by their sync uid", c do
    [_intro, multi] = rows(c.work)
    alpha = hd(multi.block.children)
    before = Changeset.change(alpha)
    [var | _] = alpha.vars

    option_op = fn options ->
      {:ok, op} = Ops.field_op(before, with_options(alpha, options), alpha.uid)
      op
    end

    # relabelled in place: each option is its own field
    assert {:set_fields, _, changes, nil} =
             option_op.([%{"label" => "Small", "value" => "50"}, %{"label" => "Large", "value" => "100"}])

    assert changes |> Enum.map(fn {[_var, {:at, "options", option, _} | _], value} -> {option, value} end) |> Enum.sort() ==
             [{{"value", "100"}, "Large"}, {{"value", "50"}, "Small"}]

    assert Enum.all?(changes, &match?({[{:at, "vars", {"key", key}, _} | _], _} when key == var.key, &1))
    # one added: what changed in the list, to merge
    assert {:set_field, _, [{:at, "vars", _, _}, "options"], {:list, [_, _], [_, _, _]}, nil} =
             option_op.([
               %{"label" => "Half", "value" => "50"},
               %{"label" => "Full", "value" => "100"},
               %{"label" => "Third", "value" => "33"}
             ])

    rows_before = %Block{
      id: 1,
      uid: "t",
      table_rows: [%TableRow{sync_uid: "r1", sequence: 0}, %TableRow{sync_uid: "r2", sequence: 1}]
    }

    rows_after =
      put_in(rows_before.table_rows, [%TableRow{sync_uid: "r1", sequence: 0}, %TableRow{sync_uid: "r2", sequence: 7}])

    assert {:ok, {:set_field, "t", [{:at, "table_rows", {"sync_uid", "r2"}, skeleton}, "sequence"], 7, nil}} =
             Ops.field_op(Changeset.change(rows_before), Changeset.change(rows_after), "t")

    assert skeleton == [%{"sync_uid" => "r1"}, %{"sync_uid" => "r2"}]

    # rows added or moved: the list is one field, sent as what changed in it
    moved = put_in(rows_before.table_rows, Enum.reverse(rows_before.table_rows))

    assert {:ok, {:set_field, "t", ["table_rows"], {:list, [_, _], [_, _]}, nil}} =
             Ops.field_op(Changeset.change(rows_before), Changeset.change(moved), "t")
  end

  # A keystroke that crossed another editor's change to the block carries
  # the browser's old values for what that change touched.
  test "fields set back to what the browser showed before another editor's change are left out", c do
    [intro | _] = rows(c.work)
    shown = Changeset.change(intro)
    path = ["block", "refs", "0", "data", "data", "text"]

    # the other editor's text arrived and replaced the form…
    theirs_params = shown |> Params.snapshot() |> put_at(path, "<p>Theirs</p>")
    theirs = Brando.Pages.Page.Blocks.changeset(intro, theirs_params, c.user.id)

    # …while this editor's keystroke in the description, sent from the old
    # form, still holds the old text
    mine_params = shown |> Params.snapshot() |> put_at(["block", "description"], "Mine")
    mine = Brando.Pages.Page.Blocks.changeset(intro, mine_params, c.user.id)

    assert {:ok, {:set_fields, _, [_, _], nil}} = Ops.field_op(theirs, mine, intro.block.uid)

    assert {:behind, {:set_field, _, ["block", "description"], "Mine", nil}, _now} =
             Ops.field_op(theirs, mine, intro.block.uid, Ops.note_behind(nil, shown, theirs))
  end

  # A block is loaded with the number it was stored with, and its next form has the one
  # of its place. Its page posts neither, and is not behind in it.
  test "a block's own number is nobody's change", c do
    [intro | _] = rows(c.work)
    next = Changeset.change(%{intro | sequence: 5, block: %{intro.block | sequence: 5}})
    typed = Changeset.change(%{intro | block: %{intro.block | description: "Mine"}})
    behind = Ops.note_behind(nil, Changeset.change(intro), next)
    assert {:ok, {:set_field, _, ["block", "description"], "Mine", nil}} = Ops.field_op(next, typed, "b", behind)
  end

  # Only the inputs the other editor's change touched can show what they did before
  # it. While someone types in the same block the form is replaced every moment, so
  # dropping every such field would lose a backspace, or a toggle set back.
  test "a field the other editor did not touch counts when set back, a backspace or a toggle", c do
    [intro | _] = rows(c.work)
    text = ["block", "refs", "0", "data", "data", "text"]
    cs = fn params -> Brando.Pages.Page.Blocks.changeset(intro, params, c.user.id) end
    snapshot = intro |> Changeset.change() |> Params.snapshot()

    # A had "abc" in the description; B's text replaced the form
    stale = cs.(put_at(snapshot, ["block", "description"], "abc"))
    replacing = cs.(snapshot |> put_at(["block", "description"], "abc") |> put_at(text, "<p>B typing</p>"))

    # A types "d", then backspaces
    typed = cs.(snapshot |> put_at(["block", "description"], "abcd") |> put_at(text, "<p>B typing</p>"))
    back = cs.(snapshot |> put_at(["block", "description"], "abc") |> put_at(text, "<p>B typing</p>"))

    behind = Ops.note_behind(nil, stale, replacing)

    assert {:ok, {:set_field, _, ["block", "description"], "abc", nil}} =
             Ops.field_op(typed, back, intro.block.uid, behind)

    # a toggle set back
    off =
      cs.(
        snapshot
        |> put_at(["block", "description"], "abc")
        |> put_at(text, "<p>B typing</p>")
        |> put_at(["block", "active"], false)
      )

    assert {:ok, {:set_field, _, ["block", "active"], true, nil}} =
             Ops.field_op(off, back, intro.block.uid, behind)

    # the field B's change touched, sent as it was before
    behind_in_text = cs.(snapshot |> put_at(["block", "description"], "abcd"))

    assert {:behind, {:set_field, _, ["block", "description"], "abcd", nil}, _now} =
             Ops.field_op(replacing, behind_in_text, intro.block.uid, behind)
  end

  test "two editors adding a select option each both keep theirs", c do
    [_intro, multi] = rows = rows(c.work)
    alpha = hd(multi.block.children)
    before = Changeset.change(alpha)
    snapshot = Params.snapshot(before)
    options = get_in(snapshot, ["vars", Access.at(0), "options"])

    add = fn option ->
      {:ok, op} = Ops.field_op(before, with_options(alpha, options ++ [option]), alpha.uid)
      op
    end

    state =
      rows
      |> Ops.from_entry_blocks()
      |> apply!(add.(%{"label" => "By A", "value" => "25"}))
      |> apply!(add.(%{"label" => "By B", "value" => "75"}))

    {:ok, params} = Ops.materialize_child(state, alpha.uid)
    [var | _] = params["vars"]
    assert var["options"] |> Enum.map(& &1["value"]) |> Enum.sort() == ~w(100 25 50 75)
  end

  test "pictures have one name, before and after a save" do
    before = [%{"uid" => "one", "image_id" => 1, "sequence" => 0}]
    saved = [%{"id" => 9, "uid" => "one", "image_id" => 1, "sequence" => 0}]
    mine = before ++ [%{"uid" => "two", "image_id" => 2, "sequence" => 1}]
    theirs = saved ++ [%{"uid" => "three", "image_id" => 3, "sequence" => 1}]

    merged = Ops.merge_list(before, mine, theirs, "gallery_objects")
    assert Enum.map(merged, & &1["image_id"]) |> Enum.sort() == [1, 2, 3]
    assert Enum.find(merged, &(&1["image_id"] == 1))["id"] == 9
  end

  # A row's id takes precedence over content identities; otherwise two
  # objects showing one image would be one item.
  describe "a gallery showing one image twice" do
    defp gallery do
      %Brando.Galleries.Gallery{
        id: 9,
        gallery_objects: [
          %Brando.Galleries.GalleryObject{id: 1, image_id: 5, sequence: 0, config: %{"caption" => "first"}},
          %Brando.Galleries.GalleryObject{id: 2, image_id: 5, sequence: 1, config: %{"caption" => "second"}}
        ]
      }
    end

    test "editing the second copy changes the second copy" do
      g = gallery()
      before = Changeset.change(g)
      [first, second] = g.gallery_objects

      now =
        Changeset.put_assoc(before, :gallery_objects, [
          Changeset.change(first),
          Changeset.change(second, config: %{"caption" => "second, edited"})
        ])

      {:ok, op} = Ops.field_op(before, now, "g")
      assert {:set_field, "g", [{:at, "gallery_objects", {"uid", "g2"}, _}, {:map, "config", _}, "caption"], _, nil} = op
      {:ok, state} = Ops.apply_op(Ops.new(["g"]), op)

      assert [%{"id" => 1}, %{"id" => 2, "config" => %{"caption" => "second, edited"}}] =
               state.diffs["g"]["gallery_objects"]
    end

    test "another editor's second copy of an image is kept beside mine" do
      before = [%{"id" => 1, "uid" => "g1", "image_id" => 5}]
      mine = %{"uid" => "mine", "image_id" => 5}
      theirs = %{"uid" => "theirs", "image_id" => 5, "config" => %{"caption" => "their copy"}}

      assert Ops.merge_list(before, before ++ [mine], before ++ [theirs], "gallery_objects") ==
               before ++ [mine, theirs]
    end

    test "two that aren't saved go as a change, which others can add to and take one out of" do
      before = Changeset.change(%Brando.Galleries.Gallery{id: 9, gallery_objects: []})

      picked = fn uids ->
        objects = for uid <- uids, do: %Brando.Galleries.GalleryObject{uid: uid, image_id: 5}
        Ops.field_op(before, Changeset.put_assoc(before, :gallery_objects, objects), "g")
      end

      assert {:ok, {:set_field, "g", ["gallery_objects"], {:list, [], [_, _] = twice}, nil}} = picked.(~w(one two))
      theirs = twice ++ [%{"uid" => "three", "image_id" => 7}]
      names = fn list -> Enum.map(list, & &1["uid"]) end
      assert names.(Ops.merge_list(twice, tl(twice), theirs, "gallery_objects")) == ~w(two three)
      assert names.(Ops.merge_list(twice, theirs, tl(twice), "gallery_objects")) == ~w(two three)

      # A site's own code can put in pictures without a name: the list is one value
      assert {:ok, {:set_field, "g", ["gallery_objects"], [_, _], nil}} = picked.([nil, nil])
    end
  end

  test "select options with the same value twice are set whole", c do
    [_intro, multi] = rows(c.work)
    alpha = hd(multi.block.children)
    before = Changeset.change(alpha)
    twice = [%{"label" => "One", "value" => "1"}, %{"label" => "Also one", "value" => "1"}]
    changed = with_options(alpha, twice)

    assert {:ok, {:set_field, _, [{:at, "vars", _, _}, "options"], [_, _], nil}} =
             Ops.field_op(before, changed, alpha.uid)
  end

  test "the input the event names is its editor's, also set back to what it was before another's change" do
    data = %Block{id: 1, uid: "b", active: false, description: "x"}

    # B turned it on; A turns it back off
    stale = Changeset.change(data)
    replacing = Changeset.change(data, %{active: true})
    off = Changeset.change(data, %{active: false})
    behind = Ops.note_behind(nil, stale, replacing)

    assert {:behind, nil, _now} = Ops.field_op(replacing, off, "b", behind)

    assert Ops.field_op(replacing, off, "b", behind, ["child_block", "active"]) ==
             {:ok, {:set_field, "b", ["active"], false, nil}}

    # B's text replaced A's; A types, then backspaces to its old value
    stale = Changeset.change(data, %{description: "abc"})
    replacing = Changeset.change(data, %{description: "abcB"})
    typed = Changeset.change(data, %{description: "abcd"})
    back = Changeset.change(data, %{description: "abc"})

    assert Ops.field_op(typed, back, "b", Ops.note_behind(nil, stale, replacing), ["child_block", "description"]) ==
             {:ok, {:set_field, "b", ["description"], "abc", nil}}
  end

  # A link that is switched to a URL lets go of its entry, and a caption that is typed
  # is used in place of the image's own: neither is what the page had in that input
  test "what the cast makes of the named input is its editor's too, also what stood there before" do
    var = %Brando.Content.Var{id: 5, key: "cta", type: :link, label: "CTA", identifier_id: nil, link_type: :url}
    block = %Block{id: 1, uid: "b", vars: [var], refs: [], table_rows: [], block_identifiers: [], children: []}
    form = fn params -> Block.block_changeset(block, %{"vars" => %{"0" => Map.put(params, "id", "5")}}, 1) end
    none = form.(%{"link_type" => "identifier", "identifier_id" => ""})
    picked = form.(%{"link_type" => "identifier", "identifier_id" => "7"})
    to_url = form.(%{"link_type" => "url", "identifier_id" => "7"})
    behind = Ops.note_behind(nil, none, picked)
    at = &(~w(child_block vars 0) ++ [&1])

    assert {:ok, {:set_fields, "b", changes, nil}} = Ops.field_op(picked, to_url, "b", behind, at.("link_type"))

    assert Enum.sort(for {path, value} <- changes, do: {List.last(path), value}) == [
             {"identifier_id", nil},
             {"link_type", :url}
           ]

    # The same from a page that hasn't drawn what was picked, about another input
    blank = form.(%{"link_type" => "identifier", "identifier_id" => "", "value" => "typed"})
    assert {:behind, {:set_field, "b", path, "typed", nil}, _now} = Ops.field_op(picked, blank, "b", behind, at.("value"))
    assert List.last(path) == "value"

    texts = fn caption ->
      flag = is_nil(caption)

      %{
        "overrides" => [
          %{"uid" => "o", "title" => caption, "use_default_title" => flag, "alt" => "a", "use_default_alt" => false}
        ]
      }
    end

    behind = Behind.note(nil, texts.(nil), texts.("Theirs"))
    assert Behind.catch_up(texts.(nil), texts.("Theirs"), behind, ~w(overrides 0 title)) == texts.(nil)
    assert Behind.catch_up(texts.(nil), texts.("Theirs"), behind, ~w(overrides 0 alt)) == texts.("Theirs")
  end

  # Were two items one row when any identity matched, another editor's new
  # item sharing a key with an existing one would vanish.
  test "list items are the same row by their first identity only" do
    before = [%{"id" => 1, "key" => "k"}]
    current = [%{"id" => 1, "key" => "k"}, %{"id" => 2, "key" => "k"}]
    assert Ops.merge_list(before, before, current) == current
  end

  # Of a, b and c, and with new ones, x and y of this editor and t of the others
  for {name, mine, theirs, merged} <- [
        {"stays in the order others gave it", "abc", "cab", "cab"},
        {"is in this editor's, who moved a row too", "bac", "cab", "bac"},
        {"has a new row after its neighbour, which others moved", "abxc", "bca", "bxca"},
        {"has others' new row after its neighbour, which this editor moved", "cab", "atbc", "catb"},
        {"has a new row after the nearest that is left", "abxc", "ca", "cax"},
        {"has a new row before the next one when none before it is left", "axbc", "cb", "cxb"},
        {"has a new first row before the one it was put before", "xabc", "cab", "cxab"},
        {"has a new row alone when nothing else is left", "abcx", "", "x"},
        {"has two new rows in their order", "abxyc", "abct", "abxyct"},
        {"has the later of two with one neighbour nearer to it", "abcx", "abct", "abcxt"},
        {"has the later nearer, and where this editor moved a row too", "cabx", "abtc", "cabxt"},
        {"is without what either took out, in the order of the other", "ac", "cba", "ca"}
      ] do
    @tag lists: {mine, theirs, merged}
    test "a list #{name}", %{lists: {mine, theirs, merged}} do
      [before, mine, theirs] =
        for names <- ["abc", mine, theirs],
            do: for(name <- String.graphemes(names), do: %{"sync_uid" => name, "id" => nil})

      assert Ops.merge_list(before, mine, theirs, "table_rows") |> Enum.map_join(& &1["sync_uid"]) == merged
    end
  end

  # A list that gained, lost or reordered items is not set whole; otherwise of
  # two editors each adding an item, one would lose theirs.
  test "two editors adding and removing list items both keep their change", c do
    [_intro, multi] = rows = rows(c.work)
    [alpha, beta | _] = multi.block.children
    base = Ops.from_entry_blocks(rows)

    list_op = fn block, change ->
      before = Changeset.change(block)
      snapshot = Params.snapshot(before)
      changed = Block.block_changeset(block, Map.update!(snapshot, "refs", change), c.user.id)
      {:ok, op} = Ops.field_op(before, changed, block.uid)
      op
    end

    new_ref = fn name ->
      %{
        "uid" => Brando.Utils.generate_uid(),
        "name" => name,
        "data" => %{"type" => "text", "data" => %{"text" => "<p>#{name}</p>"}}
      }
    end

    # A adds a ref to alpha, B adds another; A drops beta's clip, B edits its info
    a_adds = list_op.(alpha, &(&1 ++ [new_ref.("by_a")]))
    b_adds = list_op.(alpha, &(&1 ++ [new_ref.("by_b")]))
    a_drops = list_op.(beta, &Enum.reject(&1, fn ref -> ref["name"] == "clip" end))
    assert {:set_field, _, ["refs"], {:list, _, _}, _} = a_adds

    b_edits = keystroke(beta, c.user, ["refs", "0", "data", "data", "text"], "<p>Beta, by B</p>")

    one_way = Enum.reduce([a_adds, b_adds, a_drops, b_edits], base, &apply!(&2, &1))
    other_way = Enum.reduce([b_adds, b_edits, a_adds, a_drops], base, &apply!(&2, &1))

    # in either order, the same items (their order follows who came last)
    names = fn state ->
      {:ok, %{"block" => %{"children" => [alpha, beta | _]}}} = Ops.materialize_root(state, multi.block.uid)
      {alpha["refs"] |> Enum.map(&(&1["name"] || &1["id"])) |> Enum.sort(), length(beta["refs"])}
    end

    assert names.(one_way) == names.(other_way)

    BlockFixtures.save_from_ops!(c.work, rows, one_way, c.user)
    [_intro, multi] = rows(c.work)
    [alpha, beta | _] = multi.block.children
    assert alpha.refs |> Enum.map(& &1.name) |> Enum.sort() == ~w(by_a by_b clip info)
    assert Enum.map(beta.refs, & &1.name) == ["info"]
    assert hd(beta.refs).data.data.text == "<p>Beta, by B</p>"
  end

  # #1: a field op made while a block was new doesn't have the ids of its rows.
  # Replayed after a save gave them ids, and followed by an op that has them,
  # both must land on the one row — two items for it saved a new, nameless
  # ref.
  test "an op made before a save gave a row an id and one made after it meet on the same row", c do
    [intro | _] = rows = rows(c.work)
    saved = root_keystroke(intro, c.user, ["block", "refs", "0", "data", "data", "text"], "<p>Saved</p>")
    {:set_field, uid, [block, {:at, "refs", name, skeleton} | rest], _, _} = saved

    new =
      {:set_field, uid, [block, {:at, "refs", name, Enum.map(skeleton, &Map.delete(&1, "id"))} | rest], "<p>New</p>", nil}

    base = Ops.from_entry_blocks(rows)

    for ops <- [[new, saved], [saved, new]] do
      state = Enum.reduce(ops, base, &apply!(&2, &1))
      assert [_one] = get_in(state.diffs, [uid, "block", "refs"])
    end

    state = base |> apply!(new) |> apply!(saved)
    BlockFixtures.save_from_ops!(c.work, rows, state, c.user)
    [intro | _] = rows(c.work)
    assert [%{data: %{data: %{text: "<p>Saved</p>"}}}] = intro.block.refs
  end

  # A selection's meta values are one JSON field. An edit to one of them
  # sets that value, and the save keeps the others: the other fields of that
  # entry and every other entry's.
  test "an edit to one meta value keeps the block's others", c do
    metas = %{
      "Brando.Pages.Page_1" => %{"day" => nil, "starts_at" => "2026-12-01"},
      "Brando.Pages.Page_2" => %{"day" => "2026-11-30", "starts_at" => nil}
    }

    [intro | _] = rows(c.work)
    intro.block |> Changeset.change(identifier_metas: metas) |> Brando.Repo.update!()
    [intro | _] = rows = rows(c.work)

    day = root_keystroke(intro, c.user, ["block", "identifier_metas", "Brando.Pages.Page_1", "day"], "2026-12-02")
    starts = root_keystroke(intro, c.user, ["block", "identifier_metas", "Brando.Pages.Page_2", "starts_at"], "x")

    base = Ops.from_entry_blocks(rows)
    one_way = base |> apply!(day) |> apply!(starts)
    other_way = base |> apply!(starts) |> apply!(day)
    assert Ops.materialize_root(one_way, intro.block.uid) == Ops.materialize_root(other_way, intro.block.uid)

    BlockFixtures.save_from_ops!(c.work, rows, apply!(base, day), c.user)
    [intro | _] = rows(c.work)
    assert intro.block.identifier_metas == put_in(metas, ["Brando.Pages.Page_1", "day"], "2026-12-02")

    rows = rows(c.work)
    BlockFixtures.save_from_ops!(c.work, rows, one_way, c.user)
    [intro | _] = rows(c.work)

    assert intro.block.identifier_metas == %{
             "Brando.Pages.Page_1" => %{"day" => "2026-12-02", "starts_at" => "2026-12-01"},
             "Brando.Pages.Page_2" => %{"day" => "2026-11-30", "starts_at" => "x"}
           }
  end

  # An entry taken out of the selection loses its meta inputs, so the next
  # post of the block's form has no meta for it: it is removed from the
  # stored map, and the value changed beside it is set.
  test "an edit after an entry left the selection saves the metas without it", c do
    metas = %{
      "Brando.Pages.Page_1" => %{"day" => nil, "starts_at" => "2026-12-01"},
      "Brando.Pages.Page_2" => %{"day" => "2026-11-30", "starts_at" => nil}
    }

    [intro | _] = rows(c.work)
    intro.block |> Changeset.change(identifier_metas: metas) |> Brando.Repo.update!()
    [intro | _] = rows = rows(c.work)

    left = %{"Brando.Pages.Page_1" => %{"day" => "2026-12-02", "starts_at" => "2026-12-01"}}
    op = root_keystroke(intro, c.user, ["block", "identifier_metas"], left)

    state = rows |> Ops.from_entry_blocks() |> apply!(op)
    {:ok, params} = Ops.materialize_root(state, intro.block.uid)
    cast = Brando.Pages.Page.Blocks.changeset(intro, params, c.user.id, true)
    assert Changeset.apply_changes(cast).block.identifier_metas == left

    BlockFixtures.save_from_ops!(c.work, rows, state, c.user)
    [intro | _] = rows(c.work)
    assert intro.block.identifier_metas == left
  end

  @one "Brando.Pages.Page_1"
  @two "Brando.Pages.Page_2"

  @metas %{
    @one => %{"day" => "2026-12-01", "starts_at" => "09:00"},
    @two => %{"day" => "2026-12-02", "starts_at" => "10:00"}
  }

  defp put_metas(page, metas) do
    [intro | _] = rows(page)
    intro.block |> Changeset.change(identifier_metas: metas) |> Brando.Repo.update!()
    rows(page)
  end

  # The root's changeset with its block's metas as the browser posts them
  defp posted(entry_block, metas, user) do
    params = entry_block |> Changeset.change() |> Params.snapshot() |> put_in(["block", "identifier_metas"], metas)
    Brando.Pages.Page.Blocks.changeset(entry_block, params, user.id)
  end

  # What one event in the root's form sends: the form before it, the block's
  # metas as the browser posts them after it. `target`, `{entry, field}`,
  # is the input the event names (`_target`).
  defp metas_keystroke(entry_block, metas, user, target \\ nil) do
    target = with {entry, field} <- target, do: ["entry_block", "block", "identifier_metas", entry, field]
    before = Changeset.change(entry_block)

    {:ok, op} = Ops.field_op(before, posted(entry_block, metas, user), entry_block.block.uid, nil, target)
    op
  end

  # The root as its editor's form holds it, with these metas
  defp showing(entry_block, metas), do: put_in(entry_block.block.identifier_metas, metas)

  defp saved_metas(page) do
    [intro | _] = rows(page)
    intro.block.identifier_metas
  end

  # A selection datasource's meta values (`identifier_metas`: entry, then
  # field, then value) are one JSON field of the block. Two editors who
  # change them at nearly the same moment each keep the values they changed:
  # the diff holds what changed by leaf, and an entry or field that left the
  # selection as a removal of its own.
  describe "a selection's meta values" do
    doctest Brando.Content.IdentifierMetas

    # 1. Nothing stored yet: each editor's form posts every field of the
    # entry, blank but for the one they filled. Both values are kept.
    test "first edits of two fields of a block without metas both survive", c do
      [intro | _] = rows = rows(c.work)
      assert intro.block.identifier_metas == nil

      day = metas_keystroke(intro, %{@one => %{"day" => "2026-12-05", "starts_at" => ""}}, c.user)
      starts = metas_keystroke(intro, %{@one => %{"day" => "", "starts_at" => "12:00"}}, c.user)

      base = Ops.from_entry_blocks(rows)

      for ops <- [[day, starts], [starts, day]] do
        BlockFixtures.save_from_ops!(c.work, rows, Enum.reduce(ops, base, &apply!(&2, &1)), c.user)
        assert saved_metas(c.work) == %{@one => %{"day" => "2026-12-05", "starts_at" => "12:00"}}
        put_metas(c.work, nil)
      end
    end

    # 2. B changed entry 2 and saved. A's next event was sent from the form
    # A had before B's change replaced it, so it still holds entry 2's old
    # value: that is no change of A's.
    test "another editor's saved value stays when the page still had the one before", c do
      [shown_row | _] = put_metas(c.work, @metas)
      [saved_row | _] = rows = put_metas(c.work, put_in(@metas, [@two, "day"], "by B"))

      shown = Changeset.change(shown_row)
      replacing = Changeset.change(saved_row)
      mine = posted(saved_row, put_in(@metas, [@one, "day"], "by A"), c.user)

      {:behind, op, _now} = Ops.field_op(replacing, mine, saved_row.block.uid, Ops.note_behind(nil, shown, replacing))

      BlockFixtures.save_from_ops!(c.work, rows, apply!(Ops.from_entry_blocks(rows), op), c.user)

      assert saved_metas(c.work) == %{
               @one => %{"day" => "by A", "starts_at" => "09:00"},
               @two => %{"day" => "by B", "starts_at" => "10:00"}
             }
    end

    # 3. B changed `day`, the session restarted, A rejoined first and changed
    # `starts_at`; B rejoins with what it held. Each keeps its own field.
    test "a rejoin keeps the field another editor changed meanwhile", c do
      [intro | _] = rows = put_metas(c.work, @metas)
      base = Ops.from_entry_blocks(rows)

      by_b = metas_keystroke(intro, put_in(@metas, [@one, "day"], "by B"), c.user)
      by_a = metas_keystroke(intro, put_in(@metas, [@one, "starts_at"], "by A"), c.user)

      held = apply!(base, by_b)
      session = apply!(base, by_a)
      {state, []} = Ops.carry(held, base, session, lists: :merge, rows: base)

      BlockFixtures.save_from_ops!(c.work, rows, state, c.user)
      assert saved_metas(c.work)[@one] == %{"day" => "by B", "starts_at" => "by A"}
    end

    # 4. A takes entry 1 out of the selection, from a form that does not yet
    # show B's change to entry 2.
    test "an entry leaving the selection keeps another editor's change to an entry that remains", c do
      [intro | _] = rows = put_metas(c.work, @metas)

      by_b = metas_keystroke(intro, put_in(@metas, [@two, "day"], "by B"), c.user)
      left = metas_keystroke(intro, Map.delete(@metas, @one), c.user)

      base = Ops.from_entry_blocks(rows)

      for ops <- [[by_b, left], [left, by_b]] do
        BlockFixtures.save_from_ops!(c.work, rows, Enum.reduce(ops, base, &apply!(&2, &1)), c.user)
        assert saved_metas(c.work) == %{@two => %{"day" => "by B", "starts_at" => "10:00"}}
        put_metas(c.work, @metas)
      end
    end

    # A removal and another editor's value for the entry it removed: the
    # later one wins, and neither order fails to save or to show.
    test "a value set for an entry another editor removed: the order of the two decides", c do
      [intro | _] = rows = put_metas(c.work, @metas)

      left = metas_keystroke(intro, Map.delete(@metas, @one), c.user)
      by_b = metas_keystroke(intro, put_in(@metas, [@one, "day"], "by B"), c.user)

      base = Ops.from_entry_blocks(rows)

      removed_last = base |> apply!(by_b) |> apply!(left)
      {:ok, params} = Ops.materialize_root(removed_last, intro.block.uid)
      assert Changeset.apply_changes(Brando.Pages.Page.Blocks.changeset(intro, params, c.user.id, true)).block

      BlockFixtures.save_from_ops!(c.work, rows, removed_last, c.user)
      assert saved_metas(c.work) == Map.take(@metas, [@two])

      [intro | _] = rows = put_metas(c.work, @metas)
      set_last = rows |> Ops.from_entry_blocks() |> apply!(left) |> apply!(by_b)
      {:ok, params} = Ops.materialize_root(set_last, intro.block.uid)
      assert Changeset.apply_changes(Brando.Pages.Page.Blocks.changeset(intro, params, c.user.id, true)).block

      # the entry holds only what was set after the removal
      BlockFixtures.save_from_ops!(c.work, rows, set_last, c.user)
      assert saved_metas(c.work) == %{@one => %{"day" => "by B"}, @two => @metas[@two]}
    end

    # An editor takes an entry out and puts it back: its inputs are blank,
    # so nothing is sent until a value is typed. The stored values the
    # editor no longer saw do not come back with it.
    test "an entry put back in the selection holds only the values set since", c do
      [intro | _] = rows = put_metas(c.work, @metas)

      left = metas_keystroke(intro, Map.delete(@metas, @one), c.user)
      back = showing(intro, Map.delete(@metas, @one))
      day = metas_keystroke(back, Map.put(@metas, @one, %{"day" => "again", "starts_at" => ""}), c.user)
      starts = metas_keystroke(back, Map.put(@metas, @one, %{"day" => "", "starts_at" => "11:00"}), c.user)

      base = Ops.from_entry_blocks(rows)
      state = base |> apply!(left) |> apply!(day)
      {:ok, params} = Ops.materialize_root(state, intro.block.uid)
      cast = Brando.Pages.Page.Blocks.changeset(intro, params, c.user.id, true)
      assert Changeset.apply_changes(cast).block.identifier_metas == %{@one => %{"day" => "again"}, @two => @metas[@two]}

      # a later value in the entry is set beside it, also when carried
      # onto a session that holds the removal alone
      state = apply!(state, starts)
      {carried, []} = Ops.carry(state, base, apply!(base, left), lists: :merge, rows: base)

      for state <- [state, carried] do
        BlockFixtures.save_from_ops!(c.work, rows, state, c.user)

        assert saved_metas(c.work) == %{@one => %{"day" => "again", "starts_at" => "11:00"}, @two => @metas[@two]}
        put_metas(c.work, @metas)
      end
    end

    # B sets a first value for `day` and saves. A's next event comes from the
    # form A had before, which posts `day` blank: no change of A's, unless
    # `day` is the input A changed.
    test "a blank posted from the stale form keeps another editor's first value", c do
      [shown_row | _] = put_metas(c.work, %{@one => %{"starts_at" => "09:00"}})
      [saved_row | _] = rows = put_metas(c.work, %{@one => %{"day" => "Monday", "starts_at" => "09:00"}})

      shown = Changeset.change(shown_row)
      replacing = Changeset.change(saved_row)
      mine = posted(saved_row, %{@one => %{"day" => "", "starts_at" => "10:00"}}, c.user)
      target = &["entry_block", "block", "identifier_metas", @one, &1]

      behind = Ops.note_behind(nil, shown, replacing)

      for {field, saved} <- [{nil, "Monday"}, {"starts_at", "Monday"}, {"day", ""}] do
        op = replacing |> Ops.field_op(mine, saved_row.block.uid, behind, field && target.(field)) |> elem(1)
        BlockFixtures.save_from_ops!(c.work, rows, apply!(Ops.from_entry_blocks(rows), op), c.user)

        assert saved_metas(c.work) == %{@one => %{"day" => saved, "starts_at" => "10:00"}}
        put_metas(c.work, %{@one => %{"day" => "Monday", "starts_at" => "09:00"}})
      end
    end

    # A meta toggle posts "false" unchecked. A checks it; B, whose form has
    # no value for it, edits another field. B's "false" is no change.
    test "an untouched toggle keeps another editor's first check", c do
      [intro | _] = rows = rows(c.work)
      assert intro.block.identifier_metas == nil

      checked = metas_keystroke(intro, %{@one => %{"featured" => "true", "starts_at" => ""}}, c.user, {@one, "featured"})
      typed = metas_keystroke(intro, %{@one => %{"featured" => "false", "starts_at" => "12:00"}}, c.user)

      BlockFixtures.save_from_ops!(
        c.work,
        rows,
        rows |> Ops.from_entry_blocks() |> apply!(checked) |> apply!(typed),
        c.user
      )

      assert saved_metas(c.work) == %{@one => %{"featured" => "true", "starts_at" => "12:00"}}

      # unchecked on purpose, or "false" typed in a text field: the event's
      # target, a change
      put_metas(c.work, nil)
      unchecked = metas_keystroke(intro, %{@one => %{"featured" => "false"}}, c.user, {@one, "featured"})
      typed = metas_keystroke(intro, %{@one => %{"note" => "false"}}, c.user, {@one, "note"})

      BlockFixtures.save_from_ops!(
        c.work,
        rows,
        rows |> Ops.from_entry_blocks() |> apply!(unchecked) |> apply!(typed),
        c.user
      )

      assert saved_metas(c.work) == %{@one => %{"featured" => "false", "note" => "false"}}
    end

    # A child's update merges onto its diff, field by field; its whole metas
    # map is one value, and replaces the one it held.
    test "a whole update of a child replaces its metas", c do
      [_intro, multi] = rows = rows(c.work)
      alpha = hd(multi.block.children)

      params =
        alpha
        |> Changeset.change()
        |> Params.snapshot()
        |> Params.without_identity()
        |> Map.drop(["children", "refs", "vars", "table_rows"])
        |> Map.merge(%{"uid" => "metas-child", "identifier_metas" => @metas})

      update = Map.put(params, "identifier_metas", Map.take(@metas, [@two]))

      state =
        rows
        |> Ops.from_entry_blocks()
        |> apply!({:insert_child, multi.block.uid, "metas-child", :end, params})
        |> apply!({:update, "metas-child", update})

      BlockFixtures.save_from_ops!(c.work, rows, state, c.user)

      [_intro, multi] = rows(c.work)
      assert Enum.find(multi.block.children, &(&1.uid == "metas-child")).identifier_metas == Map.take(@metas, [@two])
    end

    # The datasource can use names reserved for row bookkeeping. The
    # restriction on passwords applies at every depth of a recovery copy.
    test "a recovery copy keeps arbitrary meta names except passwords", c do
      fields = %{
        "password" => "p",
        "updated_at" => "u",
        "inserted_at" => "i",
        "rendered_at" => "r",
        "rendered_x" => "x",
        "__x" => "_"
      }

      metas = %{@one => fields, "__entry" => %{"day" => "1"}}
      [intro | _] = rows = put_metas(c.work, metas)

      safe = update_in(metas, [@one], &Map.delete(&1, "password"))
      assert get_in(Params.snapshot(intro), ["block", "identifier_metas"]) == safe

      # a copy of a form that changed them, as the recovery capture takes it
      metas = metas |> put_in([@one, "password"], "q") |> put_in([@one, "updated_at"], "changed")
      safe = put_in(safe, [@one, "updated_at"], "changed")
      copy = intro |> posted(metas, c.user) |> Params.snapshot()
      assert get_in(copy, ["block", "identifier_metas"]) == safe
      # the block's own fields of those names are still left out
      refute Map.has_key?(copy["block"], "updated_at")
      refute Map.has_key?(copy["block"], "rendered_html")

      BlockFixtures.save_from_ops!(
        c.work,
        rows,
        apply!(Ops.from_entry_blocks(rows), {:update, intro.block.uid, copy}),
        c.user
      )

      assert saved_metas(c.work) == safe
    end

    test "a field that leaves an entry is removed, and the entry's others stay", c do
      [intro | _] = rows = put_metas(c.work, @metas)

      dropped = metas_keystroke(intro, Map.put(@metas, @one, %{"day" => "2026-12-01"}), c.user)
      by_b = metas_keystroke(intro, put_in(@metas, [@one, "day"], "by B"), c.user)

      state = rows |> Ops.from_entry_blocks() |> apply!(by_b) |> apply!(dropped)
      BlockFixtures.save_from_ops!(c.work, rows, state, c.user)

      assert saved_metas(c.work) == %{@one => %{"day" => "by B"}, @two => @metas[@two]}
    end

    # The block's own render artifacts are not fields; a meta field of the
    # same name is one like any other.
    test "a meta field named rendered_at is a field", c do
      metas = %{@one => %{"rendered_at" => "old", "rendered_html" => "old"}}
      [intro | _] = rows = put_metas(c.work, metas)

      op = metas_keystroke(intro, %{@one => %{"rendered_at" => "new", "rendered_html" => "new"}}, c.user)
      assert {:set_fields, _, [_, _], nil} = op

      BlockFixtures.save_from_ops!(c.work, rows, apply!(Ops.from_entry_blocks(rows), op), c.user)
      assert saved_metas(c.work) == %{@one => %{"rendered_at" => "new", "rendered_html" => "new"}}
    end

    # B adds an entry to the selection and fills a value for it, or takes one out. A's
    # next event comes from the form A had before.
    test "the values of an entry come and go with it in another editor's selection", c do
      [intro | _] = put_metas(c.work, nil)

      form = fn entries, metas ->
        chosen = for {_, id} <- entries, do: %Brando.Content.BlockIdentifier{identifier_id: id}

        block = %{
          intro.block
          | block_identifiers: chosen,
            identifier_metas: Map.take(metas, Enum.map(entries, &elem(&1, 0)))
        }

        Changeset.change(%{intro | block: block})
      end

      [first, second] = [{@one, 1}, {@two, 2}]
      by_a = put_in(@metas, [@one, "day"], "by A")

      for {shown, now} <- [{[first], [first, second]}, {[first, second], [first]}] do
        behind = Ops.note_behind(nil, form.(shown, @metas), form.(now, @metas))

        assert {:behind, {:set_field, _, [_, {:merge, _}, @one, "day"], "by A", nil}, _now} =
                 Ops.field_op(form.(now, @metas), form.(shown, by_a), "b", behind, ["entry_block", "block", "description"])

        # The editor takes it out themselves
        assert {:ok, {:set_fields, _, [_, _], nil}} =
                 Ops.field_op(
                   form.([first, second], @metas),
                   form.([first], @metas),
                   "b",
                   behind,
                   ~w(entry_block block drop_block_identifier_ids)
                 )
      end
    end

    # A recovery copy, a revision's working copy, or a form that cannot be
    # compared sends the block whole: its metas replace the stored ones, and
    # a value changed after it is set in them.
    test "a whole update replaces the stored metas, and a later edit is set in them", c do
      [intro | _] = rows = put_metas(c.work, @metas)

      copy = Map.take(@metas, [@two])
      params = intro |> posted(copy, c.user) |> Params.snapshot()
      by_b = metas_keystroke(intro, put_in(@metas, [@two, "day"], "by B"), c.user)

      state = rows |> Ops.from_entry_blocks() |> apply!({:update, intro.block.uid, params}) |> apply!(by_b)
      BlockFixtures.save_from_ops!(c.work, rows, state, c.user)

      assert saved_metas(c.work) == %{@two => %{"day" => "by B", "starts_at" => "10:00"}}
    end
  end
end
