defmodule BrandoAdmin.Components.Form.Fields do
  @moduledoc """
  The entry form's fields and drawers, beside its block fields. The parent
  owns the changeset, uploads and events. Only this subtree needs patching
  when the changeset changes.
  """
  use BrandoAdmin, :live_component

  alias BrandoAdmin.Components.Form
  alias BrandoAdmin.Components.Form.AlternatesDrawer
  alias BrandoAdmin.Components.Form.MetaDrawer
  alias BrandoAdmin.Components.Form.RevisionsDrawer
  alias BrandoAdmin.Components.Form.Rows
  alias BrandoAdmin.Components.Form.ScheduledPublishingDrawer

  def update(%{seed: %{ref: ref, form: form}} = assigns, socket) do
    socket = assign(socket, Map.delete(assigns, :seed))
    # A later parent render still carries the last synchronous seed.
    if socket.assigns[:ref] == ref, do: {:ok, socket}, else: {:ok, assign(socket, ref: ref, form: form)}
  end

  def update(%{ref: ref, form: form}, %{assigns: %{ref: ref}} = socket), do: {:ok, assign(socket, :form, form)}

  # A save or replacement overtook this edit.
  def update(%{ref: _old}, socket), do: {:ok, socket}

  def render(assigns) do
    ~H"""
    <div id={"#{@id}-fields"} style="display: contents">
      <Rows.page_inputs id={@id} form={@form} />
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
