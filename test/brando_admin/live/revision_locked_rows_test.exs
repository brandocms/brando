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

  import Brando.EditSessionEditors, only: [await: 1]
  import Ecto.Query, only: [from: 2]

  alias Brando.Authorization.{Boundary, Group, Membership, Migration}
  alias Brando.Blueprint.Forms.{Fieldset, Form, Input, Subform, Tab}
  alias Brando.Content.Proposals
  alias Brando.Content.Proposals.SetFields
  alias Brando.Publisher
  alias Brando.Revisions
  alias Brando.RowsTest
  alias Brando.SyncTest
  alias Brando.SyncTest.Article
  alias Brando.Test.Users
  alias Brando.Worker.EntryPublisher

  @form "#article_form_form"
  @group ~w(brando.admin.access brando.synctest_articles.read brando.synctest_articles.update
            brando.synctest_articles.publish brando.rows_test.brochure.read brando.rows_test.brochure.update)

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

  defp activate(view, number, form \\ "article_form") do
    view
    |> with_target(cid_of(view, "##{form}-revisions-drawer"))
    |> render_hook("activate_revision", %{"value" => number})
  end

  # What the drawer says was not restored, by its label
  defp not_restored(view) do
    assert_push_event(view, "b:alert", %{type: "warning", message: message})
    [_, fields] = Regex.run(~r/superuser can restore.*: (.*)\.$/, message)
    fields |> String.split([", ", " and "]) |> Enum.sort()
  end

  # What the drawer lists, the latest first
  defp activity(view) do
    view |> element(~s(button[aria-controls="article_form-revisions-drawer"])) |> render_click()
    html = view |> element("#article_form-revisions-drawer .activity-timeline") |> render()
    for event <- html |> Floki.parse_fragment!() |> Floki.find("li"), do: Floki.text(event)
  end

  defp load_working_copy(view, number) do
    view
    |> with_target(cid_of(view, "#article_form-revisions-drawer"))
    |> render_hook("select_revision", %{"revision" => number})
  end

  defp save(view) do
    view |> form(@form) |> render_submit()
    assert_push_event(view, "b:submit", %{})
    view |> form(@form) |> render_submit()
    assert_redirect(view)
  end

  defp shown(view, path), do: view |> render() |> form_params(@form) |> get_in(["article" | path])

  defp type(view, path, value) do
    path = ["article" | path]
    params = view |> render() |> form_params(@form) |> put_in(path, value) |> Map.put("_target", path)
    view |> element(@form) |> render_change(params)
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

        view = open(c.editor, article)
        activate(view, number)

        assert load(article).title == "Then"

        assert items(article) == [
                 {"A then", "https://a.example", "uid-a", cover},
                 {"B then", "https://b.example", "uid-b", nil}
               ]

        assert quotes(article) == [{"One then", "First"}, {"Two then", "Second"}]
        assert not_restored(view) == ["items → cover", "items → link", "items → uid", "quotes → credit"]
        assert hd(activity(view)) =~ ~r/Locked, and not restored: .*quotes → credit/
      end

      test "an editor is told of nothing when the locked inputs are as they were", %{article: article} = c do
        [a, b] = article.items
        number = revision(%{article | title: "Then", items: [%{a | label: "A then"}, b]}, c.superuser)

        view = open(c.editor, article)
        activate(view, number)

        assert [{"A then", _, _, _}, _] = items(article)
        refute_push_event(view, "b:alert", %{}, 0)
        refute hd(activity(view)) =~ "not restored"
      end

      test "a superuser who activates one gets all of them back", %{article: article} = c do
        then = changed(article, c.superuser)
        number = revision(then, c.superuser)

        view = open(c.superuser, article)
        activate(view, number)

        assert items(article) == for(item <- then.items, do: {item.label, item.link, item.uid, item.cover_id})
        assert quotes(article) == [{"One then", "Then"}, {"Two then", "Then"}]
        refute_push_event(view, "b:alert", %{}, 0)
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
        view = open(c.editor, article)
        activate(view, number)

        assert items(article) == [
                 {"A", "https://example.com/default", "a", nil},
                 {"B", "https://b.example", "uid-b", nil}
               ]

        assert quotes(article) == [{"One", "Desk"}, {"Two", "Second"}]
        assert not_restored(view) == ["items → cover", "items → link", "items → uid", "quotes → credit", "quotes → uid"]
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

        assert [by_superuser, by_editor | _] = c.editor |> open(article) |> activity()
        assert by_editor =~ ~r/as scheduled.*Locked, and not restored: .*quotes → credit/s
        refute by_superuser =~ "not restored"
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
        load_working_copy(view, number)
        assert not_restored(view) == ["items → cover", "items → link", "items → uid", "quotes → credit"]

        params = (view |> render() |> form_params(@form))["article"]
        assert %{"0" => %{"label" => "A then", "link" => "https://a.example", "uid" => "uid-a"}} = params["items"]
        assert %{"0" => %{"text" => "One then", "credit" => "First"}} = params["quotes"]

        save(view)
        assert items(article) == Enum.zip_with(before, ["A then", "B then"], &put_elem(&1, 0, &2))
        assert quotes(article) == [{"One then", "First"}, {"Two then", "Second"}]
      end

      # `superuser_rows` locks the links and credits for the editor alone
      for way <- [:saved, :activated] do
        test "a superuser's unsaved work in a locked input stays when a working copy is #{way}",
             %{article: article} = c do
          [_, b] = article.items
          then = changed(article, c.superuser)
          number = revision(%{then | items: [hd(then.items)]}, c.superuser)
          mine = open(c.editor, article, "superuser_rows")
          theirs = open(c.superuser, article, "superuser_rows")

          for path <- [["items", "0", "label"], ["items", "0", "link"], ["items", "1", "link"], ["quotes", "0", "credit"]],
              do: type(theirs, path, "By a superuser")

          await(fn -> shown(mine, ["items", "0", "label"]) == "By a superuser" end)
          load_working_copy(mine, number)
          await(fn -> shown(mine, ["items", "0", "label"]) == "A then" end)
          assert shown(mine, ["items", "0", "link"]) == "https://a.example"

          case unquote(way) do
            :saved -> save(mine)
            :activated -> activate(mine, number)
          end

          await(fn ->
            [{"A then", "https://a.example"}] == for({label, link, _, _} <- items(article), do: {label, link})
          end)

          assert Repo.get(SyncTest.ArticleItem, b.id) == nil
          assert quotes(article) == [{"One then", "First"}, {"Two then", "Second"}]

          await(fn -> shown(theirs, ["items", "0", "label"]) == "A then" end)
          assert shown(theirs, ["items", "0", "link"]) == "By a superuser"
          assert shown(theirs, ["quotes", "0", "credit"]) == "By a superuser"
          # Its row is gone
          assert shown(theirs, ["items", "1"]) == nil
        end
      end

      # `item_entries` has no input for the link, which the revision sets
      test "work in an input that a working copy's form doesn't show stays too", %{article: article} = c do
        number = article |> changed(c.superuser) |> revision(c.superuser)
        mine = open(c.editor, article, "item_entries")
        theirs = open(c.superuser, article, "superuser_rows")
        for key <- ["label", "link"], do: type(theirs, ["items", "0", key], "By a superuser")
        await(fn -> shown(mine, ["items", "0", "label"]) == "By a superuser" end)
        load_working_copy(mine, number)
        await(fn -> shown(mine, ["items", "0", "label"]) == "A then" end)
        save(mine)
        assert [{"A then", "https://then.example", _, _}, _] = items(article)
        await(fn -> shown(theirs, ["items", "0", "label"]) == "A then" end)
        assert shown(theirs, ["items", "0", "link"]) == "By a superuser"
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

      # The heading is required, and the server has none for a new row
      test "a row whose locked input can't be left empty is for a superuser to restore", c do
        rows = for heading <- ["One", "Two"], do: %RowsTest.Section{heading: heading}
        brochure = Repo.insert!(%RowsTest.Brochure{title: "Then", sections: rows})
        number = revision(brochure, c.superuser)
        brochure |> RowsTest.Brochure.changeset(%{sections: [%{id: hd(brochure.sections).id}]}) |> Repo.update!()
        headings = fn -> for(row <- Repo.get!(RowsTest.Brochure, brochure.id).sections, do: row.heading) end

        open = fn user ->
          conn = log_in_user(Phoenix.ConnTest.build_conn(), user)
          {view, _html} = live_form(conn, "/admin/brochures/update/#{brochure.id}/locked_heading", "brochure_form")
          view
        end

        view = open.(c.editor)
        activate(view, number, "brochure_form")
        assert_push_event(view, "b:alert", %{type: "error", message: message})
        assert message =~ "Sections 2 → Heading: can't be blank"
        assert message =~ "superuser"
        refute message =~ "correct this"
        assert headings.() == ["One"]

        c.superuser |> open.() |> activate(number, "brochure_form")
        assert headings.() == ["One", "Two"]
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
