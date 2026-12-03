defmodule BrandoAdmin.LockedRowsTest do
  # A locked input in a subform's row is kept at save as a top-level one is:
  # a value the browser sends for it is not written. The article's
  # `:locked_rows` form locks `link`, `uid` (a slug from `label`) and `cover`
  # in its `has_many` items, and `credit` in its `embeds_many` quotes;
  # `:superuser_rows` locks `link` and `credit` for anyone but a superuser;
  # `:transformer_locked_items` locks `link` in a transformer's rows. Each
  # save is the browser's, crafted: a first `save_form` collects, the second
  # writes.
  # Grouped, one at a time: the groups mode takes the authorization lock
  # (Brando.Authorization.Groups.lock!/0)
  use Brando.LiveCase, async: true, group: :shared_locks

  @moduletag :capture_log

  import Ecto.Query, only: [from: 2]

  alias Brando.Authorization.{Boundary, Group, Membership, Migration}
  alias Brando.SyncTest
  alias Brando.SyncTest.Article
  alias Brando.SyncTest.ArticleItem
  alias Brando.Test.Users
  alias BrandoAdmin.Components.Form
  alias BrandoAdmin.Components.Form.Transformer

  @form "#article_form_form"
  @groups ~w(brando.admin.access brando.synctest_articles.read brando.synctest_articles.update
             brando.synctest_articles.publish)

  defp article(user) do
    stored = Factory.insert(:image, creator: user, config_target: "image:Brando.SyncTest.ArticleItem:cover")

    {:ok, article} =
      SyncTest.create_article(
        %{
          title: "Rows",
          slug: "rows",
          language: "en",
          status: "published",
          items: [
            %{label: "A", link: "https://a.example", uid: "uid-a", cover_id: stored.id, sequence: 0},
            %{label: "B", link: "https://b.example", uid: "uid-b", sequence: 1}
          ],
          quotes: [%{text: "One", credit: "First"}, %{text: "Two", credit: "Second"}]
        },
        user
      )

    %{article: article, stored_image: stored}
  end

  defp open(user, article, form) do
    tab = %{"brando_tab" => "rows", "brando_tab_seq" => System.unique_integer([:monotonic, :positive])}

    {view, _} =
      Phoenix.ConnTest.build_conn()
      |> log_in_user(user)
      |> put_connect_params(tab)
      |> live_form("/admin/articles/update/#{article.id}/#{form}", "article_form")

    await(fn -> form_assigns(view).tab_editing? end)
    view
  end

  defp form_assigns(view) do
    {:ok, components} = Phoenix.LiveView.Debug.live_components(view.pid)
    Enum.find(components, &(&1.module == Form and &1.id == "article_form")).assigns
  end

  defp await(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("never came true")
      true -> Process.sleep(20) && await(fun, tries - 1)
    end
  end

  defp form_target(view), do: with_target(view, cid_of(view, "#article_form-el"))

  # The form's params as the browser has them, with `changes` (paths under
  # `article`) put in
  defp browser_form(view, changes) do
    view
    |> render()
    |> form_params(@form)
    |> then(&Enum.reduce(changes, &1, fn change, acc -> change_param(acc, change) end))
    |> Plug.Conn.Query.encode()
  end

  # A disabled input sends nothing
  defp change_param(params, {path, :unsent}), do: params |> pop_in(["article" | path]) |> elem(1)
  defp change_param(params, {path, value}), do: put_in(params, ["article" | path], value)

  # "Save and continue editing", as the browser sends it
  defp save(view, changes) do
    view |> form_target() |> render_hook("save_form", %{"form" => browser_form(view, changes), "stay" => true})
    assert_push_event(view, "b:submit", %{token: token}, 5_000)
    view |> form_target() |> render_hook("save_form", %{"form" => browser_form(view, changes), "token" => token})
    settle(view)
  end

  defp items(article) do
    Repo.all(
      from i in ArticleItem,
        where: i.article_id == ^article.id,
        order_by: i.sequence,
        select: {i.label, i.link, i.uid, i.cover_id}
    )
  end

  defp quotes(article), do: for(q <- Repo.get!(Article, article.id).quotes, do: {q.text, q.credit})

  defp saved_title(article), do: Repo.get!(Article, article.id).title

  defp add_row(view, field) do
    view
    |> with_target(
      cid_of(view, ~s(input[name="article[#{field}][0][#{if field == "items", do: "label", else: "text"}]"]))
    )
    |> render_click("add_subentry", %{})
  end

  describe "a locked input in a row, for everyone" do
    setup %{current_user: user} do
      other = Factory.insert(:image, creator: user, config_target: "image:Brando.SyncTest.ArticleItem:cover")
      user |> article() |> Map.put(:other_image, other)
    end

    test "keeps its stored value next to an edit of its row's other field", ctx do
      view = open(ctx.current_user, ctx.article, "locked_rows")

      save(view, [
        {["items", "0", "label"], "A, edited"},
        {["items", "0", "link"], "https://crafted.example"},
        {["items", "0", "uid"], "crafted"},
        {["items", "0", "cover_id"], to_string(ctx.other_image.id)},
        {["quotes", "0", "text"], "One, edited"},
        {["quotes", "0", "credit"], "Crafted"}
      ])

      assert items(ctx.article) == [
               {"A, edited", "https://a.example", "uid-a", ctx.stored_image.id},
               {"B", "https://b.example", "uid-b", nil}
             ]

      assert quotes(ctx.article) == [{"One, edited", "First"}, {"Two", "Second"}]
    end

    test "stays with its row when the rows are reordered and edited", ctx do
      view = open(ctx.current_user, ctx.article, "locked_rows")

      # Each row is sent the other's locked value
      save(view, [
        {["sort_items_ids"], ["1", "0"]},
        {["items", "0", "label"], "A, edited"},
        {["items", "0", "link"], "https://b.example"},
        {["items", "1", "label"], "B, edited"},
        {["items", "1", "link"], "https://a.example"},
        {["sort_quotes_ids"], ["1", "0"]},
        {["quotes", "0", "text"], "One, edited"},
        {["quotes", "0", "credit"], "Second"},
        {["quotes", "1", "text"], "Two, edited"},
        {["quotes", "1", "credit"], "First"}
      ])

      assert items(ctx.article) == [
               {"B, edited", "https://b.example", "uid-b", nil},
               {"A, edited", "https://a.example", "uid-a", ctx.stored_image.id}
             ]

      assert quotes(ctx.article) == [{"Two, edited", "Second"}, {"One, edited", "First"}]
    end

    test "takes the server's value in a new row, when another row is removed in the same save", ctx do
      view = open(ctx.current_user, ctx.article, "locked_rows")
      add_row(view, "items")
      add_row(view, "quotes")

      save(view, [
        {["drop_items_ids"], ["0"]},
        {["items", "2", "label"], "New row"},
        {["items", "2", "link"], "https://crafted.example"},
        {["items", "2", "uid"], "crafted"},
        {["items", "2", "cover_id"], to_string(ctx.other_image.id)},
        {["drop_quotes_ids"], ["0"]},
        {["quotes", "2", "text"], "Three"},
        {["quotes", "2", "credit"], "Crafted"}
      ])

      # The input's `default:`, the slug of the row's label, no cover; the
      # subform's default row's credit
      assert items(ctx.article) == [
               {"B", "https://b.example", "uid-b", nil},
               {"New row", "https://example.com/default", "new-row", nil}
             ]

      assert quotes(ctx.article) == [{"Two", "Second"}, {"Three", "Desk"}]
    end

    test "takes the server's value in a new row that sends none for it", ctx do
      view = open(ctx.current_user, ctx.article, "locked_rows")
      add_row(view, "items")
      add_row(view, "quotes")

      save(view, [
        {["items", "2", "label"], "New row"},
        {["items", "2", "link"], :unsent},
        {["quotes", "2", "text"], "Three"},
        {["quotes", "2", "credit"], :unsent}
      ])

      assert [_, _, {"New row", "https://example.com/default", _uid, nil}] = items(ctx.article)
      assert [_, _, {"Three", "Desk"}] = quotes(ctx.article)
    end

    test "takes in a new row what the row's changeset generates for it", ctx do
      view = open(ctx.current_user, ctx.article, "locked_rows")
      add_row(view, "quotes")
      add_row(view, "quotes")

      # The readonly input sends an empty uid; a crafted request another
      save(view, [
        {["quotes", "2", "text"], "Three"},
        {["quotes", "3", "text"], "Four"},
        {["quotes", "3", "uid"], "crafted"}
      ])

      assert [_, _, three, four] = Repo.get!(Article, ctx.article.id).quotes
      assert {three.text, four.text} == {"Three", "Four"}
      assert is_binary(three.uid) and three.uid != ""
      assert is_binary(four.uid) and four.uid not in ["", "crafted"]
    end

    test "keeps its stored value after a save that failed on another field", ctx do
      view = open(ctx.current_user, ctx.article, "locked_rows")
      crafted = [{["items", "0", "link"], "https://crafted.example"}, {["quotes", "0", "credit"], "Crafted"}]

      save(view, [{["title"], ""} | crafted])
      assert saved_title(ctx.article) == "Rows"

      save(view, [{["title"], "Rows, corrected"} | crafted])
      await(fn -> saved_title(ctx.article) == "Rows, corrected" end)
      assert [{"A", "https://a.example", "uid-a", _}, _] = items(ctx.article)
      assert quotes(ctx.article) == [{"One", "First"}, {"Two", "Second"}]
    end
  end

  describe "a locked input in a transformer's row" do
    setup %{current_user: user}, do: article(user)

    defp transformer(view) do
      {:ok, components} = Phoenix.LiveView.Debug.live_components(view.pid)
      Enum.find(components, &(&1.module == Transformer)).assigns
    end

    defp set_field(view, label, field, value) do
      %{id: id, items: items} = transformer(view)
      dom_id = Enum.find_value(items, &(&1.source.label == label && &1.dom_id))

      view
      |> with_target(cid_of(view, "##{id}-uploader"))
      |> render_hook("update_field", %{"dom_id" => dom_id, "field" => field, "value" => value})
    end

    test "keeps its stored value, also after a save that failed on another field", ctx do
      view = open(ctx.current_user, ctx.article, "transformer_locked_items")
      set_field(view, "A", "label", "A, edited")
      set_field(view, "A", "link", "https://crafted.example")

      save(view, [{["title"], ""}])
      assert saved_title(ctx.article) == "Rows"

      save(view, [{["title"], "Rows, corrected"}])
      await(fn -> saved_title(ctx.article) == "Rows, corrected" end)
      assert [{"A, edited", "https://a.example", "uid-a", _}, {"B", "https://b.example", _, _}] = items(ctx.article)
    end
  end

  # Locked for anyone but a superuser: with groups a member of the
  # Superuser group, in legacy mode the `:superuser` role
  describe "an input locked for anyone but a superuser" do
    defp crafted,
      do: [
        {["items", "0", "label"], "A, edited"},
        {["items", "0", "link"], "https://crafted.example"},
        {["quotes", "0", "text"], "One, edited"},
        {["quotes", "0", "credit"], "Crafted"}
      ]

    defp saved_rows(article), do: {hd(items(article)) |> Tuple.delete_at(3) |> Tuple.delete_at(2), hd(quotes(article))}

    defp groups_mode do
      put_test_env(:authorization_mode, :groups)
      put_test_env(:tenancy_mode, :none)
      Boundary.put_scope(nil)
    end

    defp join_superusers(user) do
      group = Repo.one!(from(g in Group, where: g.preset == :superuser and g.scope_kind == :installation))
      Repo.insert_all(Membership, [%{user_id: user.id, group_id: group.id, inserted_at: DateTime.utc_now()}])
      user
    end

    test "in legacy mode, is written for the :superuser role and not for another", %{current_user: owner} do
      editor = Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})

      %{article: article} = article(owner)
      editor |> open(article, "superuser_rows") |> save(crafted())
      assert saved_rows(article) == {{"A, edited", "https://a.example"}, {"One, edited", "First"}}

      %{article: article} = article(owner)
      owner |> open(article, "superuser_rows") |> save(crafted())
      assert saved_rows(article) == {{"A, edited", "https://crafted.example"}, {"One, edited", "Crafted"}}
    end

    test "with groups, is written for a member of the Superuser group and not for another" do
      groups_mode()
      owner = Users.insert_user(role: :superuser)
      {:ok, _} = Migration.run()
      member = [role: :editor, permissions: @groups] |> Users.insert_user() |> join_superusers()
      outsider = Users.insert_user(role: :superuser, permissions: @groups)

      %{article: article} = article(owner)
      outsider |> open(article, "superuser_rows") |> save(crafted())
      assert saved_rows(article) == {{"A, edited", "https://a.example"}, {"One, edited", "First"}}

      %{article: article} = article(owner)
      member |> open(article, "superuser_rows") |> save(crafted())
      assert saved_rows(article) == {{"A, edited", "https://crafted.example"}, {"One, edited", "Crafted"}}
    end
  end
end
