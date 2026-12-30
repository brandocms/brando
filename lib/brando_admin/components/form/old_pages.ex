defmodule BrandoAdmin.Components.Form.OldPages do
  @moduledoc """
  The one thing a page opened before 0.55 is still heard for. Its script holds
  nothing of what is typed but the inputs themselves, and sends its whole form
  when it is back after the upgrade (`draft_capture`). That is kept as a whole
  copy, as the release it was opened in did, and offered to its editor.

  Everything else its script sends is ignored: `recover_blocks`, and an event
  called `ignore` for each block.

  TODO: remove in 0.56, with `Brando.Drafts.write/7`.
  """

  import Phoenix.LiveView, only: [push_event: 3]

  alias Brando.Drafts
  alias Brando.Drafts.Modules
  alias Brando.Drafts.Params
  alias BrandoAdmin.Components.Form.Drafts, as: FormDrafts
  alias BrandoAdmin.Components.Form.LockedFields

  require Logger

  def keep_capture(%{assigns: %{draft: %{}, blocks_ready?: true}} = socket, params) do
    payload = payload(socket, params)

    if payload == payload(socket, %{}),
      do: stored(socket, params, Ecto.UUID.generate()),
      else: write(socket, params, payload)
  rescue
    error ->
      Logger.error("A form from before the upgrade could not be kept: #{inspect(error.__struct__)}")
      socket
  end

  def keep_capture(socket, _params), do: socket

  defp write(%{assigns: %{schema: schema, entry: entry}} = socket, params, payload) do
    identity = FormDrafts.identity(socket)
    # One page keeps to one copy
    id = Process.get(__MODULE__) || Ecto.UUID.generate()
    Process.put(__MODULE__, id)
    version = Brando.Blueprint.Snapshot.get_current_version(schema)
    generation = System.unique_integer([:positive, :monotonic])

    case Drafts.write(identity, id, generation, payload, Drafts.fingerprint(entry), version) do
      {:ok, _} -> socket |> stored(params, id) |> FormDrafts.refresh()
      _ -> socket
    end
  end

  # Its script waits for this before it lets go of the text
  defp stored(socket, params, id) do
    push_event(socket, "b:draft-saved", %{
      id: socket.assigns.id,
      generation: params["generation"],
      request_id: params["request_id"],
      draft_id: id
    })
  end

  defp payload(%{assigns: assigns}, params) do
    %{schema: schema, form_blueprint: blueprint, entry: entry, current_user: user, singular: singular} = assigns
    main = Plug.Conn.Query.decode(params["main"] || "")

    raw =
      LockedFields.lock(
        main[singular] || %{},
        schema,
        blueprint,
        BrandoAdmin.Authorization.superuser?(user),
        assigns[:locked_values] || {%{}, %{}},
        entry
      )

    changeset = entry |> schema.changeset(raw, user) |> Brando.RichText.validate_form(blueprint)
    saved = FormDrafts.saved_payload(schema, blueprint, entry, user)
    forms = Map.new(params["blocks"] || %{}, &block_form/1)

    blocks =
      Map.new(saved["blocks"], fn {field, rows} ->
        {field, Enum.map(rows, &Map.update!(&1, "block", fn block -> Params.overlay_block(block, forms) end))}
      end)

    main = FormDrafts.main_params(schema, blueprint, changeset)
    %{saved | "main" => main, "blocks" => blocks} |> Map.put("modules", Modules.manifest(blocks))
  end

  defp block_form({uid, encoded}) do
    decoded = Plug.Conn.Query.decode(encoded)
    {uid, decoded["entry_block"] || decoded["child_block"] || %{}}
  end
end
