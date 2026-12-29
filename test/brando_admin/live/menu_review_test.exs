defmodule BrandoAdmin.MenuReviewTest do
  use Brando.LiveCase, async: true

  alias Brando.Impact.{Dynamic, Resources}
  alias Brando.Navigation.Menu
  alias BrandoAdmin.Components.EntryReview

  setup %{current_user: user} do
    item = Menu.default_item(nil, user)
    link = %{item.link | creator_id: user.id, value: "/before"}
    item = %{item | creator_id: user.id, key: "manual", link: link, sequence: 0}

    menu =
      Repo.insert!(%Menu{
        creator_id: user.id,
        key: "review_#{System.unique_integer([:positive])}",
        status: :published,
        language: :en,
        title: "Review menu",
        items: [item]
      })

    {:ok, saved} = Dynamic.load(Menu, menu.id, user)
    %{menu: saved}
  end

  test "the content comparison shows a URL edit even when the item key stays the same", %{conn: conn, menu: menu} do
    {view, _html} = live_form(conn, "/admin/config/navigation/menus/update/#{menu.id}", "menu_form")
    params = %{"menu" => %{"items" => %{"0" => %{"link" => %{"value" => "/after"}}}}}
    view |> form("#menu_form_form", params) |> render_change()
    view |> element("button[phx-click*='review_entry']") |> render_click()
    render_async(view)
    assert has_element?(view, "#menu_form-impact-content", "/before")
    assert has_element?(view, "#menu_form-impact-content", "/after")
  end

  for key <- ["manual", "renamed"] do
    @tag key: key
    test "Content shows an item reorder with the first key set to #{key}", %{
      conn: conn,
      menu: menu,
      current_user: user,
      key: key
    } do
      item = Menu.default_item(nil, user)
      link = %{item.link | creator_id: user.id, value: "/second"}
      Repo.insert!(%{item | menu_id: menu.id, creator_id: user.id, key: "second", link: link, sequence: 1})
      {view, _} = live_form(conn, "/admin/config/navigation/menus/update/#{menu.id}", "menu_form")
      params = view |> render() |> form_params("#menu_form_form") |> put_in(["menu", "sort_items_ids"], ["1", "0"])
      params = put_in(params, ["menu", "items", "0", "key"], key)
      # The browser names each input as it changes
      for input <- [["items", "0", "key"], ["sort_items_ids"]],
          do: view |> element("#menu_form_form") |> render_change(Map.put(params, "_target", ["menu" | input]))

      view |> element("button[phx-click*='review_entry']") |> render_click()
      render_async(view)
      assert has_element?(view, "#menu_form-impact-content .draft-order-item", key)
      assert has_element?(view, "#menu_form-impact-content .draft-order-item", "second")
      assert has_element?(view, "#menu_form-impact-content [aria-label='Moved from position 2 to 1']")
    end
  end

  test "an abandoned review submit does not guard a later ordinary link save", %{menu: menu, conn: conn} do
    {view, _} = live_form(conn, "/admin/config/navigation/menus/update/#{menu.id}", "menu_form")
    view |> element("button[phx-click*='review_entry']") |> render_click()
    Brando.Test.await_selector(view, "#menu_form-impact [phx-value-mode=push_submit]")
    view |> element("#menu_form-impact [phx-value-mode=push_submit]") |> render_click()
    assert_push_event(view, "b:submit", _)
    # This submit never arrived. The next one originates in the editor.
    params =
      view |> render() |> form_params("#menu_form_form") |> put_in(["menu", "items", "0", "link", "value"], "/later")

    view |> element("#menu_form_form") |> render_change(params)
    target = with_target(view, cid_of(view, "#menu_form-el"))
    render_hook(target, "save_form", %{"form" => Plug.Conn.Query.encode(params), "stay" => true})
    [item] = menu.items
    assert Repo.reload!(item.link).value == "/later"
  end

  test "a second URL edit after review invalidates the submission", %{menu: menu, current_user: user} do
    {reviewed, request, baseline} = review(menu, user)
    submitted = change_url(menu, "/another", user)

    assert EntryReview.guard(submitted, request, baseline, user, :save).errors[:base]
    guarded = EntryReview.guard(reviewed, request, baseline, user, :save)
    assert {:ok, %{items: [%{link: %{value: "/reviewed"}}]}} = Repo.update(guarded)
  end

  test "a concurrent edit of just the saved link invalidates the submission", %{menu: menu, current_user: user} do
    {reviewed, request, baseline} = review(menu, user)
    guarded = EntryReview.guard(reviewed, request, baseline, user, :save)
    assert guarded.valid?

    [item] = menu.items
    Repo.update!(Ecto.Changeset.change(item.link, value: "/concurrent"))
    assert {:error, refused} = Repo.update(guarded)
    assert refused.errors[:base]
    assert Repo.reload!(item.link).value == "/concurrent"
  end

  defp review(menu, user) do
    reviewed = change_url(menu, "/reviewed", user)
    request = %{scope: Resources.scope(), entry: Dynamic.working(reviewed, %{}), blueprint: Menu.__form__(:default)}
    {:ok, pair} = Dynamic.versions(request, "saved", "working", user)
    {reviewed, request, {pair.baseline, %{references: nil, consumer: nil}}}
  end

  defp change_url(menu, value, user) do
    [item] = menu.items
    Menu.changeset(menu, %{items: [%{id: item.id, link: %{id: item.link.id, value: value}}]}, user)
  end
end
