defmodule BrandoAdmin.ClosedFormTest do
  # An editor loses the right to change the entry they have open. What is on their screen stays,
  # to be copied. Nothing goes in or out any more, and they are told why.
  # Not async: any other test's user write broadcasts on "brando:authorization" too.
  use Brando.LiveCase, async: false

  import Brando.EditSessionEditors, only: [await: 1, shown_text: 2, type: 3]
  import Brando.Test.EditSessionFlushes, only: [drafts: 1, edits: 1]
  import Brando.TwoArticleEditors

  alias Brando.Authorization.Groups
  alias Brando.Authorization.Scope
  alias Brando.Test.Users, as: TestUsers

  @closed "[data-testid=closed-notice]"

  setup :two_editors

  for mode <- [:legacy, :groups] do
    @tag mode: mode
    test "stays, closed, with what is on the screen, #{mode}", c do
      {user, lose} = editor(c)
      view = open(log_in_user(Phoenix.ConnTest.build_conn(), user), c.article)
      type(view, "one", "<p>Written in time</p>")
      await(fn -> shown_text(c.a, "one") == "<p>Written in time</p>" end)
      await(fn -> user.id in faces(c.a) end)
      Brando.endpoint().subscribe("user:#{user.id}")

      lose.()
      await(fn -> has_element?(view, @closed, "You can no longer change this article. Copy what you need.") end)
      assert has_element?(view, "#article_form_form[data-closed]")
      refute has_element?(view, ".draft-save-state")
      assert shown_text(view, "one") == "<p>Written in time</p>"
      await(fn -> user.id not in faces(c.a) end)

      # What was on its way goes nowhere, they aren't told of what they haven't asked for, and
      # they hear no more of the others
      type(view, "two", "<p>Written too late</p>")
      render_hook(view, "block_focused", %{"uid" => "two", "field" => "f", "label" => "L"})
      save(c.a)
      type(c.a, "three", "<p>Since then</p>")
      render(view)
      assert shown_text(view, "three") == "<p>three</p>"
      assert shown_text(c.a, "two") == "<p>two</p>"
      refute inspect(Enum.map(drafts(user), &edits/1)) =~ "too late"
      refute_received %Phoenix.Socket.Broadcast{event: "toast"}
    end

    # No word of it has come: as from another node, or the database
    @tag mode: mode
    test "closes with the first thing they do, when nobody has told it, #{mode}", c do
      {user, lose} = editor(c)
      view = open(log_in_user(Phoenix.ConnTest.build_conn(), user), c.article)
      ignore_authority_news(view)
      lose.()
      render_hook(view, "block_focused", %{"uid" => "two", "field" => "f", "label" => "L"})
      assert has_element?(view, @closed)
    end
  end

  # Somebody who may change the entry, and what takes that from them
  defp editor(%{mode: :legacy} = c) do
    user = TestUsers.insert_user(role: :editor)
    {user, fn -> {:ok, _} = Brando.Users.update_user(user.id, %{role: :user}, c.ann) end}
  end

  defp editor(%{mode: :groups} = c) do
    user = TestUsers.insert_user(role: :editor, permissions: ~w(brando.admin.access brando.synctest_articles.read))
    group = TestUsers.grant_permissions(user, ~w(brando.synctest_articles.update))
    {user, fn -> {:ok, :ok} = Groups.remove_member(Scope.current(c.ann), group.id, user.id) end}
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
