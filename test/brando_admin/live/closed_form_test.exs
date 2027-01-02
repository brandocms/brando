defmodule BrandoAdmin.ClosedFormTest do
  # An editor loses the right to change the entry they have open. What is on their screen stays,
  # to be copied, and they are told why. There is no process behind it any more: nothing goes in
  # or out, and nothing is held.
  # Not async: any other test's user write broadcasts on "brando:authorization" too.
  use Brando.LiveCase, async: false

  import Brando.EditSessionEditors, only: [await: 1, shown_text: 2, type: 3]
  import Brando.TwoArticleEditors

  alias Brando.Authorization.Groups
  alias Brando.Authorization.Scope
  alias Brando.Test.Users, as: TestUsers

  @closed "You can no longer change this entry."

  setup :two_editors

  for mode <- [:legacy, :groups] do
    @tag mode: mode
    test "stays, closed, with what is on the screen, #{mode}", c do
      {user, lose, get_back} = editor(c)
      conn = log_in_user(Phoenix.ConnTest.build_conn(), user)
      view = open(conn, c.article)
      type(view, "one", "<p>Written in time</p>")
      await(fn -> shown_text(c.a, "one") == "<p>Written in time</p>" end)
      await(fn -> user.id in faces(c.a) end)
      Brando.endpoint().subscribe("user:#{user.id}")

      lose.()
      page = closed_page(view)
      assert page =~ @closed
      assert page =~ "Copy what you need."
      assert page =~ "Written in time"
      document = Floki.parse_document!(page)
      assert [_] = Floki.find(document, "#article_form-el[data-closed] #article_form_form")
      assert Floki.find(document, ".draft-save-state") == []
      # They aren't told of what they haven't asked for, and are among the editors no more
      refute_received %Phoenix.Socket.Broadcast{event: "toast"}
      await(fn -> user.id not in faces(c.a) end)

      # Nothing of theirs is held: with the right back, another tab edits at once
      get_back.()
      again = open(conn, c.article)
      assert has_element?(again, "#article_form_form:not([data-closed])")
      refute has_element?(again, "[data-testid=tab-notice]")
    end

    # No word of it has come: as from another node, or the database
    @tag mode: mode
    test "closes with the first thing they do, when nobody has told it, #{mode}", c do
      {user, lose, _get_back} = editor(c)
      view = open(log_in_user(Phoenix.ConnTest.build_conn(), user), c.article)
      ignore_authority_news(view)
      lose.()
      render_hook(view, "block_focused", %{"uid" => "two", "field" => "f", "label" => "L"})
      assert closed_page(view) =~ @closed
    end
  end

  # The views in the page's frame hear of it too, and may be in no page of the admin any more
  @tag mode: :groups, admin_views: true
  test "stays when its editor is taken out of their only group", c do
    user = TestUsers.insert_user(role: :editor, permissions: [])
    keys = ~w(brando.admin.access brando.synctest_articles.read brando.synctest_articles.update)
    group = TestUsers.grant_permissions(user, keys)

    {:ok, view, _} =
      live(log_in_user(Phoenix.ConnTest.build_conn(), user), "/admin/articles/update/#{c.article.id}")

    assert [_, _, _ | _] = live_children(view)

    {:ok, :ok} = Groups.remove_member(Scope.current(c.ann), group.id, user.id)

    assert closed_page(view) =~ @closed
  end

  @tag mode: :legacy
  test "a superuser who is one no more keeps what they wrote in a module's form", c do
    Process.flag(:trap_exit, true)
    module = Factory.insert(:module)
    {:ok, view, _} = live(c.bob_conn, "/admin/config/content/modules/update/#{module.id}")
    {:ok, _} = Brando.Users.update_user(c.bob.id, %{role: :editor}, c.ann)
    assert closed_page(view) =~ @closed
  end

  # There is nothing on the screen that somebody has written
  @tag mode: :groups
  test "a form's page that shows no form is denied, as a list is", c do
    user = TestUsers.insert_user(role: :editor, permissions: [])
    group = TestUsers.grant_permissions(user, ~w(brando.admin.access brando.sites_seos.read brando.sites_seos.create))
    {:ok, view, _} = live(log_in_user(Phoenix.ConnTest.build_conn(), user), "/admin/config/seo?tab=content")
    {:ok, :ok} = Groups.remove_member(Scope.current(c.ann), group.id, user.id)
    assert_redirect(view, "/admin/access-denied")
  end

  # They may still write that, and mount again with the role they have now
  @tag mode: :legacy
  test "an account's own profile isn't closed to it", c do
    Process.flag(:trap_exit, true)
    user = TestUsers.insert_user(role: :editor)
    {:ok, view, _} = live(log_in_user(Phoenix.ConnTest.build_conn(), user), "/admin/users/update/#{user.id}")
    gone = Process.monitor(view.pid)
    {:ok, _} = Brando.Users.update_user(user.id, %{role: :user}, c.ann)
    assert_receive {:DOWN, ^gone, _, _, {:shutdown, :authority_changed}}
  end

  # Somebody who may change the entry, what takes that from them, and what gives it back
  defp editor(%{mode: :legacy} = c) do
    user = TestUsers.insert_user(role: :editor)
    role = fn role -> fn -> {:ok, _} = Brando.Users.update_user(user.id, %{role: role}, c.ann) end end
    {user, role.(:user), role.(:editor)}
  end

  defp editor(%{mode: :groups} = c) do
    user = TestUsers.insert_user(role: :editor, permissions: ~w(brando.admin.access brando.synctest_articles.read))
    group = TestUsers.grant_permissions(user, ~w(brando.synctest_articles.update))
    member = fn change -> fn -> {:ok, :ok} = change.(Scope.current(c.ann), group.id, user.id) end end
    {user, member.(&Groups.remove_member/3), member.(&Groups.add_member/3)}
  end

  defp faces(view) do
    for id <-
          view
          |> render()
          |> Floki.parse_document!()
          |> Floki.attribute(".page-presences [data-presence-user-id]", "data-presence-user-id"),
        do: String.to_integer(id)
  end
end
