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

  @doc "The setup: `ann` and `bob`, their views `a` and `b`, and the `article`."
  def two_editors(%{current_user: ann, conn: conn}) do
    c = ProposalFixtures.context()
    bob = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    article = Repo.insert!(%Article{title: "Blocks", slug: "blocks", language: :en, status: :draft, creator_id: ann.id})
    for {uid, n} <- Enum.with_index(~w(one two three)), do: insert_block!(c, article, uid, n)
    bob_conn = log_in_user(Phoenix.ConnTest.build_conn(), bob)

    Map.merge(c, %{
      ann: ann,
      bob: bob,
      bob_conn: bob_conn,
      article: article,
      a: open(conn, article),
      b: open(bob_conn, article)
    })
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

  def open(conn, article) do
    {view, _html} = live_form(conn, "/admin/articles/update/#{article.id}", "article_form")
    await_selector(view, "[data-block-uid]")
    view
  end

  @doc "The saved blocks: uid, description and text."
  def stored(article) do
    for %{block: block} <- EditSession.saved_rows(Article, article.id).blocks,
        do: {block.uid, block.description, Map.get(hd(block.refs).data.data, :text)}
  end

  @doc "The blocks' state in the entry's edit session."
  def state(article) do
    {:ok, %{state: state}} = EditSession.fetch(EditSession.whereis(EditSession.ref_for(article)), :blocks)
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

  @doc "A save, that keeps the form open unless `stay` is false."
  def save(view, stay \\ true) do
    push_save(view, "article_form", %{"stay" => stay})
    assert_push_event(view, "b:submit", %{token: token}, 5_000)
    push_save(view, "article_form", %{"token" => token})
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
  def after_save(view, fun) do
    cid = cid_of(view, "#article_form-el")

    :sys.replace_state(view.pid, fn state ->
      update_in(state.components, fn {components, ids, next} ->
        {module, id, assigns, private, fingerprints} = components[cid]
        assigns = put_in(assigns.form_blueprint.after_save, fun)
        {Map.put(components, cid, {module, id, assigns, private, fingerprints}), ids, next}
      end)
    end)
  end

  @doc "What the block field is told, as its own buttons tell it."
  def blocks(view, message), do: Phoenix.LiveView.send_update(view.pid, BlockField, [{:id, @blocks} | message])

  @doc "A recovery copy, as the form's hook takes one."
  def capture(view) do
    main = view |> render() |> form_params("#article_form_form") |> Plug.Conn.Query.encode()

    view
    |> with_target(cid_of(view, "#article_form-el"))
    |> render_hook("draft_capture", %{
      "main" => main,
      "blocks" => %{},
      "generation" => System.unique_integer([:positive]),
      "request_id" => 1
    })

    assert_push_event(view, "b:draft-saved", %{}, 5_000)
    settle(view)
  end

  def copies(article, user), do: Brando.Drafts.list(Brando.Drafts.identity(Article, article.id, user.id))

  @doc "The article as it is stored now, as a revision."
  def revision!(article, user) do
    entry = Article |> Repo.get!(article.id) |> Repo.preload(Brando.Blueprint.preloads_for(Article))
    {:ok, revision} = Brando.Revisions.create_revision(entry, user, false)
    revision.revision
  end

  @doc "Loads a revision as a working copy, from the revisions drawer."
  def load_revision(view, number) do
    drawer(view, "select_revision", %{"revision" => number})
    await(fn -> render(view) =~ ~r/draft-save-state" data-state="(dirty|saving|saved)"/ end)
    settle(view)
  end

  def drawer(view, event, params),
    do: view |> with_target(cid_of(view, "#article_form-revisions-drawer-tab-activity")) |> render_hook(event, params)
end
