defmodule BrandoAdmin.BlockSettlementTest do
  # A save settles a change to a block when the write asked for it, the site's
  # context returned it and the entry still has it once its callbacks have run.
  # Whatever fails one of the three is still its author's unsaved work, in every
  # editor's form. Two editors in an article whose context a test decides.
  # Grouped, one at a time: ProposalFixtures' module saves broadcast to every
  # open form
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1, set: 4, shown_text: 2, type: 3]

  alias Brando.Content.Block
  alias Brando.EditSession
  alias Brando.ProposalFixtures, as: Fixtures
  alias Brando.SyncTest.Article
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias Ecto.Changeset

  @description ["entry_block", "block", "description"]

  setup %{current_user: ann, conn: conn} do
    c = Fixtures.context()
    bob = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    article = Repo.insert!(%Article{title: "Blocks", slug: "blocks", language: :en, status: :draft, creator_id: ann.id})
    for {uid, n} <- Enum.with_index(~w(one two three)), do: insert_block!(c, article, uid, n)

    a = open(conn, article)
    b = open(log_in_user(Phoenix.ConnTest.build_conn(), bob), article)
    Map.merge(c, %{ann: ann, bob: bob, article: article, a: a, b: b})
  end

  defp insert_block!(c, article, uid, sequence) do
    params = %{
      "uid" => uid,
      "type" => "module",
      "module_id" => c.text_module.id,
      "creator_id" => c.user.id,
      "source" => to_string(Article.Blocks),
      "refs" => [%{"uid" => uid <> "-ref", "name" => "body", "data" => text("<p>#{uid}</p>")}]
    }

    block = %Block{} |> Block.recursive_block_changeset(params, c.user) |> Repo.insert!()
    Repo.insert!(%Article.Blocks{entry_id: article.id, block_id: block.id, sequence: sequence})
  end

  defp text(text), do: %{"type" => "text", "data" => %{"text" => text}}

  defp open(conn, article) do
    {view, _html} = live_form(conn, "/admin/articles/update/#{article.id}", "article_form")
    await_selector(view, "[data-block-uid]")
    view
  end

  defp stored(article) do
    for %{block: block} <- EditSession.saved_rows(Article, article.id).blocks,
        do: {block.uid, block.description, Map.get(hd(block.refs).data.data, :text)}
  end

  defp state(article) do
    {:ok, %{state: state}} = EditSession.fetch(EditSession.whereis(EditSession.ref_for(article)), :blocks)
    state
  end

  # Who has unsaved work in a block
  defp unsaved(article, uid), do: article |> state() |> Ops.marks(uid) |> Authors.accounts() |> Enum.sort()

  defp description(view, uid),
    do: view |> render() |> form_params("#entry_block_form-#{uid}") |> get_in(@description)

  defp save(view, stay \\ true) do
    push_save(view, "article_form", %{"stay" => stay})
    assert_push_event(view, "b:submit", %{token: token}, 5_000)
    push_save(view, "article_form", %{"token" => token})
    if stay, do: settle(view)
  end

  # What the site's `update_article` does to the entry blocks it is given
  defp in_context(view, fun) do
    :sys.replace_state(view.pid, fn state ->
      Process.put({Brando.SyncTest, :prepare_update}, fn changeset ->
        update_in(changeset.changes[:entry_blocks], &(&1 && fun.(&1)))
      end)

      state
    end)
  end

  # A change to the block `uid` alone
  defp in_block(entry_blocks, uid, fun) do
    Enum.map(entry_blocks, fn entry_block ->
      if Changeset.get_field(entry_block, :block).uid == uid and is_map_key(entry_block.changes, :block),
        do: update_in(entry_block.changes.block, fun),
        else: entry_block
    end)
  end

  defp after_save(view, fun) do
    cid = cid_of(view, "#article_form-el")

    :sys.replace_state(view.pid, fn state ->
      update_in(state.components, fn {components, ids, next} ->
        {module, id, assigns, private, fingerprints} = components[cid]
        assigns = put_in(assigns.form_blueprint.after_save, fun)
        {Map.put(components, cid, {module, id, assigns, private, fingerprints}), ids, next}
      end)
    end)
  end

  test "a save that stores everything leaves nothing pending", c do
    type(c.a, "one", "<p>One by Ann</p>")
    set(c.b, "two", @description, "Two by Bob")
    save(c.a)

    assert stored(c.article) == [
             {"one", nil, "<p>One by Ann</p>"},
             {"two", "Two by Bob", "<p>two</p>"},
             {"three", nil, "<p>three</p>"}
           ]

    assert %{authors: authors, diffs: diffs} = state(c.article)
    assert {authors, diffs} == {%{}, %{}}
  end

  test "a field the site's code drops stays its author's unsaved work, and the next save stores it", c do
    type(c.a, "one", "<p>One by Ann</p>")
    set(c.b, "one", @description, "Described by Bob")
    await(fn -> description(c.a, "one") == "Described by Bob" end)
    in_context(c.a, &in_block(&1, "one", fn block -> Changeset.delete_change(block, :description) end))
    save(c.a)

    assert hd(stored(c.article)) == {"one", nil, "<p>One by Ann</p>"}
    assert unsaved(c.article, "one") == [c.bob.id]
    for view <- [c.a, c.b], do: await(fn -> description(view, "one") == "Described by Bob" end)

    save(c.a)
    assert hd(stored(c.article)) == {"one", "Described by Bob", "<p>One by Ann</p>"}
    assert unsaved(c.article, "one") == []
  end

  test "text in a ref the site's code drops keeps the ref's other settings as they are stored", c do
    type(c.a, "one", "<p>One by Ann</p>")

    in_context(c.a, fn blocks ->
      in_block(blocks, "one", fn block -> Changeset.delete_change(block, :refs) end)
    end)

    # something else in the same ref is stored meanwhile
    after_save(c.a, fn article, _user ->
      [%{block: %{refs: [ref]}} | _] = EditSession.saved_rows(Article, article.id).blocks
      ref |> Changeset.change(description: "Kept") |> Repo.update!()
    end)

    save(c.a)
    assert unsaved(c.article, "one") == [c.ann.id]
    for view <- [c.a, c.b], do: await(fn -> shown_text(view, "one") == "<p>One by Ann</p>" end)

    save(c.b)
    assert hd(stored(c.article)) == {"one", nil, "<p>One by Ann</p>"}
    assert hd(hd(EditSession.saved_rows(Article, c.article.id).blocks).block.refs).description == "Kept"
    assert state(c.article).diffs == %{}
  end

  test "a value the site's code makes another settles it", c do
    set(c.a, "one", @description, "described by ann")

    in_context(
      c.a,
      &in_block(&1, "one", fn block -> Changeset.update_change(block, :description, fn d -> String.upcase(d) end) end)
    )

    save(c.a)

    assert hd(stored(c.article)) == {"one", "DESCRIBED BY ANN", "<p>one</p>"}
    assert unsaved(c.article, "one") == []
    for view <- [c.a, c.b], do: await(fn -> description(view, "one") == "DESCRIBED BY ANN" end)
  end

  test "a value a callback replaces after the write is unsaved again", c do
    set(c.a, "one", @description, "Described by Ann")

    after_save(c.a, fn _article, _user ->
      Block |> Repo.get_by!(uid: "one") |> Changeset.change(description: "Replaced") |> Repo.update!()
    end)

    save(c.a)
    assert unsaved(c.article, "one") == [c.ann.id]
    for view <- [c.a, c.b], do: await(fn -> description(view, "one") == "Described by Ann" end)
  end

  test "a new block the site's code leaves out stays new, with everybody's work in it", c do
    Phoenix.LiveView.send_update(c.a.pid, BrandoAdmin.Components.Form.BlockField,
      id: "article_form-blocks-blocks",
      event: "insert_block",
      sequence: 1,
      module_id: c.text_module.id
    )

    await(fn -> length(state(c.article).order) == 4 end)
    [_, uid | _] = state(c.article).order
    await(fn -> has_element?(c.b, "#entry_block_form-#{uid}") end)
    type(c.b, uid, "<p>New by Bob</p>")
    await(fn -> shown_text(c.a, uid) == "<p>New by Bob</p>" end)

    in_context(c.a, fn blocks -> Enum.reject(blocks, &(Changeset.get_field(&1, :block).uid == uid)) end)
    save(c.a)
    assert Enum.map(stored(c.article), &elem(&1, 0)) == ~w(one two three)
    assert %{order: ["one", ^uid, "two", "three"], statuses: %{^uid => :inserted}} = state(c.article)
    assert unsaved(c.article, uid) == Enum.sort([c.ann.id, c.bob.id])

    save(c.b)
    assert [{"one", _, _}, {^uid, _, "<p>New by Bob</p>"}, _, _] = stored(c.article)
    assert state(c.article).authors == %{}
  end

  test "a removal and a new order the site's code ignores are still to be saved", c do
    Phoenix.LiveView.send_update(c.a.pid, BrandoAdmin.Components.Form.BlockField,
      id: "article_form-blocks-blocks",
      event: "delete_block",
      uid: "one"
    )

    target = with_target(c.b, cid_of(c.b, "#article_form-blocks-blocks-wrapper"))
    await(fn -> state(c.article).order == ["two", "three"] end)
    await(fn -> not has_element?(c.b, "#entry_block_form-one") end)
    render_hook(target, "reposition", %{"uid" => "three", "old" => 1, "new" => 0})
    await(fn -> state(c.article).order == ["three", "two"] end)

    :sys.replace_state(c.a.pid, fn state ->
      Process.put({Brando.SyncTest, :prepare_update}, &%{&1 | changes: Map.delete(&1.changes, :entry_blocks)})
      state
    end)

    save(c.a)
    assert Enum.map(stored(c.article), &elem(&1, 0)) == ~w(one two three)
    assert %{order: ["three", "two"], deleted: ["one"]} = state = state(c.article)
    assert Ops.marks(state, "one").removed |> hd() |> Map.get(:author_id) == c.ann.id
    assert Ops.marks(state, "three").place |> hd() |> Map.get(:author_id) == c.bob.id

    save(c.b)
    assert Enum.map(stored(c.article), &elem(&1, 0)) == ~w(three two)
    assert %{authors: authors, deleted: []} = state(c.article)
    assert authors == %{}
  end

  # Markup is a superuser's to change. A save by anyone else writes the block
  # with the markup it had, and must not take the change for saved.
  test "markup an editor may not save stays the superuser's unsaved work", %{article: article} = c do
    icon =
      Fixtures.module!(c.user, "Icon", "{% ref refs.icon %}",
        refs: [Fixtures.ref("icon", %{type: "svg", data: %{code: "<svg><!-- module --></svg>"}})]
      )

    ref = %{"uid" => "icon-ref", "name" => "icon", "data" => %{"type" => "svg", "data" => %{"code" => "<svg></svg>"}}}

    params = %{
      "uid" => "icon",
      "type" => "module",
      "module_id" => icon.id,
      "source" => to_string(Article.Blocks),
      "refs" => [ref]
    }

    block = %Block{} |> Block.recursive_block_changeset(params, c.ann) |> Repo.insert!()
    Repo.insert!(%Article.Blocks{entry_id: article.id, block_id: block.id, sequence: 3})
    EditSession.sync_saved(article)
    editor = Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})
    d = open(log_in_user(Phoenix.ConnTest.build_conn(), editor), article)
    code = ["entry_block", "block", "refs", "0", "data", "data", "code"]
    stored = fn -> hd(List.last(EditSession.saved_rows(Article, article.id).blocks).block.refs).data.data.code end

    await(fn -> has_element?(c.a, "#entry_block_form-icon") end)
    set(c.a, "icon", code, "<svg><path/></svg>")
    await(fn -> unsaved(article, "icon") == [c.ann.id] end)
    set(d, "one", @description, "By an editor")
    save(d)
    assert hd(stored(article)) == {"one", "By an editor", "<p>one</p>"}
    assert stored.() == "<svg></svg>"
    assert unsaved(article, "icon") == [c.ann.id]
    assert unsaved(article, "one") == []

    save(c.a)
    assert stored.() == "<svg><path/></svg>"
    assert unsaved(article, "icon") == []
  end

  # What is typed while the save runs is on top of what it left
  test "a change made during a save goes over the one the save dropped", c do
    set(c.a, "one", @description, "First")
    test = self()

    in_context(c.a, fn blocks ->
      set(c.b, "two", @description, "By Bob meanwhile")
      send(test, :written)
      in_block(blocks, "one", &Changeset.delete_change(&1, :description))
    end)

    save(c.a)
    assert_received :written
    assert unsaved(c.article, "one") == [c.ann.id]
    assert unsaved(c.article, "two") == [c.bob.id]
    set(c.b, "one", @description, "Over it")
    await(fn -> description(c.a, "one") == "Over it" end)
    assert unsaved(c.article, "one") == [c.bob.id]
  end
end
