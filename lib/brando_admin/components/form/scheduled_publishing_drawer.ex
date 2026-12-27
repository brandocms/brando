defmodule BrandoAdmin.Components.Form.ScheduledPublishingDrawer do
  @moduledoc false
  use BrandoAdmin, :component
  use Gettext, backend: Brando.Gettext

  alias BrandoAdmin.Components.Content
  alias BrandoAdmin.Components.Form.Input

  attr :id, :string, required: true
  attr :publish_at, Phoenix.HTML.FormField, required: true
  attr :unpublish_at, Phoenix.HTML.FormField, required: true
  attr :status, Phoenix.HTML.FormField, required: true
  attr :close, :any, required: true

  def render(assigns) do
    ~H"""
    <Content.drawer
      id={@id}
      title={gettext("Scheduled publishing")}
      close={@close}
      icon="calendar-days"
      workspace
      editor
      narrow
    >
      <:info>
        <p>
          {gettext("Set a future publishing date for this entry. Leave blank for immediate publishing.")}
        </p>
      </:info>
      <div class="brando-input">
        <Input.datetime
          field={@publish_at}
          label={gettext("Publish at")}
          instructions={publish_at_instructions(@status, @publish_at)}
        />
      </div>
      <div class="brando-input">
        <Input.datetime
          field={@unpublish_at}
          label={gettext("Expires")}
          instructions={gettext("The entry is deactivated at this time. Leave blank to keep it published.")}
        />
      </div>
    </Content.drawer>
    """
  end

  # The job publishes only a pending entry: a coming date on a draft does nothing
  defp publish_at_instructions(%{form: %{source: %Ecto.Changeset{} = source}}, %{form: %{source: changeset}}) do
    with true <- to_string(Ecto.Changeset.get_field(source, :status)) in ["draft", "disabled"],
         %DateTime{} = publish_at <- Ecto.Changeset.get_field(changeset, :publish_at),
         true <- DateTime.after?(publish_at, DateTime.utc_now()) do
      gettext("Only a pending entry is published at this time. Set the status to Pending to schedule it.")
    else
      _ -> nil
    end
  end

  defp publish_at_instructions(_, _), do: nil
end
