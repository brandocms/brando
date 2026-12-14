defmodule BrandoAdmin.ModulePickerRefreshTest do
  use Brando.LiveCase, async: true

  alias Brando.Content
  alias Brando.Content.ModuleSet
  alias Brando.Content.ModuleSetModule
  alias Brando.ProposalFixtures

  # Let the form receive the module save on "brando:modules" and send the
  # refresh to its picker before reading the rows.
  defp choices(view) do
    view
    |> settle()
    |> Floki.parse_document!()
    |> Floki.find(".module-picker .module-row")
    |> Floki.attribute("aria-label")
  end

  describe "a block field with a module set" do
    setup %{conn: conn, current_user: user} do
      body = Factory.insert(:module, name: "Body", sequence: 0)
      outside = Factory.insert(:module, name: "Card outside")

      set =
        Repo.insert!(%ModuleSet{
          title: "Editorial",
          creator_id: user.id,
          module_set_modules: [%ModuleSetModule{module_id: body.id, sequence: 0}]
        })

      put_test_env(Brando.Pages.Page, module_sets: [blocks: set.title])
      {view, _} = live_form(conn, "/admin/pages/create")
      view |> element("[data-testid=all-modules]") |> render_click()
      assert choices(view) == ["Body"]

      %{view: view, set: set, body: body, outside: outside}
    end

    test "saving a module outside the set keeps it out of the open picker", c do
      {:ok, _} = Content.update_module(c.outside.id, %{name: "Changed elsewhere"}, c.current_user)
      assert choices(c.view) == ["Body"]
    end

    test "a refresh includes a new member and keeps the search within the set", c do
      c.view |> element(".module-picker-search input") |> render_keyup(%{"value" => "card"})
      assert choices(c.view) == []

      card = Factory.insert(:module, name: "Card", sequence: 1)
      Repo.insert!(%ModuleSetModule{module_set_id: c.set.id, module_id: card.id, sequence: 1})
      {:ok, _} = Content.update_module(card.id, %{name: "Card inside"}, c.current_user)

      assert choices(c.view) == ["Card inside"]
      assert has_element?(c.view, ".module-picker-search input[value=card]")
      c.view |> element(".module-picker-clear") |> render_click()
      assert choices(c.view) == ["Body", "Card inside"]
    end

    test "after a save while closed, reopening shows the current members of the set", c do
      c.view |> element(".module-picker-close") |> render_click()
      {:ok, _} = Content.update_module(c.body.id, %{name: "Updated body"}, c.current_user)
      settle(c.view)
      refute has_element?(c.view, ".module-picker")

      c.view |> element("[data-testid=all-modules]") |> render_click()
      assert choices(c.view) == ["Updated body"]
    end
  end

  test "a multi block still offers only its own children after another module is saved",
       %{conn: conn, current_user: user} do
    team = Factory.insert(:module, name: "Team", multi: true, code: "{{ content }}")
    Factory.insert(:module, name: "Member", parent_id: team.id)
    other = Factory.insert(:module, name: "Gallery", multi: true)
    photo = Factory.insert(:module, name: "Photo", parent_id: other.id)
    page = Factory.insert(:page, creator: user)
    block = Brando.Test.insert_block(page, team, user: user)

    {view, _} = live_form(conn, "/admin/pages/update/#{page.id}")
    view |> element("#block-#{block.uid} .block-plus") |> render_click()
    assert choices(view) == ["Member"]

    {:ok, _} = Content.update_module(photo.id, %{name: "Picture"}, user)
    assert choices(view) == ["Member"]

    view |> element(".module-picker-close") |> render_click()
    view |> element(".blocks-content > .block-plus-wrapper .block-plus") |> render_click()
    assert Enum.sort(choices(view)) == ["Gallery", "Team"]
  end

  test "a block region still excludes modules that hold collections", %{conn: conn, current_user: user} do
    region = ProposalFixtures.ref("sidebar", %{type: "blocks", data: %{module_set: "all"}})
    article = ProposalFixtures.module!(user, "Article", "{% ref refs.sidebar %}", refs: [region])
    text = Factory.insert(:module, name: "Text")
    page = Factory.insert(:page, creator: user)
    Brando.Test.insert_block(page, article, user: user)

    {view, _} = live_form(conn, "/admin/pages/update/#{page.id}")
    view |> element("[phx-click=open_block_slot]") |> render_click()
    view |> element(".block-slot-content .block-plus") |> render_click()
    assert choices(view) == ["Text"]

    {:ok, _} = Content.update_module(text.id, %{name: "Updated text"}, user)
    assert choices(view) == ["Updated text"]
  end
end
