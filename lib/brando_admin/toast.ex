defmodule BrandoAdmin.Toast do
  @moduledoc false
  defmacro __using__(_) do
    quote do
      def handle_info({:toast, message}, %{assigns: %{current_user: current_user}} = socket) do
        BrandoAdmin.Toast.send_to(current_user, message)
        {:noreply, socket}
      end
    end
  end

  use Gettext, backend: Brando.Gettext

  @doc """
  Tells the editor in this tab that an upload stays in the library: the row
  it was uploaded into was removed before it arrived. The editor's other
  tabs started no such upload.
  """
  def upload_row_gone(socket) do
    Phoenix.LiveView.push_event(socket, "b:toast", %{
      level: :error,
      message:
        gettext("The upload is in the library. Its row was removed while it uploaded, so it was not added to the form.")
    })
  end

  @doc """
  Tells the editor in this tab that the caption, alt text or settings they saved
  go nowhere: the image or video was taken out of the gallery while they typed.
  """
  def picture_gone(socket) do
    Phoenix.LiveView.push_event(socket, "b:toast", %{
      level: :error,
      message: gettext("The text was not saved. Its image or video was removed from the gallery while you typed.")
    })
  end

  @doc """
  Tells the editor in this tab that a copy from the image editor stays in the
  library: the picture it was made from was taken out of the gallery, or got
  another image, meanwhile.
  """
  def copy_left(socket) do
    Phoenix.LiveView.push_event(socket, "b:toast", %{
      level: :error,
      message: gettext("The copy is in the library. The form could not add it to the field it was made for.")
    })
  end

  def send(payload, opts \\ %{type: :mutation, level: :success})

  def send(payload, %{type: :mutation} = opts) do
    schema = payload.identifier.schema

    translated_type = Brando.Blueprint.get_singular(schema)

    identifier_with_type =
      payload.identifier
      |> identifier_fields()
      |> Map.put(:type, translated_type)

    payload = put_in(payload, [:identifier], identifier_with_type)

    map =
      Map.merge(%{payload: payload}, opts)
      |> Map.put(:authorization, %{
        prefix: Brando.Tenant.current_prefix(),
        schema: schema,
        entry_id: payload.identifier.entry_id
      })

    Brando.endpoint().broadcast("lobby", "toast", map)
  end

  def send_to(user, message, opts \\ %{level: :success, type: :notification})

  def send_to(user, message, opts) do
    Brando.endpoint().broadcast("user:#{user.id}", "toast", Map.merge(%{payload: message}, opts))
  end

  # Shallow, so updated_at stays a DateTime that encodes as ISO 8601: the
  # lobby channel pushes the payload through the socket's JSON serializer.
  # The title as text: the toast sets it as text, and a HEEx identifier stores it escaped.
  defp identifier_fields(%_{} = identifier),
    do: identifier |> Map.from_struct() |> Map.delete(:__meta__) |> identifier_fields()

  defp identifier_fields(%{title: _} = identifier),
    do: Map.put(identifier, :title, Brando.Content.Identifier.title_text(identifier))

  defp identifier_fields(identifier), do: identifier
end
