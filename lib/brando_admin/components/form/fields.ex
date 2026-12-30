defmodule BrandoAdmin.Components.Form.Fields do
  @moduledoc """
  The entry form's fields and drawers, beside its block fields. The parent
  owns the changeset, uploads and events. Only this subtree needs patching
  when the changeset changes.
  """
  use BrandoAdmin, :live_component

  alias BrandoAdmin.Components.Form
  alias BrandoAdmin.Components.Form.AlternatesDrawer
  alias BrandoAdmin.Components.Form.FieldState
  alias BrandoAdmin.Components.Form.Input.SubformHelpers
  alias BrandoAdmin.Components.Form.MetaDrawer
  alias BrandoAdmin.Components.Form.Primitives
  alias BrandoAdmin.Components.Form.RevisionsDrawer
  alias BrandoAdmin.Components.Form.Rows
  alias BrandoAdmin.Components.Form.Rows.Grants
  alias BrandoAdmin.Components.Form.ScheduledPublishingDrawer
  alias BrandoAdmin.Components.Form.Subform

  @doc """
  Sends the form `id` after an edit, `form`, to what draws it, which had
  `before`. `ref` is that of the last seed.

  The rows of a subform get it themselves (`Subform.send_edit/3`). With only
  the row patched, an edit in it doesn't make the browser go through its list
  and all the fields around that. All of it is sent at once, so the page has
  it with the next thing it asks for.

  Each of them is a patch of its own, and the browser can send something
  between two of them. So the revision, which says what the page shows
  (`Rows.Page`), goes last: under an older one, what is new on the page is
  only sent again. Under a newer one, what is old on it would be this
  editor's edit.
  """
  def send_edit(id, ref, before, form, tabs) do
    before = put_drawn(before, ref)
    form = put_drawn(form, ref)
    send_update(__MODULE__, id: id, ref: ref, form: form)

    for input <- inputs(tabs), do: send_edit(input, before, form)
    send_update(Rows.Page, id: "#{id}-rows", edited: form)
    :ok
  end

  # The options can be made of what is in the rows
  defp send_edit(%{type: type, name: name, opts: opts}, _, form) when type in [:select, :multi_select] do
    field = form[name]

    if is_function(opts[:options]),
      do: send_update(Primitives.input_target(type), id: field.id, action: :take_form, field: field)
  end

  defp send_edit(%{name: name} = input, before, form) do
    if SubformHelpers.numbered?(input), do: Subform.send_edit("#{form.id}-subform-#{name}", before[name], form[name])
  end

  # What a subform's rows were last drawn with, other than by an edit
  defp put_drawn(form, ref), do: %{form | options: Keyword.put(form.options, :drawn, ref)}

  defp inputs(tabs),
    do: for(tab <- tabs, %{fields: inputs} <- tab.fields, %{name: name} = input when name != nil <- inputs, do: input)

  # A later parent render still carries the last synchronous seed.
  def update(%{seed: %{ref: ref}} = assigns, %{assigns: %{ref: ref}, private: %{latest: latest}} = socket),
    do: {:ok, socket |> assign(Map.delete(assigns, :seed)) |> assign(:form, latest)}

  def update(%{seed: %{ref: ref, form: form}} = assigns, socket) do
    form = put_drawn(form, ref)
    assigns = assigns |> Map.delete(:seed) |> Map.merge(%{ref: ref, form: form, seeded: form})
    {:ok, socket |> assign(assigns) |> put_private(:latest, form)}
  end

  def update(%{ref: ref, form: form}, %{assigns: %{ref: ref} = assigns, private: %{latest: latest}} = socket) do
    socket = put_private(socket, :latest, form)
    {:ok, if(rows_alone?(latest, form, assigns[:body_tabs] || []), do: socket, else: assign(socket, :form, form))}
  end

  # A save or replacement overtook this edit.
  def update(%{ref: _old}, socket), do: {:ok, socket}

  # Whether an edit changed nothing but rows, which have it already
  defp rows_alone?(before, form, tabs) do
    {lists, inputs} = tabs |> inputs() |> Enum.split_with(&SubformHelpers.numbered?/1)
    lists = Enum.map(lists, & &1.name)

    lists != [] and not reads_all?(tabs, inputs) and without(before, lists) == without(form, lists) and
      FieldState.inputs(before, inputs, :form) == FieldState.inputs(form, inputs, :form)
  end

  # Something of the site's own can show what is in the rows
  defp reads_all?(tabs, inputs) do
    Enum.any?(inputs, &FieldState.opaque?/1) or
      Enum.any?(tabs, fn tab ->
        (Map.get(tab, :alerts) || []) != [] or
          Enum.any?(tab.fields, &(is_nil(Map.get(&1, :fields)) or &1.component != nil))
      end)
  end

  defp without(%{source: source, params: params} = form, lists) do
    names = Enum.map(lists, &to_string/1)

    {source.action, source.data, Map.drop(source.changes, Grants.stamps() ++ lists), Keyword.drop(form.errors, lists),
     Map.reject(params, fn {name, _} -> name in names or String.starts_with?(name, "_") end)}
  end

  def render(assigns) do
    ~H"""
    <div id={"#{@id}-fields"} style="display: contents">
      <.live_component module={Rows.Page} id={"#{@id}-rows"} form={@seeded} />
      <MetaDrawer.render
        :if={@has_meta?}
        id={"#{@id}-meta-drawer"}
        form={@form}
        config={MetaDrawer.config(@schema, @form_blueprint, @current_user)}
        entry_id={@entry.id}
        form_cid={@form_cid}
        form_id={@id}
        current_user={@current_user}
        close={toggle_drawer("##{@id}-meta-drawer")}
      />

      <.live_component
        :if={@has_revisioning?}
        module={RevisionsDrawer}
        id={"#{@id}-revisions-drawer"}
        current_user={@current_user}
        entry_id={@entry_id}
        form={@form}
        form_blueprint={@form_blueprint}
        form_cid={@form_cid}
        form_id={@id}
        status={@status_revisions}
        working_copy={@working_copy}
        close={
          JS.push("toggle_revisions_drawer_status", target: @form_cid)
          |> toggle_drawer("##{@id}-revisions-drawer")
        }
      />

      <ScheduledPublishingDrawer.render
        :if={@has_scheduled_publishing?}
        id={"#{@id}-scheduled-publishing-drawer"}
        status={@form[:status]}
        publish_at={@form[:publish_at]}
        unpublish_at={@form[:unpublish_at]}
        close={toggle_drawer("##{@id}-scheduled-publishing-drawer")}
      />

      <.live_component
        :if={@has_alternates?}
        module={AlternatesDrawer}
        id={"#{@id}-alternates-drawer"}
        entry={@entry}
        current_user={@current_user}
        on_close={toggle_drawer("##{@id}-alternates-drawer")}
        on_remove_link={JS.push("remove_link", target: @form_cid)}
      />

      <Form.form_tabs
        tabs={@body_tabs}
        read_only_text={@read_only_text}
        active_tab={@active_tab}
        current_user={@current_user}
        form={@form}
        form_cid={@form_cid}
        form_id={@id}
        schema={@schema}
        read_generation={@read_generation}
        source_locked={@source_locked}
      />
    </div>
    """
  end
end
