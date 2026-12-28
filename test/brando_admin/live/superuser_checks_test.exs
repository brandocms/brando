defmodule BrandoAdmin.SuperuserChecksTest do
  # Who the entry form and the listing row treat as a superuser. With group
  # authorization that is a member of the installation's Superuser group,
  # whatever role the account has stored; in legacy mode the `:superuser`
  # role. The test article's `:superuser_checks` form has a `superuser`
  # fieldset (`year`), an input `readonly: :unless_superuser` with an AI
  # action (`subtitle`) and one `disabled: :unless_superuser` (`featured`).
  # Grouped, one at a time: it takes the authorization lock
  # (Brando.Authorization.Groups.lock!/0), which a test's sandbox transaction
  # holds until the test ends
  use Brando.LiveCase, async: true, group: :shared_locks

  import Ecto.Query, only: [from: 2]

  alias Brando.Authorization.{Boundary, Migration}
  alias Brando.SyncTest
  alias Brando.SyncTest.Article
  alias Brando.Test.Users
  alias BrandoAdmin.Components.Form

  @form "#article_form_form"
  @group ~w(brando.admin.access brando.synctest_articles.read brando.synctest_articles.update
            brando.synctest_articles.publish)

  defp put_groups_mode do
    put_test_env(:authorization_mode, :groups)
    put_test_env(:tenancy_mode, :none)
    Boundary.put_scope(nil)
  end

  defp article(user) do
    {:ok, article} =
      SyncTest.create_article(
        %{title: "Checks", slug: "checks", subtitle: "Stored", year: 2020, language: "en", status: "published"},
        user
      )

    article
  end

  defp open(user, article) do
    conn = log_in_user(Phoenix.ConnTest.build_conn(), user)
    {view, _html} = live_form(conn, "/admin/articles/update/#{article.id}/superuser_checks", "article_form")
    view
  end

  defp save(view, params) do
    view |> form(@form) |> render_submit(%{"article" => params})
    assert_push_event(view, "b:submit", %{})
    view |> form(@form) |> render_submit(%{"article" => params})
    assert_redirect(view)
  end

  defp superuser_fieldset?(view), do: has_element?(view, "#{@form} [name='article[year]']")

  defp locked?(view, field),
    do: has_element?(view, "#{@form} [data-locked='true'] [name='article[#{field}]']")

  defp view_check? do
    {:current_stacktrace, stacktrace} = Process.info(self(), :current_stacktrace)
    Enum.any?(stacktrace, &match?({BrandoAdmin.Authorization, :check, 1, _}, &1))
  end

  defp field_action?(view), do: has_element?(view, "button[phx-click='run_field_action'][phx-value-field='subtitle']")

  defp subtitle(view), do: view |> render() |> form_params(@form) |> get_in(["article", "subtitle"])

  defp accept_field_action(view) do
    Phoenix.LiveView.send_update(view.pid, Form,
      id: "article_form",
      event: "accept_field_action",
      field_name: "article[subtitle]",
      field: :subtitle,
      text: "Written by the action",
      original: "Stored",
      replace: true
    )

    settle(view)
  end

  defp edits, do: %{"title" => "Edited", "subtitle" => "Crafted", "featured" => "true", "year" => "1999"}

  defp saved(article) do
    saved = Repo.get!(Article, article.id)
    {saved.title, saved.subtitle, saved.featured, saved.year}
  end

  describe "with groups, a member of the Superuser group whose stored role is not :superuser" do
    setup do
      put_groups_mode()
      owner = Users.insert_user(role: :superuser)
      {:ok, _} = Migration.run()
      member = [role: :editor, permissions: @group] |> Users.insert_user() |> join_superusers()
      %{article: article(owner), member: member}
    end

    test "gets the superuser fieldset and unlocked inputs", %{article: article, member: member} do
      view = open(member, article)

      assert superuser_fieldset?(view)
      refute locked?(view, "subtitle")
      refute locked?(view, "featured")
    end

    test "saves their values", %{article: article, member: member} do
      member |> open(article) |> save(edits())
      assert saved(article) == {"Edited", "Crafted", true, 1999}
    end

    test "is offered the field action, and its result is written", %{article: article, member: member} do
      Brando.AIStub.configure()
      view = open(member, article)

      assert field_action?(view)
      accept_field_action(view)
      assert subtitle(view) == "Written by the action"
    end
  end

  describe "with groups, an account whose stored role is :superuser outside the Superuser group" do
    setup do
      put_groups_mode()
      owner = Users.insert_user(role: :superuser)
      {:ok, _} = Migration.run()
      outsider = Users.insert_user(role: :superuser, permissions: @group)
      %{article: article(owner), outsider: outsider}
    end

    test "gets neither the superuser fieldset nor unlocked inputs", %{article: article, outsider: outsider} do
      view = open(outsider, article)

      refute superuser_fieldset?(view)
      assert locked?(view, "subtitle")
      assert locked?(view, "featured")
    end

    test "saves none of their values", %{article: article, outsider: outsider} do
      outsider |> open(article) |> save(edits())
      assert saved(article) == {"Edited", "Stored", false, 2020}
    end

    test "is not offered the field action, and its result is not written", %{article: article, outsider: outsider} do
      Brando.AIStub.configure()
      view = open(outsider, article)

      refute field_action?(view)
      accept_field_action(view)
      assert subtitle(view) == "Stored"
    end

    # The view's authorization is refreshed on the broadcast, and the form
    # draws its fields again (`"recheck_reads"`): no reconnect
    test "an open form follows joining the group", %{article: article, outsider: outsider} do
      view = open(outsider, article)
      refute superuser_fieldset?(view)

      join_superusers(outsider)
      send(view.pid, {:authorization_changed, :all})
      settle(view)

      assert superuser_fieldset?(view)
      refute locked?(view, "subtitle")
      refute locked?(view, "featured")
    end

    # What the form shows is the view's answer; a save asks the database
    test "a save decides on the membership stored now", %{article: article} do
      editor = Users.insert_user(role: :editor, permissions: @group)
      view = open(editor, article)
      join_superusers(editor)

      save(view, %{"subtitle" => "Crafted"})
      assert Repo.get!(Article, article.id).subtitle == "Crafted"
    end

    # Sharing is itself a write. Resolve the current grants once for the
    # entire form, even for an edit that also changes other inputs.
    test "an edit reads group membership once for all the inputs", %{article: article, outsider: outsider} do
      view = open(outsider, article)
      test = self()
      id = {__MODULE__, :membership_reads, test}

      # The snapshot reads memberships from `authorization_groups`
      # (`Brando.Authorization.Engine`), once per message the view handles
      # (`BrandoAdmin.Authorization.check/1`); any other read is the edit's.
      # The handler runs in every process that queries; another test's reads
      # are not this view's
      :telemetry.attach(
        id,
        [:brando_integration, :repo, :query],
        fn _event, _measurements, meta, _config ->
          if meta.source in ~w(authorization_groups authorization_user_groups) and
               test in [self() | Process.get(:"$callers", [])] and not view_check?(),
             do: send(test, :membership_read)
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      view |> form(@form) |> render_change(%{"article" => %{"title" => "Edited"}})
      settle(view)

      assert_received :membership_read
      refute_received :membership_read
    end
  end

  describe "in legacy mode" do
    setup %{current_user: owner} do
      editor = Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})
      %{article: article(owner), owner: owner, editor: editor}
    end

    test "the :superuser role gets the fieldset and unlocked inputs", %{article: article, owner: owner} do
      view = open(owner, article)

      assert superuser_fieldset?(view)
      refute locked?(view, "subtitle")
      refute locked?(view, "featured")
    end

    test "another role gets neither, and saves none of their values", %{article: article, editor: editor} do
      view = open(editor, article)

      refute superuser_fieldset?(view)
      assert locked?(view, "subtitle")
      assert locked?(view, "featured")

      save(view, edits())
      assert saved(article) == {"Edited", "Stored", false, 2020}
    end
  end

  # Offered to anyone who may publish the entry, as the event asks: a
  # superuser's role or group is not asked. The rerender replaces stale HTML.
  describe "the listing row's Re-render" do
    defp rerender_button?(view, article), do: has_element?(view, "#action_default_rerender_entry_#{article.id}")

    defp stale(article) do
      Repo.update_all(from(a in Article, where: a.id == ^article.id), set: [rendered_blocks: "stale"])
      article
    end

    defp rerendered?(article), do: Repo.get!(Article, article.id).rendered_blocks != "stale"

    defp listing(user, article) do
      conn = log_in_user(Phoenix.ConnTest.build_conn(), user)
      {:ok, view, _html} = live(conn, "/admin/articles")
      await_selector(view, "#list-row-#{article.id}")
      view
    end

    for mode <- [:legacy, :groups] do
      test "#{mode}: is offered to and accepted from a user who may publish the entry" do
        {owner, publisher, _reader} = users(unquote(mode))
        article = owner |> article() |> stale()
        view = listing(publisher, article)

        assert rerender_button?(view, article)
        render_hook(view, "rerender_entry", %{"id" => to_string(article.id)})
        assert rerendered?(article)
      end

      test "#{mode}: is neither offered to nor accepted from a user who may not publish it" do
        {owner, _publisher, reader} = users(unquote(mode))
        article = owner |> article() |> stale()
        view = listing(reader, article)

        refute rerender_button?(view, article)
        render_hook(view, "rerender_entry", %{"id" => to_string(article.id)})
        refute rerendered?(article)
      end
    end

    defp users(:legacy) do
      owner = Users.insert_user(role: :superuser)
      publisher = Factory.insert(:random_user, role: :editor, config: %Brando.Users.UserConfig{})
      reader = Factory.insert(:random_user, role: :user, config: %Brando.Users.UserConfig{})
      {owner, publisher, reader}
    end

    defp users(:groups) do
      put_groups_mode()
      owner = Users.insert_user(role: :superuser)
      {:ok, _} = Migration.run()
      publisher = Users.insert_user(role: :editor, permissions: @group)
      reader = Users.insert_user(role: :editor, permissions: @group -- ["brando.synctest_articles.publish"])
      {owner, publisher, reader}
    end
  end
end
