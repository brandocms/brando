defmodule Brando.Test.EntryPages do
  @moduledoc """
  What most tests of an entry's page do: open it, read its form, save it. Imported by name,
  for a `Brando.LiveCase`.
  """
  import Brando.LiveCase
  import Brando.Test, only: [await_selector: 2]
  import ExUnit.Assertions
  import Phoenix.ConnTest, only: [get: 2]
  import Phoenix.LiveViewTest, except: [find_live_child: 2, live_children: 1]

  alias Brando.EditSessionEditors

  @endpoint BrandoIntegrationWeb.Endpoint

  @doc "Opens a page with blocks, once they are drawn."
  def open_page(conn, page) do
    {view, _html} = live_form(conn, "/admin/pages/update/#{page.id}")
    await_selector(view, "[data-block-uid]")
    view
  end

  @doc "The assigns of the one form there is in `view`."
  def form_assigns(view) do
    {components, _, _} = :sys.get_state(view.pid).components
    [assigns] = for {_cid, {BrandoAdmin.Components.Form, _id, assigns, _, _}} <- components, do: assigns
    assigns
  end

  @doc "The changeset of that form."
  def form_source(view), do: form_assigns(view).form.source

  def await_editing_tab(view), do: EditSessionEditors.await(fn -> form_assigns(view).tab_editing? end)

  @doc "Saves a page as its button does: the second submit is the one that writes. Returns what that gives."
  def submit_page(view) do
    view |> element("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{}, 5_000)
    view |> element("#page_form_form") |> render_submit()
  end

  @doc "`submit_page/1`, which leads to the list."
  def save_page(view) do
    submit_page(view)
    assert_redirect(view)
  end

  @doc "Saves a page, and stays in it."
  def save_and_stay(view) do
    push_save(view, "page_form", %{"stay" => true})
    assert_push_event(view, "b:submit", %{token: token}, 5_000)
    push_save(view, "page_form", %{"token" => token})
    settle(view)
  end

  @doc "The uids of a page's root blocks, in their order."
  def root_uids(view) do
    for id <- attributes(view, "form[id^=entry_block_form-]", "id"),
        do: String.replace_prefix(id, "entry_block_form-", "")
  end

  @doc "What the elements at `selector` have for the attribute `name`."
  def attributes(view, selector, name),
    do: view |> render() |> Floki.parse_document!() |> Floki.attribute(selector, name)
end
