defmodule BrandoAdmin.RevisionLockedRowsTest do
  # A revision restored by anyone but a superuser holds the locked inputs in the
  # entry's rows as a save by the same account does (`LockedFields.hold_rows/4`),
  # in both authorization modes. The article's `:locked_rows` form locks `link`,
  # `uid` (a slug from `label`) and `cover` in its items, and `credit` in its
  # embedded quotes. No form offers `uid` and `credit` unlocked, so they are held
  # also where no form restores.
  # Grouped, one at a time: it takes the authorization lock (Brando.Authorization.Groups.lock!/0),
  # which a test's sandbox transaction holds until the test ends
  use Brando.LiveCase, async: true, group: :shared_locks

  import Ecto.Query, only: [from: 2]

  alias Brando.Authorization.{Boundary, Group, Membership, Migration}
  alias Brando.Blueprint.Forms.{Fieldset, Form, Input, Subform, Tab}
  alias Brando.Content.Proposals
  alias Brando.Content.Proposals.SetFields
  alias Brando.Publisher
  alias Brando.Revisions
  alias Brando.SyncTest
  alias Brando.SyncTest.Article
  alias Brando.Test.Users
  alias Brando.Worker.EntryPublisher

  @form "#article_form_form"
  @group ~w(brando.admin.access brando.synctest_articles.read brando.synctest_articles.update
            brando.synctest_articles.publish)

  defp put_mode(:legacy), do: %{superuser: Users.insert_user(role: :superuser)}

  defp put_mode(:groups) do
    put_test_env(:authorization_mode, :groups)
    put_test_env(:tenancy_mode, :none)
    Boundary.put_scope(nil)
    superuser = Users.insert_user(role: :superuser)
    {:ok, _} = Migration.run()
    %{superuser: superuser}
  end

  defp editor(:legacy), do: Users.insert_user(role: :editor)
  defp editor(:groups), do: Users.insert_user(role: :editor, permissions: @group)

  defp article(user) do
    params = %{
      title: "Now",
      slug: "rows-#{System.unique_integer([:positive])}",
      language: "en",
      status: "published",
      items: [
        %{label: "A", link: "https://a.example", uid: "uid-a", cover_id: image(user).id, sequence: 0},
        %{label: "B", link: "https://b.example", uid: "uid-b", sequence: 1}
      ],
      quotes: [%{text: "One", credit: "First"}, %{text: "Two", credit: "Second"}],
      author: %{name: "Ada"}
    }

    {:ok, article} = SyncTest.create_article(params, user)
    load(article)
  end

  defp image(user), do: Factory.insert(:image, creator: user, config_target: "image:Brando.SyncTest.ArticleItem:cover")

  defp load(%{id: id}), do: Article |> Repo.get!(id) |> Repo.preload(Brando.Blueprint.preloads_for(Article))

  defp revision(article, user) do
    {:ok, %{revision: number}} = Revisions.create_revision(article, user, false)
    number
  end

  # Every row with other values than the entry has now
  defp changed(%{items: [a, b], quotes: [one, two]} = article, user) do
    items = [
      %{a | label: "A then", link: "https://then.example", uid: "then", cover: nil, cover_id: image(user).id},
      %{b | label: "B then", link: "https://then.example", uid: "then-b"}
    ]

    quotes = [%{one | text: "One then", credit: "Then"}, %{two | text: "Two then", credit: "Then"}]
    %{article | title: "Then", items: items, quotes: quotes}
  end

  defp items(article), do: for(item <- load(article).items, do: {item.label, item.link, item.uid, item.cover_id})
  defp quotes(article), do: for(quote <- load(article).quotes, do: {quote.text, quote.credit})

  defp open(user, article, form \\ "locked_rows") do
    conn = log_in_user(Phoenix.ConnTest.build_conn(), user)
    {view, _html} = live_form(conn, "/admin/articles/update/#{article.id}/#{form}", "article_form")
    view
  end

  defp activate(view, number) do
    view
    |> with_target(cid_of(view, "#article_form-revisions-drawer"))
    |> render_hook("activate_revision", %{"value" => number})
  end

  defp load_working_copy(view, article, number) do
    {:ok, {_revision, {_number, entry}}} = Revisions.get_revision(Article, article.id, number)

    Phoenix.LiveView.send_update(view.pid, BrandoAdmin.Components.Form,
      id: "article_form",
      action: :load_working_copy,
      revision: number,
      revision_entry: entry
    )

    render(view)
  end

  defp save(view) do
    view |> form(@form) |> render_submit()
    assert_push_event(view, "b:submit", %{})
    view |> form(@form) |> render_submit()
    assert_redirect(view)
  end

  # Scheduled by `user`, and run once its time has come
  defp publish_on_schedule!(article, number, user, meanwhile \\ fn -> :ok end) do
    at = DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.to_iso8601()

    {:ok, job} =
      Oban.Testing.with_testing_mode(:manual, fn ->
        Publisher.schedule_revision(Article, article.id, number, at, user)
      end)

    meanwhile.()
    job |> Ecto.Changeset.change(scheduled_at: DateTime.utc_now()) |> Repo.update!()
    assert {:ok, _entry} = Oban.Job |> Repo.get!(job.id) |> EntryPublisher.perform()
  end

  # A form that locks inputs in the rows of relations, for everyone
  defp locking(inputs) do
    subforms =
      for {input, relation} <- inputs,
          do: %Subform{name: relation, sub_fields: [%Input{name: input, opts: [readonly: true]}]}

    %Form{tabs: [%Tab{fields: [%Fieldset{fields: subforms}]}]}
  end

  defp superuser(:legacy), do: Users.insert_user(role: :superuser)
  defp superuser(:groups), do: [permissions: @group] |> Users.insert_user() |> join_superusers()

  # A superuser no more
  defp demote(user, :legacy), do: user |> Ecto.Changeset.change(role: :editor) |> Repo.update!()

  defp demote(user, :groups) do
    superusers = from(g in Group, where: g.preset == :superuser, select: g.id)
    Repo.delete_all(from(m in Membership, where: m.user_id == ^user.id and m.group_id in subquery(superusers)))
    user
  end

  # Changes the article's quotes with a proposal, which is applied
  defp apply!(article, quotes, user) do
    operation = %SetFields{target: {Article, article.id}, fields: %{quotes: quotes}}
    assert {:ok, %{problems: []} = proposal} = Proposals.propose([operation], user)
    assert {:ok, _} = Proposals.approve(proposal.id, proposal.version, user)
    assert {:ok, _} = Proposals.apply(proposal.id, proposal.version, user)
    proposal
  end

  # The quotes as a proposal names them, with `changes` to each
  defp rows(article, changes),
    do: Enum.zip_with(article.quotes, changes, &Map.merge(%{id: &1.id, text: &1.text, credit: &1.credit}, &2))

  for mode <- [:legacy, :groups] do
    describe "#{mode}:" do
      setup do
        context = put_mode(unquote(mode))
        Map.merge(context, %{editor: editor(unquote(mode)), article: article(context.superuser)})
      end

      test "an editor who activates one gets the rows' open fields back", %{article: article} = c do
        [{_, _, _, cover}, _] = items(article)
        number = article |> changed(c.superuser) |> revision(c.superuser)

        c.editor |> open(article) |> activate(number)

        assert load(article).title == "Then"

        assert items(article) == [
                 {"A then", "https://a.example", "uid-a", cover},
                 {"B then", "https://b.example", "uid-b", nil}
               ]

        assert quotes(article) == [{"One then", "First"}, {"Two then", "Second"}]
      end

      test "a superuser who activates one gets all of them back", %{article: article} = c do
        then = changed(article, c.superuser)
        number = revision(then, c.superuser)

        c.superuser |> open(article) |> activate(number)

        assert items(article) == for(item <- then.items, do: {item.label, item.link, item.uid, item.cover_id})
        assert quotes(article) == [{"One then", "Then"}, {"Two then", "Then"}]
      end

      # A row it brings back is a new one: it has the input's `default:`, the
      # slug of its label and no cover, and the subform's default row's credit
      test "a row the revision adds is as an editor's new row, and one it lacks goes", %{article: article} = c do
        number = revision(article, c.superuser)
        [_, b] = article.items
        [_, two] = article.quotes

        params = %{
          items: [%{id: b.id, label: "B"}, %{label: "C", link: "https://c.example", uid: "uid-c", sequence: 1}],
          quotes: [%{id: two.id, text: "Two"}, %{text: "Three", credit: "Third"}]
        }

        article |> Article.changeset(params, c.superuser) |> Repo.update!()
        assert [{"B", _, _, _}, {"C", _, _, _}] = items(article)
        c.editor |> open(article) |> activate(number)

        assert items(article) == [
                 {"A", "https://example.com/default", "a", nil},
                 {"B", "https://b.example", "uid-b", nil}
               ]

        assert quotes(article) == [{"One", "Desk"}, {"Two", "Second"}]
      end

      # Another form offers the link and the cover unlocked, so only a form that
      # locks them holds those
      test "a scheduled one goes by who scheduled it", %{article: article} = c do
        then = changed(article, c.superuser)
        [cover, nil] = Enum.map(then.items, & &1.cover_id)

        publish_on_schedule!(article, revision(then, c.superuser), c.editor)
        assert quotes(article) == [{"One then", "First"}, {"Two then", "Second"}]

        assert items(article) == [
                 {"A then", "https://then.example", "uid-a", cover},
                 {"B then", "https://then.example", "uid-b", nil}
               ]

        publish_on_schedule!(article, revision(then, c.superuser), c.superuser)
        assert quotes(article) == [{"One then", "Then"}, {"Two then", "Then"}]
        assert [{_, _, "then", _}, {_, _, "then-b", _}] = items(article)
      end

      test "and by their rights when it runs", %{article: article} = c do
        author = superuser(unquote(mode))
        number = article |> changed(c.superuser) |> revision(c.superuser)

        publish_on_schedule!(article, number, author, fn -> demote(author, unquote(mode)) end)
        assert quotes(article) == [{"One then", "First"}, {"Two then", "Second"}]
      end

      test "a working copy shows and saves the rows' locked inputs as they are now", %{article: article} = c do
        before = items(article)
        number = article |> changed(c.superuser) |> revision(c.superuser)
        view = open(c.editor, article)
        load_working_copy(view, article, number)

        params = (view |> render() |> form_params(@form))["article"]
        assert %{"0" => %{"label" => "A then", "link" => "https://a.example", "uid" => "uid-a"}} = params["items"]
        assert %{"0" => %{"text" => "One then", "credit" => "First"}} = params["quotes"]

        save(view)
        assert items(article) == Enum.zip_with(before, ["A then", "B then"], &put_elem(&1, 0, &2))
        assert quotes(article) == [{"One then", "First"}, {"Two then", "Second"}]
      end

      test "a row's own rows are held, and those of a single row", %{article: article} = c do
        module = Factory.insert(:module)
        Repo.insert!(%SyncTest.ArticleItemModule{item_id: hd(article.items).id, module_id: module.id})
        picks = fn -> for(item <- load(article).items, do: Enum.map(item.item_modules, & &1.module_id)) end
        assert picks.() == [[module.id], []]

        # From before the pick
        number = revision(%{changed(article, c.superuser) | author: %{article.author | name: "Grace"}}, c.superuser)
        restore = &Revisions.set_entry_to_revision(Article, article.id, number, c.editor, form: &1)

        assert {:ok, _} = restore.(locking(item_modules: :items, name: :author))
        assert [{"A then", _, _, _}, _] = items(article)
        assert {picks.(), load(article).author.name} == {[[module.id], []], "Ada"}

        assert {:ok, _} = restore.(nil)
        assert {picks.(), load(article).author.name} == {[[], []], "Grace"}
      end
    end
  end

  # As for a field of the entry's own: an undo puts everything back or nothing,
  # and one that writes a locked input takes the role that wrote it
  for mode <- [:legacy, :groups] do
    describe "#{mode}, undoing a proposal" do
      setup do
        context = put_mode(unquote(mode))
        Map.put(context, :article, article(context.superuser))
      end

      test "that wrote a row's locked input takes the role that may", c do
        for change <- [
              &rows(&1, [%{credit: "Then"}, %{}]),
              &(rows(&1, [%{}, %{}]) ++ [%{text: "Three", credit: "Third"}])
            ] do
          author = superuser(unquote(mode))
          article = article(c.superuser)
          proposal = apply!(article, change.(article), author)
          applied = quotes(article)

          author = demote(author, unquote(mode))
          assert {:error, message} = Proposals.undo(proposal.id, author)
          assert message =~ "permission"
          assert quotes(article) == applied
        end
      end

      test "that left the locked inputs as they were puts the rows back", %{article: article} do
        editor = editor(unquote(mode))
        before = quotes(article)

        proposal = apply!(article, rows(article, [%{text: "One then"}, %{}]), editor)
        assert quotes(article) == [{"One then", "First"}, {"Two", "Second"}]

        assert {:ok, _} = Proposals.undo(proposal.id, editor)
        assert quotes(article) == before

        # A row the proposal took out comes back as it was
        proposal = article |> load() |> apply!(tl(rows(article, [%{}, %{}])), editor)
        assert quotes(article) == [{"Two", "Second"}]
        assert {:ok, _} = Proposals.undo(proposal.id, editor)
        assert quotes(article) == before
      end
    end
  end
end
