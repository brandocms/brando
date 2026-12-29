defmodule Brando.TransformerForms do
  @moduledoc """
  An entry form with a transformer field, driven through its LiveView
  (`Brando.LiveCase`): a form is `%{view, id}`, the view and the form's id.
  The SyncTest article's items are the transformer's rows.
  """

  import Ecto.Query, only: [from: 2]
  import ExUnit.Assertions, only: [assert_receive: 2, flunk: 1]
  import Phoenix.ConnTest, only: [get: 2]

  import Phoenix.LiveViewTest,
    only: [assert_push_event: 4, put_connect_params: 2, render: 1, render_hook: 3, with_target: 2]

  require Brando.LiveCase

  alias Brando.LiveCase
  alias Brando.SyncTest.ArticleItem
  alias BrandoAdmin.Components.Form
  alias BrandoAdmin.Components.Form.Transformer
  alias BrandoIntegration.Repo

  @endpoint BrandoIntegrationWeb.Endpoint

  @doc """
  Opens the article's form as the browser tab `tab` and waits until the tab
  edits: `form` is `{path, id, singular}`, the form's path with `:id`, its id
  and its entry's singular. Returns `%{view, id, singular}`.
  """
  def open_tab(conn, article, {path, id, singular}, tab) do
    params = %{"brando_tab" => tab, "brando_tab_seq" => System.unique_integer([:monotonic, :positive])}

    {view, _} =
      conn
      |> put_connect_params(params)
      |> LiveCase.live_form(String.replace(path, ":id", to_string(article.id)), id)

    await(fn -> form_assigns(view, id).tab_editing? end)
    %{view: view, id: id, singular: singular}
  end

  @doc "Every live component in the form's view."
  def components(%{view: view}) do
    {:ok, components} = Phoenix.LiveView.Debug.live_components(view.pid)
    components
  end

  @doc "The assigns of the form component `id`."
  def form_assigns(view, id) do
    {:ok, components} = Phoenix.LiveView.Debug.live_components(view.pid)
    Enum.find(components, &(&1.module == Form and &1.id == id)).assigns
  end

  @doc "The transformer's assigns."
  def transformer(form), do: Enum.find(components(form), &(&1.module == Transformer)).assigns

  @doc "The form component, as an event target."
  def form_target(%{view: view, id: id}), do: with_target(view, LiveCase.cid_of(view, "##{id}-el"))

  @doc "The transformer's uploader, as an event target."
  def transformer_target(%{view: view} = form),
    do: with_target(view, LiveCase.cid_of(view, "##{transformer(form).id}-uploader"))

  @doc "Waits until `fun` returns true, polling every 20 ms as long as an `assert_receive` waits, then fails."
  def await(fun, tries \\ div(ExUnit.configuration()[:assert_receive_timeout], 20)) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("never came true")
      true -> Process.sleep(20) && await(fun, tries - 1)
    end
  end

  @doc "A row added with `label`: its DOM id."
  def add_row(form, label) do
    before = Enum.map(transformer(form).items, & &1.dom_id)
    form |> transformer_target() |> render_hook("add_entry", %{})
    [dom_id] = Enum.map(transformer(form).items, & &1.dom_id) -- before
    set_field(form, dom_id, "label", label)
    dom_id
  end

  @doc "Sets the row `dom_id`'s `field` to `value`."
  def set_field(form, dom_id, field, value) do
    form |> transformer_target() |> render_hook("update_field", %{"dom_id" => dom_id, "field" => field, "value" => value})
  end

  @doc "The label a row shows."
  def shown_label(item), do: Map.get(item.entry, :label)

  @doc "The rows the transformer shows: label, and id once saved."
  def shown(form), do: Enum.map(transformer(form).items, &{shown_label(&1), &1.entry.id})

  @doc "The form's params as the browser sends them, with `changes` (`{path, value}`) put in."
  def browser_form(%{view: view, id: id}, changes) do
    view
    |> render()
    |> LiveCase.form_params("##{id}_form")
    |> then(&Enum.reduce(changes, &1, fn {path, value}, acc -> put_in(acc, path, value) end))
    |> Plug.Conn.Query.encode()
  end

  @doc """
  "Save and continue editing" with `changes` in the form's params: the first
  `save_form` collects the rows; the second, with the token from `b:submit`,
  writes.
  """
  def save(form, changes \\ []) do
    form |> form_target() |> render_hook("save_form", %{"form" => browser_form(form, changes), "stay" => true})
    assert_push_event(form.view, "b:submit", %{token: token}, 5_000)
    form |> form_target() |> render_hook("save_form", %{"form" => browser_form(form, changes), "token" => token})
    LiveCase.settle(form.view)
  end

  @doc "The title the form holds."
  def form_title(%{view: view, id: id}), do: Ecto.Changeset.get_field(form_assigns(view, id).form.source, :title)

  @doc "The article's saved title."
  def saved_title(article), do: Repo.one(from a in "synctest_articles", where: a.id == ^article.id, select: a.title)

  @doc "The article's saved rows, `{label, id}` in order."
  def rows(article) do
    Repo.all(from i in ArticleItem, where: i.article_id == ^article.id, order_by: i.sequence, select: {i.label, i.id})
  end
end
