defmodule BrandoAdmin.NavigationLiveTest do
  # Editing a menu's items in the admin, and what the site's navigation shows
  # afterwards. These were browser tests
  # (e2e/playwright/tests/configuration/navigation.spec.js). The menu form is
  # server-rendered, and the site renders its menu from the navigation cache
  # with `Brando.HTML.menu/1`, which is what the checks below render.
  # Reordering by dragging stays in the browser.
  use Brando.LiveCase, async: true

  import Phoenix.Component, only: [sigil_H: 2]

  alias Brando.Content.Var
  alias Brando.Navigation.Item
  alias Brando.Navigation.Menu
  alias Brando.Test.Users

  setup %{current_user: user} do
    # The site reads menus from a cache, which this reloads from rows that roll back.
    preserve_cache(:navigation)

    menu =
      Repo.insert!(%Menu{
        creator_id: user.id,
        key: "main",
        language: :en,
        sequence: 0,
        status: :published,
        title: "Main menu",
        items: [
          item("brando", "Brando CMS", "https://brandocms.com", user),
          item("documentation", "API Documentation", "https://hexdocs.pm/brando", user),
          item("guides", "Guides", "https://brandocms.com/guides", user)
        ]
      })

    Brando.Cache.Navigation.set()
    %{menu: menu}
  end

  defp item(key, text, url, user) do
    %Item{
      key: key,
      status: :published,
      creator_id: user.id,
      link: %Var{
        type: :link,
        link_type: :url,
        creator_id: user.id,
        link_text: text,
        link_target_blank: true,
        placement: :content,
        label: "Link",
        key: "link",
        value: url
      }
    }
  end

  # The site's navigation as the frontend layout renders it.
  defp site_menu do
    conn =
      Phoenix.ConnTest.build_conn(:get, "/")
      |> Brando.Plug.Navigation.call(key: "main", as: :navigation)

    assigns = %{conn: conn, navigation: conn.assigns.navigation}

    ~H"""
    <ul>
      <Brando.HTML.menu :let={item} menu={@navigation}>
        <li>
          <Brando.HTML.menu_item :let={text} conn={@conn} item={item}>{text}</Brando.HTML.menu_item>
        </li>
      </Brando.HTML.menu>
    </ul>
    """
    |> rendered_to_string()
    |> Floki.parse_fragment!()
    |> Floki.find("[data-menu-item-key]")
    |> Map.new(&{hd(Floki.attribute(&1, "data-menu-item-key")), String.trim(Floki.text(&1))})
  end

  defp open(conn, menu) do
    {:ok, list, _html} = live(conn, "/admin/config/navigation/menus")
    render_async(list)
    assert has_element?(list, "a[href='/admin/config/navigation/menus/update/#{menu.id}']", "Main menu")

    {view, _html} = live_form(conn, "/admin/config/navigation/menus/update/#{menu.id}", "menu_form")
    view
  end

  defp save(view, params \\ %{}) do
    view |> form("#menu_form_form", params) |> render_submit()
    assert_redirect(view, "/admin/config/navigation/menus")
  end

  test "a deactivated menu item leaves the site's navigation", %{conn: conn, menu: menu} do
    assert site_menu()["guides"] == "Guides"
    view = open(conn, menu)

    assert has_element?(view, "#status-dropdown-menu_items_2_status label", "Deactivated")
    save(view, %{"menu" => %{"items" => %{"2" => %{"status" => "disabled"}}}})

    refute Map.has_key?(site_menu(), "guides")
    assert site_menu()["documentation"] == "API Documentation"
  end

  test "a new menu item gets a key from its link text, and the site shows it", %{conn: conn, menu: menu} do
    view = open(conn, menu)

    view |> element("#menu_form_form button", "Add entry") |> render_click()
    assert has_element?(view, "#var-menu_items_3_link_0-link-config input[type=radio][value=url]")

    link = %{
      "link_type" => "url",
      "value" => "https://google.com",
      "link_text" => "Google",
      "link_target_blank" => "true"
    }

    view |> form("#menu_form_form", %{"menu" => %{"items" => %{"3" => %{"link" => link}}}}) |> render_change()

    field = view |> element("#menu_items_3_link_0_identifier_id-field-base") |> render()
    assert field =~ "Google"
    assert field =~ "https://google.com"

    # Until set, the key follows the link text.
    assert view |> element("#menu_items_3_key-disclosure .disclosed-text-summary code") |> render() =~ ">google<"

    save(view, %{"menu" => %{"items" => %{"3" => %{"key" => "new_item", "link" => link}}}})

    assert site_menu()["new_item"] == "Google"
  end

  test "a removed menu item leaves the site's navigation", %{conn: conn, menu: menu} do
    assert site_menu()["brando"] == "Brando CMS"
    view = open(conn, menu)

    # "Remove entry" dispatches a change carrying its own name and value.
    assert has_element?(view, "button[name='menu[drop_items_ids][]'][value='0']")
    view |> element("#menu_form_form") |> render_change(%{"menu" => %{"drop_items_ids" => ["0"]}})
    refute has_element?(view, "input[name='menu[items][2][key]']")
    save(view)

    refute Map.has_key?(site_menu(), "brando")
    assert Map.keys(site_menu()) |> Enum.sort() == ["documentation", "guides"]
  end

  # Two clicks on "Add entry" that both reach the server before the form has
  # re-rendered the subform. Each click is handled by the subform with the
  # form as it last rendered it; were each to build the whole changeset from
  # that copy, the second would overwrite the first and one row would be lost.
  test "two quick clicks on Add entry add two rows", %{conn: conn, menu: menu} do
    view = open(conn, menu)
    refute has_element?(view, "input[name='menu[items][3][key]']")

    view |> element("#menu_form_form button", "Add entry") |> then(&queue_clicks(view, &1))

    assert has_element?(view, "input[name='menu[items][3][key]']")
    assert has_element?(view, "input[name='menu[items][4][key]']")
    refute has_element?(view, "input[name='menu[items][5][key]']")
  end

  # A saved item the editor removes stays in the changeset, marked for
  # removal. Writing it back with the next add would raise "cannot replace
  # related" and take the LiveView down; it would also shift every position
  # after it, so an insert would land one row off.
  test "an item can be added and inserted after a saved one is removed", %{conn: conn, menu: menu} do
    view = open(conn, menu)

    view |> element("#menu_form_form") |> render_change(%{"menu" => %{"drop_items_ids" => ["0"]}})
    refute has_element?(view, "input[name='menu[items][2][key]']")

    view |> element("#menu_form_form button", "Add entry") |> render_click()
    settle(view)
    assert has_element?(view, "input[name='menu[items][1][key]'][value='guides']")
    assert has_element?(view, "input[name='menu[items][2][key]']")
    refute has_element?(view, "input[name='menu[items][3][key]']")

    # + above "guides", the second row
    view
    |> element(~s(#menu_form_form button[phx-click*="insert_subentry"][phx-click*='"index":1']))
    |> render_click()

    settle(view)
    assert has_element?(view, "input[name='menu[items][0][key]'][value='documentation']")
    assert has_element?(view, "input[name='menu[items][2][key]'][value='guides']")
    assert has_element?(view, "input[name='menu[items][3][key]']")
  end

  # An add changes the form without a round trip through the browser, so the
  # form has to give the row to the other editors itself.
  test "another editor has the new item, with its link, after an add", %{conn: conn, menu: menu} do
    view = open(conn, menu)
    colleague = Phoenix.ConnTest.build_conn() |> log_in_user(Users.insert_user(role: :superuser)) |> open(menu)

    view |> element("#menu_form_form button", "Add entry") |> render_click()

    await_selector(colleague, "input[name='menu[items][3][key]'][value='text']")
    assert has_element?(colleague, "#var-menu_items_3_link_0-link-config input[type=radio][value=url]")
  end

  # Blocks that read an entry field are sent it when it changes. A list
  # change reaches the form without the browser's change event, so the form
  # sends the new rows itself. A block registers for the fields it reads; the
  # LiveView's own messages are traced to see what the form sends it.
  test "blocks that read the items are sent the new rows after an add", %{conn: conn, menu: menu} do
    view = open(conn, menu)
    consumer = {BrandoAdmin.Components.Form.Block, "items-reader"}

    send(
      view.pid,
      {:phoenix, :send_update,
       {{BrandoAdmin.Components.Form, "menu_form"},
        %{event: "register_block_wanting_entry", block_ref: consumer, fields: ["items"]}}}
    )

    settle(view)
    :erlang.trace(view.pid, true, [:send])

    view |> element("#menu_form_form button", "Add entry") |> render_click()
    settle(view)

    assert_receive {:trace, _, :send,
                    {:phoenix, :send_update,
                     {^consumer, %{event: "update_entry_field", path: [_key], change: [_, _, _, %Item{}] = items}}}, _}

    # The new one's key is from its link's text
    assert Enum.map(items, & &1.key) == ["brando", "documentation", "guides", "text"]
  after
    :erlang.trace(:all, false, [:send])
  end
end
