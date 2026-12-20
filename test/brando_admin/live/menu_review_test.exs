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
    {reviewed, request, {pair.baseline, :unchecked}}
  end

  defp change_url(menu, value, user) do
    [item] = menu.items
    Menu.changeset(menu, %{items: [%{id: item.id, link: %{id: item.link.id, value: value}}]}, user)
  end
end
