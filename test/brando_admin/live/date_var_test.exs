defmodule BrandoAdmin.DateVarTest do
  # A block's `date` variable is edited with the date input, and saves the
  # date it is given as an ISO 8601 date.
  use Brando.LiveCase, async: true

  import Brando.EditSessionEditors

  alias Brando.Content.Block
  alias Brando.Pages.Page

  @vars ["entry_block", "block", "vars"]

  setup %{current_user: user} do
    page = Factory.insert(:page, creator: user, title: "Events", uri: "events")

    module =
      Brando.ProposalFixtures.module!(user, "Event", ~s(<p>{{ day }}</p>),
        vars: [%{key: "day", type: "date", label: "Day"}]
      )

    %{page: page, module: module}
  end

  test "an entry form renders a block's date variable with the date input", c do
    uid = insert_block!(c, "2026-12-01")
    view = open(c.conn, c.page)

    picker = ~s|#entry_block_form-#{uid} [phx-hook="Brando.DatePicker"]|
    # As it is stored, which a page that is back says it had shown
    assert has_element?(view, ~s|#{picker}[data-value="2026-12-01"][data-stored="2026-12-01"]|)
  end

  test "an empty date variable renders an empty date input", c do
    uid = insert_block!(c, nil)
    view = open(c.conn, c.page)

    assert has_element?(view, ~s|#entry_block_form-#{uid} [phx-hook="Brando.DatePicker"][data-value=""]|)
  end

  test "a changed date saves", c do
    uid = insert_block!(c, "2026-12-01")
    view = open(c.conn, c.page)

    set(view, uid, @vars ++ ["0", "value"], "2027-01-15")
    render(view)
    save(view)

    assert [%{key: "day", type: :date, value: "2027-01-15"}] = saved_vars(c.page)
  end

  test "the module editor makes a date variable and saves its default", c do
    {:ok, view, _html} = live(c.conn, "/admin/config/content/modules/update/#{c.module.id}")

    view |> element(~s(button.module-type-option[phx-value-type="date"])) |> render_click()

    assert has_element?(view, ~s|#module_form [phx-hook="Brando.DatePicker"][data-name="module[vars][0][value]"]|)

    # What the date picker writes to its hidden input
    view
    |> form("#module_form-el form.main-form")
    |> render_submit(%{"module" => %{"vars" => %{"0" => %{"value" => "2026-12-24"}}}})

    vars = Repo.preload(Repo.get!(Brando.Content.Module, c.module.id), :vars, force: true).vars
    assert %{type: :date, value: "2026-12-24"} = Enum.find(vars, &(&1.key == "date"))
  end

  defp insert_block!(c, value) do
    block =
      %Block{}
      |> Block.recursive_block_changeset(
        %{
          "uid" => Brando.Utils.generate_uid(),
          "type" => "module",
          "module_id" => c.module.id,
          "creator_id" => c.current_user.id,
          "source" => to_string(Page.Blocks),
          "vars" => [%{"key" => "day", "type" => "date", "label" => "Day", "sequence" => 0, "value" => value}]
        },
        c.current_user
      )
      |> Repo.insert!()

    struct(Page.Blocks, %{entry_id: c.page.id, block_id: block.id, sequence: 0}) |> Repo.insert!()
    block.uid
  end

  defp open(conn, page) do
    {view, _html} = live_form(conn, "/admin/pages/update/#{page.id}")
    await_selector(view, "[data-block-uid]")
    view
  end

  # A save is two submits: the first collects the blocks, the second writes
  defp save(view) do
    view |> form("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> form("#page_form_form") |> render_submit()
  end

  defp saved_vars(page) do
    [row] = rows(page)
    row.block.vars
  end
end
