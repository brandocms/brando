defmodule BrandoAdmin.DeletedEntryTest do
  # The entry somebody writes in is deleted. They are told who did it, and where it goes when
  # they save.
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [await: 1, type: 3]
  import Brando.TwoArticleEditors, only: [two_editors: 1]

  alias Brando.Authorization.Boundary
  alias Brando.Pages.Page

  @deleted "[data-testid=deleted-notice]"

  defp open(conn, page) do
    {view, _html} = live_form(conn, "/admin/pages/update/#{page.id}")
    view
  end

  defp save(view) do
    push_save(view, "page_form", %{"stay" => true})
    assert_push_event(view, "b:submit", %{token: token}, 5_000)
    push_save(view, "page_form", %{"token" => token})
    settle(view)
  end

  test "its editors are told who did it, go on and save, and hear when it is back", %{conn: conn, current_user: ann} do
    page = Factory.insert(:page, creator: ann, title: "Before", uri: "before")
    bob = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    bob_conn = log_in_user(Phoenix.ConnTest.build_conn(), bob)
    views = [_, b] = [open(conn, page), open(bob_conn, page)]
    refute has_element?(b, @deleted)

    {:ok, _} = Brando.Pages.delete_page(page.id, ann)

    for view <- views do
      await(fn -> has_element?(view, @deleted, "#{ann.name} has deleted this page.") end)
      assert has_element?(view, @deleted, "You can go on writing and save: it is among the deleted ones")
    end

    params = %{"page" => %{"title" => "Bob goes on"}, "_target" => ~w(page title)}
    b |> element("#page_form_form") |> render_change(params)
    save(b)
    assert %{title: "Bob goes on", deleted_at: %DateTime{}} = Repo.get!(Page, page.id)
    assert has_element?(b, @deleted)

    # Also to who opens it later
    late = open(bob_conn, page)
    assert has_element?(late, @deleted, "#{ann.name} has deleted this page.")

    {:ok, _} = Boundary.restore(ann, Repo.get!(Page, page.id))
    for view <- [late | views], do: await(fn -> not has_element?(view, @deleted) end)
  end

  # A type without a trash
  test "its editors are told that it can't be saved when it is gone for good", c do
    c = two_editors(c)
    type(c.b, "one", "<p>Bob's</p>")
    {:ok, _} = Brando.SyncTest.delete_article(c.article.id, c.ann)
    await(fn -> has_element?(c.b, @deleted, "#{c.ann.name} has deleted this article.") end)
    assert has_element?(c.b, @deleted, "It can’t be saved any more. Copy what you need.")
    assert Brando.EditSessionEditors.shown_text(c.b, "one") == "<p>Bob's</p>"
  end
end
