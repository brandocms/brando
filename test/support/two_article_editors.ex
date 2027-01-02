defmodule Brando.TwoArticleEditors do
  @moduledoc """
  Two editors, Ann and Bob, in one article with three text blocks (`one`, `two`
  and `three`), through real LiveViews. The article's context does to a save
  what a test tells it (`in_context/2`), as a site's own can.
  """

  import Brando.EditSessionEditors, only: [await: 1]
  import Brando.LiveCase
  import Brando.Test, only: [await_selector: 2, log_in_user: 2]
  import ExUnit.Assertions
  import Phoenix.ConnTest, only: [get: 2]
  import Phoenix.LiveViewTest

  alias Brando.Content.Block
  alias Brando.EditSession
  alias Brando.Factory
  alias Brando.ProposalFixtures
  alias Brando.Repo
  alias Brando.SyncTest.Article
  alias BrandoAdmin.Components.Form.BlockField
  alias BrandoAdmin.Components.Form.BlockField.Authors
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias Ecto.Changeset

  @endpoint Brando.endpoint()
  @blocks "article_form-blocks-blocks"
  @description ["entry_block", "block", "description"]
  @item_text ["child_block", "refs", "0", "data", "data", "text"]

  @doc """
  The setup: `ann` and `bob`, their views `a` and `b`, and the `article`. A test
  with the tag `notes: true` has a second block field, `notes`, with the block
  `note`, and the form that shows both. With `mode: :groups` the two are
  superusers by their group.
  """
  def two_editors(%{current_user: ann, conn: conn} = tags) do
    c = ProposalFixtures.context()
    bob = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    article = Repo.insert!(%Article{title: "Blocks", slug: "blocks", language: :en, status: :draft, creator_id: ann.id})
    for {uid, n} <- Enum.with_index(~w(one two three)), do: insert_root!(c, article, n, block(uid, c.text_module, "body"))
    if tags[:notes], do: insert_root!(c, article, 0, block("note", c.text_module, "body"), Article.Notes)
    form = if tags[:notes], do: "/notes", else: ""

    if tags[:mode] == :groups do
      Brando.Test.Support.put_test_env(:authorization_mode, :groups)
      {:ok, _} = Brando.Authorization.Migration.run()
    end

    bob_conn = log_in_user(Phoenix.ConnTest.build_conn(), bob)

    Map.merge(c, %{
      ann: ann,
      bob: bob,
      bob_conn: bob_conn,
      article: article,
      a: open(conn, article, form),
      b: open(bob_conn, article, form)
    })
  end

  defp insert_root!(c, article, sequence, params, join \\ Article.Blocks) do
    params = Map.put(params, "source", to_string(join))
    block = %Block{} |> Block.recursive_block_changeset(params, c.user) |> Repo.insert!()
    Repo.insert!(struct!(join, entry_id: article.id, block_id: block.id, sequence: sequence))
    block
  end

  # A block with one text, in the ref `ref` of its module
  defp block(uid, module, ref, extra \\ %{}) do
    Map.merge(
      %{
        "uid" => uid,
        "type" => "module",
        "module_id" => module.id,
        "source" => to_string(Article.Blocks),
        "refs" => [%{"uid" => uid <> "-ref", "name" => ref, "data" => text("<p>#{uid}</p>")}]
      },
      extra
    )
  end

  defp text(text), do: %{"type" => "text", "data" => %{"text" => text}}

  @doc "Adds the root `params` to the article, seen in both views."
  def add_root!(c, params) do
    insert_root!(c, c.article, 3, params)
    show_root(c, params["uid"])
  end

  defp show_root(c, uid) do
    EditSession.sync_saved(c.article)
    for view <- [c.a, c.b], do: await(fn -> has_element?(view, "#entry_block_form-#{uid}") end)
  end

  @doc """
  Adds the root `photos` to the article, with two image variables of one key.
  Gives the images there are to pick.
  """
  def two_photos(c) do
    photos = for label <- ~w(First Second), do: %{"type" => "image", "key" => "photo", "label" => label}
    named = for photo <- photos, do: %{photo | "key" => photo["label"]}

    module =
      c.user |> ProposalFixtures.module!("Photos", "{{ photo }}", vars: named) |> ProposalFixtures.one_key!("photo")

    vars = for {photo, n} <- Enum.with_index(photos), do: Map.put(photo, "sequence", n)
    params = %{"uid" => "photos", "type" => "module", "module_id" => module.id, "vars" => vars}
    c |> insert_root!(c.article, 3, params) |> ProposalFixtures.one_key!("photo")
    show_root(c, "photos")
    for _ <- 1..2, do: Factory.insert(:image, creator_id: c.user.id, status: :processed).id
  end

  @doc "Picks an image for the variable at `index` of a block."
  def pick_photo(view, uid, index, image),
    do: Brando.EditSessionEditors.set(view, uid, photo_path(index), to_string(image))

  defp photo_path(index), do: ["entry_block", "block", "vars", to_string(index), "image_id"]

  @doc "The images a view shows in the two variables of `two_photos/1`."
  def shown_photos(view, uid \\ "photos") do
    params = view |> render() |> form_params("#entry_block_form-#{uid}")
    for index <- 0..1, id = get_in(params, photo_path(index)), do: if(id != "", do: String.to_integer(id))
  end

  @doc "The images that are stored in them."
  def stored_photos(article, uid \\ "photos") do
    rows = EditSession.saved_rows(Article, article.id).blocks
    for %{block: %{uid: ^uid, vars: vars}} <- rows, var <- vars, do: var.image_id
  end

  @doc """
  Adds two rows to the article, `left` with the blocks `x` and `y` and `right`
  with `z`, that take each other's blocks. Gives their modules too.
  """
  def two_rows(%{article: article} = c) do
    row = ProposalFixtures.module!(c.user, "Row", "<section>{{ content }}</section>", multi: true)
    refs = [ProposalFixtures.ref("body", %{type: "text", data: %{text: ""}})]
    item = ProposalFixtures.module!(c.user, "Item", "{% ref refs.body %}", parent_id: row.id, refs: refs)

    for {{uid, children}, n} <- Enum.with_index([{"left", ~w(x y)}, {"right", ~w(z)}], 3) do
      children = for {child, n} <- Enum.with_index(children), do: item(child, item, n)
      insert_root!(c, article, n, block(uid, row, "body", %{"multi" => true, "refs" => [], "children" => children}))
    end

    EditSession.sync_saved(article)
    for view <- [c.a, c.b], do: await(fn -> has_element?(view, "#child_block_form-z") end)
    Map.merge(c, %{row: row, item: item})
  end

  defp item(uid, module, sequence),
    do: block(uid, module, "body", %{"type" => "module_entry", "sequence" => sequence})

  def open(conn, article, form \\ "") do
    {view, _html} = live_form(conn, "/admin/articles/update/#{article.id}#{form}", "article_form")
    await_selector(view, "[data-block-uid]")
    view
  end

  @doc "The saved blocks: uid, description and text."
  def stored(article, field \\ :blocks) do
    for %{block: block} <- EditSession.saved_rows(Article, article.id)[field],
        do: {block.uid, block.description, block.refs |> List.first() |> then(&(&1 && Map.get(&1.data.data, :text)))}
  end

  @doc "The saved blocks of the rows: each row's, with their texts."
  def stored_rows(article) do
    for %{block: %{multi: true} = block} <- EditSession.saved_rows(Article, article.id).blocks,
        do: {block.uid, for(%{uid: uid, refs: refs} <- block.children, do: {uid, texts(refs)})}
  end

  defp texts(refs), do: Enum.map_join(refs, & &1.data.data.text)

  @doc "The blocks a view shows in a row, with their texts."
  def shown_row(view, row) do
    html = render(view)

    ~r/<div[^>]+id="child-([^"]+)"[^>]+data-parent_uid="#{row}"/
    |> Regex.scan(html, capture: :all_but_first)
    |> List.flatten()
    |> Enum.map(&{&1, html |> form_params("#child_block_form-#{&1}") |> get_in(@item_text)})
  end

  def type_item(view, uid, text) do
    form = "#child_block_form-#{uid}"
    params = view |> render() |> form_params(form) |> put_in(@item_text, text) |> Map.put("_target", @item_text)
    view |> element(form) |> render_change(params)
  end

  @doc "A block dragged from place `old` in one row to place `new` in another, as the browser sends it."
  def drag(view, uid, {from, old}, {to, new}) do
    view
    |> with_target(cid_of(view, ~s(.block-children[data-parent-uid="#{from}"])))
    |> render_hook("reposition", %{
      "uid" => uid,
      "parent_uid" => from,
      "old" => old,
      "new" => new,
      "from" => %{"parentUid" => from},
      "to" => %{"parentUid" => to}
    })

    render(view)
  end

  @doc "The blocks' state in the entry's edit session."
  def state(article, field \\ :blocks) do
    {:ok, %{state: state}} = EditSession.fetch(EditSession.whereis(EditSession.ref_for(article)), field)
    state
  end

  @doc "The accounts with unsaved work in a block."
  def unsaved(article, uid), do: article |> state() |> Ops.marks(uid) |> Authors.accounts() |> Enum.sort()

  def description(view, uid),
    do: view |> render() |> form_params("#entry_block_form-#{uid}") |> get_in(@description)

  def describe(view, uid, text), do: Brando.EditSessionEditors.set(view, uid, @description, text)

  def title(view), do: view |> render() |> form_params("#article_form_form") |> get_in(~w(article title))

  def type_title(view, title) do
    params = view |> render() |> form_params("#article_form_form") |> put_in(~w(article title), title)
    view |> element("#article_form_form") |> render_change(Map.put(params, "_target", ~w(article title)))
  end

  @doc "The titles unsaved in the entry's session."
  def unsaved_title(article) do
    case EditSession.text(EditSession.whereis(EditSession.ref_for(article)), :operations) do
      %{title: %{pending?: true, value: title}} -> title
      _ -> nil
    end
  end

  @doc "A save, that keeps the form open unless `stay` is false. `edit` makes the form what the page has."
  def save(view, stay \\ true, edit \\ &Function.identity/1) do
    push_save(view, "article_form", %{"stay" => stay}, edit)
    assert_push_event(view, "b:submit", %{token: token}, 5_000)
    push_save(view, "article_form", %{"token" => token}, edit)
    if stay, do: settle(view)
  end

  @doc "What the article's context does to the entry blocks of the view's next save."
  def in_context(view, fun),
    do: in_update(view, fn changeset -> update_in(changeset.changes[:entry_blocks], &(&1 && fun.(&1))) end)

  @doc "What the article's context does to the changeset of the view's next save."
  def in_update(view, fun) do
    :sys.replace_state(view.pid, fn state ->
      Process.put({Brando.SyncTest, :prepare_update}, fun)
      state
    end)
  end

  @doc "What the article's context gives back of the article after the view's next save."
  def giving_back(view, fun) do
    :sys.replace_state(view.pid, fn state ->
      Process.put({Brando.SyncTest, :give_back}, fun)
      state
    end)
  end

  @doc "`entry_blocks`, changesets, without the changes to `fields` of the block `uid`."
  def without(entry_blocks, uid, fields),
    do: in_block(entry_blocks, uid, &Enum.reduce(fields, &1, fn f, b -> Changeset.delete_change(b, f) end))

  @doc "`entry_blocks`, changesets, with `fun` applied to the changes of the block `uid`."
  def in_block(entry_blocks, uid, fun) do
    Enum.map(entry_blocks, fn entry_block ->
      if Changeset.get_field(entry_block, :block).uid == uid and is_map_key(entry_block.changes, :block),
        do: update_in(entry_block.changes.block, fun),
        else: entry_block
    end)
  end

  @doc "The form's `after_save` callback."
  def after_save(view, fun), do: in_form(view, &put_in(&1.form_blueprint.after_save, fun))

  @doc "Changes the assigns of the view's form."
  def in_form(view, fun, id \\ "article_form") do
    cid = cid_of(view, "##{id}-el")

    :sys.replace_state(view.pid, fn state ->
      update_in(state.components, fn {components, ids, next} ->
        {module, id, assigns, private, fingerprints} = components[cid]
        {Map.put(components, cid, {module, id, fun.(assigns), private, fingerprints}), ids, next}
      end)
    end)
  end

  @doc "What the block field is told, as its own buttons tell it."
  def blocks(view, message), do: Phoenix.LiveView.send_update(view.pid, BlockField, [{:id, @blocks} | message])

  @doc "The article as it is stored now, as a revision."
  def revision!(article, user) do
    entry = Article |> Repo.get!(article.id) |> Repo.preload(Brando.Blueprint.preloads_for(Article))
    {:ok, revision} = Brando.Revisions.create_revision(entry, user, false)
    revision.revision
  end

  @doc "What the address of `view` has after the entry's, for `open/3`: which working copy it shows."
  def address(view) do
    {components, _ids, _next} = :sys.get_state(view.pid).components
    %{copy: copy} = components |> Map.fetch!(cid_of(view, "#article_form-el")) |> elem(2)
    if copy, do: "?revision=#{copy.revision}&copy=#{copy.id}", else: ""
  end

  def drawer(view, event, params),
    do: view |> with_target(cid_of(view, "#article_form-revisions-drawer-tab-activity")) |> render_hook(event, params)
end
